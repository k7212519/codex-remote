// Native Mac only. History identifies failures. Sending needs either a
// verified desktop target or a successful, exclusive resume by thread ID.
// The bridge requires the exact local URL or a unique title and user message.
use super::*;
use serde::{Deserialize, Serialize};

const FILE: &str = "auto-continue.local.json";
const WEEK_PLUS_DAY: i64 = 8 * 86400;
const WATCHING: &str = "正在监测额度耗尽的任务";
const WAITING: &str = "等待额度恢复";
const WINDOW: &str = "等待桌面释放会话或显示原对话";
const BACKGROUND: &str = "已在后台发送 continue，请保持 Codex Remote 运行";
const REJECTED: &str = "暂时无法恢复会话，将自动重试";
const IDLE: &str = "等待 Mac 空闲后检查原对话";
const CHANGED: &str = "会话状态已变化，等待重新检查";
const QUEUED: &str = "等待原对话的消息队列清空";
const VERIFY: &str = "暂时无法核实额度，将自动重试";
const SENT: &str = "已向原对话发送 continue";
const UNKNOWN: &str = "未确认发送结果，请在原对话核对";

#[derive(Clone, Default, Deserialize, Serialize)]
struct Plan {
    since: i64,
    account: String,
    // Save a per-thread high water mark before dispatch on any transport.
    attempted: HashMap<String, i64>,
}

fn active_account() -> Api<Profile> {
    let auth = current(&desktop_home()?)?.ok_or(err(409, "未找到默认登录"))?;
    profile(&auth)
}

impl Plan {
    fn new(account: String) -> Self {
        Self {
            since: now(),
            account,
            ..Self::default()
        }
    }

    fn save(&self, root: &Path) -> Api<()> {
        let bytes = serde_json::to_vec(self).map_err(|_| storage_error())?;
        identity::save(&root.join(FILE), &bytes).map_err(|_| err(500, "配置保存失败"))
    }

    fn candidate(&self, id: &str, turn: &Value, time: i64) -> Option<String> {
        let end = turn["completedAt"].as_i64()?;
        let last = self.attempted.get(id).copied().unwrap_or_default();
        // A failed continuation must not cause a rapid retry loop.
        if self.since <= 0
            || end <= self.since / 1000
            || end < time - WEEK_PLUS_DAY
            || end > time
            || end <= last.saturating_add(120)
            || turn["status"] != "failed"
            || turn["error"]["codexErrorInfo"] != "usageLimitExceeded"
            || (!turn["threadId"].is_null() && turn["threadId"] != id)
        {
            return None;
        }
        turn["id"]
            .as_str()
            .filter(|s| !s.is_empty())
            .map(str::to_owned)
    }
}

#[derive(Default)]
struct State {
    plan: Plan,
    message: &'static str,
    pending: usize,
}

#[derive(Default)]
pub(crate) struct Controller {
    state: Mutex<State>,
    changed: Notify,
}

impl Controller {
    pub(crate) fn load(root: &Path) -> Self {
        let plan = identity::read(&root.join(FILE), Value::Null)
            .ok()
            .and_then(|v| serde_json::from_value::<Plan>(v).ok())
            .filter(|p| p.since > 0 && !p.account.is_empty())
            .unwrap_or_default();
        Self {
            state: Mutex::new(State {
                plan,
                ..State::default()
            }),
            ..Self::default()
        }
    }

    pub(crate) async fn settings(&self, root: &Path, input: &Value) -> Api<Value> {
        let mut state = self.state.lock().await;
        if let Some(value) = input.get("enabled") {
            let enabled = value.as_bool().ok_or(err(400, "配置格式无效"))?;
            if enabled != (state.plan.since > 0) {
                let plan = if enabled {
                    Plan::new(active_account()?.id)
                } else {
                    Plan::default()
                };
                plan.save(root)?;
                *state = State {
                    plan,
                    ..State::default()
                };
                self.changed.notify_one();
            }
        }
        Ok(json!({"enabled":state.plan.since > 0,"pending":state.pending,"message":state.message}))
    }
}

