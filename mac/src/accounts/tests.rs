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
    assert_eq!(vault.tasks.len(), 1);
    assert_eq!(vault.tasks[0].ids, std::slice::from_ref(&id));
    assert_eq!(vault.tasks[0].next, Some(123));
    let reloaded = Vault::load(tmp.path()).unwrap();
    assert_eq!(reloaded.tasks.len(), 1);
    assert_eq!(reloaded.tasks[0].id, vault.tasks[0].id);
    let keys = credentials::Credentials::new(tmp.path()).unwrap();
    let dir = tmp.path().join("secrets/accounts");
    let file = dir.join(format!("{id}.local.json"));
    assert_eq!(
        fs::metadata(&dir).unwrap().permissions().mode() & 0o777,
        0o700
    );
    assert_eq!(
        fs::metadata(&file).unwrap().permissions().mode() & 0o777,
        0o600
    );
    vault.remove(&id).unwrap();
    assert_eq!(keys.read(&id).unwrap_err().0, 409);
    assert!(!file.exists());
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

#[test]
fn quota_matches_duration_and_only_exposes_remaining_and_reset() {
    let response = json!({
        "accountId":"team", "rateLimits":{"primary":{"windowDurationMins":300,"usedPercent":99}},
        "rateLimitsByLimitId":{"codex":{
            "primary":{"windowDurationMins":10080,"usedPercent":40,"resetsAt":1900000000},
            "secondary":{"windowDurationMins":300,"usedPercent":105,"resetsAt":null},
            "credits":{"balance":"secret"}
        }}
    });
    assert_eq!(
        quota::windows(&response, "team").unwrap(),
        json!({"weekly":{"remainingPercent":60.0,"resetsAt":1900000000},
               "fiveHour":{"remainingPercent":0.0,"resetsAt":null}})
    );
    assert!(quota::windows(&response, "other").is_err());
    let partial = json!({"rateLimits":{
        "primary":{"windowDurationMins":1440,"usedPercent":10},
        "secondary":{"windowDurationMins":10080,"usedPercent":27.5,"resetsAt":"invalid"}
    }});
    assert_eq!(
        quota::windows(&partial, "team").unwrap(),
        json!({"weekly":{"remainingPercent":72.5,"resetsAt":null}})
    );
    assert_eq!(quota::windows(&Value::Null, "team").unwrap(), json!({}));
}

#[test]
fn isolated_refresh_preserves_pending_login_and_external_switch() {
    let tmp = tempfile::tempdir().unwrap();
    let home = tmp.path().join("home");
    let desktop = auth("alice", "team");
    let id = profile(&desktop).unwrap().id;
    write_auth(&home, &desktop).unwrap();
    let mut vault = Vault::load(tmp.path()).unwrap();
    let mut pending = desktop.clone();
    pending["tokens"]["access_token"] = json!("new-login");
    vault.save_login(pending.clone(), true).unwrap();
    let session = Session::open(tmp.path(), &home, &id, pending.clone(), true).unwrap();
    assert_eq!(current(session.dir.path()).unwrap(), Some(pending.clone()));
    pending["tokens"]["refresh_token"] = json!("rotated");
    write_auth(session.dir.path(), &pending).unwrap();
    session.finish(&mut vault, &home, &id).unwrap();
    assert!(vault.entries[&id].pending);
    assert_eq!(vault.credential(&id).unwrap(), pending);
    assert_eq!(current(&home).unwrap(), Some(desktop.clone()));
    vault.save_login(desktop.clone(), false).unwrap();
    let session = Session::open(tmp.path(), &home, &id, desktop, false).unwrap();
    let other = auth("bob", "team");
    write_auth(&home, &other).unwrap();
    write_auth(session.dir.path(), &pending).unwrap();
    session.finish(&mut vault, &home, &id).unwrap();
    assert_eq!(current(&home).unwrap(), Some(other));
    assert_eq!(vault.credential(&id).unwrap(), pending);
    vault.remove(&id).unwrap();
}

