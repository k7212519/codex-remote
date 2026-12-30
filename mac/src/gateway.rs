#[path = "browser.rs"]
mod browser;
use crate::identity::{Identity, random, read, save};
use crate::*;
use axum::{
    body::{Body, to_bytes},
    extract::{Extension, Query},
    http::{Method, Uri},
    routing::any,
};
use hyper_util::{rt::TokioIo, service::TowerToHyperService};
use openssl::ssl::Ssl;
use std::{io::Write, net::IpAddr, os::unix::fs::OpenOptionsExt};
use tokio::{
    sync::{Semaphore, watch},
    task::{JoinHandle, JoinSet},
};
use tokio_openssl::SslStream;

// Keep results for an hour from submission, including uncertain errors.
// Under sustained load apply backpressure rather than replaying recent commands.
struct Receipt {
    digest: String,
    result: watch::Receiver<Option<Api<Value>>>,
    started: std::time::Instant,
}
impl Receipt {
    fn retained(&self) -> bool {
        self.started.elapsed() < Duration::from_secs(3600)
            || (self.result.borrow().is_none() && self.result.has_changed().is_ok())
    }
}
const RECEIPT_LIMIT: usize = 2000;
pub struct Gateway {
    pub config: Value,
    pub identity: Identity,
    access: Option<access::Access>,
    web_fingerprint: Option<String>,
    web_host: String,
    pub address: String,
    pub(crate) worker: Worker,
    root: PathBuf,
    devices: Mutex<Vec<Value>>,
    pairing: Mutex<Pairing>,
    operations: Mutex<HashMap<String, Receipt>>,
    thread_locks: Mutex<HashMap<String, std::sync::Weak<Mutex<()>>>>,
    updates: Mutex<(i64, Value)>,
    voice: Semaphore,
    transfers: Semaphore,
    closed: std::sync::atomic::AtomicBool,
}
struct Pairing {
    pin: Option<String>,
    until: i64,
    attempts: HashMap<IpAddr, (i64, u32)>,
}
impl Pairing {
    fn new() -> Self {
        Self {
            pin: None,
            until: 0,
            attempts: HashMap::new(),
        }
    }
}
pub struct Runtime {
    pub gateway: Arc<Gateway>,
    listen: JoinHandle<()>,
    shutdown: Arc<Notify>,
}
impl Drop for Runtime {
    fn drop(&mut self) {
        self.listen.abort()
    }
}
impl Runtime {
    pub async fn stop(&mut self) {
        self.gateway
            .closed
            .store(true, std::sync::atomic::Ordering::Release);
        self.shutdown.notify_one();
        let _ = (&mut self.listen).await;
        let _ = timeout(
            Duration::from_secs(3),
            self.gateway.worker.call("close", json!({})),
        )
        .await;
    }
    pub async fn start(app: &App, config: Value) -> Api<Self> {
        let host = config["host"]
            .as_str()
            .ok_or(err(400, "缺少网卡"))?
            .to_owned();
        let port = config["port"].as_u64().ok_or(err(400, "缺少端口"))? as u16;
        let socket = bind(&host, port).await?;
        let root = app.root.clone();
        let identity = tokio::task::spawn_blocking(move || Identity::load(&root))
            .await
            .map_err(|_| err(500, "证书准备失败"))?
            .map_err(|_| err(500, "无法加载证书，请检查本地身份配置"))?;
        let access = access::Access::load(&app.root)?;
        let tls = web_tls::load(&app.root)?;
        let web_fingerprint = web_tls::validate(&tls)?;
        let web_host = tls["domain"]
            .as_str()
            .filter(|s| !s.is_empty())
            .unwrap_or(&host)
            .to_owned();
        let devices: Vec<Value> = serde_json::from_value(
            read(&app.root.join("secrets/devices.local.json"), json!([]))
                .map_err(|_| err(500, "读取设备失败"))?,
        )
        .map_err(|_| err(500, "设备记录无效"))?;
        let worker = Worker::new(&config);
        let gateway = Arc::new(Gateway {
            config,
            identity,
            access,
            web_fingerprint,
            web_host,
            root: app.root.clone(),
            address: format!("https://{host}:{port}"),
            worker,
            devices: Mutex::new(devices),
            pairing: Mutex::new(Pairing::new()),
            operations: Default::default(),
            thread_locks: Default::default(),
            updates: Default::default(),
            voice: Semaphore::new(1),
            transfers: Semaphore::new(2),
            closed: Default::default(),
        });
        let sites = browser::listeners(gateway.clone(), &app.base, &tls).await?;
        let mut sockets = vec![(
            socket,
            Router::new()
                .route("/v1/{*op}", any(handle))
                .with_state(gateway.clone()),
            Some(gateway.identity.tls.context().to_owned()),
        )];
        for (sock, site, ssl) in sites {
            sockets.push((
                sock,
                Router::new().fallback(any(browser::serve)).with_state(site),
                ssl.map(|a| a.context().to_owned()),
            ))
        }

        let shutdown = Arc::new(Notify::new());
        let stop = shutdown.clone();
        let listen = tokio::spawn(async move {
            let slots = Arc::new(Semaphore::new(40));
            let mut servers = JoinSet::new();
            for (socket, routes, tls) in sockets {
                let slots = slots.clone();
                servers.spawn(async move {
                    let mut jobs = JoinSet::new();
                    loop {
                        let result = tokio::select! {
                            _=jobs.join_next(),if !jobs.is_empty()=>continue,
                            result=socket.accept()=>result,
                        };
                        let Ok((stream, addr)) = result else { break };
                        let Ok(permit) = slots.clone().try_acquire_owned() else {
                            continue;
                        };
                        let tls = tls.clone();
                        let service =
                            TowerToHyperService::new(routes.clone().layer(Extension(addr.ip())));
                        jobs.spawn(async move {
                            let _permit = permit;
                            let mut http = hyper::server::conn::http1::Builder::new();
                            http.max_buf_size(16384).keep_alive(false);
                            if let Some(ctx) = tls {
                                let Ok(ssl) = Ssl::new(&ctx) else { return };
                                let Ok(mut io) = SslStream::new(ssl, stream) else {
                                    return;
                                };
                                if !matches!(
                                    timeout(
                                        Duration::from_secs(10),
                                        std::pin::Pin::new(&mut io).accept()
                                    )
                                    .await,
                                    Ok(Ok(()))
                                ) {
                                    return;
                                }
                                let _ = timeout(
                                    Duration::from_secs(130),
                                    http.serve_connection(TokioIo::new(io), service),
                                )
                                .await;
                            } else {
                                let _ = timeout(
                                    Duration::from_secs(130),
                                    http.serve_connection(TokioIo::new(stream), service),
                                )
                                .await;
                            }
                        });
                    }
                });
            }
            // Wait for every listener to drop its socket before restarting on
            // the same ports after a password or certificate change.
            stop.notified().await;
            servers.shutdown().await;
        });
        Ok(Self {
            gateway,
            listen,
            shutdown,
        })
    }
}
async fn bind(host: &str, port: u16) -> Api<TcpListener> {
    let ip: std::net::Ipv4Addr = host.parse().map_err(|_| err(400, "网卡地址无效"))?;
    if ip.is_unspecified() || ip.is_multicast() {
        return Err(err(400, "需要指定网卡"));
    }
    TcpListener::bind((ip, port))
        .await
        .map_err(|_| err(409, "无法监听，请检查端口和网卡"))
}
impl Gateway {
    fn web_address(&self) -> Option<String> {
        let port = self.config["webPort"].as_u64()?;
        let scheme = if self.web_fingerprint.is_some() {
            "https"
        } else {
            "http"
        };
        Some(format!("{scheme}://{}:{port}", self.web_host))
    }

