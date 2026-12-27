// Local manager only. The paired gateway has no route to this module.
mod keychain;
mod store;
mod wake;
use crate::*;
use std::process::Stdio;
pub(crate) use store::desktop_home;
use store::*;
use tokio::process::Command;
use wake::Schedule;

#[derive(Default)]
pub(crate) struct State {
    login: Option<tokio::task::JoinHandle<()>>,
    running: Option<String>,
    message: String,
    reschedule: Arc<Notify>,
}

fn storage_error() -> Failure {
    err(500, "无法读写本地账号库，请检查文件和权限")
}
fn temporary(root: &Path) -> Api<tempfile::TempDir> {
    let dir = root.join("secrets");
    identity::private(&dir).map_err(|_| storage_error())?;
    let tmp = tempfile::tempdir_in(dir).map_err(|_| storage_error())?;
    identity::private(tmp.path()).map_err(|_| storage_error())?;
    Ok(tmp)
}

pub(crate) fn command(binary: &Path, home: &Path) -> Command {
    let mut c = Command::new(binary);
    // Do not inherit a provider, auth token, parent thread or desktop socket.
    c.env_clear()
        .current_dir(home)
        .env("CODEX_HOME", home)
        .env("HOME", home)
        .env("PATH", "/usr/bin:/bin:/usr/sbin:/sbin")
        .args(["-c", "cli_auth_credentials_store=\"file\""]);
    for key in [
        "TMPDIR",
        "LANG",
        "HTTPS_PROXY",
        "HTTP_PROXY",
        "ALL_PROXY",
        "NO_PROXY",
        "SSL_CERT_FILE",
    ] {
        if let Some(val) = std::env::var_os(key) {
            c.env(key, val);
        }
    }
    c
}

async fn login_start(bin: &Path, home: &Path) -> Api<(rpc::Client, String, String)> {
    let mut client = rpc::Client::isolated(bin, home).await?;
    let r = client
        .request("account/login/start", json!({"type":"chatgpt"}))
        .await?;
    let url = r["authUrl"]
        .as_str()
        .filter(|s| s.starts_with("https://auth.openai.com/"))
        .ok_or(err(409, "登录地址不受支持"))?;
    let id = r["loginId"].as_str().ok_or(err(409, "登录未启动"))?;
    Ok((client, id.into(), url.into()))
}
async fn wait_for_login(mut client: rpc::Client, login_id: String, home: &Path) -> Api<Value> {
    loop {
        let note = client.next().await?;
        if note["method"] != "account/login/completed" || note["params"]["loginId"] != login_id {
            continue;
        }
        if note["params"]["success"] != true {
            return Err(err(409, "浏览器授权失败，请重试"));
        }
        return current(home)?.ok_or(err(409, "登录完成但未找到文件凭据"));
    }
}
async fn login(app: &Arc<App>, state: &mut State) -> Api<Value> {
    let tmp = temporary(&app.root)?;
    let (client, id, url) = login_start(&config::account_binary(&app.root)?, tmp.path()).await?;
    let app = app.clone();
    state.message.clear();
    state.login = Some(tokio::spawn(async move {
        let result = timeout(
            Duration::from_secs(600),
            wait_for_login(client, id, tmp.path()),
        )
        .await
        .unwrap_or_else(|_| Err(err(408, "登录超时，请重试")));
        let mut state = app.accounts.lock().await;
        let saved = result.and_then(|auth| {
            let key = profile(&auth)?.id;
            let active = current(&desktop_home()?).ok().flatten();
            let pending = active
                .as_ref()
                .is_some_and(|v| profile(v).is_ok_and(|p| p.id == key) && *v != auth);
            Vault::load(&app.root)?.save_login(auth, pending)
        });
        state.message = match saved {
            Ok(()) => "账号已保存，默认登录保持不变".into(),
            Err(e) => e.1,
        };
        state.login = None;
        state.reschedule.notify_one();
    }));
    Ok(json!({"authUrl":url}))
}

