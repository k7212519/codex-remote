mod control;
use crate::*;
pub(crate) use control::Continuation;
use std::os::unix::fs::{FileTypeExt, MetadataExt};
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    net::UnixStream,
};
use uuid::Uuid;
fn private(p: &Path, socket: bool) -> bool {
    p.symlink_metadata().is_ok_and(|m| {
        m.uid() == unsafe { libc::getuid() }
            && m.mode() & 0o077 == 0
            && if socket {
                m.file_type().is_socket()
            } else {
                m.is_dir()
            }
    })
}
fn failure() -> Failure {
    err(503, "桌面通信未确认，请刷新核对，勿重复发送")
}
enum Transport {
    Tools(UnixStream),
    Control(Box<control::Control>),
}
pub struct Live {
    transport: Transport,
    pub can_send: bool,
    pub model: bool,
    pub snapshot: Value,
}
impl Live {
    pub fn control(&self) -> bool {
        matches!(self.transport, Transport::Control(_))
    }
    pub async fn subscribe(&mut self, id: &str, turn: &str) -> Api<Value> {
        let Transport::Control(client) = &mut self.transport else {
            return Err(failure());
        };
        timeout(Duration::from_secs(3), client.subscribe(id, turn))
            .await
            .map_err(|_| failure())?
    }
    pub async fn event(&mut self) -> Api<Value> {
        let Transport::Control(client) = &mut self.transport else {
            return Err(failure());
        };
        client.event().await
    }
    pub async fn operate_control(&mut self, id: &str, input: &Value, parts: Value) -> Api<Value> {
        let Transport::Control(client) = &mut self.transport else {
            return Err(failure());
        };
        timeout(Duration::from_secs(25), client.operate(id, input, parts))
            .await
            .map_err(|_| failure())?
    }
    async fn rpc(&mut self, method: &str, params: Value) -> Api<Value> {
        let Transport::Tools(stream) = &mut self.transport else {
            return Err(failure());
        };
        let id = Uuid::new_v4();
        let bytes = json!({"jsonrpc":"2.0","id":id.to_string(),"method":method,"params":params})
            .to_string();
        timeout(Duration::from_secs(25), async {
            stream
                .write_u32_le(bytes.len() as u32)
                .await
                .map_err(|_| failure())?;
            stream
                .write_all(bytes.as_bytes())
                .await
                .map_err(|_| failure())?;
            loop {
                let n = stream.read_u32_le().await.map_err(|_| failure())?;
                if n > 32 * 1024 * 1024 {
                    return Err(failure());
                }
                let mut buf = vec![0; n as usize];
                stream.read_exact(&mut buf).await.map_err(|_| failure())?;
                let mut reply: Value = serde_json::from_slice(&buf).map_err(|_| failure())?;
                if reply["id"] == id.to_string() {
                    return reply.get_mut("result").map(Value::take).ok_or_else(failure);
                }
            }
        })
        .await
        .map_err(|_| failure())?
    }
    async fn tool(&mut self, id: &str, tool: &str, args: Value) -> Api<Value> {
        let turn = self.snapshot["turns"][0]["id"]
            .as_str()
            .map(String::from)
            .unwrap_or_else(|| format!("codex-remote:{}", Uuid::new_v4()));
        let r=self.rpc("tools/call",json!({"namespace":"codex_app","tool":tool,"arguments":args,"hostId":"local","callerSource":"codex","threadId":id,"turnId":turn,"callId":Uuid::new_v4().to_string()})).await?;
        if r["success"] != true {
            return Err(failure());
        }
        let s = r["contentItems"]
            .as_array()
            .ok_or_else(failure)?
            .iter()
            .filter_map(|v| v["text"].as_str())
            .collect::<Vec<_>>()
            .join("\n");
        serde_json::from_str(&s).map_err(|_| failure())
    }
    pub async fn shared(id: &str) -> bool {
        control::Control::discover(id).await.is_some()
    }
    pub async fn discover(id: &str) -> Option<Self> {
        #[cfg(test)]
        if id == "test" || id == "chat" {
            return None;
        }
        if let Some(live) = control::Control::discover(id).await {
            return Some(live);
        }
        Self::desktop_tools(id).await
    }
    pub(crate) async fn desktop_tools(id: &str) -> Option<Self> {
        timeout(Duration::from_secs(2), Self::tools(id))
            .await
            .ok()
            .flatten()
    }
    async fn tools(id: &str) -> Option<Self> {
        let mut paths = vec![];
        for dir in fs::read_dir("/tmp").ok()?.flatten() {
            if !dir
                .file_name()
                .to_string_lossy()
                .starts_with("codex-app-tools-")
                || !private(&dir.path(), false)
            {
                continue;
            }
            for entry in fs::read_dir(dir.path()).into_iter().flatten().flatten() {
                let path = entry.path();
                if path.extension().is_some_and(|e| e == "sock") && private(&path, true) {
                    if let Ok(meta) = entry.metadata() {
                        paths.push((meta.mtime(), path))
                    }
                }
            }
        }
        paths.sort_by(|a, b| b.0.cmp(&a.0));
        for (_, path) in paths {
            let Ok(stream) = UnixStream::connect(path).await else {
                continue;
            };
            let mut live = Self {
                transport: Transport::Tools(stream),
                can_send: false,
                model: false,
                snapshot: Value::Null,
            };
            let Ok(tools) = live
                .rpc("tools/list", json!({"threadStartKind":"all"}))
                .await
            else {
                continue;
            };
            let Some(tools) = tools["tools"].as_array() else {
                continue;
            };
            let find = |name: &str| {
                tools
                    .iter()
                    .find(|v| v["namespace"] == "codex_app" && v["name"] == name)
            };
            if find("read_thread").is_none() {
                continue;
            }
            if let Some(t) = find("send_message_to_thread") {
                live.can_send = true;
                let fields = &t["inputSchema"]["properties"];
                live.model =
                    fields["model"]["type"] == "string" && fields["thinking"]["type"] == "string"
            }
            let Ok(v)=live.tool(id,"read_thread",json!({"threadId":id,"hostId":"local","includeTurns":true,"turnLimit":1,"itemLimit":100,"includeOutputs":true,"maxOutputCharsPerItem":20000})).await else{continue};
            if v["thread"]["id"] == id
                && v["thread"]["kind"] == "codex"
                && v["thread"]["hostId"] == "local"
            {
                live.snapshot = v;
                return Some(live);
            }
        }
        None
    }
    pub async fn send(&mut self, id: &str, text: &str, input: &Value) -> Api<Value> {
        if !self.can_send || text.chars().count() > 16000 {
            return Err(err(409, "当前无法发送，请检查消息长度和桌面状态"));
        }
        let mut args = json!({"threadId":id,"hostId":"local","prompt":text});
        if input["model"].is_string() || input["effort"].is_string() {
            if !self.model || self.snapshot["thread"]["status"]["type"] == "active" {
                return Err(err(409, "当前不能切换模型"));
            }
            args["model"] = input["model"].clone();
            args["thinking"] = input["effort"].clone();
        }
        let result = self.tool(id, "send_message_to_thread", args).await?;
        if result["threadId"] != id {
            return Err(failure());
        }
        Ok(json!({"accepted":true}))
    }
}
// The helper holds the same AX session across preflight and dispatch.
// Closing stdin instead of confirming releases it without editing anything.
pub(crate) struct WindowContinuation {
    child: Option<tokio::process::Child>,
    lines: tokio::io::Lines<tokio::io::BufReader<tokio::process::ChildStdout>>,
}
impl WindowContinuation {
    pub(crate) async fn prepare(request: Value) -> Api<(Self, Value)> {
        use std::process::Stdio;
        use tokio::io::{AsyncBufReadExt, BufReader};
        let mut child = tokio::process::Command::new("mac/window-bridge")
            .arg("--auto-continue")
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .kill_on_drop(true)
            .spawn()
            .map_err(|_| failure())?;
        let lines = BufReader::new(child.stdout.take().ok_or_else(failure)?).lines();
        let mut bridge = Self {
            child: Some(child),
            lines,
        };
        let frame = bridge.exchange(&request).await?;
        Ok((bridge, frame))
    }
    async fn exchange(&mut self, request: &Value) -> Api<Value> {
        timeout(Duration::from_secs(9), async {
            self.child
                .as_mut()
                .ok_or_else(failure)?
                .stdin
                .as_mut()
                .ok_or_else(failure)?
                .write_all(format!("{request}\n").as_bytes())
                .await
                .map_err(|_| failure())?;
            let line = self
                .lines
                .next_line()
                .await
                .map_err(|_| failure())?
                .ok_or_else(failure)?;
            serde_json::from_str(&line).map_err(|_| failure())
        })
        .await
        .map_err(|_| failure())?
    }
    // None means the helper explicitly stopped before pressing Send. A
    // broken pipe or missing receipt can follow a press and is never retried.
    pub(crate) async fn send(mut self) -> Option<bool> {
        let Ok(reply) = self.exchange(&json!({"message":"continue"})).await else {
            return Some(false);
        };
        match reply["state"].as_str() {
            Some("sent") => Some(true),
            Some(
                "away" | "mismatch" | "occupied" | "userActive" | "permission" | "changed"
                | "editFailed",
            ) => None,
            _ => Some(false),
        }
    }
}
impl Drop for WindowContinuation {
    fn drop(&mut self) {
        // Allow the helper to restore the previous chat on cancellation.
        if let Some(mut child) = self.child.take() {
            child.stdin.take();
            tokio::spawn(async move {
                let _ = timeout(Duration::from_secs(3), child.wait()).await;
            });
        }
    }
}

