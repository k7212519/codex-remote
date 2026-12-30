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
            .current_dir(root)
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

#[test]
fn auto_continue_only_after_confirmed_recovery() {
    exercise_auto_continue(false, false);
    exercise_auto_continue(true, false);
}

#[test]
fn auto_continue_lost_receipt_does_not_send_twice() {
    exercise_auto_continue(true, true);
}

fn exercise_auto_continue(background: bool, lose_receipt: bool) {
    let tmp = tempfile::tempdir().unwrap();
    let root = tmp.path().join("manager");
    let home = tmp.path().join("home");
    let bin = tmp.path().join("Mock.app/Contents/MacOS/codex");
    let bridge = root.join("mac/window-bridge");
    for path in [bridge.parent().unwrap(), &home, bin.parent().unwrap()] {
        fs::create_dir_all(path).unwrap();
    }
    fs::write(home.join("auth.json"), auth("one").to_string()).unwrap();
    fs::write(
        root.join("config.local.json"),
        json!({"codexBinary":bin}).to_string(),
    )
    .unwrap();
    fs::write(&bin,r#"#!/bin/sh
set -eu
n=0
while IFS= read -r request; do
  case "$request" in
    *'"method":"initialize"'*) r='{}';;
    *'"method":"initialized"'*) continue;;
    *'"method":"thread/list"'*)
      now=$(date +%s)
      indexed=$now
      if test -f multiple; then indexed=$((now-3600)); fi
      chat='{"id":"chat","originator":null,"source":"vscode","modelProvider":"openai","name":"fixture","updatedAt":'"$indexed"'}'
      busy='{"id":"busy","originator":"codex_work_desktop","source":"vscode","modelProvider":"openai","name":"busy","updatedAt":'"$now"'}'
      other='{"id":"other","originator":null,"source":"vscode","modelProvider":"openai","updatedAt":'"$now"'}'
      case "$request" in
        *'"includedThreadIds":["busy"]'*) r='{"data":['"$busy"']}';;
        *'"includedThreadIds":'*|*'"searchTerm":'*) r='{"data":['"$chat"']}';;
        *) if test -f multiple; then r='{"data":['"$busy,$other,$chat"']}'; else r='{"data":['"$chat"']}'; fi;;
      esac;;
    *'"method":"thread/read"'*)
      case "$request" in
        *'"threadId":"chat"'*) r='{"thread":{"id":"chat","originator":"Codex Desktop","source":"vscode","modelProvider":"openai"}}';;
        *) r='{"thread":{"id":"other","originator":"other","source":"vscode","modelProvider":"openai"}}';;
      esac;;
    *'"method":"thread/turns/list"'*)
      older=''
      case "$request" in
        *'"itemsView":"summary"'*'"limit":16'*) older=',{"id":"prior","status":"interrupted","items":[{"type":"userMessage","content":[{"type":"text","text":"secret-prompt"}]}]}';;
      esac
      r='{"data":[{"id":"turn","status":"failed","completedAt":'"$(cat "$0.end")"',"error":{"codexErrorInfo":"usageLimitExceeded"},"items":[]}'"$older"']}';;
    *'"method":"thread/queue/list"'*'"threadId":"busy"'*)
      r='{"data":[{"id":"queued"}]}';;
    *'"method":"thread/queue/list"'*)
      if test -f queued; then r='{"data":[{"id":"queued"}]}'; else r='{"data":[]}'; fi;;
    *'"method":"thread/resume"'*)
      test "$request" = '{"id":2,"method":"thread/resume","params":{"excludeTurns":true,"threadId":"chat"}}'
      if test -f denied; then
        echo '{"id":2,"error":{"code":-32600,"message":"unsupported"}}'
        continue
      fi
      if ! test -f background; then
        echo '{"id":2,"error":{"code":-32600,"message":"thread chat already has an active writer"}}'
        continue
      fi
      if test -f changed; then status=active; else status=idle; fi
      r='{"modelProvider":"openai","thread":{"id":"chat","canAcceptDirectInput":true,"status":{"type":"'"$status"'"}}}';;
    *'"method":"turn/start"'*)
      case "$request" in
        *'"input":[{"text":"continue","type":"text"}],"threadId":"chat"'*) ;;
        *) exit 1;;
      esac
      echo continue >> sent
      if test -f lose-receipt; then exit 1; fi
      echo '{"id":4,"result":{"turn":{"id":"next","status":"inProgress"}}}'
      sleep 0.08
      echo '{"method":"turn/completed","params":{"threadId":"chat","turn":{"id":"next","status":"completed"}}}'
      echo done > completed
      continue;;
    *'"method":"account/rateLimits/read"'*)
      r='{"accountId":"one","rateLimits":{"primary":{"usedPercent":10,"windowDurationMins":300}},"ordinaryUsageAllowed":'"$(cat "$0.allowed")"'}';;
    *) exit 1;;
  esac
  n=$((n+1))
  echo "{\"id\":$n,\"result\":$r}"
done
"#).unwrap();
    fs::write(
        &bridge,
        r#"#!/bin/sh
test "$1" = --auto-continue || exit 1
read -r request
echo invoked >> window-calls
if test -f queue-race; then touch queued; fi
case "$request" in
 *'"anchors":["secret-prompt"]'*'"title":"fixture"'*) ;;
 *) exit 1;;