// Ask the installed client to load the candidate in isolation first. Keep
// refreshed credentials even if the desktop changed while we were waiting.
async fn switch(app: &App, vault: &mut Vault, home: &Path, id: &str) -> Api<()> {
    let original = current(home)?;
    let tmp = temporary(&app.root)?;
    let entry = vault.entry(id)?;
    if !entry.pending
        && original
            .as_ref()
            .is_some_and(|a| profile(a).is_ok_and(|p| p.id == id))
    {
        return Err(err(409, "已经是当前账号，请刷新"));
    }
    let pending = entry.pending;
    let candidate = vault.credential(id)?;
    write_auth(tmp.path(), &candidate)?;
    let mut client = rpc::Client::isolated(&config::account_binary(&app.root)?, tmp.path()).await?;
    let check = client
        .request(
            "account/read",
            json!({"refreshToken":refresh_due(&candidate)}),
        )
        .await;
    drop(client);
    let auth = current(tmp.path())?.ok_or(err(409, "请重新登录该账号"))?;
    if profile(&auth)?.id != id {
        return Err(err(409, "登录身份已变化，请重新登录"));
    }
    if candidate != auth {
        vault.save_login(auth.clone(), pending)?;
    }
    if check.map_err(|_| err(409, "无法验证目标账号，请检查网络或重新登录"))?["account"]["type"]
        != "chatgpt"
        || refresh_due(&auth)
    {
        return Err(err(409, "请重新登录该账号"));
    }
    vault.activate(home, id, original)?;
    if let Some(r) = app.active.lock().await.as_ref() {
        r.gateway.worker.reader.reset().await;
    }
    Ok(())
}

pub(crate) async fn handle(app: &Arc<App>, input: Value) -> Api<Value> {
    let mut state = app.accounts.lock().await;
    let home = desktop_home()?;
    let mut vault = Vault::load(&app.root)?;
    let action = input["action"].as_str().unwrap_or("");
    let id = input["id"].as_str().unwrap_or("");
    if state.running.is_some() && matches!(action, "switch" | "wake" | "save" | "login" | "remove")
    {
        return Err(err(409, "正在唤醒，请稍后操作"));
    }
    if state.login.is_some() && !matches!(action, "list" | "cancel") {
        return Err(err(409, "请先完成或取消登录"));
    }
    match action {
        "list" => {}
        "login" => return login(app, &mut state).await,
        "cancel" => {
            if let Some(task) = state.login.take() {
                task.abort()
            }
            state.message = "已取消登录".into();
        }
        "save" => {
            vault.save_login(current(&home)?.ok_or(err(409, "未找到默认登录"))?, false)?;
            state.message = "已保存默认登录".into();
        }
        "switch" => {
            switch(app, &mut vault, &home, id).await?;
            state.message = "已更新默认登录，请在桌面核对账号，必要时重新打开桌面应用".into();
        }
        "remove" => {
            vault.remove(id)?;
            state.message = "已移除保存的账号和计划，默认登录保持不变".into();
        }
        "schedule" => {
            let schedule: Option<Schedule> =
                serde_json::from_value(input.get("schedule").cloned().ok_or(err(400, "缺少计划"))?)
                    .map_err(|_| err(400, "唤醒计划无效"))?;
            let e = vault.entry(id)?;
            e.next = schedule
                .as_ref()
                .map(|s| s.next(chrono::Local::now()))
                .transpose()?;
            e.schedule = schedule;
            vault.save()?;
            state.message = "已更新唤醒计划".into();
        }
        "wake" => wake::launch(app, &mut state, &mut vault, id, false)?,
        _ => return Err(err(400, "未知账号操作")),
    }
    if matches!(action, "schedule" | "remove" | "cancel") {
        state.reschedule.notify_one();
    }
    vault.summary(&home, &state)
}

pub(crate) async fn scheduler(app: Arc<App>) {
    let changed = app.accounts.lock().await.reschedule.clone();
    loop {
        let deadline = {
            let mut state = app.accounts.lock().await;
            if state.running.is_some() || state.login.is_some() {
                None
            } else {
                match wake::tick(&app, &mut state) {
                    Ok(deadline) => deadline,
                    Err(e) => {
                        state.message = e.1;
                        Some(chrono::Utc::now().timestamp() + 60)
                    }
                }
            }
        };
        // Only retain the deadline while asleep. Never cache credentials here.
        let Some(deadline) = deadline else {
            changed.notified().await;
            continue;
        };
        loop {
            let left = deadline.saturating_sub(chrono::Utc::now().timestamp());
            if left <= 0 {
                break;
            }
            // A monotonic timer can pause across Mac sleep. Recheck wall time.
            tokio::select! {
                _=changed.notified()=>break,
                _=tokio::time::sleep(Duration::from_secs(left.min(15) as u64))=>{}
            }
        }
    }
}

#[cfg(test)]
mod tests;
