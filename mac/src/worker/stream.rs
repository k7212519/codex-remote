// Keep only public assistant text for the selected task on its verified runtime.
// The persisted timeline is still read separately and eventually replaces it.
use super::*;
#[derive(Default)]
pub(super) struct Preview {
    item: String,
    pub text: String,
}
impl Preview {
    pub fn accept(&mut self, frame: &Value, thread: &str, turn: &str) {
        let p = &frame["params"];
        if p["threadId"] != thread || p["turnId"] != turn {
            return;
        }
        match string(&frame["method"]) {
            "item/agentMessage/delta" => {
                let Some(id) = p["itemId"].as_str() else {
                    return;
                };
                if self.item != id {
                    self.item = id.to_owned();
                    self.text.clear();
                }
                if let Some(delta) = p["delta"].as_str() {
                    let mut space = 65536 - self.text.len();
                    for ch in delta.chars() {
                        if ch.len_utf8() > space {
                            break;
                        }
                        self.text.push(ch);
                        space -= ch.len_utf8();
                    }
                }
            }
            "item/completed" if p["item"]["id"] == self.item => {
                self.text.clear();
                self.item.clear();
            }
            _ => {}
        }
    }
}
#[test]
fn stream_is_scoped_to_public_messages_of_the_current_turn() {
    let mut preview = Preview::default();
    let mut frame = json!({"method":"item/agentMessage/delta","params":{"threadId":"chat","turnId":"run","itemId":"item","delta":"你好"}});
    preview.accept(&frame, "other", "run");
    preview.accept(&frame, "chat", "old");
    assert!(preview.text.is_empty());
    preview.accept(&frame, "chat", "run");
    frame["method"] = json!("item/reasoning/textDelta");
    preview.accept(&frame, "chat", "run");
    assert_eq!(preview.text, "你好");
    frame["method"] = json!("item/completed");
    frame["params"]["item"] = json!({"id":"item"});
    preview.accept(&frame, "chat", "run");
    assert!(preview.text.is_empty());
}

// One short-lived subscriber per authenticated phone. Controls use a fresh
// connection, so command responses cannot consume the stream's notifications.
#[derive(Clone)]
pub(super) struct Feed {
    turn: String,
    rx: watch::Receiver<Preview>,
    last_read: Arc<std::sync::Mutex<std::time::Instant>>,
}
impl Feed {
    async fn open(mut live: native::Live, id: String, turn: String) -> Option<Self> {
        let snapshot = live.subscribe(&id, &turn).await.ok()?;
        let mut preview = Preview::default();
        // Resume includes the in-flight prefix, even when turns/list omits it.
        if let Some(last) = items(&snapshot["items"]).last()
            && last["type"] == "agentMessage"
            && last["text"].is_string()
        {
            preview.accept(
                &json!({"method":"item/agentMessage/delta","params":{
                  "threadId":id,"turnId":turn,"itemId":last["id"],"delta":last["text"]
                }}),
                &id,
                &turn,
            );
        }
        let (tx, rx) = watch::channel(preview);
        let last_read = Arc::new(std::sync::Mutex::new(std::time::Instant::now()));
        let feed = Feed {
            turn: turn.clone(),
            rx,
            last_read: last_read.clone(),
        };
        tokio::spawn(async move {
            let mut check = tokio::time::interval(Duration::from_secs(5));
            loop {
                tokio::select! {
                    _=tx.closed()=>break,
                    _=check.tick()=>{
                        if !last_read.lock().is_ok_and(|t|t.elapsed()<Duration::from_secs(12)){break}
                    }
                    frame=live.event()=>{
                        let Ok(frame)=frame else{break};
                        let params=&frame["params"];
                        if params["threadId"]!=id {continue}
                        match string(&frame["method"]) {
                            "turn/completed"|"turn/started"|"thread/closed"=>break,
                            "item/agentMessage/delta"|"item/completed" if params["turnId"]==turn=>{
                                tx.send_if_modified(|preview|{
                                    let before=(preview.item.clone(),preview.text.len());
                                    preview.accept(&frame,&id,&turn);
                                    before.0!=preview.item || before.1!=preview.text.len()
                                });
                            }
                            _=>{}
                        }
                    }
                }
            }
        });
        Some(feed)
    }
    pub(super) fn text(&mut self) -> String {
        if let Ok(mut seen) = self.last_read.lock() {
            *seen = std::time::Instant::now()
        }
        self.rx.borrow_and_update().text.clone()
    }
}
impl Worker {
    pub(super) async fn attach_feed(
        &self,
        session: &str,
        id: &str,
        turn: &str,
        live: native::Live,
    ) -> Option<Feed> {
        let previous = {
            let sessions = self.sessions.lock().await;
            let cur = sessions.get(session)?;
            if cur.selected != id {
                return None;
            }
            cur.feed.clone()
        };
        if let Some(feed) = previous
            && feed.turn == turn
            && feed.rx.has_changed().is_ok()
        {
            return Some(feed);
        }
        Feed::open(live, id.to_owned(), turn.to_owned()).await
    }
    pub async fn streaming(&self, session: &str) -> bool {
        self.sessions
            .lock()
            .await
            .get(session)
            .is_some_and(|s| s.feed.is_some())
    }
    pub async fn stream_update(&self, session: &str, after: &str, version: u64) -> Option<Value> {
        let (revision, selected, mut listener) = {
            let sessions = self.sessions.lock().await;
            let s = sessions.get(session)?;
            if s.route != Route::AppServer || s.baseline.as_ref()?.version.to_string() != after {
                return None;
            }
            (s.revision, s.selected.clone(), s.feed.as_ref()?.rx.clone())
        };
        listener.changed().await.ok()?;
        // Coalesce bursts while retaining every UTF-8 fragment in the preview.
        tokio::time::sleep(Duration::from_millis(35)).await;
        let mut sessions = self.sessions.lock().await;
        let s = sessions.get_mut(session)?;
        let baseline = s.baseline.as_mut()?;
        let feed = s.feed.as_mut()?;
        if s.revision != revision
            || s.selected != selected
            || s.route != Route::AppServer
            || !listener.same_channel(&feed.rx)
            || feed.rx.has_changed().is_err()
            || baseline.version.to_string() != after
            || s.checked?.elapsed() >= Duration::from_secs(2)
        {
            return None;
        }
        let base = std::mem::replace(&mut baseline.version, version);
        let text = feed.text();
        Some(json!({"sync":"stream","baseVersion":base,"threads":[{
            "id":selected,"activeTurnId":feed.turn,"streamReply":text
        }]}))
    }
}
