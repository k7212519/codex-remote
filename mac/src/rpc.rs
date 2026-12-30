// A read client is never resumed as a writer. Each submitted run has a separate owner.
use crate::*;
use std::process::Stdio;
use tokio::{
    io::{AsyncBufReadExt, AsyncWriteExt, BufReader, Lines},
    process::{Child, ChildStdin, ChildStdout, Command},
};
pub struct Client {
    _process: Child,
    input: ChildStdin,
    output: Lines<BufReader<ChildStdout>>,
    seq: u64,
    pub finished: bool,
}
fn offline() -> Failure {
    err(503, "桌面协议连接中断，请检查电脑状态")
}
impl Client {
    pub async fn connect(binary: &Path) -> Api<Self> {
        Self::spawn(Command::new(binary)).await
    }
    pub async fn isolated(binary: &Path, home: &Path) -> Api<Self> {
        Self::spawn(crate::accounts::command(binary, home)).await
    }
    async fn spawn(mut command: Command) -> Api<Self> {
        let mut child = command
            .args(["app-server", "--listen", "stdio://"])
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .kill_on_drop(true)
            .spawn()
            .map_err(|_| offline())?;
        let mut client = Self {
            input: child.stdin.take().unwrap(),
            output: BufReader::new(child.stdout.take().unwrap()).lines(),
            _process: child,
            seq: 0,
            finished: false,
        };
        client.request("initialize",json!({"clientInfo":{"name":"codex_remote","version":VERSION},"capabilities":{"experimentalApi":true}})).await?;
        client.send(json!({"method":"initialized"})).await?;
        Ok(client)
    }
    async fn send(&mut self, row: Value) -> Api<()> {
        self.input
            .write_all(format!("{row}\n").as_bytes())
            .await
            .map_err(|_| offline())
    }
    pub async fn next(&mut self) -> Api<Value> {
        let line = self
            .output
            .next_line()
            .await
            .map_err(|_| offline())?
            .ok_or_else(offline)?;
        let value: Value = serde_json::from_str(&line).map_err(|_| offline())?;
        if value.get("id").is_some() && value.get("method").is_some() {
            self.send(
                json!({"id":value["id"],"error":{"code":-32601,"message":"Approval unavailable"}}),
            )
            .await?;
        }
        if value["method"] == "turn/completed" {
            self.finished = true
        }
        Ok(value)
    }
    pub async fn request(&mut self, method: &str, params: Value) -> Api<Value> {
        self.exchange(method, params, None)
            .await?
            .ok_or_else(offline)
    }

    // Only an explicit writer conflict permits trying the owner's window.
    // Never translate permission, configuration or protocol errors into one.
    pub async fn resume_if_free(&mut self, id: &str) -> Api<Option<Value>> {
        self.exchange(
            "thread/resume",
            json!({"threadId":id,"excludeTurns":true}),
            Some(id),
        )
        .await
    }