esac
echo '{"state":"connected","draft":'$(cat draft)',"busy":false}'
if read -r command && test "$command" = '{"message":"continue"}'; then
  if test -f user-active; then echo '{"state":"userActive"}'; exit 0; fi
  echo continue >> sent
  echo '{"state":"sent"}'
fi
"#,
    )
    .unwrap();
    for path in [&bin, &bridge] {
        fs::set_permissions(path, fs::Permissions::from_mode(0o700)).unwrap();
    }
    let read = json!({"action":"autoContinue"});
    let enable = json!({"action":"autoContinue","enabled":true});
    let m = Manager::start(&root, &home);
    assert_eq!(m.post("accounts", "token", enable.clone()).0, 401);
    assert_eq!(m.accounts(read.clone())["enabled"], false);
    fs::write(bin.with_extension("end"), "1").unwrap();
    assert_eq!(m.accounts(enable)["enabled"], true);
    m.stop();
    std::thread::sleep(Duration::from_millis(1050));
    fs::write(
        bin.with_extension("end"),
        chrono::Utc::now().timestamp().to_string(),
    )
    .unwrap();
    let run = |allowed: &str, draft: bool, expected: &str| {
        fs::write(bin.with_extension("allowed"), allowed).unwrap();
        fs::write(root.join("draft"), draft.to_string()).unwrap();
        let m = Manager::start(&root, &home);
        let mut status = Value::Null;
        for _ in 0..100 {
            status = m.accounts(read.clone());
            if status["message"] != "" {
                break;
            }
            std::thread::sleep(Duration::from_millis(20));
        }
        assert_eq!(status["message"], expected);
        if root.join("multiple").exists() {
            let pending = if expected == "等待额度恢复" {
                2
            } else {
                1
            };
            assert_eq!(status["pending"], pending);
        }
        if expected.starts_with("已在后台") {
            for _ in 0..100 {
                if root.join("completed").exists() {
                    break;
                }
                std::thread::sleep(Duration::from_millis(10));
            }
            assert!(root.join("completed").exists());
        }
        m.stop();
    };
    fs::write(home.join("auth.json"), auth("other").to_string()).unwrap();
    run("true", false, "账号已切换，请重新开启自动继续");
    fs::write(home.join("auth.json"), auth("one").to_string()).unwrap();
    run("false", false, "等待额度恢复");
    run("null", false, "暂时无法核实额度，将自动重试");
    fs::write(root.join("queued"), "").unwrap();
    run("true", true, "等待原对话的消息队列清空");
    fs::remove_file(root.join("queued")).unwrap();
    fs::write(root.join("denied"), "").unwrap();
    run("true", false, "暂时无法恢复会话，将自动重试");
    assert!(!root.join("window-calls").exists());
    fs::remove_file(root.join("denied")).unwrap();
    if background {
        fs::write(root.join("background"), "").unwrap();
        fs::write(root.join("changed"), "").unwrap();
        run("true", true, "会话状态已变化，等待重新检查");
        fs::remove_file(root.join("changed")).unwrap();
        assert!(!root.join("sent").exists());
        if lose_receipt {
            fs::write(root.join("lose-receipt"), "").unwrap();
            run("true", true, "未确认发送结果，请在原对话核对");
        } else {
            run(
                "true",
                true,
                "已在后台发送 continue，请保持 Codex Remote 运行",
            );
        }
        assert!(!root.join("window-calls").exists());
    } else {
        fs::write(root.join("queue-race"), "").unwrap();
        run("true", false, "等待原对话的消息队列清空");
        fs::remove_file(root.join("queued")).unwrap();
        fs::remove_file(root.join("queue-race")).unwrap();
        run("true", true, "等待原对话空闲且无草稿");
        assert!(!root.join("sent").exists());
        fs::write(root.join("user-active"), "").unwrap();
        run("true", false, "会话状态已变化，等待重新检查");
        fs::remove_file(root.join("user-active")).unwrap();
        assert!(!root.join("sent").exists());
        // A second window with a queue must not block a failed automatic
        // follow-up whose user message is in a previous turn. A third chat
        // belongs to a different client and must never become pending.
        fs::write(root.join("multiple"), "").unwrap();
        run("false", false, "等待额度恢复");
        run("true", false, "已向原对话发送 continue");
        run("true", false, "等待原对话的消息队列清空");
        fs::remove_file(root.join("multiple")).unwrap();
    }
    run("true", false, "正在监测额度耗尽的任务");
    assert_eq!(fs::read_to_string(root.join("sent")).unwrap(), "continue\n");
    let saved = fs::read_to_string(root.join("auto-continue.local.json")).unwrap();
    assert!(!saved.contains("secret-"));
    let m = Manager::start(&root, &home);
    assert_eq!(
        m.accounts(json!({"action":"autoContinue","enabled":false}))["enabled"],
        false
    );
    m.stop();
    let m = Manager::start(&root, &home);
    assert_eq!(m.accounts(read)["enabled"], false);
    m.stop();
}