    // The browser opens the web origin. The app reads the pinned TLS endpoint
    // from the fragment. Never include a credential in the URL.
    fn pairing_url(&self) -> Option<String> {
        Some(format!(
            "{}/#remote={}&sha256={}",
            self.web_address()?,
            self.address.strip_prefix("https://")?,
            self.identity.fingerprint
        ))
    }

    pub async fn status(&self) -> Api<Value> {
        let chats = self.worker.call("chats", json!({})).await?;
        let devices:Vec<_>=self.devices.lock().await.iter().filter_map(|d|{
        let id=d["tokenHash"].as_str()?.get(..24)?;
        Some(json!({"id":id,"name":d["name"],"createdAt":d["createdAt"],"lastSeen":d["lastSeen"],"recentlyOnline":now()-d["lastSeen"].as_i64().unwrap_or(0)<45000}))
    }).collect();
        let pairing = self.pairing.lock().await;
        let available = pairing.pin.is_some() && pairing.until > now();
        Ok(
            json!({"running":true,"pinAvailable":available,"webAddress":self.web_address(),"pairingURL":self.pairing_url(),"webFingerprint":self.web_fingerprint,"mode":self.config["mode"],"address":self.address,"fingerprint":self.identity.fingerprint,"deviceId":self.identity.id,"devices":devices,"chats":chats}),
        )
    }
    pub async fn pairing(&self, rotate: bool, mut network: Value) -> Value {
        let mut p = self.pairing.lock().await;
        if rotate {
            *p = Pairing::new();
            p.until = now() + 600000;
            p.pin = Some(format!(
                "{:08}",
                getrandom::u64().map(|v| v % 100000000).expect("system RNG")
            ));
        }
        network["pin"] = json!(p.pin);
        network["address"] = json!(self.address);
        network["pairingURL"] = json!(self.pairing_url());
        network["fingerprint"] = json!(self.identity.fingerprint);
        network["expiresAt"] = json!(
            chrono::DateTime::from_timestamp_millis(p.until)
                .unwrap()
                .to_rfc3339()
        );
        network
    }
    fn persist(&self, rows: &[Value]) -> Api<()> {
        save(
            &self.root.join("secrets/devices.local.json"),
            &serde_json::to_vec(
                &rows
                    .iter()
                    .filter(|r| r["temporary"] != true)
                    .collect::<Vec<_>>(),
            )
            .unwrap(),
        )
        .map_err(|_| err(500, "设备授权保存失败"))
    }
    async fn pair(&self, ip: IpAddr, input: Value) -> Api<Value> {
        let mut p = self.pairing.lock().await;
        self.check_open()?;
        if now() >= p.until {
            return Err(err(403, "配对码已过期"));
        }
        p.attempts.retain(|_, v| now() - v.0 < 60000);
        if p.attempts.len() >= 256 {
            return Err(err(429, "请稍后配对"));
        }
        let rate = p.attempts.entry(ip).or_insert((now(), 0));
        rate.1 += 1;
        if rate.1 > 5 {
            return Err(err(429, "配对尝试过多"));
        }
        let by_pin = p
            .pin
            .as_ref()
            .is_some_and(|pin| equal(input["code"].as_str().unwrap_or_default(), pin));
        if !by_pin {
            return Err(err(403, "配对码不正确"));
        }
        let mut rows = self.devices.lock().await;
        if rows.len() >= 16 {
            return Err(err(409, "请先清理已授权设备"));
        }
        let temporary = input["remember"] != true;
        let token = random::<32>();
        let mut next = rows.clone();
        next.push(json!({"temporary":temporary,"name":input["name"].as_str().unwrap_or("网页控制端").chars().take(60).collect::<String>(),"createdAt":now(),"tokenHash":hash(token.as_bytes())}));
        self.persist(&next)?;
        p.pin = None;
        p.until = 0;
        *rows = next;
        Ok(
            json!({"token":token,"deviceId":self.identity.id,"deviceName":self.config["name"],"protocol":1}),
        )
    }
    pub async fn revoke(&self, id: &str) -> Api<Value> {
        if ![24, 64].contains(&id.len()) {
            return Err(err(400, "无效设备"));
        }
        let mut rows = self.devices.lock().await;
        let index = rows
            .iter()
            .position(|r| r["tokenHash"].as_str().is_some_and(|v| v.starts_with(id)))
            .ok_or(err(404, "设备不存在"))?;
        let mut next = rows.clone();
        let device = next.remove(index);
        self.persist(&next)?;
        *rows = next;
        drop(rows);
        if let Some(access) = &self.access {
            access
                .lock(device["tokenHash"].as_str().unwrap_or_default())
                .await;
        }
        let _ = self
            .worker
            .call("revoke", json!({"session":device["tokenHash"]}))
            .await;
        Ok(json!({"revoked":true}))
    }
    fn check_open(&self) -> Api<()> {
        if self.closed.load(std::sync::atomic::Ordering::Acquire) {
            return Err(err(503, "连接已停止"));
        }
        Ok(())
    }
    async fn authorized(&self, session: &str) -> Api<Value> {
        self.check_open()?;
        let mut rows = self.devices.lock().await;
        let row = rows
            .iter_mut()
            .find(|row| row["tokenHash"] == session)
            .ok_or(err(401, "请先配对"))?;
        row["lastSeen"] = now().into();
        Ok(row["name"].clone())
    }
    // Keep the operation alive even if its HTTP client disconnects. Never retry an uncertain command.
    async fn command(
        self: &Arc<Self>,
        session: &str,
        op: &str,
        key: &str,
        headers: &HeaderMap,
        args: Value,
    ) -> Api<Value> {
        if !(16..=80).contains(&key.len())
            || !key.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-')
        {
            return Err(err(400, "无效操作编号"));
        }
        let digest = hash(&serde_json::to_vec(&(op, &args["input"])).unwrap());
        let key = format!("{session}:{key}");
        let mut ops = self.operations.lock().await;
        let mut rx = if let Some(receipt) = ops.get(&key) {
            if receipt.digest != digest {
                return Err(err(409, "操作编号已被使用"));
            }
            receipt.result.clone()
        } else {
            if ops.len() >= RECEIPT_LIMIT {
                ops.retain(|_, receipt| receipt.retained());
                if ops.len() >= RECEIPT_LIMIT {
                    return Err(err(429, "近期操作过多，请稍后重试"));
                }
            }
            let (tx, rx) = watch::channel(None);
            ops.insert(
                key,
                Receipt {
                    digest,
                    result: rx.clone(),
                    started: std::time::Instant::now(),
                },
            );
            let mut access_headers = HeaderMap::new();
            if let Some(grant) = headers.get("x-codex-unlock") {
                access_headers.insert("x-codex-unlock", grant.clone());
            }
            let g = Arc::downgrade(self);
            let session = session.to_string();
            let op = op.to_owned();
            let thread = args["input"]["threadId"]
                .as_str()
                .unwrap_or_default()
                .to_owned();
            let lock = {
                let mut locks = self.thread_locks.lock().await;
                locks.retain(|_, v| v.strong_count() != 0);
                let slot = locks.entry(thread.clone()).or_default();
                slot.upgrade().unwrap_or_else(|| {
                    let lock = Arc::new(Mutex::new(()));
                    *slot = Arc::downgrade(&lock);
                    lock
                })
            };
            tokio::spawn(async move {
                let _guard = lock.lock().await;
                let Some(g) = g.upgrade() else { return };
                let name = match g.authorized(&session).await {
                    Ok(v) => v,
                    Err(e) => {
                        let _ = tx.send(Some(Err(e)));
                        return;
                    }
                };
                // A command can wait behind another thread operation while the device is locked.
                if let Some(access) = &g.access {
                    if let Err(e) = access.check(&session, &access_headers).await {
                        let _ = tx.send(Some(Err(e)));
                        return;
                    }
                }
                let action = args["input"]["op"].as_str().unwrap_or("new").to_owned();
                let result = g.worker.call(&op, args).await;
                if op == "command" {
                    let row = json!({"at":chrono::Utc::now().to_rfc3339(),"deviceName":name,"threadId":thread,"op":action,"ok":result.is_ok()});
                    if let Ok(mut file) = std::fs::OpenOptions::new()
                        .create(true)
                        .append(true)
                        .mode(0o600)
                        .open(g.root.join("actions.local.jsonl"))
                    {
                        let _ = writeln!(file, "{row}");
                    }
                }
                let _ = tx.send(Some(result));
            });
            rx
        };
        drop(ops);
        let result = rx
            .wait_for(Option::is_some)
            .await
            .map_err(|_| err(503, "操作结果未知，请核对电脑"))?
            .clone();
        result.unwrap()
    }
}
async fn handle(
    State(g): State<Arc<Gateway>>,
    Extension(ip): Extension<IpAddr>,
    method: Method,
    uri: Uri,
    headers: HeaderMap,
    Query(query): Query<HashMap<String, String>>,
    body: Body,
) -> Api<Response> {
    if headers.contains_key("origin") || headers.contains_key("sec-fetch-site") {
        return Err(err(403, "请通过配对客户端访问"));
    }
    let op = uri.path().strip_prefix("/v1/").unwrap_or("");
    let route = (method.as_str(), op);
    if route == ("GET", "info") {
        return Ok(reply(
            json!({"protocol":1,"desktopVersion":VERSION,"deviceId":g.identity.id,"deviceName":g.config["name"],"pairingOpen":g.pairing.lock().await.until>now()}),
        ));
    }
    if route == ("POST", "pair") {
        let bytes = limited(body, 65536).await?;
        return Ok(reply(g.pair(ip, object(&headers, &bytes)?).await?));
    }
    let token = header(&headers, "authorization")
        .strip_prefix("Bearer ")
        .filter(|v| v.len() == 64)
        .ok_or(err(401, "请先配对"))?;
    let session = hash(token.as_bytes());
    g.authorized(&session).await?;
    if let Some(access) = &g.access {
        if route == ("POST", "unlock") {
            let bytes = limited(body, 4096).await?;
            let grant = access.unlock(&session, object(&headers, &bytes)?).await?;
            g.authorized(&session).await?;
            return Ok(reply(grant));
        }
        if route == ("POST", "lock") {
            access.lock(&session).await;
            return Ok(reply(json!({"locked":true})));
        }
        access.check(&session, &headers).await?;
    }
    if route == ("GET", "access") {
        return Ok(reply(json!({"passwordRequired":g.access.is_some()})));
    }
    let (input, body) = if method == Method::POST && !matches!(op, "attachments" | "dictation") {
        (
            object(&headers, &limited(body, 65536).await?)?,
            Body::empty(),
        )
    } else {
        (Value::Null, body)
    };
    if let Some(access) = &g.access {
        access.check(&session, &headers).await?
    }
    let mut args = json!({"session":session,"query":query,"input":input});
    let _slot = if matches!(route, ("GET", "file" | "history") | ("POST", "attachments")) {
        Some(
            g.transfers
                .try_acquire()
                .map_err(|_| err(429, "文件或历史正在同步"))?,
        )
    } else {
        None
    };
    let result = match route {
        ("DELETE", "session") => return Ok(reply(g.revoke(&session).await?)),
        ("GET", "state") => {
            let mut version = g.worker.version.clone();
            let serial = g.worker.next_version();
            let mut patch = None;
            if let Some(after) = query.get("after") {
                version.borrow_and_update();
                let stream = query.get("stream").is_some_and(|v| v == "1")
                    && query.get("delta").is_some_and(|v| v == "1")
                    && g.worker.streaming(&session).await;
                let watch = query.get("window").is_some_and(|v| v == "1")
                    && query.get("delta").is_some_and(|v| v == "1")
                    && g.worker.watching_window(&session).await;
                tokio::select! {
                    _=version.changed()=>{},
                    _=tokio::time::sleep(Duration::from_millis(1800))=>{},
                    result=g.worker.stream_update(&session,after,serial),if stream=>patch=result,
                    result=g.worker.window_update(&session,after,serial),if watch=>patch=result,
                }
            }
            g.authorized(&session).await?;
            args["version"] = serial.into();
            let mut state = match patch {
                Some(row) => row,
                None => g.worker.call("state", args).await?,
            };
            state["version"] = serial.into();
            state["desktopVersion"] = json!(VERSION);
            state["deviceId"] = json!(g.identity.id);
            state["connectionAddresses"] = json!({"primary":g.address});
            state["dictation"] = json!("codex-realtime");
            state["macOffline"] = json!(crate::local_voice::available());
            state
        }
        ("POST", "dictation") => {
            let _permit = g
                .voice
                .try_acquire()
                .map_err(|_| err(429, "已有设备正在转写"))?;
            let body = limited(body, 2880000).await?;
            g.authorized(&session).await?;
            if header(&headers, "content-type") != "audio/pcm;rate=24000"
                || !(4800..=2880000).contains(&body.len())
                || body.len() % 2 != 0
            {
                return Err(err(400, "录音应为 0.1–60 秒单声道 PCM"));
            }
            let bin = g.config["codexBinary"]
                .as_str()
                .ok_or(err(503, "没有可用的桌面 Codex"))?;
            let text = match query.get("engine").map(String::as_str) {
                Some("mac") => crate::local_voice::transcribe(&body).await?,
                Some("codex") | None => crate::voice::transcribe(Path::new(bin), &body).await?,
                _ => return Err(err(400, "未知转写方式")),
            };
            json!({"text":text})
        }
        ("POST", "command" | "threads/new") => {
            g.command(
                &session,
                op,
                header(&headers, "idempotency-key"),
                &headers,
                args,
            )
            .await?
        }
        ("POST", "attachments") => {
            if header(&headers, "content-type").split(';').next()
                != Some("application/octet-stream")
            {
                return Err(err(415, "需要文件内容"));
            }
            let bytes = limited(body, files::MAX_FILE).await?;
            g.authorized(&session).await?;
            if let Some(access) = &g.access {
                access.check(&session, &headers).await?
            }
            g.worker.upload(&session, &args["query"], bytes).await?
        }
        ("GET", "file") => {
            let bytes = g.worker.download(&session, &args["query"]).await?;
            g.authorized(&session).await?;
            if let Some(access) = &g.access {
                access.check(&session, &headers).await?
            }
            return Ok((
                [
                    ("content-type", "application/octet-stream"),
                    ("cache-control", "no-store"),
                    ("x-content-type-options", "nosniff"),
                ],
                bytes,
            )
                .into_response());
        }
        ("DELETE", "attachments") => g.worker.call("cancel", args).await?,
        ("GET", "threads" | "usage" | "models" | "commands" | "project-files" | "history")
        | ("POST", "select") => g.worker.call(op, args).await?,
        _ => return Err(err(404, "接口不存在")),
    };
    g.authorized(&session).await?;
    if let Some(access) = &g.access {
        access.check(&session, &headers).await?
    }
    Ok(reply(result))
}

