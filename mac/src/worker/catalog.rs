// Keep the rows and their authorization index in one immutable snapshot.
use super::*;
use std::time::{Duration, Instant};

pub(super) struct Catalog {
    pub rows: Vec<Value>,
    pub ids: HashSet<String>,
    expires: Instant,
}

impl Catalog {
    fn build(worker: &Worker, threads: Vec<Value>, projects: &[Value]) -> Self {
        let mut by_id = HashMap::new();
        let mut by_root = HashMap::new();
        for p in projects {
            if let Some(id) = p["id"].as_str() {
                by_id.entry(id).or_insert(p);
            }
            for root in items(&p["roots"]) {
                if let Some(path) = root["path"].as_str() {
                    by_root.entry(path).or_insert(p);
                }
            }
        }
        let mut ids = HashSet::new();
        let mut rows = Vec::new();
        for t in threads {
            let id = string(&t["id"]);
            if !worker.allowed(id)
                || t["archived"] == true
                || t["ephemeral"] == true
                || !ids.insert(id.to_owned())
            {
                continue;
            }
            let project = t["projectId"]
                .as_str()
                .and_then(|k| by_id.get(k))
                .or_else(|| t["cwd"].as_str().and_then(|k| by_root.get(k)));
            // Section UUIDs are opaque and vary between installations.
            let section = &t["section"];
            let pinned = t["pinned"] == true
                || section["appearance"]["icon"] == "pin"
                || matches!(string(&section["name"]).trim(), "置顶" | "置頂")
                || string(&section["name"])
                    .trim()
                    .eq_ignore_ascii_case("pinned");
            let (group, name) = if pinned {
                ("pinned".to_owned(), "置顶")
            } else if let Some(p) = project {
                (format!("project:{}", string(&p["id"])), string(&p["name"]))
            } else {
                ("chats".to_owned(), "其他会话")
            };
            let title = t["name"]
                .as_str()
                .filter(|s| !s.is_empty())
                .map(String::from)
                .unwrap_or_else(|| {
                    t["preview"]
                        .as_str()
                        .unwrap_or("未命名聊天")
                        .chars()
                        .take(70)
                        .collect()
                });
            rows.push(json!({"id":id,"name":title,"updatedAt":t["updatedAt"],"groupId":group,"groupName":name,"pinned":pinned}));
        }
        rows.sort_by_key(|v| v["pinned"] != true);
        Self {
            rows,
            ids,
            expires: Instant::now() + Duration::from_secs(10),
        }
    }
}
impl Worker {
    pub(super) async fn catalog(&self) -> Api<Arc<Catalog>> {
        let mut slot = self.rows.lock().await;
        if let Some(snapshot) = slot.as_ref().filter(|v| v.expires > Instant::now()) {
            return Ok(snapshot.clone());
        }
        let mut params = json!({"limit":100,"sortKey":"updated_at","sourceKinds":[],"modelProviders":[],"useStateDbOnly":true});
        if self.config["allowSelectedChats"] != true {
            params["includedThreadIds"] = items(&self.config["threads"])
                .iter()
                .map(|v| v["id"].clone())
                .collect();
        }
        let raw = self.reader.pages(&self.bin, "thread/list", params).await?;
        let projects = self
            .reader
            .pages(
                &self.bin,
                "project/list",
                json!({"limit":100,"sortKey":"position"}),
            )
            .await
            .unwrap_or_default();
        let snapshot = Arc::new(Catalog::build(self, raw, &projects));
        *slot = Some(snapshot.clone());
        Ok(snapshot)
    }
}
#[test]
fn filters_even_when_server_ignores_scope() {
    let w = Worker::new(
        &json!({"allowSelectedChats":false,"threads":[{"id":"a"},{"id":"b"},{"id":"c"}]}),
    );
    let c = Catalog::build(
        &w,
        vec![
            json!({"id":"hidden"}),
            json!({"id":"c","archived":true}),
            json!({"id":"a","cwd":"shared","projectId":"p2"}),
            json!({"id":"a"}),
            json!({"id":"b","section":{"name":"Pinned"}}),
        ],
        &[
            json!({"id":"p1","roots":[{"path":"shared"}]}),
            json!({"id":"p2"}),
        ],
    );
    assert_eq!(c.rows.len(), 2);
    assert_eq!(c.rows[0]["id"], "b");
    assert_eq!(c.rows[1]["groupId"], "project:p2");
    assert!(!c.ids.contains("hidden"));
}
