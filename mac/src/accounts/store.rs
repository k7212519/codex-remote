// Credentials stay in the manager. Only summary() is returned to the local UI.
use super::*;
use base64::{Engine, engine::general_purpose::URL_SAFE_NO_PAD};
use serde::{Deserialize, Serialize};
use std::collections::{BTreeMap, HashSet};
use wake::Task;

#[derive(Default, Serialize, Deserialize)]
pub(super) struct Entry {
    // Only the legacy format contains auth. Never serialize it again.
    #[serde(default, skip_serializing)]
    auth: Option<Value>,
    #[serde(default)]
    label: String,
    // Both formats reference an external credential. Resolve only local
    // files, keeping account metadata even if reauthorization is required.
    #[serde(default, alias = "keychain")]
    local: bool,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    deleting: bool,
    #[serde(default)]
    pub pending: bool,
    // Read per-account schedules only while upgrading older indexes.
    #[serde(skip_serializing)]
    schedule: Option<Schedule>,
    #[serde(skip_serializing)]
    next: Option<i64>,
    #[serde(rename = "manualAt")]
    pub manual_at: Option<i64>,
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

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Index {
    entries: BTreeMap<String, Entry>,
    tasks: Vec<Task>,
}

pub(super) struct Vault {
    path: PathBuf,
    keys: credentials::Credentials,
    pub entries: BTreeMap<String, Entry>,
    pub tasks: Vec<Task>,
}
impl Vault {
    pub fn load(root: &Path) -> Api<Self> {
        let path = root.join("secrets/codex-accounts.local.json");
        let keys = credentials::Credentials::new(root)?;
        let raw = identity::read(&path, json!({})).map_err(|_| storage_error())?;
        let legacy = raw.get("entries").is_none();
        let Index { entries, tasks } = if legacy {
            Index {
                entries: serde_json::from_value(raw).map_err(|_| storage_error())?,
                tasks: vec![],
            }
        } else {
            serde_json::from_value(raw).map_err(|_| storage_error())?
        };
        let mut vault = Self {
            path,
            entries,
            tasks,
            keys,
        };
        // Validate the entire index before starting a resumable migration.
        for (id, entry) in &vault.entries {
            if id.len() != 64 || !id.bytes().all(|b| b.is_ascii_hexdigit()) {
                return Err(storage_error());
            }
            match &entry.auth {
                Some(auth) if !entry.local && !entry.deleting && profile(auth)?.id == *id => {}
                None if entry.local && !entry.label.is_empty() => {}
                _ => return Err(storage_error()),
            }
            if let Some(schedule) = &entry.schedule {
                if !legacy {
                    return Err(storage_error());
                }
                schedule.validate()?;
            }
        }
        let mut task_ids = HashSet::new();
        for task in &vault.tasks {
            task.schedule.validate()?;
            let mut members = HashSet::new();
            let mut remaining = HashSet::new();
            if task.id.is_empty()
                || !task_ids.insert(&task.id)
                || task.ids.is_empty()
                || task
                    .ids
                    .iter()
                    .any(|id| !vault.entries.contains_key(id) || !members.insert(id))
                || task.results.keys().any(|id| !members.contains(id))
                || task.remaining.iter().any(|id| {
                    !members.contains(id) || task.results.contains_key(id) || !remaining.insert(id)
                })
                || (task.next.is_none() && !task.remaining.is_empty())
            {
                return Err(storage_error());
            }
        }
        let mut changed = legacy && !vault.entries.is_empty();
        for (id, entry) in &mut vault.entries {
            if let Some(schedule) = entry.schedule.take() {
                // Old indexes did not retain batch identity. Do not merge
                // unrelated plans just because their times happen to match.
                let name = format!("唤醒任务 {}", vault.tasks.len() + 1);
                let mut task = Task::new(name, vec![id.clone()], schedule, entry.next.take());
                task.last = entry.last;
                if let Some(result) = entry.result.take() {
                    task.results.insert(id.clone(), result);
                }
                vault.tasks.push(task);
            } else if legacy {
                entry.manual_at = entry.last;
            }
            if let Some(auth) = entry.auth.take() {
                vault.keys.put(id, &auth)?;
                entry.label = profile(&auth)?.label;
                entry.local = true;
                changed = true;
            }
            if entry.deleting {
                vault.keys.remove(id)?;
                changed = true;
            }
        }
        if changed {
            vault.finish_deletions();
            vault.save()?;
        }
        Ok(vault)
    }
    pub fn import_default(&mut self, home: &Path) -> Api<()> {
        if let Ok(Some(auth)) = current(home) {
            let id = profile(&auth)?.id;
            if self
                .entries
                .get(&id)
                .is_none_or(|e| !e.pending && !self.keys.exists(&id))
            {
                self.save_login(auth, false)?;
            }
        }
        Ok(())
    }
    pub fn credential(&self, id: &str) -> Api<Value> {
        if !self.entries.contains_key(id) {
            return Err(err(404, "账号不存在，请刷新"));
        }
        self.keys.read(id)
    }
    fn finish_deletions(&mut self) {
        self.entries.retain(|id, entry| {
            if entry.deleting {
                for task in &mut self.tasks {
                    task.remove_account(id);
                }
            }
            !entry.deleting
        });
        self.tasks.retain(|t| !t.ids.is_empty());
    }
    pub fn remove(&mut self, id: &str) -> Api<()> {
        // Durable intent lets the next launch finish an interrupted deletion.
        self.entry(id)?.deleting = true;
        self.save()?;
        self.keys.remove(id)?;
        self.finish_deletions();
        self.save()
    }
    pub fn save(&self) -> Api<()> {
        identity::private(self.path.parent().unwrap()).map_err(|_| storage_error())?;
        let bytes = serde_json::to_vec(&json!({"entries":self.entries,"tasks":self.tasks}))
            .map_err(|_| storage_error())?;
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
        entry.local = true;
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
            rows.push(
                json!({"id":id,"label":e.label,"active":p.as_ref().is_some_and(|a|a.id==*id),
                "needsLogin":!self.keys.exists(id),"pending":e.pending,"last":e.last,"manualAt":e.manual_at,"result":e.result}),
            );
        }
        Ok(
            json!({"storage":"local","rows":rows,"current":p.map(|a|a.label),"warning":warning,
            "tasks":self.tasks,"runningTask":state.running_task,
            "loggingIn":state.login.is_some(),"running":state.running,"queued":state.queued,"message":state.message}),
        )
    }
}

