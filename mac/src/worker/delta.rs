// Fingerprint the new window before taking the shared session lock. Each
// phone can only apply a patch to the exact window it acknowledged.
use super::*;

pub(super) struct Baseline {
    pub(super) version: u64,
    hashes: HashMap<String, [u8; 32]>,
}
impl Baseline {
    pub fn build(version: u64, turns: &[Value]) -> Self {
        let mut hashes = HashMap::with_capacity(turns.len());
        let mut buf = Vec::new();
        for turn in turns {
            buf.clear();
            serde_json::to_writer(&mut buf, turn).expect("JSON value");
            hashes.insert(string(&turn["id"]).to_owned(), Sha256::digest(&buf).into());
        }
        Self { version, hashes }
    }
    pub fn update(
        self,
        slot: &mut Option<Self>,
        after: &Value,
        turns: &mut Vec<Value>,
    ) -> Option<(u64, Value)> {
        let patch = slot
            .as_ref()
            .filter(|old| after == &old.version.to_string())
            .map(|old| {
                let order = turns.iter().map(|t| t["id"].clone()).collect();
                turns.retain(|t| {
                    let id = string(&t["id"]);
                    old.hashes.get(id) != self.hashes.get(id)
                });
                (old.version, Value::Array(order))
            });
        *slot = Some(self);
        patch
    }
}

#[test]
fn deltas_preserve_order_remove_missing_turns_and_reset_on_version_gap() {
    let mut slot = None;
    let mut turns = vec![json!({"id":"a"}), json!({"id":"b"}), json!({"id":"c"})];
    assert!(
        Baseline::build(1, &turns)
            .update(&mut slot, &Value::Null, &mut turns)
            .is_none()
    );
    let mut turns = vec![json!({"id":"c"}), json!({"id":"a","text":"changed"})];
    let patch = Baseline::build(2, &turns).update(&mut slot, &json!("1"), &mut turns);
    assert_eq!(patch, Some((1, json!(["c", "a"]))));
    assert_eq!(turns, vec![json!({"id":"a","text":"changed"})]);
    assert!(
        Baseline::build(3, &turns)
            .update(&mut slot, &json!("1"), &mut turns)
            .is_none()
    );
    assert_eq!(turns.len(), 1);
}
