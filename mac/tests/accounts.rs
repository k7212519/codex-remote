// Exercise the real loopback manager with synthetic file logins in a separate
// process. CODEX_HOME is isolated. Use the login keychain with a unique
// service scoped to this temporary data root, then delete both test entries.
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
            if data["loggingIn"] == false && data["running"].is_null() {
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
    grep -q '"account_id":"one"' "$CODEX_HOME/auth.json"
    echo wake >> "$0.calls"
    exit 0;;
esac
while IFS= read -r request; do
  case "$request" in
    *'"method":"initialize"'*) echo '{"id":1,"result":{}}';;
    *'"method":"account/login/start"'*)
      cp "$0.login" "$CODEX_HOME/auth.json"
      echo '{"id":2,"result":{"authUrl":"https://auth.openai.com/fixture","loginId":"fixture"}}'
      echo '{"method":"account/login/completed","params":{"success":true,"loginId":"fixture"}}';;
    *'"method":"account/read"'*) echo '{"id":2,"result":{"account":{"type":"chatgpt"}}}';;
  esac
done
"#,
    )
    .unwrap();
    fs::set_permissions(&bin, fs::Permissions::from_mode(0o700)).unwrap();
    let m = Manager::start(&root, &home);
    assert_eq!(m.post("accounts", "token", json!({"action":"list"})).0, 401);
    let one = m.accounts(json!({"action":"save"}))["rows"][0]["id"].clone();
    m.accounts(json!({"action":"login"}));
    let rows = m.idle()["rows"].as_array().unwrap().clone();
    assert_eq!(rows.len(), 2);
    let two = rows.iter().find(|r| r["active"] == false).unwrap()["id"].clone();
    assert_eq!(
        fs::read_to_string(&desktop).unwrap(),
        auth("one").to_string()
    );
    m.accounts(json!({"action":"switch","id":two}));
    assert_eq!(
        fs::read_to_string(&desktop).unwrap(),
        auth("two").to_string()
    );
    m.accounts(json!({"action":"schedule","id":one,"schedule":{"kind":"interval","hours":5}}));
    m.accounts(json!({"action":"wake","id":one}));
    let data = m.idle();
    assert!(
        data["rows"]
            .as_array()
            .unwrap()
            .iter()
            .any(|r| r["id"] == one && r["result"] == "唤醒成功")
    );
    m.stop();
    let path = root.join("secrets/codex-accounts.local.json");
    let mut db: Value = serde_json::from_slice(&fs::read(&path).unwrap()).unwrap();
    assert!(!db.to_string().contains("secret-"));
    assert!(
        db.as_object()
            .unwrap()
            .values()
            .all(|e| e.get("auth").is_none() && e["keychain"] == true)
    );
    db[one.as_str().unwrap()]["next"] = json!(1);
    fs::write(&path, db.to_string()).unwrap();
    let m = Manager::start(&root, &home);
    let calls = bin.with_extension("calls");
    for _ in 0..100 {
        if fs::read_to_string(&calls).unwrap().lines().count() == 2 {
            break;
        }
        std::thread::sleep(Duration::from_millis(20));
    }
    let _ = m.idle();
    assert_eq!(fs::read_to_string(&calls).unwrap().lines().count(), 2);
    assert_eq!(
        fs::read_to_string(&desktop).unwrap(),
        auth("two").to_string()
    );
    m.stop();
    let m = Manager::start(&root, &home);
    m.idle();
    m.accounts(json!({"action":"schedule","id":one,"schedule":null}));
    m.accounts(json!({"action":"switch","id":one}));
    m.accounts(json!({"action":"remove","id":two}));
    m.accounts(json!({"action":"remove","id":one}));
    assert_eq!(
        fs::read_to_string(&desktop).unwrap(),
        auth("one").to_string()
    );
    assert_eq!(fs::read_to_string(calls).unwrap().lines().count(), 2);
    m.stop();
}
