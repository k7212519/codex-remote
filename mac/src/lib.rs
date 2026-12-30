mod access;
mod accounts;
mod assets;
mod config;
mod control;
mod files;
mod gateway;
mod identity;
mod local_voice;
mod native;
mod rpc;
mod voice;
mod web_tls;
mod worker;
use anyhow::{Result, ensure};
use axum::{
    Json, Router,
    body::Bytes,
    extract::{DefaultBodyLimit, State},
    http::{HeaderMap, Method, StatusCode, Uri},
    response::{IntoResponse, Response},
    routing::any,
};
use gateway::Runtime;
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use std::{
    collections::HashMap,
    fs,
    os::unix::fs::OpenOptionsExt,
    path::{Path, PathBuf},
    sync::Arc,
};
use subtle::ConstantTimeEq;
use tokio::{
    net::TcpListener,
    sync::{Mutex, Notify},
    time::{Duration, timeout},
};
use worker::Worker;
const VERSION: &str = env!("CARGO_PKG_VERSION");
#[derive(Debug, Clone)]
struct Failure(u16, String);
type Api<T> = std::result::Result<T, Failure>;
fn err(status: u16, message: &str) -> Failure {
    Failure(status, message.into())
}
impl IntoResponse for Failure {
    fn into_response(self) -> Response {
        (
            StatusCode::from_u16(self.0).unwrap_or(StatusCode::INTERNAL_SERVER_ERROR),
            [("cache-control", "no-store")],
            Json(json!({"error":self.1})),
        )
            .into_response()
    }
}
fn now() -> i64 {
    chrono::Utc::now().timestamp_millis()
}
fn equal(a: &str, b: &str) -> bool {
    a.as_bytes().ct_eq(b.as_bytes()).into()
}
fn hash(bytes: &[u8]) -> String {
    format!("{:x}", Sha256::digest(bytes))
}
fn header<'a>(h: &'a HeaderMap, key: &str) -> &'a str {
    h.get(key).and_then(|v| v.to_str().ok()).unwrap_or_default()
}
fn reply(body: Value) -> Response {
    (
        [
            ("cache-control", "no-store"),
            ("x-content-type-options", "nosniff"),
        ],
        Json(body),
    )
        .into_response()
}
fn object(headers: &HeaderMap, bytes: &[u8]) -> Api<Value> {
    if bytes.len() > 65536 {
        return Err(err(413, "请求过大"));
    }
    if header(headers, "content-type").split(';').next() != Some("application/json") {
        return Err(err(415, "需要 JSON"));
    }
    serde_json::from_slice::<Value>(bytes)
        .ok()
        .filter(Value::is_object)
        .ok_or(err(400, "无效 JSON"))
}
struct App {
    root: PathBuf,
    base: PathBuf,
    token: String,
    accounts_token: String,
    origin: String,
    foreground: bool,
    active: Mutex<Option<Runtime>>,
    accounts: Mutex<accounts::State>,
    continuation: accounts::continuation::Controller,
    events: std::sync::Mutex<Vec<Value>>,
    shutdown: Notify,
}
impl App {
    fn record(&self, message: &'static str) {
        let mut events = self.events.lock().unwrap();
        if events.len() >= 50 {
            events.remove(0);
        }
        events.push(json!({"at":chrono::Utc::now().to_rfc3339(),"message":message}));
    }
    async fn status(&self, running: Option<&Runtime>) -> Api<Value> {
        let access = access::Access::load(&self.root)?;
        let settings = config::settings(&self.root)?;
        let gateway = match running {
            Some(r) => r.gateway.status().await?,
            None => json!({"running":false,"chats":[],"devices":[]}),
        };
        Ok(
            json!({"kind":"codex-remote-manager","platform":"darwin","engine":"rust","foreground":self.foreground,"version":VERSION,
            "capabilities":{"autoStart":false,"elevate":false},"addresses":settings["addresses"],
            "webTls":web_tls::load(&self.root)?,"passwordEnabled":access.is_some(),"publicOrigin":access.map(|a|a.origin),"config":settings["config"],"detectedCodexBinary":settings["detectedCodexBinary"],"gateway":gateway,
            "events":*self.events.lock().unwrap(),"recovery":{"state":"idle","attempts":0,"nextRetryAt":null}}),
        )
    }
    async fn start(&self, active: &mut Option<Runtime>) -> Api<()> {
        let cfg = config::load(&self.root)?;
        if active.as_ref().is_some_and(|r| r.gateway.config == cfg) {
            return Ok(());
        }
        let prior = if let Some(mut runtime) = active.take() {
            runtime.stop().await;
            Some(runtime.gateway.config.clone())
        } else {
            None
        };
        match Runtime::start(self, cfg).await {
            Ok(r) => {
                self.record("手机和网页连接服务已启动");
                *active = Some(r);
                Ok(())
            }
            Err(e) => {
                if let Some(cfg) = prior {
                    *active = Runtime::start(self, cfg).await.ok()
                }
                self.record("启动失败，请检查网络和配置");
                Err(e)
            }
        }
    }
}
async fn admin(
    State(app): State<Arc<App>>,
    method: Method,
    uri: Uri,
    h: HeaderMap,
    body: Bytes,
) -> Api<Response> {
    if header(&h, "host") != &app.origin[7..]
        || h.contains_key("origin") && header(&h, "origin") != app.origin
    {
        return Err(err(403, "仅允许本机页面"));
    }
    let route = uri.path();
    if method == Method::GET
        && matches!(
            route,
            "/" | "/style.css" | "/qrcode.js" | "/app.js" | "/brand.svg"
        )
    {
        let file = if route == "/" {
            "index.html"
        } else {
            &route[1..]
        };
        let path = app.base.join("mac/settings").join(file);
        let data = tokio::fs::read(path)
            .await
            .map_err(|_| err(404, "设置资源缺失"))?;
        let mime = match file {
            "index.html" => "text/html; charset=utf-8",
            "style.css" => "text/css; charset=utf-8",
            "brand.svg" => "image/svg+xml",
            _ => "text/javascript; charset=utf-8",
        };
        return Ok(([("content-type",mime),("cache-control","no-store"),("referrer-policy","no-referrer"),("x-content-type-options","nosniff"),("content-security-policy","default-src 'self'; script-src 'self'; style-src 'self'; connect-src 'self'; img-src 'self' data:; frame-ancestors 'self'; base-uri 'none'")],data).into_response());
    }
    // Browser settings URLs (including MCP links) never carry the native account capability.
    let token = if route == "/api/accounts" {
        &app.accounts_token
    } else {
        &app.token
    };
    if !equal(header(&h, "authorization"), &format!("Bearer {token}")) {
        return Err(err(401, "请重新打开设置页面"));
    }
    if method == Method::POST && route == "/api/accounts" {
        return accounts::handle(&app, object(&h, &body)?).await.map(reply);
    }
    let mut active = app.active.lock().await;
    if method == Method::GET && route == "/api/status" {
        return Ok(reply(app.status(active.as_ref()).await?));
    }
    if method != Method::POST {
        return Err(err(404, "未知接口"));
    }
    let input = object(&h, &body)?;
    let result = match route {
        "/api/web-tls" => {
            let previous = web_tls::load(&app.root)?;
            web_tls::save(&app.root, &input)?;
            if let Some(mut old) = active.take() {
                old.stop().await;
                if let Err(e) = app.start(&mut active).await {
                    web_tls::save(&app.root, &previous)?;
                    app.start(&mut active).await?;
                    return Err(e);
                }
            }
            json!({"saved":true})
        }
        "/api/password" => {
            access::Access::configure(&app.root, &input).await?;
            if let Some(mut old) = active.take() {
                old.stop().await;
                app.start(&mut active)
                    .await
                    .map_err(|_| err(503, "密码设置已保存，服务未启动，请检查网卡和端口"))?;
            }
            app.record("访问密码设置已更新");
            json!({"saved":true})
        }
        "/api/config" => config::save(&app.root, &input)?,
        "/api/start" => {
            app.start(&mut active).await?;
            app.status(active.as_ref()).await?
        }
        "/api/stop" => {
            let _ = fs::remove_file(app.root.join("resume-lan.local.json"));
            if let Some(mut runtime) = active.take() {
                runtime.stop().await;
            }
            app.record("连接服务已停止");
            app.status(None).await?
        }
        "/api/pairing" => {
            if input["mode"] != "existing"
                || input
                    .as_object()
                    .unwrap()
                    .keys()
                    .any(|k| !matches!(k.as_str(), "mode" | "apply" | "rotate" | "config"))
            {
                return Err(err(400, "仅支持局域网"));
            }
            if input["apply"] == true {
                if input["mode"] != input["config"]["mode"] {
                    return Err(err(400, "网络方式不一致"));
                }
                let path = app.root.join("config.local.json");
                let previous =
                    identity::read(&path, Value::Null).map_err(|_| err(500, "配置读取失败"))?;
                config::save(&app.root, &input["config"])?;
                if let Err(error) = app.start(&mut active).await {
                    // Runtime::start restores the old listener. Restore its persisted settings too.
                    if previous.is_null() {
                        fs::remove_file(path).map_err(|_| err(500, "启动失败，无法撤销配置"))?;
                    } else {
                        identity::save(&path, previous.to_string().as_bytes())
                            .map_err(|_| err(500, "启动失败，无法恢复原配置"))?;
                    }
                    return Err(error);
                }
                let _ = identity::save(
                    &app.root.join("resume-lan.local.json"),
                    input["config"]["host"].to_string().as_bytes(),
                );
            }
            let g = &active.as_ref().ok_or(err(409, "请先启用服务"))?.gateway;
            if config::load(&app.root)? != g.config {
                return Err(err(409, "请先应用已保存配置"));
            }
            g.pairing(input["rotate"] == true, json!({"networkMode":"lan"}))
                .await
        }
        "/api/revoke" => {
            active
                .as_ref()
                .ok_or(err(409, "服务尚未运行"))?
                .gateway
                .revoke(input["id"].as_str().unwrap_or_default())
                .await?
        }
        "/api/permissions" => {
            std::process::Command::new("/usr/bin/open")
                .args(["-b", "com.apple.systempreferences"])
                .status()
                .map_err(|_| err(500, "请手动打开系统设置"))?;
            json!({"opened":true})
        }
        "/api/shutdown" => {
            app.shutdown.notify_one();
            json!({"stopping":true})
        }
        _ => return Err(err(404, "未知接口")),
    };
    match route {
        "/api/config" => app.record("配置已保存，启用后生效"),
        "/api/revoke" => app.record("已撤销一台设备的授权"),
        "/api/pairing" => app.record("已生成配对信息"),
        _ => {}
    }
    Ok(reply(result))
}
struct Lock(PathBuf);
impl Drop for Lock {
    fn drop(&mut self) {
        for file in ["manager.local.json", "manager.lock/pid"] {
            let _ = fs::remove_file(self.0.join(file));
        }
        let _ = fs::remove_dir(self.0.join("manager.lock"));
    }
}
fn reveal(origin: &str, token: &str) {
    let _ = std::process::Command::new("/usr/bin/open")
        .arg(format!("{origin}/#{token}"))
        .status();
}
#[tokio::main]
pub async fn run(menu: bool) -> Result<()> {
    let args: Vec<_> = std::env::args().collect();
    if args.get(1).is_some_and(|arg| arg == "--offline-voice") {
        return local_voice::helper();
    }
    let foreground = menu || args.iter().any(|v| v == "--foreground");
    let show = !menu && foreground && !args.iter().any(|v| v == "--no-browser");
    let base = std::env::current_dir()?;
    let root = args
        .windows(2)
        .find(|a| a[0] == "--data")
        .map(|a| PathBuf::from(&a[1]))
        .or_else(|| std::env::var_os("CODEX_REMOTE_DATA_DIR").map(PathBuf::from))
        .unwrap_or_else(|| {
            PathBuf::from(std::env::var_os("HOME").unwrap())
                .join("Library/Application Support/CodexRemote")
        });
    identity::private(&root)?;
    if let Some(op @ ("--stop" | "--web" | "--mcp")) = args.get(1).map(String::as_str) {
        return control::run(&root, op);
    }
    if args.get(1).is_some_and(|a| a == "--update-web") {
        return assets::publish(
            &root.join("web-v1"),
            &base.join("web"),
            args.get(2).map_or("publish", String::as_str),
        );
    }
    let endpoint = root.join("manager.local.json");
    let lock = root.join("manager.lock");
    if let Err(e) = fs::create_dir(&lock) {
        if e.kind() != std::io::ErrorKind::AlreadyExists {
            return Err(e.into());
        }
        let existing = identity::read(&endpoint, Value::Null)?;
        if let (Some(origin), Some(token), Some(pid)) = (
            existing["origin"].as_str(),
            existing["token"].as_str(),
            existing["pid"].as_u64(),
        ) {
            if origin
                .strip_prefix("http://127.0.0.1:")
                .is_some_and(|s| s.parse::<u16>().is_ok())
                && token.len() == 64
                && token.bytes().all(|v| v.is_ascii_hexdigit())
                && pid > 0
                && std::process::Command::new("/bin/kill")
                    .args(["-0", &pid.to_string()])
                    .status()?
                    .success()
            {
                if show {
                    reveal(origin, token)
                }
                return Ok(());
            }
        }
        anyhow::bail!("已有管理锁，未修改运行实例")
    }
    let _lock = Lock(root.clone());
    use std::io::Write;
    let mut pid = fs::OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(0o600)
        .open(lock.join("pid"))?;
    write!(pid, "{}", std::process::id())?;
    let listener = TcpListener::bind((
        "127.0.0.1",
        std::env::var("CODEX_REMOTE_MANAGER_PORT")
            .unwrap_or_else(|_| "0".into())
            .parse::<u16>()?,
    ))
    .await?;
    let app = Arc::new(App {
        continuation: accounts::continuation::Controller::load(&root),
        root,
        base,
        token: identity::random::<32>(),
        accounts_token: identity::random::<32>(),
        origin: format!("http://{}", listener.local_addr()?),
        foreground,
        events: Default::default(),
        active: Mutex::new(None),
        accounts: Default::default(),
        shutdown: Notify::new(),
    });
    identity::save(
        &endpoint,
        &serde_json::to_vec(
            &json!({"origin":app.origin,"token":app.token,"accountsToken":app.accounts_token,"pid":std::process::id()}),
        )?,
    )?;
    if menu || args.iter().any(|v| v == "--menu") {
        if let Ok(host) = identity::read(&app.root.join("resume-lan.local.json"), Value::Null) {
            if host.is_string() && config::load(&app.root).is_ok_and(|cfg| cfg["host"] == host) {
                let mut active = app.active.lock().await;
                let _ = app.start(&mut active).await;
            }
        }
    }
    tokio::spawn(accounts::scheduler(app.clone()));
    tokio::spawn(accounts::continuation::monitor(app.clone()));
    if show {
        reveal(&app.origin, &app.token)
    }
    eprintln!("Codex Remote · Rust 本机管理服务已启动");
    let router = Router::new()
        .fallback(any(admin))
        .layer(DefaultBodyLimit::max(65536))
        .with_state(app.clone());
    use tokio::signal::unix::{SignalKind, signal};
    let mut term = signal(SignalKind::terminate())?;
    let mut hup = signal(SignalKind::hangup())?;
    axum::serve(listener,router).with_graceful_shutdown(async move{
        tokio::select!{_=app.shutdown.notified()=>{},_=tokio::signal::ctrl_c()=>{},_=term.recv()=>{},_=hup.recv()=>{}}
        if let Some(mut runtime)=app.active.lock().await.take(){runtime.stop().await;}
    }).await?;
    Ok(())
}

#[unsafe(no_mangle)]
pub extern "C" fn codex_remote_run() -> i32 {
    match run(true) {
        Ok(()) => 0,
        Err(_) => 1,
    }
}