async fn limited(body: Body, limit: usize) -> Api<Bytes> {
    timeout(Duration::from_secs(45), to_bytes(body, limit))
        .await
        .map_err(|_| err(408, "上传超时"))?
        .map_err(|_| err(413, "请求过大或未完整传输"))
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::unix::fs::PermissionsExt;
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    async fn request(port: u16, path: &str, headers: &str, data: &str) -> (u16, Value) {
        let mut sock = tokio::net::TcpStream::connect(("127.0.0.1", port))
            .await
            .unwrap();
        let method = if data.is_empty() { "GET" } else { "POST" };
        let host = format!("127.0.0.1:{port}");
        let req = format!(
            "{method} {path} HTTP/1.1\r\nHost: {host}\r\nOrigin: http://{host}\r\nx-codex-web: 1\r\n{headers}Content-Length: {}\r\nConnection: close\r\n\r\n{data}",
            data.len()
        );
        sock.write_all(req.as_bytes()).await.unwrap();
        let mut r = String::new();
        sock.read_to_string(&mut r).await.unwrap();
        let (head, body) = r.split_once("\r\n\r\n").unwrap();
        (
            head.split_whitespace().nth(1).unwrap().parse().unwrap(),
            serde_json::from_str(body).unwrap_or_default(),
        )
    }
    #[test]
    fn receipts_protect_inflight_and_expire_completed() {
        let (tx, rx) = watch::channel(None);
        let mut r = Receipt {
            digest: String::new(),
            result: rx,
            started: std::time::Instant::now(),
        };
        assert!(r.retained());
        r.started -= Duration::from_secs(3601);
        assert!(r.retained());
        tx.send(Some(Ok(json!({})))).unwrap();
        assert!(!r.retained());
    }
    fn fixture() -> (tempfile::TempDir, PathBuf, App) {
        let root = tempfile::tempdir().unwrap();
        let bin = root.path().join("fixture");
        fs::write(
            &bin,
            r#"#!/bin/sh
while read -r line; do
case "$line" in
 *initialized*) continue;;
 *thread/list*) r='{"data":[{"id":"test","name":"Test"}]}';;
 *thread/read*|*thread/resume*) r='{"thread":{"id":"test","name":"Test"}}';;
 *turn/start*) echo 'sent' >> "$0.sent"; r='{"turn":{"id":"turn","status":"completed"}}';;
 *) r='{"data":[]}';;
