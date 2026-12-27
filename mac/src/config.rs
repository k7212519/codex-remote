use crate::*;
use std::{ffi::CStr, net::Ipv4Addr, os::unix::fs::PermissionsExt};
fn addresses() -> Vec<Value> {
    let mut rows = vec![];
    // getifaddrs owns all pointers until freeifaddrs. Read only IPv4 records.
    unsafe {
        let mut first = std::ptr::null_mut();
        if libc::getifaddrs(&mut first) != 0 {
            return rows;
        }
        let mut p = first;
        while let Some(n) = p.as_ref() {
            p = n.ifa_next;
            if n.ifa_addr.is_null()
                || n.ifa_netmask.is_null()
                || (*n.ifa_addr).sa_family as i32 != libc::AF_INET
            {
                continue;
            }
            let name = CStr::from_ptr(n.ifa_name).to_string_lossy();
            if !name
                .strip_prefix("en")
                .is_some_and(|x| !x.is_empty() && x.bytes().all(|b| b.is_ascii_digit()))
            {
                continue;
            }
            let ip = Ipv4Addr::from(
                (*n.ifa_addr.cast::<libc::sockaddr_in>())
                    .sin_addr
                    .s_addr
                    .to_ne_bytes(),
            );
            let bits = (*n.ifa_netmask.cast::<libc::sockaddr_in>())
                .sin_addr
                .s_addr
                .count_ones();
            if ip.is_private() && bits > 0 {
                rows.push(json!({"name":name,"address":ip,"cidr":format!("{ip}/{bits}")}))
            }
        }
        libc::freeifaddrs(first);
    }
    rows
}
pub fn prefix(host: &str) -> Api<u32> {
    #[cfg(test)]
    if host == "127.0.0.1" {
        return Ok(8);
    }
    addresses()
        .iter()
        .find(|r| r["address"] == host)
        .and_then(|r| r["cidr"].as_str()?.split_once('/')?.1.parse().ok())
        .ok_or(err(409, "请选择当前局域网的 Wi-Fi 或以太网网卡"))
}
fn executable(p: &Path) -> bool {
    p.is_file()
        && p.metadata()
            .is_ok_and(|m| m.permissions().mode() & 0o111 != 0)
}
fn binary(path: &str) -> Api<PathBuf> {
    if !path.is_empty() {
        let p = Path::new(path);
        if p.is_absolute()
            && p.ends_with("codex")
            && ["Resources", "MacOS"]
                .iter()
                .any(|s| path.contains(&format!(".app/Contents/{s}/")))
            && !path.split('/').any(|s| s == "..")
            && executable(p)
        {
            return Ok(p.into());
        }
        if !path.starts_with("/Applications/ChatGPT.app/Contents/Resources/")
            && !path.starts_with("/Applications/Codex.app/Contents/Resources/")
        {
            return Err(err(409, "指定的桌面 Codex 程序不可用"));
        }
    }
    let mut roots = vec![PathBuf::from("/Applications")];
    if let Some(home) = std::env::var_os("HOME") {
        roots.push(PathBuf::from(home).join("Applications"))
    }
    for root in roots {
        for app in ["ChatGPT.app", "Codex.app"] {
            for file in ["codex-cli/CodexCLI.app/Contents/MacOS/codex", "codex"] {
                let path = root.join(app).join("Contents/Resources").join(file);
                if executable(&path) {
                    return Ok(path);
                }
            }
        }
    }
    Err(err(409, "未找到 ChatGPT 或 Codex 桌面应用内的 codex 程序"))
}
fn read(root: &Path) -> Api<Value> {
    let c = identity::read(&root.join("config.local.json"), Value::Null)
        .map_err(|_| err(500, "配置读取失败"))?;
    if c.is_null() {
        return Ok(c);
    }
    let threads = c["threads"].as_array().cloned().unwrap_or_default();
    if !c.is_object() || c.get("threads").is_some_and(|v| !v.is_array()) {
        return Err(err(409, "配置格式无效"));
    }
    Ok(
        json!({"mode":"existing","host":if c["mode"]=="existing"{c["host"].as_str().unwrap_or("")}else{""},"port":c["port"],"webPort":c["webPort"].as_u64().unwrap_or(47832),"name":c["name"],"threads":threads,"allowSelectedChats":c.get("allowSelectedChats").cloned().unwrap_or(json!(threads.is_empty())),"codexBinary":c["codexBinary"]}),
    )
}
pub fn account_binary(root: &Path) -> Api<PathBuf> {
    binary(read(root)?["codexBinary"].as_str().unwrap_or(""))
}
pub fn settings(root: &Path) -> Api<Value> {
    Ok(json!({"config":read(root)?,"addresses":addresses(),"detectedCodexBinary":binary("").ok()}))
}
fn validate(mut c: Value) -> Api<Value> {
    if c["mode"] != "existing" || !c["lanHost"].is_null() {
        return Err(err(409, "仅支持局域网"));
    }
    prefix(c["host"].as_str().unwrap_or(""))?;
    if c.get("webPort").is_none() {
        c["webPort"] = json!(47832)
    }
    if ["port", "webPort"]
        .iter()
        .any(|k| !c[*k].as_u64().is_some_and(|p| (1024..=65535).contains(&p)))
        || c["port"] == c["webPort"]
    {
        return Err(err(409, "请设置两个不同的端口，范围 1024–65535"));
    }
    if c.get("threads").is_none() {
        c["threads"] = json!([])
    }
    let threads = c["threads"]
        .as_array()
        .ok_or(err(409, "授权聊天列表无效"))?;
    let allow = c
        .get("allowSelectedChats")
        .map_or(Some(threads.is_empty()), Value::as_bool)
        .ok_or(err(409, "授权设置无效"))?;
    if threads.len() > 24 || (!allow && threads.is_empty()) {
        return Err(err(409, "请检查授权聊天 ID"));
    }
    let mut list = vec![];
    for t in threads {
        let id = t["id"].as_str().unwrap_or("");
        if id.is_empty()
            || id.len() > 128
            || !id
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || b"_-".contains(&b))
        {
            return Err(err(409, "请检查授权聊天 ID"));
        }
        list.push(json!({"id":id,"name":t["name"].as_str().unwrap_or("桌面聊天").chars().take(80).collect::<String>()}));
    }
    let bin = binary(c["codexBinary"].as_str().unwrap_or(""))?;
    Ok(
        json!({"host":c["host"],"mode":"existing","port":c["port"],"webPort":c["webPort"],"name":c["name"].as_str().filter(|x|!x.is_empty()).unwrap_or("Mac").chars().take(60).collect::<String>(),"threads":list,"allowSelectedChats":allow,"codexBinary":bin}),
    )
}
pub fn load(root: &Path) -> Api<Value> {
    validate(read(root)?)
}
pub fn save(root: &Path, input: &Value) -> Api<Value> {
    let mut c = read(root)?;
    for (k, v) in input.as_object().ok_or(err(400, "配置无效"))? {
        c[k] = v.clone()
    }
    let c = validate(c)?;
    identity::save(&root.join("config.local.json"), c.to_string().as_bytes())
        .map_err(|_| err(500, "配置保存失败"))?;
    Ok(c)
}
#[test]
fn legacy() {
    let d = tempfile::tempdir().unwrap();
    let p = d.path().join("config.local.json");
    fs::write(
        &p,
        r#"{"mode":"existing","threads":[{"id":"x"}],"secret":"ignored"}"#,
    )
    .unwrap();
    let c = read(d.path()).unwrap();
    assert_eq!(c["allowSelectedChats"], false);
    assert_eq!(c["webPort"], 47832);
    assert!(c.get("secret").is_none());
    assert!(save(d.path(), &json!({"host":"0.0.0.0"})).is_err());
    assert_eq!(read(d.path()).unwrap(), c);
}
