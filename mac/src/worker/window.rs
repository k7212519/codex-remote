// A session remembers only its last validated anchor and public window frame.
// Each wait has a deadline, and is cancelled if its long poll goes away.
use super::*;

pub(super) struct Link {
    request: Value,
    frame: Value,
}
impl Link {
    pub fn new(request: Value, frame: Value) -> Self {
        Self { request, frame }
    }
    fn wait_request(&self) -> Value {
        let mut req = self.request.clone();
        req["previous"] = self.frame.clone();
        req
    }
}

// A separate reader may report notLoaded or interrupted while ChatGPT is
// visibly generating. Never promote AX state to app-server permissions.
pub(super) fn apply(thread: &mut Value, frame: &Value) {
    let busy = frame["busy"] == true;
    let draft = frame["draft"] != false;
    thread["connectionMode"] = json!("window");
    thread["windowLinked"] = json!(true);
    thread["windowMinimized"] = json!(frame["minimized"] == true);
    thread["windowBusy"] = json!(busy);
    thread["windowDraft"] = json!(draft);
    thread["windowBlocked"] = json!(busy || draft);
    thread["connectionNotice"] = json!(if busy {
        "正在同步电脑上的回复"
    } else if draft {
        "电脑输入框有草稿"
    } else {
        "发送到当前电脑窗口"
    });
    thread["recordedActivity"] = if busy {
        json!({"label":"正在执行","summary":frame["activity"]})
    } else {
        Value::Null
    };
    thread["windowReply"] = if busy {
        frame["reply"].clone()
    } else {
        Value::Null
    };
}

// Electron may suspend the renderer while minimized. The desktop binary
// continues publishing public messages through thread/turns/list. A saved
// message is a progress snapshot, never proof of an active runtime.
pub(super) fn finished(turn: &Value) -> bool {
    turn["completedAtMs"].is_number()
        || matches!(turn["status"].as_str(), Some("completed" | "failed"))
}

pub(super) fn reconcile(row: &mut Value, turn: &Value) {
    if row["windowMinimized"] != true || row["windowBusy"] != true {
        return;
    }
    if finished(turn) {
        row["windowBusy"] = false.into();
        row["windowPending"] = true.into();
        row["windowBlocked"] = true.into();
        row["windowReply"] = Value::Null;
        row["recordedActivity"] = Value::Null;
        row["connectionNotice"] = json!("任务已结束，等待电脑窗口更新");
        return;
    }
    // Never carry commentary across a new user message, even mid-turn.
    let progress = items(&turn["timeline"])
        .iter()
        .rev()
        .take_while(|r| r["type"] != "user")
        .find(|r| r["type"] == "message");
    if let Some(msg) = progress {
        row["turnProgress"] = msg["text"].clone();
        row["windowReply"] = Value::Null;
        row["recordedActivity"]["summary"] = Value::Null;
    }
}

// Queue entries are shared across the desktop binary's processes. A receipt
// proves only that the submission was queued, never that a turn has started.
pub(super) async fn enqueue(client: &mut rpc::Client, id: &str, text: &str) -> Api<Value> {
    let key = Uuid::new_v4().to_string();
    let result = client
        .request(
            "thread/queue/add",
            json!({
                "threadId":id, "clientUserMessageId":key,
                "input":[{"type":"text","text":text}]
            }),
        )
        .await?;
    let entry = &result["queuedSubmission"];
    if entry["clientUserMessageId"] != key
        || string(&entry["id"]).is_empty()
        || (!entry["threadId"].is_null() && entry["threadId"] != id)
    {
        return Err(err(409, "未确认排队结果，请核对队列后再操作"));
    }
    Ok(json!({"accepted":true,"via":"protocolQueue","delivery":"queued","messageId":entry["id"]}))
}

impl Worker {
    pub async fn window_update(&self, session: &str, after: &str, version: u64) -> Option<Value> {
        let (revision, selected, request) = {
            let sessions = self.sessions.lock().await;
            let cur = sessions.get(session)?;
            if cur.route != Route::Window
                || cur.baseline.as_ref()?.version.to_string() != after
                || cur.checked?.elapsed() > Duration::from_secs(3)
            {
                return None;
            }
            (
                cur.revision,
                cur.selected.clone(),
                cur.window.as_ref()?.wait_request(),
            )
        };
        if request["previous"]["minimized"] == true {
            // A bounded protocol refresh replaces repeated reads of a frozen UI.
            let delay = if request["previous"]["busy"] == true {
                650
            } else {
                1600
            };
            tokio::time::sleep(Duration::from_millis(delay)).await;
            return None;
        }
        let frame = native::window(request).await.ok()?;
        let mut sessions = self.sessions.lock().await;
        let cur = sessions.get_mut(session)?;
        if cur.revision != revision
            || cur.selected != selected
            || cur.route != Route::Window
            || cur.checked?.elapsed() >= Duration::from_secs(2)
        {
            return None;
        }
        let link = cur.window.as_mut()?;
        let baseline = cur.baseline.as_mut()?;
        // On any transition fetch a fresh history, recheck the anchor and
        // re-evaluate the transport. Only stream updates within one busy turn.
        if baseline.version.to_string() != after
            || frame["state"] != "connected"
            || frame["busy"] != true
            || link.frame["busy"] != true
            || frame["minimized"] == true
            || frame == link.frame
        {
            return None;
        }
        let mut update = json!({"id":selected});
        apply(&mut update, &frame);
        link.frame = frame;
        let base = std::mem::replace(&mut baseline.version, version);
        Some(json!({"sync":"window","baseVersion":base,"threads":[update]}))
    }
    pub async fn watching_window(&self, session: &str) -> bool {
        self.sessions
            .lock()
            .await
            .get(session)
            .is_some_and(|s| s.window.is_some())
    }
}

#[test]
fn busy_window_is_live_even_when_the_history_reader_reports_interrupted() {
    let mut row =
        json!({"ready":false,"historyReady":true,"macSubmit":true,"connectionMode":"history"});
    apply(
        &mut row,
        &json!({"busy":true,"draft":false,"reply":"partial","activity":"检验中"}),
    );
    assert_eq!(row["ready"], false);
    assert_eq!(row["windowBlocked"], true);
    assert_eq!(row["windowReply"], "partial");
    assert_eq!(row["recordedActivity"]["summary"], "检验中");
    apply(
        &mut row,
        &json!({"busy":false,"draft":true,"reply":"saved"}),
    );
    assert_eq!(row["windowBlocked"], true);
    assert!(row["recordedActivity"].is_null() && row["windowReply"].is_null());
}

#[test]
fn minimized_progress_prefers_protocol_and_respects_terminal_state() {
    let mut row = json!({"ready":false});
    let frame = json!({"busy":true,"draft":false,"reply":"stale","minimized":true});
    let mut turn = json!({"status":"interrupted","timeline":[{"type":"user"},{"type":"message","text":"fresh"},{"type":"tool"}]});
    apply(&mut row, &frame);
    reconcile(&mut row, &turn);
    assert_eq!(row["turnProgress"], "fresh");
    assert!(row["windowReply"].is_null() && row["ready"] == false);
    assert_eq!(row["windowBusy"], true);
    turn["completedAtMs"] = 1.into();
    let mut row = json!({});
    apply(&mut row, &frame);
    reconcile(&mut row, &turn);
    assert!(
        row["windowBusy"] == false && row["windowBlocked"] == true && row["windowPending"] == true
    );
    assert!(row["recordedActivity"].is_null());
}
