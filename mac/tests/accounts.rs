// Exercise the real loopback manager with synthetic file logins in a separate
// process. Both CODEX_HOME and the local credential store are isolated.
use base64::{Engine, engine::general_purpose::URL_SAFE_NO_PAD};
use serde_json::{Value, json};
use std::{
    fs,
    io::{Read, Write},
    net::TcpStream,
    os::unix::fs::PermissionsExt,
    path::Path,
    process::{Child, Command},
    time::Duration,
};

struct Manager(Child, Value);
impl Drop for Manager {
    fn drop(&mut self) {
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}
impl Manager {
    fn start(root: &Path, home: &Path) -> Self {
        let child = Command::new(env!("CARGO_BIN_EXE_codex-remote"))
            .env_clear()
            .env("HOME", std::env::var_os("HOME").unwrap())
            .env("CODEX_HOME", home)
            .env("PATH", "/bin:/usr/bin")
            .arg("--data")
            .arg(root)
            .spawn()
            .unwrap();
        let mut m = Self(child, Value::Null);
        for _ in 0..150 {
            if let Ok(bytes) = fs::read(root.join("manager.local.json")) {
                m.1 = serde_json::from_slice(&bytes).unwrap();
                return m;
            }
            std::thread::sleep(Duration::from_millis(20));
        }
        panic!("manager failed to start")
    }
    fn post(&self, route: &str, token: &str, input: Value) -> (u16, Value) {
        let host = self.1["origin"]
            .as_str()
            .unwrap()
            .strip_prefix("http://")
            .unwrap();
        let mut stream = TcpStream::connect(host).unwrap();
        stream
            .set_read_timeout(Some(Duration::from_secs(6)))
            .unwrap();
        let body = input.to_string();
        let key = self.1[token].as_str().unwrap();
        write!(stream,"POST /api/{route} HTTP/1.1\r\nHost: {host}\r\nContent-Type: application/json\r\nAuthorization: Bearer {key}\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",body.len()).unwrap();
        let mut response = String::new();
        stream.read_to_string(&mut response).unwrap();
        let (headers, body) = response.split_once("\r\n\r\n").unwrap();
        assert!(!body.contains("secret-"));
        (
            headers[9..12].parse().unwrap(),
            serde_json::from_str(body).unwrap(),
        )
    }
    fn accounts(&self, input: Value) -> Value {
        let (status, v) = self.post("accounts", "accountsToken", input);
        assert_eq!(status, 200, "{}", v["error"]);
        v
    }
    fn idle(&self) -> Value {
        for _ in 0..100 {
            let data = self.accounts(json!({"action":"list"}));
            if data["loggingIn"] == false
                && data["running"].is_null()
                && data["queued"] == json!([])
                && data["tasks"]
                    .as_array()
                    .unwrap()
                    .iter()
                    .all(|t| t["remaining"] == json!([]))
            {
                return data;
            }
            std::thread::sleep(Duration::from_millis(20));
        }
        panic!("account operation did not finish")
    }
    fn stop(mut self) {
        assert_eq!(self.post("shutdown", "token", json!({})).0, 200);
        assert!(self.0.wait().unwrap().success());
    }
}

fn auth(name: &str) -> Value {
    let claims = json!({"sub":name,"email":format!("{name}@example.test")});
    let b64 = URL_SAFE_NO_PAD.encode(claims.to_string());
    json!({"auth_mode":"chatgpt","tokens":{"account_id":name,
        "access_token":"secret-access","refresh_token":"secret-refresh","id_token":format!("a.{b64}.b")}})
}

#[test]
fn manager_login_switch_and_scheduled_wake() {
    let tmp = tempfile::tempdir().unwrap();
    let root = tmp.path().join("manager");
    let home = tmp.path().join("home");
    let bin = tmp.path().join("Mock.app/Contents/MacOS/codex");
    fs::create_dir_all(&root).unwrap();
    fs::create_dir_all(&home).unwrap();
    fs::create_dir_all(bin.parent().unwrap()).unwrap();
    let desktop = home.join("auth.json");
    fs::write(&desktop, auth("one").to_string()).unwrap();
    fs::write(bin.with_extension("login"), auth("two").to_string()).unwrap();
    fs::write(
        root.join("config.local.json"),
        json!({"codexBinary":bin}).to_string(),
    )
    .unwrap();
    fs::write(
        &bin,
        r#"#!/bin/sh
set -eu
case "$*" in
  *" exec "*)
    test "$HOME" = "$CODEX_HOME"
    test -f "$CODEX_HOME/auth.json"
    if grep -q '"account_id":"one"' "$CODEX_HOME/auth.json"; then echo one >> "$0.calls"
    else echo two >> "$0.calls"; fi
    # Fail the second scheduled task for the same account.
    if test "$(wc -l < "$0.calls")" -eq 5; then exit 1; fi
    exit 0;;
esac
while IFS= read -r request; do
  case "$request" in
    *'"method":"initialize"'*) echo '{"id":1,"result":{}}';;
    *'"method":"account/login/start"'*)
      cp "$0.login" "$CODEX_HOME/auth.json"
      echo '{"id":2,"result":{"authUrl":"https://auth.openai.com/fixture","loginId":"fixture"}}'
      echo '{"method":"account/login/completed","params":{"success":true,"loginId":"fixture"}}';;
    *'"method":"account/rateLimits/read"'*)
      test "$HOME" = "$CODEX_HOME"
      if test -f "$0.batch"; then
        # Neither query can finish until both isolated processes are live.
        wait_for_peer() {
          touch "$0.$1"
          attempts=0
          while ! test -f "$0.$2"; do
            attempts=$((attempts+1))
            test "$attempts" -lt 150 || exit 1
            sleep 0.02
          done
        }
        if grep -q '"account_id":"one"' "$CODEX_HOME/auth.json"; then
          wait_for_peer one two
          echo '{"id":2,"result":{"accountId":"wrong"}}'
          continue
        fi
        wait_for_peer two one
      fi
      grep -q '"account_id":"two"' "$CODEX_HOME/auth.json"
      echo '{"id":2,"result":{"accountId":"two","rateLimits":{"primary":{"usedPercent":27,"windowDurationMins":300,"resetsAt":1900000000},"credits":"secret-balance"}}}';;
    *'"method":"account/read"'*) echo '{"id":2,"result":{"account":{"type":"chatgpt"}}}';;
  esac