#[derive(Default)]
struct Scan {
    reader: rpc::Reader,
    checked: i64,
    reconciled: i64,
    last_checked: String,
    pending: HashMap<String, (String, i64)>,
    quota_due: i64,
    waiting: Option<&'static str>,
    last_result: Option<&'static str>,
}

fn desktop_candidate(row: &Value) -> bool {
    row["archived"] != true
        && row["ephemeral"] != true
        && row["parentThreadId"].is_null()
        && row["attachedToThreadId"].is_null()
        && row["modelProvider"] == "openai"
        && row["source"] == "vscode"
        && matches!(
            row["originator"].as_str(),
            None | Some("Codex Desktop" | "codex_work_desktop")
        )
}

impl Scan {
    // The fast index can omit originator even for desktop conversations.
    // Confirm against the per-thread metadata before enqueueing or sending.
    async fn desktop_chat(&self, bin: &Path, row: &Value) -> Api<bool> {
        if !desktop_candidate(row) {
            return Ok(false);
        }
        if row["originator"].is_string() {
            return Ok(true);
        }
        let meta = self
            .reader
            .read(
                bin,
                "thread/read",
                json!({"threadId":row["id"],"includeTurns":false}),
            )
            .await?;
        let chat = &meta["thread"];
        Ok(chat["id"] == row["id"] && chat["originator"].is_string() && desktop_candidate(chat))
    }

    async fn latest(&self, bin: &Path, id: &str) -> Api<Value> {
        self.reader
            .read(
                bin,
                "thread/turns/list",
                json!({"threadId":id,"limit":1,"sortDirection":"desc","itemsView":"notLoaded"}),
            )
            .await
    }

    // Read only metadata and terminal error codes until there is a candidate.
    // Overlap scans to allow for second-resolution timestamps and index lag.
    async fn discover(&mut self, bin: &Path, plan: &Plan, time: i64) -> Api<()> {
        // A long turn may finish without an immediate index bump. Periodically
        // revisit the full window, including turns started before opt-in.
        // Eligibility still uses the failure time, never the index timestamp.
        let reconcile = time - self.reconciled >= 300;
        let cutoff = if reconcile {
            (plan.since / 1000 - 86400).max(time - WEEK_PLUS_DAY)
        } else {
            self.checked - 60
        };
        self.pending
            .retain(|_, (_, end)| *end >= time - WEEK_PLUS_DAY);
        let mut params = json!({"limit":100,"sortKey":"updated_at","sortDirection":"desc",
            "currentAccountOnly":true,"useStateDbOnly":true,"archived":false,"modelProviders":[]});
        loop {
            let page = self.reader.read(bin, "thread/list", params.clone()).await?;
            let rows = page["data"].as_array().ok_or_else(storage_error)?;
            for row in rows {
                let Some(id) = row["id"].as_str() else {
                    continue;
                };
                if row["updatedAt"].as_i64().unwrap_or_default() < cutoff || !desktop_candidate(row)
                {
                    continue;
                }
                let turns = match self.latest(bin, id).await {
                    Ok(turns) => turns,
                    // One unavailable conversation must not block other windows.
                    Err(_) => continue,
                };
                if let Some(turn) = plan.candidate(id, &turns["data"][0], time) {
                    if !self.desktop_chat(bin, row).await.unwrap_or(false) {
                        continue;
                    }
                    let end = turns["data"][0]["completedAt"].as_i64().unwrap_or(time);
                    self.pending.insert(id.to_owned(), (turn, end));
                } else {
                    self.pending.remove(id);
                }
            }
            if rows
                .last()
                .is_none_or(|r| r["updatedAt"].as_i64().unwrap_or_default() < cutoff)
                || !page["nextCursor"].is_string()
                || page["nextCursor"] == params["cursor"]
            {
                break;
            }
            params["cursor"] = page["nextCursor"].clone();
        }
        if reconcile {
            self.reconciled = time;
        }
        self.checked = time;
        Ok(())
    }

