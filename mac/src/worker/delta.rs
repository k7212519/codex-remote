// Fingerprint the new window before taking the shared session lock. Each
// phone can only apply a patch to the exact window it acknowledged.
use super::*;

pub(super) struct Baseline {
    pub(super) version: u64,
    snapshot: Option<[u8; 32]>,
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
        Self {
            version,
            hashes,
            snapshot: None,
        }
    }
    // Include order and every non-history field, especially control permissions,
    // unanswered requests and queue state. Never retain a second transcript.
    pub fn track(&mut self, metadata: &Value, turns: &[Value]) {
        let mut digest = Sha256::new();
        serde_json::to_writer(&mut digest, metadata).expect("JSON value");
        for turn in turns {
            digest.update(self.hashes[string(&turn["id"])]);
        }
        if self.hashes.len() == turns.len() {
            self.snapshot = Some(digest.finalize().into());
        }
    }
    pub fn unchanged(&self, old: Option<&Self>, after: &Value) -> bool {
        self.snapshot.is_some()
            && old.is_some_and(|base| {
                after == &base.version.to_string() && base.snapshot == self.snapshot
            })
    }
    pub fn advance_partial(&mut self, version: u64) -> u64 {
        // A fast stream/window update changes the visible metadata independently.
        self.snapshot = None;
        std::mem::replace(&mut self.version, version)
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

#[test]
fn heartbeat_requires_identical_state_and_acknowledged_version() {
    let rows = vec![json!({"id":"a"}), json!({"id":"b"})];
    let build = |meta: Value, turns: &[Value]| {
        let mut base = Baseline::build(3, turns);
        base.track(&meta, turns);
        base
    };
    let mut old = build(json!({"ready":true}), &rows);
    let new = build(json!({"ready":true}), &rows);
    assert!(new.unchanged(Some(&old), &json!("3")));
    assert!(!new.unchanged(Some(&old), &json!("2")));
    assert!(!build(json!({"ready":false}), &rows).unchanged(Some(&old), &json!("3")));
    assert!(
        !build(json!({"ready":true}), &[rows[1].clone(), rows[0].clone()])
            .unchanged(Some(&old), &json!("3"))
    );
    assert!(
        !build(
            json!({"ready":true}),
            &[json!({"id":"a","text":"new"}), rows[1].clone()]
        )
        .unchanged(Some(&old), &json!("3"))
    );
    assert_eq!(old.advance_partial(4), 3);
    assert!(!new.unchanged(Some(&old), &json!("4")));
}