done
"#,
    )
    .unwrap();
    fs::set_permissions(&bin, fs::Permissions::from_mode(0o700)).unwrap();
    let m = Manager::start(&root, &home);
    assert_eq!(m.post("accounts", "token", json!({"action":"list"})).0, 401);
    let first = m.accounts(json!({"action":"list"}));
    assert_eq!(first["rows"][0]["active"], true);
    let one = first["rows"][0]["id"].clone();
    assert_eq!(m.accounts(json!({"action":"list"})), first);
    m.accounts(json!({"action":"login"}));
    let rows = m.idle()["rows"].as_array().unwrap().clone();
    assert_eq!(rows.len(), 2);
    let two = rows.iter().find(|r| r["active"] == false).unwrap()["id"].clone();
    assert_eq!(
        fs::read_to_string(&desktop).unwrap(),
        auth("one").to_string()
    );
    assert_eq!(
        m.accounts(json!({"action":"quota","id":two})),
        json!({"fiveHour":{"remainingPercent":73.0,"resetsAt":1900000000}})
    );
    assert_eq!(
        fs::read_to_string(&desktop).unwrap(),
        auth("one").to_string()
    );
    fs::write(bin.with_extension("batch"), "").unwrap();
    let batch = m.accounts(json!({"action":"quota","ids":[one,two]}));
    assert_eq!(batch[one.as_str().unwrap()]["error"], "额度所属账号不匹配");
    assert_eq!(
        batch[two.as_str().unwrap()],
        json!({"fiveHour":{"remainingPercent":73.0,"resetsAt":1900000000}})
    );
    assert!(!bin.with_extension("calls").exists());
    m.accounts(json!({"action":"switch","id":two}));
    assert_eq!(
        fs::read_to_string(&desktop).unwrap(),
        auth("two").to_string()
    );
    let plan = json!({"kind":"interval","hours":5});
    for bad in [json!([]), json!([one, one]), json!([one, "missing"])] {
        for action in ["schedule", "wake"] {
            assert!(
                m.post(
                    "accounts",
                    "accountsToken",
                    json!({"action":action,"ids":bad,"schedule":plan})
                )
                .0 >= 400
            );
        }
    }
    assert_eq!(m.idle()["tasks"], json!([]));
    // Even identical schedules and account sets are independent tasks.
    let batch =
        m.accounts(json!({"action":"schedule","name":"工作日","ids":[one,two],"schedule":plan}));
    assert_eq!(batch["tasks"].as_array().unwrap().len(), 1);
    let first = &batch["tasks"][0];
    assert_eq!(first["ids"], json!([one, two]));
    let more = m.accounts(json!({"action":"schedule","ids":[one,two],"schedule":plan}));
    assert_eq!(more["tasks"].as_array().unwrap().len(), 2);
    assert_eq!(&more["tasks"][0], first);
    let second = &more["tasks"][1]["id"];
    assert_ne!(second, &first["id"]);
    for bad in [
        json!({"action":"editTask","taskId":second,"ids":[one,"missing"],"schedule":plan}),
        json!({"action":"editTask","taskId":"missing","ids":[one],"schedule":plan}),
        json!({"action":"schedule","id":one,"schedule":null}),
        json!({"action":"deleteTask","taskId":"missing"}),
    ] {
        assert!(m.post("accounts", "accountsToken", bad).0 >= 400);
        assert_eq!(m.idle()["tasks"], more["tasks"]);
    }
    let paused = m.accounts(json!({"action":"pauseTask","taskId":second}));
    assert!(paused["tasks"][1]["next"].is_null());
    assert_eq!(&paused["tasks"][0], first);
    let edited = m.accounts(json!({"action":"editTask","taskId":second,"name":"晚上","ids":[one],"schedule":{"kind":"interval","hours":6}}));
    assert!(edited["tasks"][1]["next"].is_null());
    assert_eq!(edited["tasks"][1]["name"], "晚上");
    assert_eq!(edited["tasks"][1]["ids"], json!([one]));
    let resumed = m.accounts(json!({"action":"resumeTask","taskId":second}));
    assert!(resumed["tasks"][1]["next"].is_number());
    assert_eq!(&resumed["tasks"][0], first);
    let wake = m.accounts(json!({"action":"wake","ids":[one,two]}));
    assert_eq!(wake["queued"], json!([two]));
    let data = m.idle();
    assert_eq!(data["tasks"], resumed["tasks"]);
    assert!(
        data["rows"]
            .as_array()
            .unwrap()
            .iter()
            .all(|r| r["result"] == "唤醒成功")
    );
    m.stop();
    let path = root.join("secrets/codex-accounts.local.json");
    let mut db: Value = serde_json::from_slice(&fs::read(&path).unwrap()).unwrap();
    assert!(!db.to_string().contains("secret-"));
    assert!(
        db["entries"]
            .as_object()
            .unwrap()
            .values()
            .all(|e| e.get("auth").is_none() && e["local"] == true && e.get("keychain").is_none())
    );
    let credentials = root.join("secrets/accounts");
    assert_eq!(fs::read_dir(&credentials).unwrap().count(), 2);
    db["tasks"][0]["next"] = json!(1);
    db["tasks"][1]["next"] = json!(1);
    fs::write(&path, db.to_string()).unwrap();
    let m = Manager::start(&root, &home);
    let calls = bin.with_extension("calls");
    for _ in 0..100 {
        if fs::read_to_string(&calls).unwrap().lines().count() == 5 {
            break;
        }
        std::thread::sleep(Duration::from_millis(20));
    }
    let done = m.idle();
    assert_eq!(
        fs::read_to_string(&calls).unwrap(),
        "one\ntwo\none\ntwo\none\n"
    );
    assert_eq!(
        done["tasks"][0]["results"][one.as_str().unwrap()],
        "唤醒成功"
    );
    assert_eq!(
        done["tasks"][0]["results"][two.as_str().unwrap()],
        "唤醒成功"
    );
    assert!(
        done["tasks"][1]["results"][one.as_str().unwrap()]
            .as_str()
            .unwrap()
            .contains("失败")
    );
    assert_eq!(
        fs::read_to_string(&desktop).unwrap(),
        auth("two").to_string()
    );
    m.stop();
    let m = Manager::start(&root, &home);
    assert_eq!(m.idle()["tasks"], done["tasks"]);
    let deleted = m.accounts(json!({"action":"deleteTask","taskId":second}));
    assert_eq!(deleted["tasks"], json!([done["tasks"][0]]));
    m.stop();
    // Recreate a shutdown after the first member was claimed. Only the
    // unclaimed member should run on restart, with the same task deadline.
    let mut interrupted: Value = serde_json::from_slice(&fs::read(&path).unwrap()).unwrap();
    interrupted["tasks"][0]["remaining"] = json!([two]);
    interrupted["tasks"][0]["results"] = json!({one.as_str().unwrap():"上次执行中断，结果未知"});
    fs::write(&path, interrupted.to_string()).unwrap();
    let m = Manager::start(&root, &home);
    let recovered = m.idle();
    assert_eq!(recovered["tasks"][0]["next"], done["tasks"][0]["next"]);
    assert_eq!(
        recovered["tasks"][0]["results"][one.as_str().unwrap()],
        "上次执行中断，结果未知"
    );
    assert_eq!(
        recovered["tasks"][0]["results"][two.as_str().unwrap()],
        "唤醒成功"
    );
    assert_eq!(
        fs::read_to_string(&calls).unwrap(),
        "one\ntwo\none\ntwo\none\ntwo\n"
    );
    // Wake one saved account without switching the desktop or modifying its schedule.
    let single = m.accounts(json!({"action":"wake","id":one}));
    assert_eq!(single["running"], one);
    assert_eq!(single["queued"], json!([]));
    assert_eq!(m.idle()["tasks"], recovered["tasks"]);
    assert_eq!(
        fs::read_to_string(&desktop).unwrap(),
        auth("two").to_string()
    );
    assert_eq!(
        fs::read_to_string(&calls).unwrap(),
        "one\ntwo\none\ntwo\none\ntwo\none\n"
    );
    m.accounts(json!({"action":"switch","id":one}));
    let removed = m.accounts(json!({"action":"remove","id":two}));
    assert_eq!(removed["tasks"][0]["ids"], json!([one]));
    assert!(
        removed["tasks"][0]["results"]
            .get(two.as_str().unwrap())
            .is_none()
    );
    assert_eq!(
        m.accounts(json!({"action":"remove","id":one}))["tasks"],
        json!([])
    );
    assert_eq!(
        fs::read_to_string(&desktop).unwrap(),
        auth("one").to_string()
    );
    assert_eq!(fs::read_to_string(calls).unwrap().lines().count(), 7);
    assert_eq!(fs::read_dir(&credentials).unwrap().count(), 0);
    m.stop();
}