pub async fn window(request: Value) -> Api<Value> {
    let raw = helper("mac/window-bridge", &[], request).await?;
    serde_json::from_slice(&raw).map_err(|_| failure())
}
async fn helper(file: &str, args: &[&str], request: Value) -> Api<Vec<u8>> {
    use std::process::Stdio;
    let mut child = tokio::process::Command::new(file)
        .args(args)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .kill_on_drop(true)
        .spawn()
        .map_err(|_| failure())?;
    child
        .stdin
        .take()
        .unwrap()
        .write_all(format!("{request}\n").as_bytes())
        .await
        .map_err(|_| failure())?;
    let o = timeout(Duration::from_secs(10), child.wait_with_output())
        .await
        .ok()
        .and_then(Result::ok)
        .ok_or_else(failure)?;
    Ok(o.stdout)
}

// Only attach controls to an active turn confirmed by the live desktop.
pub fn pending(snapshot: &Value) -> Vec<Value> {
    let t = &snapshot["turns"][0];
    if !t["id"].is_string()
        || snapshot["thread"]["status"]["type"] != "active"
        || t["status"] != "inProgress"
    {
        return vec![];
    }
    let mut requests = vec![];
    let mut answered = std::collections::HashSet::new();
    for item in t["items"].as_array().into_iter().flatten().rev() {
        if item["threadId"].is_string() && item["threadId"] != snapshot["thread"]["id"]
            || item["turnId"].is_string() && item["turnId"] != t["id"]
        {
            continue;
        }
        if item["type"] == "userMessage"
            && (item["status"].is_null()
                || item["status"] == "accepted"
                || item["status"] == "completed")
        {
            for p in item["content"].as_array().into_iter().flatten() {
                let Some(s) = p["text"]
                    .as_str()
                    .and_then(|v| v.trim().strip_prefix("<send_user_message_question_reply>"))
                    .and_then(|v| v.strip_suffix("</send_user_message_question_reply>"))
                else {
                    continue;
                };
                if let Ok(rows) = serde_json::from_str::<Vec<Value>>(s) {
                    for r in rows {
                        if r["answer"].is_string() {
                            answered.insert(r["questionItemId"].to_string());
                        }
                    }
                }
            }
        }
        if item["type"] != "agentMessage" || !item["id"].is_string() {
            continue;
        }
        let mut fields = vec![];
        for (i, q) in item["questions"]
            .as_array()
            .into_iter()
            .flatten()
            .enumerate()
        {
            let id = json!(["request_user_input_async", item["id"], i]).to_string();
            if !q["title"].is_string() || answered.contains(&json!(id).to_string()) {
                continue;
            }
            let options = q["options"]
                .as_array()
                .into_iter()
                .flatten()
                .filter_map(|o| {
                    let name = o.as_str().or_else(|| o["label"].as_str())?;
                    Some(
                        json!({"label":name,"description":o["description"].as_str().unwrap_or("")}),
                    )
                })
                .collect::<Vec<_>>();
            fields.push(json!({"id":id,"title":q["title"],"isOther":q["isOther"].as_bool().unwrap_or(true),"isSecret":q["isSecret"]==true,"options":options,"placeholder":q["placeholder"].as_str()}));
        }
        if !fields.is_empty() {
            requests.push(json!({"id":item["id"],"turnId":t["id"],"kind":"async","readOnly":fields.iter().any(|q|q["isSecret"]==true),"questions":fields}))
        }
    }
    requests.reverse();
    requests
}
pub fn answer(snapshot: &Value, input: &Value) -> Api<String> {
    let invalid = || err(409, "提问已变化，或答案不完整，请刷新");
    let r = pending(snapshot)
        .into_iter()
        .find(|r| {
            r["turnId"] == input["turnId"] && r["id"] == input["requestId"] && r["readOnly"] != true
        })
        .ok_or_else(invalid)?;
    let mut rows = vec![];
    for q in r["questions"].as_array().unwrap() {
        let key = q["id"].as_str().unwrap();
        let value = input["answers"][key]["answers"][0]
            .as_str()
            .filter(|s| !s.trim().is_empty())
            .ok_or_else(invalid)?;
        if q["isOther"] != true
            && !q["options"]
                .as_array()
                .unwrap()
                .iter()
                .any(|o| o["label"] == value)
        {
            return Err(invalid());
        }
        rows.push(json!({"questionItemId":key,"question":q["title"],"answer":value}))
    }
    Ok(format!(
        "<send_user_message_question_reply>\n{}\n</send_user_message_question_reply>",
        json!(rows)
    ))
}
#[test]
fn question_lifecycle() {
    let mut v = json!({"thread":{"status":{"type":"active"}},"turns":[{"id":"turn","status":"inProgress","items":[{"id":"q","type":"agentMessage","questions":[{"title":"选择","options":["A"],"isOther":false}]}]}]});
    let key = pending(&v)[0]["questions"][0]["id"]
        .as_str()
        .unwrap()
        .to_owned();
    let cmd = json!({"requestId":"q","turnId":"turn","answers":{key:{"answers":["A"]}}});
    let reply = answer(&v, &cmd).unwrap();
    v["turns"][0]["items"]
        .as_array_mut()
        .unwrap()
        .push(json!({"type":"userMessage","content":[{"type":"text","text":reply}]}));
    assert!(answer(&v, &cmd).is_err());
}