#[test]
fn migrate_keychain_plans_without_merging_matching_times() {
    let tmp = tempfile::tempdir().unwrap();
    let path = tmp.path().join("secrets/codex-accounts.local.json");
    identity::private(path.parent().unwrap()).unwrap();
    let ids = ["a".repeat(64), "b".repeat(64)];
    let mut old = json!({});
    for id in &ids {
        old[id] = json!({"keychain":true,"label":"fixture","last":17,"result":"唤醒成功",
            "schedule":{"kind":"daily","time":"08:00"},"next":123});
    }
    identity::save(&path, old.to_string().as_bytes()).unwrap();
    let vault = Vault::load(tmp.path()).unwrap();
    assert_eq!(vault.tasks.len(), 2);
    assert_ne!(vault.tasks[0].id, vault.tasks[1].id);
    for (task, id) in vault.tasks.iter().zip(&ids) {
        assert_eq!(task.ids, std::slice::from_ref(id));
        assert_eq!(task.next, Some(123));
        assert_eq!(task.last, Some(17));
        assert_eq!(task.results[id], "唤醒成功");
    }
    let mut current: Value = serde_json::from_slice(&fs::read(&path).unwrap()).unwrap();
    assert!(current["entries"][&ids[0]].get("schedule").is_none());
    current["tasks"][0]["remaining"] = json!([ids[0]]);
    // Reject a corrupted queue that could repeat an already claimed request.
    identity::save(&path, current.to_string().as_bytes()).unwrap();
    assert!(Vault::load(tmp.path()).is_err());
}

#[test]
fn local_upgrade_recovers_default_and_preserves_other_accounts() {
    let tmp = tempfile::tempdir().unwrap();
    let home = tmp.path().join("home");
    let path = tmp.path().join("secrets/codex-accounts.local.json");
    identity::private(path.parent().unwrap()).unwrap();
    let a = auth("alice", "team");
    let b = auth("bob", "team");
    let ka = profile(&a).unwrap().id;
    let kb = profile(&b).unwrap().id;
    write_auth(&home, &a).unwrap();
    let old = json!({"entries":{
        ka.clone():{"keychain":true,"label":"a"},
        kb.clone():{"keychain":true,"label":"b","pending":true}
    },"tasks":[]});
    identity::save(&path, old.to_string().as_bytes()).unwrap();
    let mut vault = Vault::load(tmp.path()).unwrap();
    vault.import_default(&home).unwrap();
    assert_eq!(vault.credential(&ka).unwrap(), a);
    assert_eq!(vault.credential(&kb).unwrap_err().0, 409);
    write_auth(&home, &b).unwrap();
    vault.import_default(&home).unwrap();
    assert!(vault.credential(&kb).is_err());
    vault.save_login(b.clone(), false).unwrap();
    let vault = Vault::load(tmp.path()).unwrap();
    assert_eq!(vault.credential(&kb).unwrap(), b);
    assert_eq!(vault.entries.len(), 2);
    assert!(!fs::read_to_string(path).unwrap().contains("keychain"));
}

#[test]
fn local_credentials_reject_mismatch_symlinks_and_unsafe_permissions() {
    let tmp = tempfile::tempdir().unwrap();
    let mut vault = Vault::load(tmp.path()).unwrap();
    let a = auth("a", "team");
    let id = profile(&a).unwrap().id;
    vault.save_login(a.clone(), false).unwrap();
    let path = tmp
        .path()
        .join("secrets/accounts")
        .join(format!("{id}.local.json"));
    fs::set_permissions(&path, fs::Permissions::from_mode(0o644)).unwrap();
    assert!(vault.credential(&id).is_err());
    identity::save(&path, auth("b", "team").to_string().as_bytes()).unwrap();
    assert!(vault.credential(&id).is_err());
    let other = tmp.path().join("other");
    identity::save(&other, a.to_string().as_bytes()).unwrap();
    fs::remove_file(&path).unwrap();
    std::os::unix::fs::symlink(&other, &path).unwrap();
    assert!(vault.credential(&id).is_err());
    vault.remove(&id).unwrap();
    assert!(other.is_file());
}
