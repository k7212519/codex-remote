use crate::*;
use std::{
    io::{BufRead, Read, Write},
    net::{Ipv4Addr, TcpStream},
    process::{Command, Stdio},
};
fn endpoint(root: &Path) -> Result<(String, u16, String)> {
    let e = identity::read(&root.join("manager.local.json"), Value::Null)?;
    let origin = e["origin"]
        .as_str()
        .ok_or_else(|| anyhow::anyhow!("未运行"))?;
    let port = origin
        .strip_prefix("http://127.0.0.1:")
        .unwrap_or("")
        .parse()?;
    let token = e["token"].as_str().unwrap_or("");
    ensure!(
        token.len() == 64 && token.bytes().all(|b| b.is_ascii_hexdigit()),
        "invalid manager"
    );
    Ok((origin.into(), port, token.into()))
}
fn call(root: &Path, route: &str) -> Result<Value> {
    let (origin, port, token) = endpoint(root)?;
    let mut stream = TcpStream::connect((Ipv4Addr::LOCALHOST, port))?;
    stream.set_read_timeout(Some(Duration::from_secs(30)))?;
    let method = if route == "status" { "GET" } else { "POST" };
    write!(
        stream,
        "{method} /api/{route} HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nAuthorization: Bearer {token}\r\nConnection: close\r\nContent-Type: application/json\r\nContent-Length: 2\r\n\r\n{{}}"
    )?;
    let mut text = String::new();
    stream.take(2 << 20).read_to_string(&mut text)?;
    let (_, data) = text
        .split_once("\r\n\r\n")
        .ok_or_else(|| anyhow::anyhow!("invalid reply"))?;
    let r: Value = serde_json::from_str(data)?;
    ensure!(
        text.starts_with("HTTP/1.1 200 ") && r.get("error").is_none(),
        "本机管理请求失败"
    );
    if route == "shutdown" {
        return Ok(r);
    }
    ensure!(
        r["kind"] == "codex-remote-manager" && r["platform"] == "darwin",
        "unknown manager"
    );
    Ok(
        json!({"settingsUrl":format!("{origin}/#{token}"),"status":{"version":r["version"],"platform":r["platform"],"capabilities":r["capabilities"],"gateway":r["gateway"]}}),
    )
}
fn ensure_manager(root: &Path) -> Result<()> {
    if call(root, "status").is_ok() {
        return Ok(());
    }
    let mut child = Command::new(std::env::current_exe()?)
        .args(["--foreground", "--no-browser", "--menu"])
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn()?;
    for _ in 0..80 {
        if call(root, "status").is_ok() {
            std::thread::spawn(move || child.wait());
            return Ok(());
        }
        if child.try_wait()?.is_some() {
            break;
        }
        std::thread::sleep(Duration::from_millis(100));
    }
    anyhow::bail!("本机管理服务启动失败")
}
pub fn run(root: &Path, op: &str) -> Result<()> {
    if op == "--stop" {
        if !root.join("manager.local.json").exists() {
            return Ok(());
        }
        call(root, "status")?;
        ensure!(call(root, "shutdown")?["stopping"] == true, "停止失败");
        for _ in 0..80 {
            if !root.join("manager.local.json").exists() {
                return Ok(());
            }
            std::thread::sleep(Duration::from_millis(100))
        }
        anyhow::bail!("请核实后台是否已退出")
    }
    if op == "--web" {
        ensure_manager(root)?;
        let r = call(root, "status")?;
        let url = r["status"]["gateway"]["webAddress"]
            .as_str()
            .or_else(|| r["settingsUrl"].as_str())
            .unwrap();
        ensure!(
            url.starts_with("http://") || url.starts_with("https://"),
            "网页地址无效"
        );
        Command::new("/usr/bin/open").arg(url).status()?;
        return Ok(());
    }
    let tools = [
        ("open_phone_settings", "打开本机手机连接设置", "status"),
        ("phone_connection_status", "查看服务状态", "status"),
        ("start_phone_connection", "应用配置并启动服务", "start"),
        ("stop_phone_connection", "按用户要求停止连接服务", "stop"),
    ];
    for line in std::io::stdin().lock().lines() {
        let msg: Value = serde_json::from_str(&line?).unwrap_or_default();
        if msg.get("id").is_none() {
            continue;
        }
        let mut response = json!({"jsonrpc":"2.0","id":msg["id"]});
        let result = match msg["method"].as_str().unwrap_or_default() {
            "initialize" => {
                json!({"protocolVersion":msg["params"]["protocolVersion"].as_str().unwrap_or("2024-11-05"),"capabilities":{"tools":{}},"serverInfo":{"name":"codex-remote-desktop","version":VERSION}})
            }
            "ping" => json!({}),
            "tools/list" => {
                json!({"tools":tools.iter().map(|(name,d,route)|json!({"name":name,"description":d,"inputSchema":{"type":"object","properties":{},"additionalProperties":false},"annotations":{"readOnlyHint":*route=="status","destructiveHint":*route=="stop"}})).collect::<Vec<_>>()})
            }
            "tools/call" => {
                let name = &msg["params"]["name"];
                let data = tools
                    .iter()
                    .find(|(n, _, _)| *name == *n)
                    .and_then(|(_, _, route)| {
                        ensure_manager(root).ok()?;
                        call(root, route).ok()
                    });
                let text=match &data{Some(r) if name=="open_phone_settings"=>json!({"settingsUrl":r["settingsUrl"],"instruction":"仅限本机使用，请勿分享链接。"}).to_string(),Some(r)=>r["status"].to_string(),_=>"无法完成操作，请检查本机设置".into()};
                json!({"content":[{"type":"text","text":text}],"isError":data.is_none()})
            }
            _ => {
                response["error"] = json!({"code":-32601,"message":"Unknown method"});
                println!("{response}");
                continue;
            }
        };
        response["result"] = result;
        println!("{response}");
    }
    Ok(())
}