pub async fn form(id: &str, title: &str, snapshot: &Value, input: &Value) -> Api<bool> {
    let Some(request) = pending(snapshot)
        .into_iter()
        .find(|r| r["id"] == input["requestId"] && r["turnId"] == input["turnId"])
    else {
        return Err(failure());
    };
    let qs = request["questions"].as_array().unwrap();
    if title.trim().is_empty()
        || qs.len() != 1
        || request["readOnly"] == true
        || !request["id"]
            .as_str()
            .is_some_and(|v| v.starts_with("call_"))
    {
        return Ok(false);
    }
    let q = &qs[0];
    let options = q["options"]
        .as_array()
        .unwrap()
        .iter()
        .map(|v| &v["label"])
        .collect::<Vec<_>>();
    let payload = json!({"thread":id,"title":title,"item":request["id"],"questions":[{"title":q["title"],"options":options}],"answer":input["answers"][q["id"].as_str().unwrap()]["answers"][0]});
    let output = helper("mac/form-bridge", &["--submit"], payload).await?;
    match std::str::from_utf8(&output).unwrap_or("").trim() {
        "submitted" => Ok(true),
        "unavailable" | "invalid" | "hidden" | "no-match" | "changed-window" => Ok(false),
        _ => Err(err(409, "请在电脑上核对回答，避免重复操作")),
    }
}

