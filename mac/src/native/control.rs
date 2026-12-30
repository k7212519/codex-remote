// Local Codex app-server: WebSocket over a user-private Unix socket. This
// client only operates on threads already loaded by their owner.
use super::*;
use futures_util::{SinkExt, StreamExt};
use tokio_tungstenite::{WebSocketStream, client_async, tungstenite::Message};

pub(super) struct Control(WebSocketStream<UnixStream>);

impl Control {
    async fn connect(path: &Path) -> Api<Self> {
        if !path.is_absolute() || !path.parent().is_some_and(|p| private(p, false)) {
            return Err(failure());
        }
        // Codex on macOS may shorten its control path with a symlink to a
        // private per-user directory. Check both parents and the resolved node.
        let target = path.canonicalize().map_err(|_| failure())?;
        if !target.parent().is_some_and(|p| private(p, false)) || !private(&target, true) {
            return Err(failure());
        }
        let stream = UnixStream::connect(target).await.map_err(|e| {
            if e.kind() == std::io::ErrorKind::ConnectionRefused {
                err(410, "直连服务已退出")
            } else {
                failure()
            }
        })?;
        if stream.peer_cred().map_err(|_| failure())?.uid() != unsafe { libc::getuid() } {
            return Err(failure());
        }
        let (socket, _) = client_async("ws://localhost/", stream)
            .await
            .map_err(|_| failure())?;
        let mut client = Self(socket);
        client.request("initialize",json!({"clientInfo":{"name":"codex_remote","version":VERSION},"capabilities":{"experimentalApi":true}})).await?;
        client.write(json!({"method":"initialized"})).await?;
        Ok(client)
    }
    async fn write(&mut self, frame: Value) -> Api<()> {
        self.0
            .send(Message::Text(frame.to_string().into()))
            .await
            .map_err(|_| failure())
    }
    async fn request(&mut self, method: &str, params: Value) -> Api<Value> {
        let id = Uuid::new_v4().to_string();
        self.write(json!({"id":id,"method":method,"params":params}))
            .await?;
        while let Some(frame) = self.0.next().await {
            match frame.map_err(|_| failure())? {
                Message::Text(text) => {
                    let mut r: Value = serde_json::from_str(&text).map_err(|_| failure())?;
                    if r.get("method").is_none() && r["id"] == id {
                        return r.get_mut("result").map(Value::take).ok_or_else(failure);
                    }
                }
                Message::Close(_) => break,
                _ => {}
            }
        }
        Err(failure())
    }
    async fn loaded(&mut self, id: &str) -> Api<bool> {
        let mut cursor = Value::Null;
        for _ in 0..32 {
            let mut list = self
                .request("thread/loaded/list", json!({"limit":100,"cursor":cursor}))
                .await?;
            if list["data"]
                .as_array()
                .is_some_and(|ids| ids.iter().any(|v| v == id))
            {
                return Ok(true);
            }
            if !list["nextCursor"].is_string() || list["nextCursor"] == cursor {
                break;
            }
            cursor = list["nextCursor"].take();
        }
        Ok(false)
    }
    async fn inspect(&mut self, id: &str) -> Api<Value> {
        if !self.loaded(id).await? {
            return Err(failure());
        }
        let mut reply = self
            .request("thread/read", json!({"threadId":id,"includeTurns":false}))
            .await?;
        let thread = reply["thread"].take();
        if thread["id"] != id
            || thread["archived"] == true
            || !matches!(thread["status"]["type"].as_str(), Some("active" | "idle"))
        {
            return Err(failure());
        }
        Ok(thread)
    }
    async fn active_turn(&mut self, id: &str) -> Api<Value> {
        let mut r = self
            .request(
                "thread/turns/list",
                json!({
                    "threadId":id,"limit":1,"itemsView":"full","sortDirection":"desc"
                }),
            )
            .await?;
        let t = r["data"][0].take();
        if t["status"] != "inProgress"
            || !t["id"].is_string()
            || (!t["threadId"].is_null() && t["threadId"] != id)
        {
            return Err(failure());
        }
        Ok(t)
    }
    // For this protocol version thread/resume also registers a second client
    // for deltas. Never supply paths, history, configuration or lock overrides.
    pub(super) async fn subscribe(&mut self, id: &str, turn: &str) -> Api<Value> {
        if self.inspect(id).await?["status"]["type"] != "active"
            || self.active_turn(id).await?["id"] != turn
        {
            return Err(failure());
        }
        let params = json!({
          "threadId":id,"initialTurnsPage":{"limit":1,"itemsView":"full","sortDirection":"desc"}
        });
        let mut r = self.request("thread/resume", params).await?;
        let t = &mut r["thread"];
        if t["id"] != id
            || t["status"]["type"] != "active"
            || t["turns"][0]["id"] != turn
            || t["turns"][0]["status"] != "inProgress"
        {
            return Err(failure());
        }
        Ok(t["turns"][0].take())
    }
    pub(super) async fn event(&mut self) -> Api<Value> {
        while let Some(frame) = self.0.next().await {
            match frame.map_err(|_| failure())? {
                Message::Text(text) => return serde_json::from_str(&text).map_err(|_| failure()),
                Message::Close(_) => break,
                _ => {}
            }
        }
        Err(failure())
    }
    async fn discover_at(path: &Path, id: &str) -> Api<Live> {
        let mut client = Self::connect(path).await?;
        let thread = client.inspect(id).await?;
        let idle = thread["status"]["type"] == "idle";
        let turns = if idle {
            Vec::new()
        } else {
            client.active_turn(id).await.ok().into_iter().collect()
        };
        Ok(Live {
            transport: Transport::Control(Box::new(client)),
            can_send: idle,
            model: idle,
            snapshot: json!({"thread":thread,"turns":turns}),
        })
    }
    pub(super) async fn discover(id: &str) -> Option<Live> {
        let home = crate::accounts::desktop_home().ok()?;
        let path = home.join("app-server-control/app-server-control.sock");
        timeout(Duration::from_secs(2), Self::discover_at(&path, id))
            .await
            .ok()?
            .ok()
    }
    pub(super) async fn operate(&mut self, id: &str, input: &Value, parts: Value) -> Api<Value> {
        if matches!(input["op"].as_str(), Some("steer" | "interrupt")) {
            let turn = input["turnId"]
                .as_str()
                .filter(|v| !v.is_empty())
                .ok_or_else(failure)?;
            if input["requireAppServer"] != true
                || self.inspect(id).await?["status"]["type"] != "active"
                || self.active_turn(id).await?["id"] != turn
            {
                return Err(err(409, "当前任务已变化，操作已取消"));
            }
            if input["op"] == "interrupt" {
                if input["confirmed"] != true {
                    return Err(err(409, "请先确认停止当前任务"));
                }
                self.request("turn/interrupt", json!({"threadId":id,"turnId":turn}))
                    .await?;
                return Ok(
                    json!({"accepted":true,"via":"appServer","turnId":turn,"delivery":"interruptRequested"}),
                );
            }
            let r = self
                .request(
                    "turn/steer",
                    json!({"threadId":id,"expectedTurnId":turn,
                "clientUserMessageId":Uuid::new_v4().to_string(),"input":parts}),
                )
                .await?;
            if r["turnId"] != turn {
                return Err(failure());
            }
            return Ok(
                json!({"accepted":true,"via":"appServer","turnId":turn,"delivery":"steered"}),
            );
        }
        if input["op"] != "start" || self.inspect(id).await?["status"]["type"] != "idle" {
            return Err(err(409, "任务状态已变化，请在电脑核对"));
        }
        let mut params =
            json!({"threadId":id,"clientUserMessageId":Uuid::new_v4().to_string(),"input":parts});
        if input["model"].is_string() {
            params["model"] = input["model"].clone();
            params["effort"] = input["effort"].clone();
        }
        let r = self.request("turn/start", params).await?;
        if !r["turn"]["id"].is_string() || r["turn"]["status"] == "failed" {
            return Err(failure());
        }
        Ok(json!({"accepted":true,"turnId":r["turn"]["id"],"via":"appServer"}))
    }
}