    async fn exchange(
        &mut self,
        method: &str,
        params: Value,
        resume_id: Option<&str>,
    ) -> Api<Option<Value>> {
        self.seq += 1;
        timeout(Duration::from_secs(24), async {
            self.send(json!({"id":self.seq,"method":method,"params":params}))
                .await?;
            loop {
                let mut v = self.next().await?;
                if v["id"] != self.seq || v.get("method").is_some() {
                    continue;
                }
                if v.get("error").is_some() {
                    if let Some(id) = resume_id
                        && v["error"]["code"] == -32600
                        && v["error"]["message"]
                            == format!("thread {id} already has an active writer")
                    {
                        return Ok(None);
                    }
                    return Err(err(409, "桌面拒绝请求，请检查会话归属和状态"));
                }
                return Ok(Some(v["result"].take()));
            }
        })
        .await
        .map_err(|_| err(504, "未收到桌面回执，请核对后再操作"))?
    }
}
#[derive(Default)]
pub struct Reader(Mutex<Option<Client>>);
impl Reader {
    pub async fn reset(&self) {
        self.0.lock().await.take();
    }
    pub async fn read(&self, bin: &Path, method: &str, params: Value) -> Api<Value> {
        if !matches!(
            method,
            "thread/list"
                | "thread/read"
                | "thread/turns/list"
                | "thread/queue/list"
                | "model/list"
                | "skills/list"
                | "project/list"
                | "account/rateLimits/read"
        ) {
            return Err(err(403, "只读连接禁止写入"));
        }
        let mut slot = self.0.lock().await;
        let mut client = match slot.take() {
            Some(c) => c,
            None => Client::connect(bin).await?,
        };
        let r = client.request(method, params).await;
        if r.is_ok() {
            *slot = Some(client)
        }
        r
    }
    pub async fn pages(&self, bin: &Path, method: &str, mut params: Value) -> Api<Vec<Value>> {
        let mut rows = vec![];
        let mut seen = std::collections::HashSet::new();
        loop {
            let mut page = self.read(bin, method, params.clone()).await?;
            let mut data = page["data"].as_array_mut().ok_or_else(offline)?;
            rows.append(&mut data);
            let Some(cursor) = page["nextCursor"].as_str().filter(|c| !c.is_empty()) else {
                break;
            };
            if !seen.insert(cursor.to_owned()) || seen.len() > 1000 {
                return Err(err(409, "目录分页异常"));
            }
            params["cursor"] = json!(cursor);
        }
        Ok(rows)
    }
}
pub fn turns(id: &str, page: &Value) -> Api<Vec<Value>> {
    let check = |v: &Value| v["threadId"].is_null() || v["threadId"] == id;
    if !check(page) {
        return Err(err(409, "聊天历史不匹配"));
    }
    let mut turns = vec![];
    for t in page["data"].as_array().ok_or_else(offline)?.iter().rev() {
        if !check(t) {
            return Err(err(409, "会话不匹配"));
        }
        let mut timeline = vec![];
        let mut users = vec![];
        let mut replies = vec![];
        let mut budget = 24000;
        let mut detail = |value: &Value| {
            let text: String = value
                .as_str()
                .unwrap_or("")
                .chars()
                .take(6000.min(budget))
                .collect();
            budget -= text.chars().count();
            text
        };
        for item in t["items"].as_array().into_iter().flatten() {
            let kind = item["type"].as_str().unwrap_or("");
            let key = &item["id"];
            match kind {
                "userMessage" | "steeringUserMessage" => {
                    let parts = item
                        .get("content")
                        .unwrap_or(&item["input"])
                        .as_array()
                        .map_or(&[][..], Vec::as_slice);
                    let raw = parts
                        .iter()
                        .filter(|p| {
                            matches!(
                                p["type"].as_str(),
                                Some("text" | "input_text" | "inputText")
                            )
                        })
                        .filter_map(|p| p["text"].as_str())
                        .collect::<Vec<_>>()
                        .join("\n");
                    let mut text = raw.as_str();
                    for _ in 0..24 {
                        let v = text.trim_start();
                        let tag = if v.starts_with("<in-app-browser-context ") {
                            "</in-app-browser-context>"
                        } else if v.starts_with("<external_codex_apps_open_page>") {
                            "</external_codex_apps_open_page>"
                        } else if v.starts_with("# Response annotations:") {
                            "</response-annotations>"
                        } else {
                            break;
                        };
                        text = v.split_once(tag).map(|(_, s)| s.trim_start()).unwrap_or("");
                        if let Some(x) = text
                            .trim_start_matches('#')
                            .trim_start()
                            .strip_prefix("My request:")
                        {
                            text = x.trim_start()
                        }
                    }
                    users.push(text.to_string());
                    timeline.push(json!({"id":key,"type":"user","text":text,"files":files::references(text,parts)}))
                }
                "agentMessage" => {
                    let text = item["text"].as_str().unwrap_or("");
                    replies.push(text);
                    timeline.push(json!({"id":key,"type":"message","phase":item["phase"],"text":text,"files":files::references(text,&[])}))
                }
                "commandExecution" | "fileChange" | "mcpToolCall" | "webSearch"
                | "subAgentActivity" | "imageGeneration" | "imageView" => {
                    let title = match kind {
                        "commandExecution" => "执行命令",
                        "fileChange" => "修改文件",
                        "webSearch" => "网页搜索",
                        "imageGeneration" => "生成图片",
                        "imageView" => "查看图片",
                        "subAgentActivity" => "子代理",
                        _ => "调用工具",
                    };
                    let mut row = json!({"type":"tool","id":key,"status":item["status"],"title":title,"toolType":kind});
                    if kind == "commandExecution" {
                        row["input"] = json!(detail(&item["command"]));
                        row["output"] = json!(detail(
                            item.get("aggregatedOutput")
                                .unwrap_or(&item["output"]["text"])
                        ));
                        row["exitCode"] = item["exitCode"].clone();
                        row["truncated"] = json!(item["output"]["truncated"] == true);
                    }
                    timeline.push(row)
                }
                _ => {}
            }
        }
        let ms = |k: &str| t[k].as_i64().and_then(|x| x.checked_mul(1000));
        turns.push(json!({"id":t["id"],"input":users.join("\n"),"agentMessages":replies,"timeline":timeline,"status":t["status"],"startedAtMs":ms("startedAt"),"completedAtMs":ms("completedAt"),"durationMs":t["durationMs"]}))
    }
    Ok(turns)
}
#[cfg(test)]
mod tests {
    use super::*;
    #[tokio::test]
    async fn no_write() {
        assert!(
            Reader::default()
                .read(Path::new(""), "turn/start", json!({}))
                .await
                .is_err()
        );
        assert!(turns("a", &json!({"data":[{"threadId":"b"}]})).is_err())
    }
    #[tokio::test]
    #[ignore = "requires installed desktop Codex"]
    async fn desktop_read() {
        let bin = PathBuf::from(
            config::settings(tempfile::tempdir().unwrap().path()).unwrap()["detectedCodexBinary"]
                .as_str()
                .unwrap(),
        );
        let r = Reader::default();
        let p = r
            .read(
                &bin,
                "thread/list",
                json!({"limit":1,"sourceKinds":[],"modelProviders":[]}),
            )
            .await
            .unwrap();
        if let Some(id) = p["data"][0]["id"].as_str() {
            let t = r
                .read(
                    &bin,
                    "thread/turns/list",
                    json!({"threadId":id,"limit":1,"sortDirection":"desc","itemsView":"full"}),
                )
                .await
                .unwrap();
            turns(id, &t).unwrap();
            if std::env::var_os("CODEX_REMOTE_READ_LIVE").is_some() {
                let live = crate::native::Live::discover(id).await;
                eprintln!("live read confirmed: {}", live.is_some());
            }
        }
    }
}