    async fn tick(&mut self, app: &App, plan: &Plan) -> Api<&'static str> {
        let account = active_account()?;
        if account.id != plan.account {
            *self = Self::default();
            return Ok("账号已切换，请重新开启自动继续");
        }
        let bin = config::account_binary(&app.root)?;
        let time = now() / 1000;
        self.discover(&bin, plan, time).await?;
        if self.pending.is_empty() {
            self.quota_due = 0;
            return Ok(self.last_result.unwrap_or(WATCHING));
        }
        if time < self.quota_due {
            return Ok(self.waiting.unwrap_or(WAITING));
        }
        self.waiting = Some(VERIFY);
        self.quota_due = time + 60;
        let snapshot = match recovery(app, &bin, plan).await {
            Ok(snapshot) => snapshot,
            Err(_) => return Ok(VERIFY),
        };
        match snapshot.allowed {
            None => return Ok(VERIFY),
            Some(false) => {
                let reset = ["fiveHour", "weekly"]
                    .iter()
                    .map(|key| &snapshot.windows[*key])
                    .filter(|w| w["remainingPercent"].as_f64() == Some(0.))
                    .filter_map(|w| w["resetsAt"].as_i64())
                    .max();
                self.waiting = Some(WAITING);
                self.quota_due = reset.unwrap_or(time + 60).clamp(time + 15, time + 300);
                return Ok(WAITING);
            }
            Some(true) => {}
        }
        let message = self
            .deliver(app, plan, &bin, &account.workspace, now() / 1000)
            .await?;
        self.waiting = Some(message);
        Ok(message)
    }

    // Check each conversation independently. A missing row or superseding
    // turn cancels just that entry. A failed read leaves it pending for retry.
    async fn pending_chat(
        &mut self,
        bin: &Path,
        plan: &Plan,
        id: &str,
        turn: &str,
    ) -> Result<Value, &'static str> {
        let mut page = self
            .reader
            .read(
                bin,
                "thread/list",
                json!({
                    "includedThreadIds":[id],"currentAccountOnly":true,
                    "useStateDbOnly":true,"archived":false,"modelProviders":[]
                }),
            )
            .await
            .map_err(|_| CHANGED)?;
        let rows = page["data"].as_array_mut().ok_or(CHANGED)?;
        let row = rows.pop().unwrap_or_default();
        if row["id"] != id || !self.desktop_chat(bin, &row).await.map_err(|_| CHANGED)? {
            self.pending.remove(id);
            return Err(CHANGED);
        }
        let queue = self
            .reader
            .read(bin, "thread/queue/list", json!({"threadId":id,"limit":1}))
            .await
            .map_err(|_| CHANGED)?;
        if !queue["data"].as_array().ok_or(CHANGED)?.is_empty() {
            return Err(QUEUED);
        }
        let turns = self.latest(bin, id).await.map_err(|_| CHANGED)?;
        if plan
            .candidate(id, &turns["data"][0], now() / 1000)
            .as_deref()
            != Some(turn)
        {
            self.pending.remove(id);
            return Err(CHANGED);
        }
        Ok(row)
    }

    async fn deliver(
        &mut self,
        app: &App,
        plan: &Plan,
        bin: &Path,
        workspace: &str,
        time: i64,
    ) -> Api<&'static str> {
        let mut message = WINDOW;
        // Resume after the last window checked if a slow bridge consumed
        // the quota snapshot's time budget on the previous pass.
        let mut ids: Vec<_> = self.pending.keys().cloned().collect();
        ids.sort_unstable();
        let start = ids.partition_point(|id| id <= &self.last_checked);
        ids.rotate_left(start);
        for id in ids {
            let turn = self.pending[&id].0.clone();
            if app.continuation.state.lock().await.plan.since != plan.since
                || active_account()?.id != plan.account
                || now() / 1000 - time > 30
            {
                return Ok(CHANGED);
            }
            self.last_checked.clone_from(&id);
            let row = match self.pending_chat(bin, plan, &id, &turn).await {
                Ok(row) => row,
                Err(reason) => {
                    message = reason;
                    continue;
                }
            };
            let target = match self.target(bin, &row, &id, &turn, workspace).await {
                Ok(target) => target,
                Err(reason) => {
                    message = reason;
                    continue;
                }
            };
            // Serialize with account switching and disabling. Never claim a
            // send on a stale scan or fall through to a separate writer.
            let _accounts = app.accounts.lock().await;
            match self.pending_chat(bin, plan, &id, &turn).await {
                Ok(current) if current["name"] == row["name"] => (),
                Ok(_) => {
                    message = CHANGED;
                    continue;
                }
                Err(reason) => {
                    message = reason;
                    continue;
                }
            }
            let mut state = app.continuation.state.lock().await;
            let at = now() / 1000;
            if state.plan.since != plan.since
                || active_account()?.id != plan.account
                || at - time > 30
                || state.plan.attempted.get(&id) != plan.attempted.get(&id)
            {
                return Ok(WATCHING);
            }
            let mut claimed = state.plan.clone();
            claimed.attempted.retain(|_, t| *t >= at - WEEK_PLUS_DAY);
            claimed.attempted.insert(id.clone(), at);
            claimed.save(&app.root)?;
            state.plan = claimed;
            // The attempt is durable. Do not hold the settings mutex
            // through a slow or missing acknowledgement.
            drop(state);
            let Some(result) = target.send(&id).await else {
                // A verified pre-press cancellation is safe to retry. Never
                // restore the previous plan across a settings change.
                let mut state = app.continuation.state.lock().await;
                if state.plan.since == plan.since && state.plan.attempted.get(&id) == Some(&at) {
                    plan.save(&app.root)?;
                    state.plan = plan.clone();
                }
                message = CHANGED;
                continue;
            };
            self.pending.remove(&id);
            self.quota_due = 0;
            self.last_result = Some(result);
            return Ok(result);
        }
        Ok(if self.pending.is_empty() {
            WATCHING
        } else {
            message
        })
    }

    async fn target(
        &self,
        bin: &Path,
        row: &Value,
        id: &str,
        turn: &str,
        workspace: &str,
    ) -> Result<Target, &'static str> {
        match native::Continuation::prepare(id, turn, workspace).await {
            Ok(Some(control)) => return Ok(Target::Direct(Box::new(control))),
            Ok(None) => (),
            Err(_) => return Err("等待直连会话确认恢复"),
        }
        if uuid::Uuid::parse_str(id).is_ok()
            && let Some(live) = native::Live::desktop_tools(id).await
        {
            let thread = &live.snapshot["thread"];
            let latest = &live.snapshot["turns"][0];
            if thread["status"]["type"] == "active"
                || thread["archived"] == true
                || (latest["id"].is_string() && latest["id"] != turn)
            {
                return Err(CHANGED);
            }
            if live.can_send && ready(thread, latest, id, turn) {
                return Ok(Target::Desktop(Box::new(live)));
            }
        }
        // An independent stdio owner can only resume a released thread.
        // Never supply permission overrides, history, paths or force flags.
        let mut owner = rpc::Client::connect(bin).await.map_err(|_| REJECTED)?;
        match owner.resume_if_free(id).await {
            Ok(Some(resumed)) => {
                let chat = &resumed["thread"];
                let page = owner
                    .request(
                        "thread/turns/list",
                        json!({"threadId":id,"limit":1,"itemsView":"notLoaded","sortDirection":"desc"}),
                    )
                    .await
                    .map_err(|_| CHANGED)?;
                if resumed["modelProvider"] != "openai"
                    || !ready(chat, &page["data"][0], id, turn)
                    || chat["canAcceptDirectInput"] != true
                    || chat["status"]["type"] != "idle"
                {
                    return Err(CHANGED);
                }
                Ok(Target::Background(Box::new(owner)))
            }
            // No turn has been submitted. If another process owns this
            // thread we may still use its independently matched window.
            Ok(None) => {
                drop(owner);
                self.window_target(bin, row, id, turn).await
            }
            Err(_) => Err(REJECTED),
        }
    }

    async fn window_target(
        &self,
        bin: &Path,
        row: &Value,
        id: &str,
        turn: &str,
    ) -> Result<Target, &'static str> {
        // Automatic follow-up turns may have no userMessage of their own.
        // Only use a textual fallback when the title is unique. When it is
        // ambiguous the bridge must match the exact local thread URL.
        let title = row["name"].as_str().unwrap_or_default();
        let mut req = json!({"autoThreadId":id,"title":title,"anchors":[]});
        if !title.is_empty() {
            let matches = self
                .reader
                .pages(
                    bin,
                    "thread/list",
                    json!({
                        "searchTerm":title,"useStateDbOnly":true,"limit":100,"modelProviders":[]
                    }),
                )
                .await
                .map_err(|_| WINDOW)?;
            let mut exact = matches.iter().filter(|r| r["name"] == title);
            if exact.next().is_some_and(|r| r["id"] == id) && exact.next().is_none() {
                let turns = self
                    .reader
                    .read(
                        bin,
                        "thread/turns/list",
                        json!({
                            "threadId":id,"limit":16,"sortDirection":"desc",
                            "itemsView":"summary","deferImages":true
                        }),
                    )
                    .await
                    .map_err(|_| WINDOW)?;
                if turns["data"][0]["id"] != turn {
                    return Err(CHANGED);
                }
                let history = rpc::turns(id, &turns).map_err(|_| WINDOW)?;
                if let Some(anchor) = history
                    .iter()
                    .rev()
                    .find_map(|t| worker::window_anchor(row, std::slice::from_ref(t)))
                {
                    req["anchors"] = anchor["anchors"].clone();
                }
            }
        }
        let (bridge, frame) = native::WindowContinuation::prepare(req)
            .await
            .map_err(|_| WINDOW)?;
        match frame["state"].as_str() {
            Some("userActive") => Err(IDLE),
            Some("permission") => Err("请在系统设置中授权辅助功能"),
            Some("connected") if frame["draft"] == false && frame["busy"] == false => {
                Ok(Target::Window(Box::new(bridge)))
            }
            Some("connected") => Err("等待原对话空闲且无草稿"),
            _ => Err(WINDOW),
        }
    }
}

