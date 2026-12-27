use super::*;
use chrono::{DateTime, Datelike, Local, NaiveTime, TimeZone};
use serde::{Deserialize, Serialize};

#[derive(Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "lowercase", deny_unknown_fields)]
pub(super) enum Schedule {
    Interval { hours: u32 },
    Daily { time: String },
    Weekly { time: String, day: u32 },
}

fn invalid() -> Failure {
    err(400, "请设置有效时间或 1–168 小时间隔")
}
impl Schedule {
    pub fn validate(&self) -> Api<()> {
        match self {
            Self::Interval { hours } if (1..=168).contains(hours) => Ok(()),
            Self::Interval { .. } | Self::Weekly { day: 7.., .. } => Err(invalid()),
            Self::Daily { time } | Self::Weekly { time, .. } => {
                NaiveTime::parse_from_str(time, "%H:%M")
                    .map(|_| ())
                    .map_err(|_| invalid())
            }
        }
    }
    pub fn next(&self, now: DateTime<Local>) -> Api<i64> {
        self.validate()?;
        let (time, day) = match self {
            Self::Interval { hours } => return Ok(now.timestamp() + i64::from(*hours) * 3600),
            Self::Daily { time } => (time, None),
            Self::Weekly { time, day } => (time, Some(*day)),
        };
        let clock = NaiveTime::parse_from_str(time, "%H:%M").map_err(|_| invalid())?;
        for n in 0..=14 {
            let date = now.date_naive() + chrono::Days::new(n);
            if day.is_some_and(|d| d != date.weekday().num_days_from_sunday()) {
                continue;
            }
            // Run once on a repeated hour and skip a nonexistent local time.
            if let Some(t) = Local.from_local_datetime(&date.and_time(clock)).earliest()
                && t > now
            {
                return Ok(t.timestamp());
            }
        }
        Err(invalid())
    }
}

pub(super) fn tick(app: &Arc<App>, state: &mut State) -> Api<Option<i64>> {
    let mut vault = Vault::load(&app.root)?;
    let next = vault
        .entries
        .iter()
        .filter(|(_, entry)| entry.schedule.is_some())
        .filter_map(|(id, entry)| entry.next.map(|at| (at, id.clone())))
        .min();
    if let Some((at, id)) = next {
        if at > Local::now().timestamp() {
            return Ok(Some(at));
        }
        launch(app, state, &mut vault, &id, true)?;
    }
    Ok(None)
}
pub(super) fn launch(
    app: &Arc<App>,
    state: &mut State,
    vault: &mut Vault,
    id: &str,
    scheduled: bool,
) -> Api<()> {
    if state.running.is_some() || state.login.is_some() {
        return Err(err(409, "请等待当前操作完成"));
    }
    let entry = vault.entry(id)?;
    let now = Local::now();
    // Persist the claim before dispatch. Restarting cannot replay a charged request.
    if scheduled {
        entry.next = Some(entry.schedule.as_ref().ok_or_else(invalid)?.next(now)?);
    }
    entry.last = Some(now.timestamp());
    entry.result = Some("上次执行中断，结果未知".into());
    let pending = entry.pending;
    let saved = vault.credential(id)?;
    vault.save()?;
    state.running = Some(id.into());
    state.message.clear();
    let id = id.to_owned();
    let app = app.clone();
    tokio::spawn(async move {
        let outcome = run(&app, &id, saved, pending).await;
        let mut state = app.accounts.lock().await;
        let result = match outcome {
            Ok(()) => "唤醒成功".to_string(),
            Err(e) => e.1,
        };
        let commit = || -> Api<()> {
            let mut vault = Vault::load(&app.root)?;
            vault.entry(&id)?.result = Some(result);
            vault.save()
        };
        if let Err(e) = commit() {
            state.message = e.1
        }
        state.running = None;
        state.reschedule.notify_one();
    });
    Ok(())
}

async fn run(app: &App, id: &str, saved: Value, pending: bool) -> Api<()> {
    let home = desktop_home()?;
    let desktop = current(&home).ok().flatten();
    let active = !pending
        && desktop
            .as_ref()
            .is_some_and(|a| profile(a).is_ok_and(|p| p.id == id));
    let auth = if active {
        desktop.as_ref().unwrap()
    } else {
        &saved
    };
    let tmp = temporary(&app.root)?;
    write_auth(tmp.path(), auth)?;
    let status = execute(&config::account_binary(&app.root)?, tmp.path()).await;
    // Codex may rotate refresh tokens even on a failed request. Never write a
    // credential for a different account or clobber an external desktop change.
    let updated = current(tmp.path())?.ok_or(err(409, "登录已失效，请重新登录"))?;
    if profile(&updated)?.id != id {
        return Err(err(409, "账号发生变化，请重新登录"));
    }
    if updated != saved {
        let _guard = app.accounts.lock().await;
        let mut vault = Vault::load(&app.root)?;
        vault.entry(id)?;
        vault.save_login(updated.clone(), pending)?;
        if active && &updated != auth && current(&home)? == desktop {
            write_auth(&home, &updated)?;
        }
    }
    status
}

async fn execute(bin: &Path, home: &Path) -> Api<()> {
    let mut cmd = command(bin, home);
    cmd.args([
        "exec",
        "--ephemeral",
        "--ignore-user-config",
        "--skip-git-repo-check",
        "--sandbox",
        "read-only",
        "--web-search",
        "disabled",
        "--no-subagents",
        "--disable",
        "shell_tool",
        "--disable",
        "apps",
        "--disable",
        "plugins",
        "--disable",
        "hooks",
        "--disable",
        "image_generation",
        "Reply only with OK. Do not use tools.",
    ])
    .stdin(Stdio::null())
    .stdout(Stdio::null())
    .stderr(Stdio::null())
    .kill_on_drop(true);
    let status = timeout(Duration::from_secs(120), cmd.status())
        .await
        .map_err(|_| err(504, "唤醒超时，结果未知"))?
        .map_err(|_| err(503, "无法启动桌面 Codex"))?;
    if status.success() {
        Ok(())
    } else {
        Err(err(409, "唤醒失败，请检查登录、额度和网络"))
    }
}