// Use the owner only if it independently confirms recovery and the same
// terminal turn. After a failed turn the live status may be systemError.
pub(crate) struct Continuation {
    client: Control,
    id: String,
}

impl Continuation {
    pub(crate) async fn prepare(id: &str, turn: &str, workspace: &str) -> Api<Option<Self>> {
        let path = accounts::desktop_home()?.join("app-server-control/app-server-control.sock");
        Self::prepare_at(&path, id, turn, workspace).await
    }

    async fn prepare_at(path: &Path, id: &str, turn: &str, workspace: &str) -> Api<Option<Self>> {
        if !path.exists() {
            return Ok(None);
        }
        timeout(Duration::from_secs(10), async {
            let mut client = match Control::connect(path).await {
                // A stopped daemon may leave its socket node behind. Do not
                // unlink it or treat its presence as an active connection.
                Err(Failure(410, _)) => return Ok(None),
                result => result?,
            };
            if !client.loaded(id).await? {
                return Ok(None);
            }
            let quota = client
                .request(
                    "account/rateLimits/read",
                    json!({"excludeResetCreditDetails":true}),
                )
                .await?;
            if quota["accountId"] != workspace || quota["ordinaryUsageAllowed"] != true {
                return Err(failure());
            }
            let meta = client
                .request("thread/read", json!({"threadId":id,"includeTurns":false}))
                .await?;
            let chat = &meta["thread"];
            if chat["id"] != id
                || chat["archived"] == true
                || chat["canAcceptDirectInput"] == false
                || !matches!(
                    chat["status"]["type"].as_str(),
                    Some("idle" | "systemError")
                )
            {
                return Err(failure());
            }
            let page = client
                .request(
                    "thread/turns/list",
                    json!({"threadId":id,"limit":1,
                "sortDirection":"desc","itemsView":"notLoaded"}),
                )
                .await?;
            let latest = &page["data"][0];
            if latest["id"] != turn
                || latest["status"] != "failed"
                || latest["error"]["codexErrorInfo"] != "usageLimitExceeded"
            {
                return Err(failure());
            }
            Ok(Some(Self {
                client,
                id: id.to_owned(),
            }))
        })
        .await
        .map_err(|_| failure())?
    }