pub async fn activity(title: &str, turn: &mut Value) {
    let Some(rows) = turn["timeline"].as_array_mut() else {
        return;
    };
    if title.is_empty() || !rows.iter().any(|r| r["type"] == "tool") {
        return;
    }
    let mut anchors = vec![];
    let mut indices = vec![];
    for (i, r) in rows.iter().enumerate().rev() {
        if let Some(text) = r["text"]
            .as_str()
            .map(str::trim)
            .filter(|s| (8..=800).contains(&s.len()) && !s.contains(['<', '>', '\n', '\r']))
        {
            if rows
                .iter()
                .filter(|r| r["text"].as_str().map(str::trim) == Some(text))
                .count()
                == 1
            {
                anchors.push(text.to_owned());
                indices.push(i);
            }
            if anchors.len() == 40 {
                break;
            }
        }
    }
    if anchors.is_empty() {
        return;
    }
    let Ok(out) = helper(
        "mac/activity-bridge",
        &[],
        json!({"title":title,"anchors":anchors}),
    )
    .await
    else {
        return;
    };
    let Ok(markers) = serde_json::from_slice::<Vec<Value>>(&out) else {
        return;
    };
    let mut from = None;
    for m in markers {
        if let Some(i) = m["anchor"].as_u64() {
            from = indices.get(i as usize).copied();
            continue;
        }
        if let (Some(i), Some(label)) = (
            from.take(),
            m["label"]
                .as_str()
                .filter(|l| l.len() <= 480 && !l.chars().any(char::is_control)),
        ) {
            if let Some(next) = rows.get_mut(i + 1).filter(|v| v["type"] == "tool") {
                next["activityLabel"] = json!(label)
            }
        }
    }
}
