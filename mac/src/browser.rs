use super::*;
use openssl::ssl::{SslAcceptor, SslFiletype, SslMethod, SslVersion};

fn release_repo() -> Option<&'static str> {
    let repo = option_env!("CODEX_REMOTE_RELEASE_REPO")?;
    let (owner, name) = repo.split_once('/')?;
    [owner, name]
        .iter()
        .all(|part| {
            !matches!(*part, "" | "." | "..")
                && part
                    .bytes()
                    .all(|c| c.is_ascii_alphanumeric() || b"-_.".contains(&c))
        })
        .then_some(repo)
}

#[derive(Clone)]
pub(super) struct Site {
    g: Arc<Gateway>,
    origin: String,
    net: Option<(u32, u32)>,
    src: PathBuf,
}
pub(super) async fn listeners(
    g: Arc<Gateway>,
    base: &Path,
    tls: &Value,
) -> Api<Vec<(TcpListener, Site, Option<SslAcceptor>)>> {
    let host = g.config["host"].as_str().unwrap();
    let port = g.config["webPort"].as_u64().unwrap() as u16;
    let prefix = config::prefix(host)?;
    let net = Some((
        u32::from(host.parse::<std::net::Ipv4Addr>().unwrap()),
        u32::MAX << (32 - prefix),
    ));
    let ssl = if tls["enabled"] == true {
        let setup = || -> Result<SslAcceptor> {
            let mut b = SslAcceptor::mozilla_intermediate_v5(SslMethod::tls())?;
            b.set_min_proto_version(Some(SslVersion::TLS1_2))?;
            b.set_certificate_chain_file(tls["cert"].as_str().unwrap())?;
            b.set_private_key_file(tls["key"].as_str().unwrap(), SslFiletype::PEM)?;
            b.check_private_key()?;
            Ok(b.build())
        };
        Some(setup().map_err(|_| err(400, "证书加载失败"))?)
    } else {
        None
    };
    let origin = format!(
        "{}://{}:{port}",
        if ssl.is_some() { "https" } else { "http" },
        g.web_host
    );
    let src = base.join("web");
    let mut rows = vec![(
        bind(host, port).await?,
        Site {
            g: g.clone(),
            origin,
            net,
            src: src.clone(),
        },
        ssl,
    )];
    if let Some(a) = g.access.as_ref().filter(|a| !a.origin.is_empty()) {
        rows.push((
            bind("127.0.0.1", 47833).await?,
            Site {
                g: g.clone(),
                origin: a.origin.clone(),
                net: None,
                src,
            },
            None,
        ))
    }
    Ok(rows)
}
pub(super) async fn serve(
    State(site): State<Site>,
    Extension(ip): Extension<IpAddr>,
    method: Method,
    uri: Uri,
    h: HeaderMap,
    query: Query<HashMap<String, String>>,
    body: Body,
) -> Response {
    let worker = uri.path() == "/vosk-worker.js";
    let mut r = site
        .request(ip, method, uri, h, query, body)
        .await
        .into_response();
    let csp = if worker {
        "default-src 'none'; script-src 'unsafe-eval'; connect-src 'self' data: blob:"
    } else {
        "default-src 'none'; script-src 'self'; connect-src 'self'; worker-src 'self'; style-src 'self' 'unsafe-inline'; img-src 'self' blob:; frame-src blob:; object-src 'none'; frame-ancestors 'none'; base-uri 'none'; form-action 'none'"
    };
    for (k, v) in [
        ("cache-control", "no-store"),
        ("referrer-policy", "no-referrer"),
        ("x-content-type-options", "nosniff"),
        ("cross-origin-resource-policy", "same-origin"),
        ("content-security-policy", csp),
    ] {
        r.headers_mut().insert(k, v.parse().unwrap());
    }
    r
}
impl Site {
    async fn request(
        &self,
        ip: IpAddr,
        method: Method,
        uri: Uri,
        mut h: HeaderMap,
        query: Query<HashMap<String, String>>,
        body: Body,
    ) -> Api<Response> {
        let g = &self.g;
        let path = uri.path();
        let (scheme, host) = self.origin.split_once("://").unwrap();
        let denied = err(403, "仅允许指定的同源请求");
        match (self.net, ip) {
            (Some((addr, mask)), IpAddr::V4(p)) if addr & mask == u32::from(p) & mask => {}
            (None, IpAddr::V4(p))
                if p.is_loopback() && header(&h, "x-forwarded-proto") == scheme => {}
            _ => return Err(denied),
        }
        if header(&h, "host") != host
            || uri.authority().is_some()
            || ((method != Method::GET || h.contains_key("origin"))
                && header(&h, "origin") != self.origin)
        {
            return Err(denied);
        }
        if method == Method::GET && path == "/lan.json" {
            return Ok(reply(
                json!({"address":g.address,"fingerprint":g.identity.fingerprint,"passwordRequired":g.access.is_some(),"updatesEnabled":release_repo().is_some()}),
            ));
        }
        let secure = scheme == "https";
        let cookie = if secure {
            "__Host-CodexUnlock".to_string()
        } else {
            format!("CodexUnlock_{}", host.split_once(':').map_or("", |t| t.1))
        };
        let grant = header(&h, "cookie")
            .split(';')
            .filter_map(|v| v.trim().split_once('='))
            .find(|(k, _)| *k == cookie)
            .map(|t| t.1)
            .unwrap_or("")
            .to_owned();
        h.remove("x-codex-unlock");
        if let Some(a) = &g.access {
            if matches!(
                path,
                "/voice" | "/voice-cn-022.tar.gz" | "/updates" | "/vosk.js" | "/vosk-worker.js"
            ) {
                a.asset(&grant).await?
            }
            if let Ok(v) = grant.parse() {
                h.insert("x-codex-unlock", v);
            }
        }
        if method == Method::GET
            && !path.starts_with("/v1/")
            && !matches!(path, "/updates" | "/voice-cn-022.tar.gz")
        {
            return assets::asset(&g.root.join("web-v1"), &self.src, path, g.access.is_some())
                .map_err(|_| err(404, "网页资源不可用"));
        }
        if (self.net.is_none() || h.contains_key("sec-fetch-site"))
            && header(&h, "sec-fetch-site") != "same-origin"
        {
            return Err(denied);
        }
        if path == "/voice-cn-022.tar.gz" && method == Method::GET {
            return Ok((
                [("content-type", "application/gzip")],
                tokio::fs::read(model(&g.root))
                    .await
                    .map_err(|_| err(404, "请准备语音模型"))?,
            )
                .into_response());
        }
        if header(&h, "x-codex-web") != "1" {
            return Err(denied);
        }
        if method == Method::POST && path == "/voice" {
            let _slot = g
                .voice
                .try_acquire()
                .map_err(|_| err(429, "正在准备模型"))?;
            let root = g.root.clone();
            let src = self.src.clone();
            tokio::task::spawn_blocking(move || prepare(&root, &src))
                .await
                .ok()
                .and_then(Result::ok)
                .ok_or(err(502, "中文模型准备失败"))?;
            return Ok(reply(json!({})));
        }
        if method == Method::GET && path == "/updates" {
            let Some(repo) = release_repo() else {
                return Ok(reply(json!({"installed":VERSION,"latest":null})));
            };
            let mut cached = g.updates.lock().await;
            if cached.0 < now() {
                let output = tokio::process::Command::new("/usr/bin/curl")
                    .args([
                        "-q",
                        "-fsS",
                        "--max-time",
                        "8",
                        "--max-filesize",
                        "1048576",
                        &format!("https://api.github.com/repos/{repo}/releases/latest"),
                    ])
                    .output()
                    .await
                    .map_err(|_| err(502, "检查失败"))?;
                let data: Value = serde_json::from_slice(&output.stdout).unwrap_or_default();
                let latest = data["tag_name"]
                    .as_str()
                    .unwrap_or("")
                    .trim_start_matches('v');
                if latest.split('.').count() != 3
                    || !latest.split('.').all(|n| n.parse::<u32>().is_ok())
                {
                    return Err(err(502, "版本信息不可用"));
                }
                *cached = (
                    now() + 3600000,
                    json!({"installed":VERSION,"latest":latest,"repo":repo}),
                );
            }
            return Ok(reply(cached.1.clone()));
        }
        if !path.starts_with("/v1/")
            || path == "/v1/info"
            || header(&h, "x-address") != g.address
            || header(&h, "x-fingerprint") != g.identity.fingerprint
        {
            return Err(denied);
        }
        let unlock = path == "/v1/unlock";
        let clear = matches!(path, "/v1/lock" | "/v1/session");
        if unlock && g.access.is_none() {
            return Err(denied);
        }
        h.remove("origin");
        h.remove("sec-fetch-site");
        if method == Method::POST {
            let mime = match path {
                "/v1/attachments" => "application/octet-stream",
                "/v1/dictation" => "audio/pcm;rate=24000",
                _ => "application/json",
            };
            h.insert("content-type", mime.parse().unwrap());
        }
        let mut r = handle(State(g.clone()), Extension(ip), method, uri, h, query, body).await?;
        if g.access.is_some() && (unlock || clear) {
            let value = if unlock {
                let bytes = limited(r.into_body(), 1024).await?;
                let v: Value = serde_json::from_slice(&bytes).map_err(|_| err(502, "登录失败"))?;
                r = reply(json!({"unlocked":true}));
                v["grant"].as_str().ok_or(err(502, "登录失败"))?.to_owned()
            } else {
                "; Max-Age=0".into()
            };
            let cookie = format!(
                "{cookie}={value}; Path=/; HttpOnly; SameSite=Strict{}",
                if secure { "; Secure" } else { "" }
            );
            r.headers_mut().insert(
                "set-cookie",
                cookie.parse().map_err(|_| err(502, "登录失败"))?,
            );
        }
        Ok(r)
    }
}
const DIGEST: &str = "3af8b0e7e0f835ae9d414ce5df580237a3cfb08d586c9fbbb0f7ff29ad5b14ba";
fn model(root: &Path) -> PathBuf {
    root.join(format!("voice/{DIGEST}-2.tar.gz"))
}
fn prepare(root: &Path, src: &Path) -> Result<()> {
    let out = model(root);
    if out.is_file() {
        return Ok(());
    }
    let dir = out.parent().unwrap();
    identity::private(dir)?;
    let temp = tempfile::tempdir_in(dir)?;
    let zip = temp.path().join("model.zip");
    let bundled = src
        .parent()
        .unwrap()
        .join("mac/voice/vosk-model-small-cn-0.22.zip");
    use std::process::Command;
    if bundled.is_file() {
        fs::copy(bundled, &zip)?;
    } else {
        ensure!(
            Command::new("/usr/bin/curl")
                .args([
                    "-q",
                    "-fsS",
                    "--max-time",
                    "600",
                    "--max-filesize",
                    "43898754",
                    "https://alphacephei.com/vosk/models/vosk-model-small-cn-0.22.zip",
                    "-o"
                ])
                .arg(&zip)
                .status()?
                .success(),
            "download"
        )
    }
    ensure!(hash(&fs::read(&zip)?) == DIGEST, "digest");
    ensure!(
        Command::new("/usr/bin/ditto")
            .args(["-x", "-k"])
            .arg(&zip)
            .arg(temp.path())
            .status()?
            .success(),
        "extract"
    );
    fs::rename(
        temp.path().join("vosk-model-small-cn-0.22"),
        temp.path().join("model"),
    )?;
    ensure!(
        Command::new("/usr/bin/tar")
            .current_dir(temp.path())
            .args(["-czf", "audio.tar.gz", "model"])
            .status()?
            .success(),
        "archive"
    );
    fs::rename(temp.path().join("audio.tar.gz"), out)?;
    Ok(())
}