    pub(crate) async fn send(mut self) -> bool {
        let params = json!({"threadId":self.id,"clientUserMessageId":Uuid::new_v4().to_string(),
            "input":[{"type":"text","text":"continue"}]});
        matches!(timeout(Duration::from_secs(8),self.client.request("turn/start",params)).await,
            Ok(Ok(r)) if r["turn"]["id"].is_string() && matches!(r["turn"]["status"].as_str(),Some("inProgress"|"completed")))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[tokio::test]
    async fn stale_socket_does_not_block_ordinary_mode() {
        use std::os::unix::fs::PermissionsExt;
        let tmp = tempfile::tempdir_in("/tmp").unwrap();
        identity::private(tmp.path()).unwrap();
        let path = tmp.path().join("stale.sock");
        drop(tokio::net::UnixListener::bind(&path).unwrap());
        fs::set_permissions(&path, fs::Permissions::from_mode(0o600)).unwrap();
        assert!(
            Continuation::prepare_at(&path, "chat", "previous", "one")
                .await
                .unwrap()
                .is_none()
        );
        assert!(path.exists());
    }

    #[tokio::test]
    async fn continue_checks_live_turn_and_account_before_sending() {
        use std::os::unix::fs::PermissionsExt;
        let tmp = tempfile::tempdir_in("/tmp").unwrap();
        identity::private(tmp.path()).unwrap();
        let path = tmp.path().join("owner.sock");
        let socket = tokio::net::UnixListener::bind(&path).unwrap();
        fs::set_permissions(&path, fs::Permissions::from_mode(0o600)).unwrap();
        let server = tokio::spawn(async move {
            for case in 0..3 {
                let (stream, _) = socket.accept().await.unwrap();
                let mut ws = tokio_tungstenite::accept_async(stream).await.unwrap();
                while let Some(Ok(Message::Text(line))) = ws.next().await {
                    let frame: Value = serde_json::from_str(&line).unwrap();
                    let result = match frame["method"].as_str().unwrap() {
                        "initialize" => json!({}),
                        "initialized" => continue,
                        "thread/loaded/list" => json!({"data":["chat"]}),
                        "account/rateLimits/read" => {
                            json!({"accountId":"one","ordinaryUsageAllowed":true})
                        }
                        "thread/read" => {
                            json!({"thread":{"id":"chat","status":{"type":"systemError"}}})
                        }
                        "thread/turns/list" => json!({"data":[{"id":"first","status":"failed",
                            "error":{"codexErrorInfo":"usageLimitExceeded"}}]}),
                        "turn/start" => {
                            assert_eq!(case, 2);
                            assert_eq!(frame["params"]["threadId"], "chat");
                            assert_eq!(
                                frame["params"]["input"],
                                json!([{"type":"text","text":"continue"}])
                            );
                            json!({"turn":{"id":"second","status":"inProgress"}})
                        }
                        _ => panic!("unexpected method"),
                    };
                    ws.send(Message::Text(
                        json!({"id":frame["id"],"result":result}).to_string().into(),
                    ))
                    .await
                    .unwrap();
                }
            }
        });
        assert!(
            Continuation::prepare_at(&path, "chat", "first", "other")
                .await
                .is_err()
        );
        assert!(
            Continuation::prepare_at(&path, "chat", "stale", "one")
                .await
                .is_err()
        );
        let ready = Continuation::prepare_at(&path, "chat", "first", "one")
            .await
            .unwrap()
            .unwrap();
        assert!(ready.send().await);
        server.await.unwrap();
    }

    #[tokio::test]
    #[ignore = "installed desktop binary, isolated local SSE provider"]
    async fn desktop_control_stream() {
        use axum::response::sse::{Event, Sse};
        use futures_util::stream;
        // This model never completes normally. Only a correct interrupt can
        // make the owner report an interrupted turn.
        async fn replies()
        -> Sse<impl futures_util::Stream<Item = Result<Event, std::convert::Infallible>>> {
            Sse::new(stream::unfold(0usize, |n| async move {
                let data = match n {
                    0 => {
                        json!({"type":"response.created","response":{"id":"r","object":"response","status":"in_progress"}})
                    }
                    1 => {
                        json!({"type":"response.output_item.added","output_index":0,"item":{"type":"message","role":"assistant","id":"m","status":"in_progress","content":[]}})
                    }
                    _ => {
                        tokio::time::sleep(Duration::from_millis(50)).await;
                        json!({"type":"response.output_text.delta","item_id":"m","content_index":0,"output_index":0,"delta":"字"})
                    }
                };
                Some((
                    Ok(Event::default()
                        .event(data["type"].as_str().unwrap())
                        .data(data.to_string())),
                    n + 1,
                ))
            }))
        }
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let address = listener.local_addr().unwrap();
        let provider = tokio::spawn(async move {
            let app = axum::Router::new().route("/v1/responses", axum::routing::post(replies));
            axum::serve(listener, app).await.unwrap();
        });
        let temp = tempfile::tempdir_in("/tmp").unwrap();
        identity::private(temp.path()).unwrap();
        let path = temp.path().join("control.sock");
        let bin = config::account_binary(temp.path()).unwrap();
        fs::write(
            temp.path().join("config.toml"),
            format!(
                r#"
model="fixture"
model_provider="fixture"
[model_providers.fixture]
name="fixture"
base_url="http://{address}/v1"
wire_api="responses"
request_max_retries=0
stream_max_retries=0
"#
            ),
        )
        .unwrap();
        let mut child = accounts::command(&bin, temp.path())
            .env("NO_PROXY", "127.0.0.1,localhost")
            .args([
                "app-server",
                "--listen",
                &format!("unix://{}", path.display()),
            ])
            .stdin(std::process::Stdio::null())
            .stdout(std::process::Stdio::null())
            .stderr(std::process::Stdio::null())
            .kill_on_drop(true)
            .spawn()
            .unwrap();
        timeout(Duration::from_secs(20), async {
            while !path.exists() {
                assert!(child.try_wait().unwrap().is_none());
                tokio::time::sleep(Duration::from_millis(40)).await;
            }
            let mut owner = Control::connect(&path).await.unwrap();
            let created = owner
                .request(
                    "thread/start",
                    json!({"cwd":temp.path(),"sandbox":"read-only","approvalPolicy":"never"}),
                )
                .await
                .unwrap();
            let id = created["thread"]["id"].as_str().unwrap();
            let parts = json!([{"type":"text","text":"fixture"}]);
            let start = owner
                .request("turn/start", json!({"threadId":id,"input":parts}))
                .await
                .unwrap();
            let turn = start["turn"]["id"].as_str().unwrap();
            while owner.event().await.unwrap()["method"] != "item/agentMessage/delta" {}
            let mut feed = Control::discover_at(&path, id).await.unwrap();
            let prefix = feed.subscribe(id, turn).await.unwrap();
            assert!(
                prefix["items"]
                    .as_array()
                    .unwrap()
                    .iter()
                    .any(|item| item["type"] == "agentMessage"
                        && item["text"].as_str().is_some_and(|s| s.starts_with('字')))
            );
            let delta = loop {
                let e = feed.event().await.unwrap();
                if e["method"] == "item/agentMessage/delta" {
                    break e;
                }
            };
            assert_eq!(delta["params"]["turnId"], turn);
            assert_eq!(delta["params"]["delta"], "字");
            let mut control = Control::discover_at(&path, id).await.unwrap();
            let mut req = json!({"op":"steer","turnId":"stale","requireAppServer":true});
            assert!(
                control
                    .operate_control(id, &req, parts.clone())
                    .await
                    .is_err()
            );
            req["turnId"] = json!(turn);
            assert_eq!(
                control
                    .operate_control(id, &req, parts.clone())
                    .await
                    .unwrap()["delivery"],
                "steered"
            );
            req["op"] = json!("interrupt");
            assert!(
                control
                    .operate_control(id, &req, Value::Null)
                    .await
                    .is_err()
            );
            req["confirmed"] = true.into();
            control
                .operate_control(id, &req, Value::Null)
                .await
                .unwrap();
            loop {
                let e = owner.event().await.unwrap();
                if e["method"] == "turn/completed" {
                    assert_eq!(e["params"]["turn"]["id"], turn);
                    assert_eq!(e["params"]["turn"]["status"], "interrupted");
                    break;
                }
            }
            let next = Continuation {
                client: Control::connect(&path).await.unwrap(),
                id: id.to_owned(),
            };
            assert!(next.send().await);
            loop {
                let event = owner.event().await.unwrap();
                if event["method"] == "turn/started" {
                    assert_ne!(event["params"]["turn"]["id"], turn);
                    break;
                }
            }
        })
        .await
        .unwrap();
        provider.abort();
        child.kill().await.unwrap();
    }

    #[tokio::test]
    #[ignore = "requires installed desktop Codex, isolated temporary runtime"]
    async fn desktop_control() {
        let tmp = tempfile::Builder::new()
            .prefix("remote-test-")
            .tempdir_in("/tmp")
            .unwrap();
        identity::private(tmp.path()).unwrap();
        let bin = config::account_binary(tmp.path()).unwrap();
        let dir = tmp.path().join("app-server-control");
        identity::private(&dir).unwrap();
        let path = dir.join("app-server-control.sock");
        let mut child = accounts::command(&bin, tmp.path())
            .args([
                "app-server",
                "--listen",
                &format!("unix://{}", path.display()),
            ])
            .stdin(std::process::Stdio::null())
            .stderr(std::process::Stdio::null())
            .kill_on_drop(true)
            .spawn()
            .unwrap();
        let exercise = async {
            while !path.exists() {
                assert!(child.try_wait().unwrap().is_none());
                tokio::time::sleep(Duration::from_millis(40)).await;
            }
            let mut owner = Control::connect(&path).await.unwrap();
            let created=owner.request("thread/start",json!({
                "ephemeral":true,"cwd":tmp.path(),"sandbox":"read-only","approvalPolicy":"never"
            })).await.unwrap();
            let id = created["thread"]["id"].as_str().unwrap();
            let live = Control::discover_at(&path, id)
                .await
                .expect("second client should confirm a loaded ephemeral thread");
            assert_eq!(live.snapshot["thread"]["id"], id);
            assert_eq!(live.snapshot["thread"]["status"]["type"], "idle");
            assert!(
                Control::discover_at(&path, &Uuid::new_v4().to_string())
                    .await
                    .is_err()
            );
        };
        timeout(Duration::from_secs(18), exercise).await.unwrap();
        // Only this isolated test child is shut down. Give it time to unlink its socket.
        if let Some(pid) = child.id() {
            unsafe {
                libc::kill(pid as i32, libc::SIGTERM);
            }
        }
        timeout(Duration::from_secs(5), child.wait())
            .await
            .unwrap()
            .unwrap();
    }
}

#[tokio::test]
async fn reject_unprotected_socket() {
    use std::os::unix::fs::PermissionsExt;
    use tokio::net::UnixListener;
    let tmp = tempfile::tempdir().unwrap();
    let path = tmp.path().join("test.sock");
    let _server = UnixListener::bind(&path).unwrap();
    fs::set_permissions(&path, fs::Permissions::from_mode(0o666)).unwrap();
    assert!(Control::connect(&path).await.is_err());
}