fn ready(chat: &Value, latest: &Value, id: &str, turn: &str) -> bool {
    chat["id"] == id
        && chat["archived"] != true
        && chat["ephemeral"] != true
        && chat["canAcceptDirectInput"] != false
        && matches!(
            chat["status"]["type"].as_str(),
            Some("idle" | "systemError")
        )
        && latest["id"] == turn
        && (latest["threadId"].is_null() || latest["threadId"] == id)
        && latest["status"] == "failed"
        && latest["error"]["codexErrorInfo"] == "usageLimitExceeded"
}

enum Target {
    Window(Box<native::WindowContinuation>),
    Direct(Box<native::Continuation>),
    Desktop(Box<native::Live>),
    Background(Box<rpc::Client>),
}

impl Target {
    async fn send(self, id: &str) -> Option<&'static str> {
        let sent = match self {
            Self::Direct(control) => control.send().await,
            Self::Desktop(mut live) => live.send(id, "continue", &Value::Null).await.is_ok(),
            Self::Background(owner) => return Some(start_background(*owner, id).await),
            Self::Window(bridge) => bridge.send().await?,
        };
        Some(if sent { SENT } else { UNKNOWN })
    }
}

async fn start_background(mut owner: rpc::Client, id: &str) -> &'static str {
    let args = json!({"threadId":id,"clientUserMessageId":uuid::Uuid::new_v4().to_string(),
        "input":[{"type":"text","text":"continue"}]});
    let Ok(reply) = owner.request("turn/start", args).await else {
        return UNKNOWN;
    };
    let turn = &reply["turn"];
    let Some(turn_id) = turn["id"].as_str().filter(|s| !s.is_empty()) else {
        return UNKNOWN;
    };
    if !turn["threadId"].is_null() && turn["threadId"] != id {
        return UNKNOWN;
    }
    if turn["status"] == "completed" {
        return SENT;
    }
    if turn["status"] != "inProgress" {
        return UNKNOWN;
    }
    // Dropping a stdio client terminates the process that runs the task.
    // Keep draining notifications, without granting any approval requests.
    let id = id.to_owned();
    let turn_id = turn_id.to_owned();
    tokio::spawn(async move {
        while !owner.finished {
            let Ok(event) = owner.next().await else { break };
            if event["method"] == "turn/completed" {
                owner.finished =
                    event["params"]["threadId"] == id && event["params"]["turn"]["id"] == turn_id;
            }
        }
    });
    BACKGROUND
}

