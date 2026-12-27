// Credentials stay in the manager. Only summary() is returned to the local UI.
use super::*;
use base64::{Engine, engine::general_purpose::URL_SAFE_NO_PAD};
use serde::{Deserialize, Serialize};

#[derive(Default, Serialize, Deserialize)]
pub(super) struct Entry {
    // Only the legacy format contains auth. Never serialize it again.
    #[serde(default, skip_serializing)]
    auth: Option<Value>,
    #[serde(default)]
    label: String,
    #[serde(default)]
    keychain: bool,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    deleting: bool,
    #[serde(default)]
    pub pending: bool,
    pub schedule: Option<Schedule>,
    pub next: Option<i64>,
    pub last: Option<i64>,
    pub result: Option<String>,
}

pub(super) struct Profile {
    pub id: String,
    pub label: String,
    pub workspace: String,
}

fn unsupported() -> Failure {
    err(409, "仅支持文件保存的 ChatGPT 登录，未覆盖原凭据")
}
fn invalid() -> Failure {
    err(409, "登录信息不完整，请重新登录")
}
fn required(v: &Value) -> Api<&str> {
    v.as_str().filter(|s| !s.is_empty()).ok_or_else(invalid)
}

fn decode_claims(token: &str) -> Api<Value> {
    let payload = token.split('.').nth(1).ok_or_else(invalid)?;
    let claims: Value = serde_json::from_slice(
        &URL_SAFE_NO_PAD
            .decode(payload.trim_end_matches('='))
            .map_err(|_| invalid())?,
    )
    .map_err(|_| invalid())?;
    Ok(claims)
}

pub(super) fn refresh_due(auth: &Value) -> bool {
    auth["tokens"]["access_token"]
        .as_str()
        .and_then(|t| decode_claims(t).ok())
        .and_then(|c| c["exp"].as_i64())
        .is_some_and(|exp| exp <= chrono::Utc::now().timestamp() + 300)
}

// Claims identify a local record, never grant access. Codex handles OAuth and refresh.
pub(super) fn profile(auth: &Value) -> Api<Profile> {
    if !auth["auth_mode"].is_null() && auth["auth_mode"] != "chatgpt"
        || !auth["OPENAI_API_KEY"].is_null()
    {
        return Err(unsupported());
    }
    let t = &auth["tokens"];
    required(&t["access_token"])?;
    required(&t["refresh_token"])?;
    let workspace = required(&t["account_id"])?;
    let claims = decode_claims(required(&t["id_token"])?)?;
    let info = &claims["https://api.openai.com/auth"];
    if info["chatgpt_account_id"]
        .as_str()
        .is_some_and(|v| v != workspace)
    {
        return Err(invalid());
    }
    let subject = required(&claims["sub"])?;
    let id = hash(json!([subject, workspace]).to_string().as_bytes());
    let email = claims["email"].as_str().unwrap_or("ChatGPT");
    let plan = info["chatgpt_plan_type"].as_str().unwrap_or("Codex");
    let suffix = workspace.chars().take(6).collect::<String>();
    Ok(Profile {
        id,
        label: format!("{email} · {plan} · {suffix}"),
        workspace: workspace.into(),
    })
}

pub(crate) fn desktop_home() -> Api<PathBuf> {
    std::env::var_os("CODEX_HOME")
        .filter(|v| !v.is_empty())
        .map(PathBuf::from)
        .or_else(|| std::env::var_os("HOME").map(|v| PathBuf::from(v).join(".codex")))
        .filter(|p| p.is_absolute())
        .ok_or_else(unsupported)
}

#[derive(Default, Deserialize)]
struct Policy {
    cli_auth_credentials_store: Option<String>,
    forced_login_method: Option<String>,
    forced_chatgpt_workspace_id: Option<String>,
}
fn policy(home: &Path) -> Api<Policy> {
    let p: Policy = match fs::read_to_string(home.join("config.toml")) {
        Ok(s) => toml::from_str(&s).map_err(|_| unsupported())?,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Policy::default(),
        Err(_) => return Err(unsupported()),
    };
    if p.cli_auth_credentials_store
        .as_deref()
        .is_some_and(|s| s != "file")
        || p.forced_login_method
            .as_deref()
            .is_some_and(|s| s != "chatgpt")
    {
        return Err(unsupported());
    }
    Ok(p)
}
pub(super) fn current(home: &Path) -> Api<Option<Value>> {
    policy(home)?;
    let path = home.join("auth.json");
    match path.symlink_metadata() {
        Ok(m) if m.is_file() => {}
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(None),
        _ => return Err(unsupported()),
    }
    let v = identity::read(&path, Value::Null).map_err(|_| invalid())?;
    profile(&v)?;
    Ok(Some(v))
}

