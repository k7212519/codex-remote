use super::*;
use chrono::{DateTime, Datelike, Local, NaiveTime, TimeZone};
use serde::{Deserialize, Serialize};

#[derive(PartialEq, Serialize, Deserialize)]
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

#[derive(Serialize, Deserialize)]
pub(super) struct Task {
    pub id: String,
    pub name: String,
    pub ids: Vec<String>,
    pub schedule: Schedule,
    // A paused task retains its schedule, but has no deadline.
    pub next: Option<i64>,
    pub last: Option<i64>,
    pub results: std::collections::BTreeMap<String, String>,
    // Persist only unclaimed scheduled members. Never replay an in-flight call.
    pub remaining: std::collections::VecDeque<String>,
}

impl Task {
    pub fn new(name: String, ids: Vec<String>, schedule: Schedule, next: Option<i64>) -> Self {
        Self {
            id: uuid::Uuid::new_v4().to_string(),
            name,
            ids,
            schedule,
            next,
            last: None,
            results: Default::default(),
            remaining: Default::default(),
        }
    }
    pub fn remove_account(&mut self, id: &str) {
        self.ids.retain(|member| member != id);
        self.remaining.retain(|member| member != id);
        self.results.remove(id);
    }
}

pub(super) fn change_task(
    vault: &mut Vault,
    state: &State,
    action: &str,
    input: &Value,
) -> Api<String> {
    let index = if action == "schedule" {
        if input.get("taskId").is_some() {
            return Err(err(400, "新任务不能指定已有任务"));
        }
        None
    } else {
        let i = vault
            .tasks
            .iter()
            .position(|t| input["taskId"] == t.id)
            .ok_or(err(404, "任务不存在，请刷新"))?;
        let task = &vault.tasks[i];
        if state.running_task.as_ref() == Some(&task.id) || !task.remaining.is_empty() {
            return Err(err(409, "该任务正在执行，请完成后再修改"));
        }
        Some(i)
    };
    let now = Local::now();
    let message = match (action, index) {
        ("deleteTask", Some(i)) => {
            vault.tasks.remove(i);
            "已删除唤醒任务"
        }
        ("pauseTask", Some(i)) => {
            vault.tasks[i].next = None;
            "已暂停唤醒任务"
        }
        ("resumeTask", Some(i)) => {
            let task = &mut vault.tasks[i];
            if task.next.is_none() {
                task.next = Some(task.schedule.next(now)?);
            }
            "已恢复唤醒任务"
        }
        ("schedule", None) | ("editTask", Some(_)) => {
            let schedule: Schedule = serde_json::from_value(input["schedule"].clone())
                .map_err(|_| err(400, "唤醒计划无效"))?;
            let ids = targets(input, vault)?;
            let next = schedule.next(now)?;
            let name = input["name"].as_str().unwrap_or("").trim();
            if name.chars().count() > 60 || name.chars().any(char::is_control) {
                return Err(err(400, "任务名请使用 60 个字符以内的单行文字"));
            }
            if let Some(i) = index {
                let task = &mut vault.tasks[i];
                if !name.is_empty() {
                    task.name = name.into();
                }
                if task.next.is_some() && task.schedule != schedule {
                    task.next = Some(next);
                }
                task.schedule = schedule;
                task.results.retain(|id, _| ids.contains(id));
                task.ids = ids;
                "已更新唤醒任务"
            } else {
                let name = if name.is_empty() {
                    (1..)
                        .map(|n| format!("唤醒任务 {n}"))
                        .find(|s| vault.tasks.iter().all(|t| t.name != *s))
                        .unwrap()
                } else {
                    name.into()
                };
                vault.tasks.push(Task::new(name, ids, schedule, Some(next)));
                "已添加唤醒任务"
            }
        }
        _ => return Err(err(400, "无效的任务操作")),
    };
    vault.save()?;
    Ok(message.into())
}

pub(super) fn tick(app: &Arc<App>, state: &mut State) -> Api<Option<i64>> {
    let mut vault = Vault::load(&app.root)?;
    if let Some(id) = state.queued.pop_front() {
        launch(app, state, &mut vault, &id, None)?;
        return Ok(None);
    }
    let now = Local::now();
    // Finish the current task before starting the next, even after a restart.
    let i = if let Some(i) = vault.tasks.iter().position(|t| !t.remaining.is_empty()) {
        i
    } else {
        let Some((at, i)) = vault
            .tasks
            .iter()
            .enumerate()
            .filter_map(|(i, t)| t.next.map(|at| (at, i)))
            .min()
        else {
            return Ok(None);
        };
        if at > now.timestamp() {
            return Ok(Some(at));
        }
        let task = &mut vault.tasks[i];
        task.next = Some(task.schedule.next(now)?);
        task.last = Some(now.timestamp());
        task.results.clear();
        task.remaining = task.ids.clone().into();
        i
    };
    let id = vault.tasks[i].remaining.pop_front().ok_or_else(invalid)?;
    launch(app, state, &mut vault, &id, Some(i))?;
    Ok(None)
}

pub(super) fn launch(
    app: &Arc<App>,
    state: &mut State,
    vault: &mut Vault,
    id: &str,
    task_index: Option<usize>,
) -> Api<()> {
    if state.running.is_some() || state.login.is_some() {
        return Err(err(409, "请等待当前操作完成"));
    }
    let entry = vault.entry(id)?;
    entry.last = Some(Local::now().timestamp());
    let pending = entry.pending;
    let unknown = "上次执行中断，结果未知".to_string();
    let task_id = if let Some(index) = task_index {
        let task = &mut vault.tasks[index];
        task.results.insert(id.into(), unknown);
        Some(task.id.clone())
    } else {
        entry.manual_at = entry.last;
        entry.result = Some(unknown);
        None
    };
    // Atomically advance the deadline and claim this member before dispatch.
    vault.save()?;
    let saved = vault.credential(id);
    state.running = Some(id.into());
    state.running_task = task_id.clone();
    state.message.clear();
    let id = id.to_owned();
    let app = app.clone();
    tokio::spawn(async move {
        let outcome = match saved {
            Ok(auth) => run(&app, &id, auth, pending).await,
            Err(e) => Err(e),
        };
        let mut state = app.accounts.lock().await;
        let result = match outcome {
            Ok(()) => "唤醒成功".to_string(),
            Err(e) => e.1,
        };
        let commit = || -> Api<()> {
            let mut vault = Vault::load(&app.root)?;
            if let Some(key) = task_id {
                let task = vault
                    .tasks
                    .iter_mut()
                    .find(|t| t.id == key)
                    .ok_or_else(storage_error)?;
                task.results.insert(id, result);
            } else {
                vault.entry(&id)?.result = Some(result);
            }
            vault.save()
        };
        if let Err(e) = commit() {
            state.message = e.1
        }
        state.running = None;
        state.running_task = None;
        state.reschedule.notify_one();
    });
    Ok(())
}

async fn run(app: &App, id: &str, saved: Value, pending: bool) -> Api<()> {
    let home = desktop_home()?;
    let session = Session::open(&app.root, &home, id, saved, pending)?;
    let status = execute(&config::account_binary(&app.root)?, session.dir.path()).await;
    let _guard = app.accounts.lock().await;
    session.finish(&mut Vault::load(&app.root)?, &home, id)?;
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
