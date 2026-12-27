// Device pairing and password unlock are distinct credentials. Only a paired
// device may attempt a password. Unlock grants never survive a gateway restart.
use crate::*;
use identity::{random, read, save};
use std::time::Instant;

const FILE: &str = "secrets/access.local.json";
const LIFETIME: Duration = Duration::from_secs(12 * 3600);
const WINDOW: Duration = Duration::from_secs(60);

pub struct Access {
    salt: String,
    verifier: String,
    pub origin: String,
    grants: Mutex<HashMap<String, (String, Instant)>>,
    attempts: Mutex<Vec<(String, Instant)>>,
    computing: Arc<tokio::sync::Semaphore>,
}

async fn derive(password: String, salt: String) -> Api<String> {
    tokio::task::spawn_blocking(move || {
        let mut bytes = [0u8; 32];
        openssl::pkcs5::scrypt(
            password.as_bytes(),
            salt.as_bytes(),
            1 << 17,
            8,
            1,
            192 << 20,
            &mut bytes,
        )?;
        Ok::<_, openssl::error::ErrorStack>(hash(&bytes))
    })
    .await
    .ok()
    .and_then(Result::ok)
    .ok_or(err(500, "密码处理失败"))
}

fn public_origin(raw: &str) -> Api<String> {
    let origin = raw.trim().trim_end_matches('/').to_ascii_lowercase();
    if origin.is_empty() {
        return Ok(origin);
    }
    let invalid = || err(400, "请输入 HTTP 或 HTTPS 公网地址，不含路径或账号");
    let (scheme, host) = origin
        .split_once("://")
        .filter(|(s, _)| matches!(*s, "http" | "https"))
        .ok_or_else(invalid)?;
    if host.is_empty()
        || !host
            .bytes()
            .all(|c| c.is_ascii_alphanumeric() || b".-:".contains(&c))
    {
        return Err(invalid());
    }
    let (name, suffix) = if let Some((name, port)) = host.split_once(':') {
        let n = port
            .parse::<u16>()
            .ok()
            .filter(|p| *p > 0)
            .ok_or_else(invalid)?;
        (
            name,
            if (scheme == "https" && n == 443) || (scheme == "http" && n == 80) {
                String::new()
            } else {
                format!(":{n}")
            },
        )
    } else {
        (host, String::new())
    };
    if name
        .split('.')
        .any(|s| s.is_empty() || s.len() > 63 || s.starts_with('-') || s.ends_with('-'))
    {
        return Err(invalid());
    }
    Ok(format!("{scheme}://{name}{suffix}"))
}

impl Access {
    pub fn load(root: &Path) -> Api<Option<Self>> {
        let path = root.join(FILE);
        let bad = || err(500, "访问密码配置损坏，已阻止启动");
        if !path.try_exists().map_err(|_| bad())? {
            return Ok(None);
        }
        let row = read(&path, Value::Null).map_err(|_| bad())?;
        if row == json!({"enabled":false}) {
            return Ok(None);
        }
        let field = |key: &str| {
            row[key]
                .as_str()
                .filter(|s| s.len() == 64 && s.bytes().all(|b| b.is_ascii_hexdigit()))
                .map(str::to_owned)
                .ok_or_else(bad)
        };
        if row["format"] != "scrypt-v1" {
            return Err(bad());
        }
        Ok(Some(Self {
            salt: field("salt")?,
            verifier: field("verifier")?,
            origin: public_origin(row["origin"].as_str().ok_or_else(bad)?)?,
            grants: Default::default(),
            attempts: Default::default(),
            computing: Arc::new(tokio::sync::Semaphore::new(1)),
        }))
    }

    pub async fn configure(root: &Path, input: &Value) -> Api<()> {
        let row = match input["action"].as_str() {
            Some("disable") => json!({"enabled":false}),
            Some("set") => {
                let password = input["password"].as_str().unwrap_or_default();
                if password.trim().chars().count() < 12 || password.len() > 512 {
                    return Err(err(400, "密码至少 12 个字符且不超过 512 字节"));
                }
                let origin = public_origin(input["origin"].as_str().unwrap_or_default())?;
                let salt = random::<32>();
                let verifier = derive(password.to_owned(), salt.clone()).await?;
                json!({"format":"scrypt-v1","salt":salt,"verifier":verifier,"origin":origin})
            }
            _ => return Err(err(400, "无效的密码设置")),
        };
        identity::private(&root.join("secrets"))
            .and_then(|_| save(&root.join(FILE), &serde_json::to_vec(&row)?))
            .map_err(|_| err(500, "保存密码设置失败"))
    }

    pub async fn unlock(&self, device: &str, input: Value) -> Api<Value> {
        let limit = || err(429, "尝试过多，请稍后再试");
        let permit = self
            .computing
            .clone()
            .try_acquire_owned()
            .map_err(|_| limit())?;
        {
            let mut attempts = self.attempts.lock().await;
            attempts.retain(|(_, t)| t.elapsed() < WINDOW);
            if attempts.len() >= 20 || attempts.iter().filter(|(d, _)| d == device).count() >= 5 {
                return Err(limit());
            }
            attempts.push((device.into(), Instant::now()));
        }
        let password = input["password"].as_str().unwrap_or_default();
        if password.len() > 512
            || !equal(
                &derive(password.into(), self.salt.clone()).await?,
                &self.verifier,
            )
        {
            return Err(err(403, "访问密码不正确"));
        }
        drop(permit);
        self.attempts.lock().await.retain(|(d, _)| d != device);
        let token = random::<32>();
        let mut grants = self.grants.lock().await;
        grants.retain(|_, (_, t)| t.elapsed() < LIFETIME);
        grants.insert(device.into(), (hash(token.as_bytes()), Instant::now()));
        Ok(json!({"grant":token}))
    }

    pub async fn check(&self, device: &str, headers: &HeaderMap) -> Api<()> {
        let grant = header(headers, "x-codex-unlock");
        if grant.len() == 64
            && self
                .grants
                .lock()
                .await
                .get(device)
                .is_some_and(|(v, t)| t.elapsed() < LIFETIME && equal(&hash(grant.as_bytes()), v))
        {
            Ok(())
        } else {
            Err(err(423, "请先输入访问密码"))
        }
    }
    pub async fn lock(&self, device: &str) {
        self.grants.lock().await.remove(device);
    }
}
impl Access {
    pub async fn asset(&self, grant: &str) -> Api<()> {
        let key = hash(grant.as_bytes());
        if grant.len() == 64
            && self
                .grants
                .lock()
                .await
                .values()
                .any(|(v, t)| t.elapsed() < LIFETIME && equal(&key, v))
        {
            Ok(())
        } else {
            Err(err(423, "请先登录"))
        }
    }
}
