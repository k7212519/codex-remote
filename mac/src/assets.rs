use crate::*;
use std::io::Read;
const FILES: &[&str] = &[
    "app.js",
    "aurora.svg",
    "capture.js",
    "core.js",
    "devices.svg",
    "index.html",
    "notifications.js",
    "preview.js",
    "style.css",
    "voice.js",
    "word.js",
];
fn text(p: &Path) -> Result<String> {
    let f = fs::OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
        .open(p)?;
    ensure!(f.metadata()?.is_file(), "invalid asset");
    let mut s = String::new();
    f.take(4194305).read_to_string(&mut s)?;
    ensure!((1..=4194304).contains(&s.len()), "invalid size");
    Ok(s)
}
fn valid(id: &str) -> bool {
    id == "builtin" || id.len() == 64 && id.bytes().all(|b| b.is_ascii_hexdigit())
}
fn load(dir: &Path, id: &str) -> Result<Value> {
    ensure!(valid(id), "invalid version");
    if id == "builtin" {
        return Ok(Value::Null);
    }
    let bytes = text(&dir.join(format!("{id}.json")))?;
    ensure!(hash(bytes.as_bytes()) == id, "invalid digest");
    let files: Value = serde_json::from_str(&bytes)?;
    ensure!(
        FILES
            .iter()
            .all(|n| files[*n].as_str().is_some_and(|s| !s.is_empty())),
        "incomplete assets"
    );
    Ok(files)
}
pub fn publish(dir: &Path, src: &Path, action: &str) -> Result<()> {
    identity::private(dir)?;
    let p = dir.join("current.json");
    let old = identity::read(&p, json!({"active":"builtin","previous":"builtin"}))?;
    let id = match action {
        "publish" => {
            let mut v = json!({});
            for n in FILES {
                v[*n] = json!(text(&src.join(n))?)
            }
            let bytes = serde_json::to_vec(&v)?;
            ensure!(bytes.len() <= 4194304, "网页包过大");
            let id = hash(&bytes);
            identity::save(&dir.join(format!("{id}.json")), &bytes)?;
            id
        }
        "rollback" => old["previous"].as_str().unwrap_or("").into(),
        "builtin" => "builtin".into(),
        _ => anyhow::bail!("未知操作"),
    };
    load(dir, &id)?;
    if old["active"] != id {
        identity::save(
            &p,
            json!({"active":id,"previous":old["active"]})
                .to_string()
                .as_bytes(),
        )?
    }
    Ok(())
}
pub fn asset(dir: &Path, src: &Path, path: &str, password: bool) -> Result<Response> {
    let pin = path.strip_prefix("/ui/").and_then(|s| s.split_once('/'));
    let name = pin.map_or(
        if path == "/" {
            "index.html"
        } else {
            path.trim_start_matches('/')
        },
        |p| p.1,
    );
    if pin.is_none()
        && matches!(
            name,
            "markdown.js" | "zip.js" | "cfb.js" | "qr.js" | "vosk.js" | "vosk-worker.js"
        )
    {
        return Ok((
            [("content-type", "text/javascript")],
            fs::read(src.join(name))?,
        )
            .into_response());
    }
    ensure!(FILES.contains(&name), "unknown");
    let pointer = identity::read(&dir.join("current.json"), Value::Null).unwrap_or_default();
    let mut id = pin
        .map(|p| p.0)
        .or_else(|| pointer["active"].as_str())
        .unwrap_or("builtin");
    let v = match load(dir, id) {
        Ok(v) => v,
        Err(_) if pin.is_none() => {
            id = "builtin";
            Value::Null
        }
        Err(e) => return Err(e),
    };
    let mut data = if id == "builtin" {
        text(&src.join(name))?
    } else {
        v[name].as_str().unwrap().to_string()
    };
    let mime = if name == "index.html" {
        for file in ["app.js", "style.css", "devices.svg"] {
            data = data.replace(&format!("\"/{file}\""), &format!("\"/ui/{id}/{file}\""))
        }
        data = data.replace(
            "<head>",
            &format!(
                "<head><meta name=\"codex-access\" content=\"{}\">",
                if password { "password" } else { "pair" }
            ),
        );
        "text/html; charset=utf-8"
    } else if name.ends_with(".css") {
        "text/css"
    } else if name.ends_with(".svg") {
        "image/svg+xml"
    } else {
        "text/javascript"
    };
    Ok(([("content-type", mime), ("x-codex-web-version", id)], data).into_response())
}
#[test]
fn release() {
    let tmp = tempfile::tempdir().unwrap();
    let dir = tmp.path();
    let src = Path::new("../web");
    publish(dir, src, "publish").unwrap();
    let r = asset(dir, src, "/", false).unwrap();
    assert_ne!(r.headers()["x-codex-web-version"], "builtin");
    publish(dir, src, "rollback").unwrap();
    assert_eq!(
        asset(dir, src, "/", false).unwrap().headers()["x-codex-web-version"],
        "builtin"
    );
    assert!(asset(dir, src, "/../Cargo.toml", false).is_err());
}