esac
n=$((n+1))
echo "{\"id\":$n,\"result\":$r}"
done
"#,
        )
        .unwrap();
        fs::set_permissions(&bin, fs::Permissions::from_mode(0o700)).unwrap();
        let app = App {
            root: root.path().into(),
            base: "..".into(),
            token: String::new(),
            accounts_token: String::new(),
            origin: String::new(),
            foreground: true,
            active: Default::default(),
            accounts: Default::default(),
            continuation: Default::default(),
            events: Default::default(),
            shutdown: Notify::new(),
        };
        (root, bin, app)
    }

    // Loopback only. The Swift test consumes a one-time grant from a private,
    // ignored directory. All commands go to the fixture, never a real chat.
    #[tokio::test]
    #[ignore = "requires the iOS Simulator, run scripts/verify-ios.sh"]
    async fn ios_gateway() {
        let (root, bin, app) = fixture();
        let folder = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../.local/ios-fixture");
        identity::private(&folder).unwrap();
        let grant = folder.join("pair.local.json");
        let port = bind("127.0.0.1", 0)
            .await
            .unwrap()
            .local_addr()
            .unwrap()
            .port();
        let password = identity::random::<16>();
        access::Access::configure(root.path(), &json!({"action":"set","password":password}))
            .await
            .unwrap();
        let mut r = Runtime::start(&app,json!({"host":"127.0.0.1","port":port,"webPort":0,"allowSelectedChats":true,"codexBinary":bin})).await.unwrap();
        let mut data = r.gateway.pairing(true, json!({})).await;
        data["password"] = json!(password);
        save(&grant, &serde_json::to_vec(&data).unwrap()).unwrap();
        let done = timeout(Duration::from_secs(150), async {
            while grant.exists() {
                tokio::time::sleep(Duration::from_millis(100)).await;
            }
        })
        .await;
        let _ = fs::remove_file(grant);
        r.stop().await;
        done.unwrap();
        assert!(r.gateway.devices.lock().await.is_empty());
        assert_eq!(
            fs::read_to_string(bin.with_extension("sent")).unwrap(),
            "sent\n"
        );
    }

    #[tokio::test]
    async fn paired_web() {
        let (_root, bin, app) = fixture();
        let p = bind("127.0.0.1", 0).await.unwrap();
        let port = p.local_addr().unwrap().port();
        drop(p);
        let mut r=Runtime::start(&app,json!({"host":"127.0.0.1","port":0,"webPort":port,"allowSelectedChats":true,"codexBinary":bin})).await.unwrap();
        let g = &r.gateway;
        assert_eq!(request(port, "/", "", "").await.0, 200);
        let (status, peer) = request(port, "/lan.json", "", "").await;
        assert_eq!(status, 200);
        if option_env!("CODEX_REMOTE_RELEASE_REPO").is_none() {
            assert_eq!(peer["updatesEnabled"], false);
            let (code, version) = request(port, "/updates", "", "").await;
            assert_eq!(code, 200);
            assert_eq!(version, json!({"installed":VERSION,"latest":null}));
        }
        let pin = g.pairing(true, json!({})).await;
        assert!(pin.get("code").is_none());
        assert_eq!(
            pin["pairingURL"],
            format!(
                "http://127.0.0.1:{port}/#remote={}&sha256={}",
                g.address.trim_start_matches("https://"),
                g.identity.fingerprint
            )
        );
        let h = format!(
            "x-address: {}\r\nx-fingerprint: {}\r\n",
            g.address,
            peer["fingerprint"].as_str().unwrap()
        );
        assert_eq!(request(port, "/v1/pair", "", "{}").await.0, 403);
        let (status, dev) = request(
            port,
            "/v1/pair",
            &h,
            &json!({"code":pin["pin"]}).to_string(),
        )
        .await;
        assert_eq!(status, 200);
        assert_eq!(
            request(
                port,
                "/v1/pair",
                &h,
                &json!({"code":pin["pin"]}).to_string()
            )
            .await
            .0,
            403
        );
        let auth = format!(
            "{h}Authorization: Bearer {}\r\nIdempotency-Key: test-request-number-1\r\n",
            dev["token"].as_str().unwrap()
        );
        assert_eq!(
            request(port, "/v1/threads", &auth, "").await.1["threads"][0]["id"],
            "test"
        );
        assert_eq!(
            request(port, "/v1/select", &auth, r#"{"threadId":"test"}"#)
                .await
                .0,
            200
        );
        assert_eq!(
            request(port, "/v1/state", &auth, "").await.1["threads"][0]["id"],
            "test"
        );
        for _ in 0..2 {
            assert_eq!(
                request(
                    port,
                    "/v1/command",
                    &auth,
                    r#"{"threadId":"test","op":"start","text":"fixture"}"#
                )
                .await
                .0,
                200
            )
        }
        assert_eq!(
            fs::read_to_string(bin.with_extension("sent"))
                .unwrap()
                .lines()
                .count(),
            1
        );
        assert_eq!(
            request(
                port,
                "/v1/command",
                &auth,
                r#"{"threadId":"test","op":"start","text":"different"}"#
            )
            .await
            .0,
            409
        );
        g.revoke(&hash(dev["token"].as_str().unwrap().as_bytes()))
            .await
            .unwrap();
        assert_eq!(request(port, "/v1/threads", &auth, "").await.0, 401);
        r.stop().await;
    }
}