pub(super) fn write_auth(home: &Path, auth: &Value) -> Api<()> {
    let p = profile(auth)?;
    if policy(home)?
        .forced_chatgpt_workspace_id
        .is_some_and(|i| i != p.workspace)
    {
        return Err(err(409, "账号与指定的工作区不匹配"));
    }
    if !home.exists() {
        identity::private(home).map_err(|_| storage_error())?;
    }
    identity::save(&home.join("auth.json"), auth.to_string().as_bytes())
        .map_err(|_| storage_error())
}

pub(super) struct Vault {
    path: PathBuf,
    keys: keychain::Keychain,
    pub entries: std::collections::BTreeMap<String, Entry>,
}
impl Vault {
    pub fn load(root: &Path) -> Api<Self> {
        let path = root.join("secrets/codex-accounts.local.json");
        let entries: std::collections::BTreeMap<String, Entry> =
            serde_json::from_value(identity::read(&path, json!({})).map_err(|_| storage_error())?)
                .map_err(|_| storage_error())?;
        let mut vault = Self {
            path,
            entries,
            keys: keychain::Keychain::new(root)?,
        };
        // Validate the entire index before starting a resumable migration.
        for (id, entry) in &vault.entries {
            if id.len() != 64 || !id.bytes().all(|b| b.is_ascii_hexdigit()) {
                return Err(storage_error());
            }
            match &entry.auth {
                Some(auth) if !entry.keychain && !entry.deleting && profile(auth)?.id == *id => {}
                None if entry.keychain && !entry.label.is_empty() => {}
                _ => return Err(storage_error()),
            }
            if let Some(schedule) = &entry.schedule {
                schedule.validate()?;
            }
        }
        let mut changed = false;
        for (id, entry) in &mut vault.entries {
            if let Some(auth) = entry.auth.take() {
                vault.keys.put(id, &auth)?;
                entry.label = profile(&auth)?.label;
                entry.keychain = true;
                changed = true;
            }
            if entry.deleting {
                vault.keys.remove(id)?;
                changed = true;
            }
        }
        if changed {
            vault.entries.retain(|_, e| !e.deleting);
            vault.save()?;
        }
        Ok(vault)
    }
    pub fn credential(&self, id: &str) -> Api<Value> {
        if !self.entries.contains_key(id) {
            return Err(err(404, "账号不存在，请刷新"));
        }
        self.keys.read(id)
    }
    pub fn remove(&mut self, id: &str) -> Api<()> {
        // Durable intent lets the next launch finish an interrupted deletion.
        self.entry(id)?.deleting = true;
        self.save()?;
        self.keys.remove(id)?;
        self.entries.remove(id);
        self.save()
    }
    pub fn save(&self) -> Api<()> {
        identity::private(self.path.parent().unwrap()).map_err(|_| storage_error())?;
        let bytes = serde_json::to_vec(&self.entries).map_err(|_| storage_error())?;
        identity::save(&self.path, &bytes).map_err(|_| storage_error())
    }
    pub fn entry(&mut self, id: &str) -> Api<&mut Entry> {
        self.entries
            .get_mut(id)
            .ok_or(err(404, "账号不存在，请刷新"))
    }
    pub fn save_login(&mut self, auth: Value, pending: bool) -> Api<()> {
        let info = profile(&auth)?;
        self.keys.put(&info.id, &auth)?;
        let entry = self.entries.entry(info.id).or_default();
        entry.keychain = true;
        entry.label = info.label;
        entry.pending = pending;
        self.save()
    }
    pub fn activate(&mut self, home: &Path, id: &str, original: Option<Value>) -> Api<()> {
        let target = self.credential(id)?;
        if let Some(old) = &original {
            let key = profile(old)?.id;
            // A separate, newly authorized session supersedes a stale desktop login.
            if key != id && !self.entries.get(&key).is_some_and(|e| e.pending) {
                self.save_login(old.clone(), false)?;
            }
        }
        if current(home)? != original {
            return Err(err(409, "登录已变化，请刷新后再切换"));
        }
        write_auth(home, &target)?;
        if self.entry(id)?.pending {
            self.entry(id)?.pending = false;
            self.save()?;
        }
        Ok(())
    }
    pub fn summary(&self, home: &Path, state: &State) -> Api<Value> {
        let active = current(home);
        let warning = active.as_ref().err().map(|e| e.1.clone());
        let p = active.ok().flatten().map(|a| profile(&a)).transpose()?;
        let mut rows = vec![];
        for (id, e) in &self.entries {
            rows.push(json!({"id":id,"label":e.label,"active":p.as_ref().is_some_and(|a|a.id==*id),
                "pending":e.pending,"schedule":e.schedule,"next":e.next,"last":e.last,"result":e.result}));
        }
        Ok(
            json!({"storage":"macOS Keychain","rows":rows,"current":p.map(|a|a.label),"warning":warning,
            "loggingIn":state.login.is_some(),"running":state.running,"message":state.message}),
        )
    }
}