async fn recovery(app: &App, bin: &Path, plan: &Plan) -> Api<quota::Snapshot> {
    let state = app.accounts.lock().await;
    if state.running.is_some()
        || state.login.is_some()
        || app.continuation.state.lock().await.plan.since != plan.since
        || active_account()?.id != plan.account
    {
        return Err(err(409, VERIFY));
    }
    let home = desktop_home()?;
    let mut vault = Vault::load(&app.root)?;
    vault.import_default(&home)?;
    if vault.entry(&plan.account)?.pending {
        return Err(err(409, VERIFY));
    }
    let auth = vault.credential(&plan.account)?;
    let session = Session::open(&app.root, &home, &plan.account, auth, false)?;
    let result = quota::query(bin, &session).await;
    session.finish(&mut vault, &home, &plan.account)?;
    result
}

pub(crate) async fn monitor(app: Arc<App>) {
    let controller = &app.continuation;
    let mut scan = Scan::default();
    loop {
        let plan = controller.state.lock().await.plan.clone();
        if plan.since == 0 {
            controller.changed.notified().await;
            scan = Scan::default();
            continue;
        }
        let message = scan
            .tick(&app, &plan)
            .await
            .unwrap_or("无法检查任务，请核对登录和桌面连接");
        {
            let mut state = controller.state.lock().await;
            if state.plan.since != plan.since {
                scan = Scan::default();
                continue;
            }
            state.message = message;
            state.pending = scan.pending.len();
        }
        tokio::select! {
            _ = controller.changed.notified() => scan = Scan::default(),
            _ = tokio::time::sleep(Duration::from_secs(20)) => {}
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_new_terminal_usage_errors_are_candidates() {
        let mut plan = Plan::new("account".into());
        let time = plan.since / 1000 + 10;
        let failure = json!({"id":"turn","status":"failed","completedAt":time,
            "error":{"codexErrorInfo":"usageLimitExceeded"}});
        assert_eq!(
            plan.candidate("chat", &failure, time).as_deref(),
            Some("turn")
        );
        for change in [
            json!({"error":{"message":"usageLimitExceeded"}}),
            json!({"error":{"codexErrorInfo":"rateLimitExceeded"}}),
            json!({"error":{"codexErrorInfo":"contextWindowExceeded"}}),
            json!({"status":"interrupted"}),
            json!({"status":"completed"}),
            json!({"status":"inProgress"}),
            json!({"threadId":"other"}),
            json!({"completedAt":time-10}),
            json!({"completedAt":null}),
        ] {
            let mut changed = failure.clone();
            changed
                .as_object_mut()
                .unwrap()
                .extend(change.as_object().unwrap().clone());
            assert!(plan.candidate("chat", &changed, time).is_none());
        }
        assert!(
            plan.candidate("chat", &failure, time + WEEK_PLUS_DAY + 1)
                .is_none()
        );
        plan.attempted.insert("chat".into(), time);
        assert!(plan.candidate("chat", &failure, time + 600).is_none());
        let mut next = failure;
        next["id"] = json!("next");
        next["completedAt"] = json!(time + 30);
        assert!(plan.candidate("chat", &next, time + 30).is_none());
        next["completedAt"] = json!(time + 600);
        assert!(plan.candidate("chat", &next, time + 600).is_some());
    }
    #[tokio::test]
    #[ignore = "installed desktop binary, isolated stdio owners and local model"]
    async fn desktop_background_continue() {
        use axum::{body::Bytes, http::StatusCode, response::IntoResponse};
        use std::sync::atomic::{AtomicUsize, Ordering};
        let calls = Arc::new(AtomicUsize::new(0));
        let observed = calls.clone();
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        let server = tokio::spawn(async move {
            let route = axum::routing::post(move |body: Bytes| {
                let calls = observed.clone();
                async move {
                    if calls.fetch_add(1, Ordering::SeqCst) == 0 {
                        return (StatusCode::TOO_MANY_REQUESTS, "fixture").into_response();
                    }
                    let request: Value = serde_json::from_slice(&body).unwrap();
                    assert!(
                        request["input"]
                            .as_array()
                            .unwrap()
                            .iter()
                            .any(|item| item["role"] == "user"
                                && item["content"][0]["text"] == "continue")
                    );
                    tokio::time::sleep(Duration::from_millis(250)).await;
                    let mut response = String::new();
                    for data in [
                        json!({"type":"response.created","response":{"id":"r2","object":"response","status":"in_progress"}}),
                        json!({"type":"response.output_item.done","output_index":0,"item":{"type":"message","id":"m2","role":"assistant","content":[{"type":"output_text","text":"done"}]}}),
                        json!({"type":"response.completed","response":{"id":"r2","object":"response","status":"completed","output":[]}}),
                    ] {
                        response.push_str(&format!(
                            "event: {}\ndata: {data}\n\n",
                            data["type"].as_str().unwrap()
                        ));
                    }
                    ([("content-type", "text/event-stream")], response).into_response()
                }
            });
            axum::serve(listener, Router::new().route("/v1/responses", route))
                .await
                .unwrap();
        });
        let dir = tempfile::tempdir().unwrap();
        let home = dir.path();
        let binary = config::account_binary(home).unwrap();
        fs::write(
            home.join("config.toml"),
            format!(
                r#"
model="fixture"
model_provider="fixture"
[model_providers.fixture]
name="fixture"
base_url="http://{addr}/v1"
wire_api="responses"
request_max_retries=0
stream_max_retries=0
"#
            ),
        )
        .unwrap();
        timeout(Duration::from_secs(20), async {
            let mut desktop = rpc::Client::isolated(&binary, home).await.unwrap();
            let r = desktop
                .request(
                    "thread/start",
                    json!({"cwd":home,"sandbox":"read-only","approvalPolicy":"never"}),
                )
                .await
                .unwrap();
            let id = r["thread"]["id"].as_str().unwrap();
            desktop
                .request(
                    "turn/start",
                    json!({"threadId":id,"input":[{"type":"text","text":"fixture"}]}),
                )
                .await
                .unwrap();
            while !desktop.finished {
                desktop.next().await.unwrap();
            }
            let mut other = rpc::Client::isolated(&binary, home).await.unwrap();
            assert!(other.resume_if_free(id).await.unwrap().is_none());
            assert_eq!(calls.load(Ordering::SeqCst), 1);
            drop(desktop);
            let mut owner = rpc::Client::isolated(&binary, home).await.unwrap();
            let resumed = owner.resume_if_free(id).await.unwrap().unwrap();
            assert_eq!(resumed["thread"]["id"], id);
            assert_eq!(resumed["thread"]["status"]["type"], "idle");
            assert_eq!(resumed["thread"]["canAcceptDirectInput"], true);
            // A generic 429 is deliberately not a quota signal. Test the
            // transport here; synthetic quota fixtures exercise the gate.
            assert_eq!(start_background(owner, id).await, BACKGROUND);
            loop {
                tokio::time::sleep(Duration::from_millis(100)).await;
                let page = other
                    .request(
                        "thread/turns/list",
                        json!({"threadId":id,
                    "limit":2,"sortDirection":"desc","itemsView":"summary"}),
                    )
                    .await
                    .unwrap();
                if page["data"].as_array().unwrap().len() == 2
                    && page["data"][0]["completedAt"].is_number()
                {
                    assert_eq!(page["data"][1]["status"], "failed");
                    assert_eq!(page["data"][0]["status"], "completed");
                    assert_eq!(
                        page["data"][0]["items"][0]["content"][0]["text"],
                        "continue"
                    );
                    break;
                }
            }
            assert_eq!(calls.load(Ordering::SeqCst), 2);
        })
        .await
        .unwrap();
        server.abort();
    }
}
