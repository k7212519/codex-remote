use super::*;
use base64::{Engine, engine::general_purpose::URL_SAFE_NO_PAD};
use chrono::{Local, TimeZone};
use std::os::unix::fs::PermissionsExt;

fn auth(user: &str, team: &str) -> Value {
    let claims = json!({"sub":user,"email":format!("{user}@example.test"),
        "https://api.openai.com/auth":{"chatgpt_account_id":team,"chatgpt_plan_type":"plus"}});
    let payload = URL_SAFE_NO_PAD.encode(claims.to_string());
    json!({"auth_mode":"chatgpt","OPENAI_API_KEY":null,"tokens":{
        "id_token":format!("e30.{payload}.signature"),"account_id":team,
        "access_token":"sensitive-token","refresh_token":"secret-refresh","extra":"preserved"}})
}

#[test]
fn switch_back_redaction_and_permissions() {
    let tmp = tempfile::tempdir().unwrap();
    let home = tmp.path().join("home");
    let mut v = Vault::load(tmp.path()).unwrap();
    let a = auth("alice", "workspace");
    let b = auth("bob", "workspace");
    let ka = profile(&a).unwrap().id;
    let kb = profile(&b).unwrap().id;
    assert_ne!(ka, kb);
    assert_ne!(ka, profile(&auth("alice", "other")).unwrap().id);
    write_auth(&home, &a).unwrap();
    v.save_login(b.clone(), false).unwrap();
    assert_eq!(current(&home).unwrap(), Some(a.clone()));
    v.activate(&home, &kb, Some(a.clone())).unwrap();
    assert_eq!(current(&home).unwrap(), Some(b.clone()));
    let view = v.summary(&home, &State::default()).unwrap().to_string();
    for secret in [
        "secret-refresh",
        "sensitive-token",
        "signature",
        "preserved",
    ] {
        assert!(!view.contains(secret))
    }
    let mut v = Vault::load(tmp.path()).unwrap();
    let mut latest = b.clone();
    latest["tokens"]["refresh_token"] = json!("rotated");
    write_auth(&home, &latest).unwrap();
    assert!(v.activate(&home, &ka, Some(b)).is_err());
    assert_eq!(current(&home).unwrap(), Some(latest.clone()));
    v.activate(&home, &ka, Some(latest.clone())).unwrap();
    assert_eq!(current(&home).unwrap(), Some(a));
    assert_eq!(
        Vault::load(tmp.path()).unwrap().credential(&kb).unwrap(),
        latest
    );
    v.remove(&ka).unwrap();
    v.remove(&kb).unwrap();
    for file in [
        home.join("auth.json"),
        tmp.path().join("secrets/codex-accounts.local.json"),
    ] {
        assert_eq!(
            fs::metadata(file).unwrap().permissions().mode() & 0o777,
            0o600
        );
    }
}
#[test]
fn reject_other_stores_and_malformed_credentials() {
    let tmp = tempfile::tempdir().unwrap();
    let h = tmp.path();
    let a = auth("test", "team");
    write_auth(h, &a).unwrap();
    for config in [
        "cli_auth_credentials_store = 'keyring'",
        "cli_auth_credentials_store = 'auto'",
        "forced_login_method = 'api'",
        "bad key",
    ] {
        fs::write(h.join("config.toml"), config).unwrap();
        assert!(current(h).is_err());
    }
    fs::write(
        h.join("config.toml"),
        "forced_chatgpt_workspace_id = 'other'",
    )
    .unwrap();
    assert!(write_auth(h, &a).is_err());
    assert!(profile(&json!({"auth_mode":"apikey","OPENAI_API_KEY":"secret"})).is_err());
    assert!(profile(&Value::Null).is_err());
    let mut bad = a;
    bad["tokens"]["account_id"] = json!("other");
    assert!(profile(&bad).is_err());
}
#[test]
fn schedules_are_strictly_future() {
    let t = Local.with_ymd_and_hms(2026, 12, 27, 8, 0, 0).unwrap();
    let daily = Schedule::Daily {
        time: "08:00".into(),
    };
    let weekly = Schedule::Weekly {
        time: "08:00".into(),
        day: 0,
    };
    assert_eq!(
        daily.next(t).unwrap(),
        (t + chrono::Days::new(1)).timestamp()
    );
    assert_eq!(
        weekly.next(t).unwrap(),
        (t + chrono::Days::new(7)).timestamp()
    );
    assert_eq!(
        Schedule::Interval { hours: 5 }.next(t).unwrap(),
        t.timestamp() + 18000
    );
    assert!(Schedule::Interval { hours: 0 }.next(t).is_err());
    assert!(
        Schedule::Weekly {
            time: "09:00".into(),
            day: 7
        }
        .next(t)
        .is_err()
    );
    assert!(
        Schedule::Daily {
            time: "25:99".into()
        }
        .next(t)
        .is_err()
    );
}

#[tokio::test]
#[ignore = "isolated login start/cancel requires installed desktop Codex and a free callback port"]
async fn desktop_login() {
    let tmp = tempfile::tempdir().unwrap();
    let bin = config::account_binary(tmp.path()).unwrap();
    let (mut client, id, _) = login_start(&bin, tmp.path()).await.unwrap();
    let reply = client
        .request("account/login/cancel", json!({"loginId":id}))
        .await
        .unwrap();
    assert_eq!(reply["status"], "canceled");
    assert!(current(tmp.path()).unwrap().is_none());
}

#[test]
fn legacy_credentials_migrate_without_exposing_or_losing_the_schedule() {
    let tmp = tempfile::tempdir().unwrap();
    let path = tmp.path().join("secrets/codex-accounts.local.json");
    identity::private(path.parent().unwrap()).unwrap();
    let login = auth("fixture", "test");
    let id = profile(&login).unwrap().id;
    let legacy = json!({id.clone():{"auth":login,"pending":true,"schedule":{"kind":"interval","hours":8},"next":123}});
    identity::save(&path, legacy.to_string().as_bytes()).unwrap();
    let mut vault = Vault::load(tmp.path()).unwrap();
    let index = fs::read_to_string(&path).unwrap();
    assert!(
        !index.contains("auth")
            && !index.contains("sensitive-token")
            && !index.contains("secret-refresh")
    );
    assert_eq!(vault.credential(&id).unwrap(), login);
    assert!(vault.entries[&id].pending);
    assert_eq!(vault.entries[&id].next, Some(123));
    let keys = keychain::Keychain::new(tmp.path()).unwrap();
    vault.remove(&id).unwrap();
    assert_eq!(keys.read(&id).unwrap_err().0, 409);
    assert!(Vault::load(tmp.path()).unwrap().entries.is_empty());
}
#[test]
fn invalid_legacy_record_keeps_original_index() {
    let tmp = tempfile::tempdir().unwrap();
    let path = tmp.path().join("secrets/codex-accounts.local.json");
    identity::private(path.parent().unwrap()).unwrap();
    let bytes = json!({("0".repeat(64)):{"auth":auth("bad","team")}}).to_string();
    identity::save(&path, bytes.as_bytes()).unwrap();
    assert!(Vault::load(tmp.path()).is_err());
    assert_eq!(fs::read_to_string(path).unwrap(), bytes);
}