// Wake and quota reads both use a private copy. Codex can rotate tokens even
// on a failed request. Check identity and the desktop snapshot before syncing.
pub(super) struct Session {
    pub dir: tempfile::TempDir,
    desktop: Option<Value>,
    saved: Value,
    active: bool,
    pending: bool,
}

impl Session {
    pub fn open(root: &Path, home: &Path, id: &str, saved: Value, pending: bool) -> Api<Self> {
        let desktop = current(home).ok().flatten();
        let active = !pending
            && desktop
                .as_ref()
                .is_some_and(|a| profile(a).is_ok_and(|p| p.id == id));
        let dir = temporary(root)?;
        let session = Self {
            dir,
            desktop,
            saved,
            active,
            pending,
        };
        write_auth(session.dir.path(), session.auth())?;
        Ok(session)
    }

    pub fn auth(&self) -> &Value {
        if self.active {
            self.desktop.as_ref().unwrap()
        } else {
            &self.saved
        }
    }

    pub fn finish(&self, vault: &mut Vault, home: &Path, id: &str) -> Api<()> {
        let updated = current(self.dir.path())?.ok_or(err(409, "登录已失效，请重新登录"))?;
        if profile(&updated)?.id != id {
            return Err(err(409, "账号发生变化，请重新登录"));
        }
        if updated != self.saved {
            vault.entry(id)?;
            vault.save_login(updated.clone(), self.pending)?;
            if self.active && &updated != self.auth() && current(home)? == self.desktop {
                write_auth(home, &updated)?;
            }
        }
        Ok(())
    }
}
