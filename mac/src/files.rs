use crate::*;
pub const MAX_FILE: usize = 32 << 20;
fn invalid() -> Failure {
    err(400, "文件名、路径或格式无效")
}
fn safe(name: &str) -> bool {
    let s = name.to_lowercase();
    !s.is_empty()
        && !s.starts_with('.')
        && !s.contains(['/', '\\', ':', '%'])
        && !s.chars().any(char::is_control)
        && !matches!(
            s.as_str(),
            "node_modules"
                | "secrets"
                | "secret"
                | "credentials"
                | "credential"
                | "target"
                | "library"
                | "private"
                | "keychains"
        )
        && ![
            ".key",
            ".pem",
            ".pfx",
            ".jks",
            ".keystore",
            ".p12",
            ".local.json",
            ".local.toml",
            ".local.md",
        ]
        .iter()
        .any(|x| s.ends_with(x))
}
pub fn list(cwd: &str, dir: &str) -> Api<Value> {
    if !Path::new(cwd).is_absolute()
        || dir.len() > 1024
        || (!dir.is_empty() && !dir.split('/').all(safe))
    {
        return Err(invalid());
    }
    let root = fs::canonicalize(cwd).map_err(|_| invalid())?;
    let p = root.join(dir);
    if root.parent().is_none()
        || Some(root.as_os_str()) == std::env::var_os("HOME").as_deref()
        || p.canonicalize().ok().as_ref() != Some(&p)
    {
        return Err(invalid());
    }
    let mut rows = vec![];
    for e in fs::read_dir(p).map_err(|_| invalid())?.flatten() {
        let name = e.file_name().to_string_lossy().into_owned();
        if let Ok(t) = e.file_type() {
            if safe(&name) && (t.is_file() || t.is_dir()) {
                rows.push((!t.is_dir(), name))
            }
        }
    }
    rows.sort();
    let more = rows.len() > 1000;
    Ok(
        json!({"truncated":more,"rows":rows.into_iter().take(1000).map(|(file,name)|json!({"dir":!file,"name":name})).collect::<Vec<_>>()}),
    )
}
fn kind(name: &str) -> Api<&'static str> {
    if !safe(name) || name.len() > 200 || name.trim() != name {
        return Err(invalid());
    }
    let ext = name.rsplit_once('.').ok_or_else(invalid)?.1.to_lowercase();
    if "png jpg jpeg webp gif bmp"
        .split_whitespace()
        .any(|x| x == ext)
    {
        return Ok("image");
    }
    if "txt md markdown csv tsv json jsonl log xml yaml yml toml ini tex bib py js mjs cjs ts tsx jsx java kt kts gradle m r c h cpp hpp rs go css html svg sh ps1 bat sql diff patch pdf doc docx xls xlsx ppt pptx odt ods odp rtf zip apk mp4 mp3 wav".split_whitespace().any(|x|x==ext){return Ok("file")}
    Err(invalid())
}
struct File {
    owner: String,
    thread: String,
    path: PathBuf,
    descriptor: Value,
    expires: i64,
    digest: String,
}
impl File {
    // Recheck staged files in chunks, including their size and type.
    fn unchanged(&self) -> Api<bool> {
        use std::io::Read;
        let file = fs::OpenOptions::new()
            .read(true)
            .custom_flags(libc::O_NONBLOCK | libc::O_NOFOLLOW)
            .open(&self.path)
            .map_err(|_| invalid())?;
        let meta = file.metadata().map_err(|_| invalid())?;
        if !meta.is_file() || self.descriptor["size"] != meta.len() {
            return Ok(false);
        }
        let mut digest = Sha256::new();
        let size =
            std::io::copy(&mut file.take(meta.len() + 1), &mut digest).map_err(|_| invalid())?;
        Ok(size == meta.len() && format!("{:x}", digest.finalize()) == self.digest)
    }
}
impl Drop for File {
    fn drop(&mut self) {
        if self.expires != 0 {
            let _ = fs::remove_file(&self.path);
            let _ = fs::remove_dir(self.path.parent().unwrap());
        }
    }
}
#[derive(Default)]
pub struct Uploads(HashMap<String, File>);
impl Uploads {
    pub fn revoke(&mut self, s: &str) {
        self.0.retain(|_, f| f.owner != s)
    }
    pub fn put(&mut self, s: &str, id: &str, name: &str, bytes: &[u8]) -> Api<Value> {
        let kind = kind(name)?;
        self.0.retain(|_, f| f.expires > now());
        if bytes.is_empty()
            || bytes.len() > MAX_FILE
            || self.0.len() >= 256
            || self
                .0
                .values()
                .map(|f| f.descriptor["size"].as_u64().unwrap())
                .sum::<u64>()
                + bytes.len() as u64
                > 256 << 20
        {
            return Err(err(413, "附件超限或为空"));
        }
        let key = uuid::Uuid::new_v4().to_string();
        let root = std::env::var_os("CODEX_HOME")
            .map(PathBuf::from)
            .unwrap_or_else(|| PathBuf::from(std::env::var_os("HOME").unwrap()).join(".codex"));
        let dir = root.join("attachments/codex-remote").join(&key);
        let path = dir.join(name);
        identity::private(&dir)
            .and_then(|_| identity::save(&path, bytes))
            .map_err(|_| invalid())?;
        let descriptor = json!({"id":key,"kind":kind,"name":name,"size":bytes.len()});
        self.0.insert(
            key,
            File {
                owner: s.into(),
                thread: id.into(),
                path,
                expires: now() + 3600000,
                descriptor: descriptor.clone(),
                digest: hash(bytes),
            },
        );
        Ok(descriptor)
    }
    pub fn cancel(&mut self, s: &str, id: &str, key: &str) -> Api<Value> {
        if self
            .0
            .get(key)
            .is_some_and(|f| f.owner == s && f.thread == id)
        {
            self.0.remove(key);
        }
        Ok(json!({"deleted":true}))
    }
    pub fn take(&mut self, s: &str, id: &str, keys: &Value) -> Api<Vec<PathBuf>> {
        if keys.is_null() {
            return Ok(vec![]);
        }
        let keys = keys
            .as_array()
            .filter(|v| v.len() <= 8)
            .ok_or_else(invalid)?;
        let mut found = vec![];
        for key in keys {
            let k = key.as_str().ok_or_else(invalid)?;
            let f = self
                .0
                .get(k)
                .filter(|f| f.owner == s && f.thread == id && f.expires > now())
                .ok_or_else(invalid)?;
            if found.contains(&k) || !f.unchanged()? {
                return Err(invalid());
            }
            found.push(k)
        }
        Ok(found
            .into_iter()
            .map(|k| {
                let mut f = self.0.remove(k).unwrap();
                f.expires = 0;
                f.path.clone()
            })
            .collect())
    }
}
#[test]
fn boundaries() {
    assert!(kind("../note.md").is_err());
    assert!(kind("private.pem").is_err());
    assert!(list("/tmp", "../").is_err());
    assert!(Uploads::default().take("a", "b", &json!(["bad"])).is_err())
}

// Only explicit message links and attachment records may grant file access.
// The lookup is repeated against the authorized chat when downloading.
fn permitted(path: &Path) -> bool {
    let mut components = path
        .strip_prefix("/private/var/folders")
        .unwrap_or(path)
        .components()
        .peekable();
    while let Some(part) = components.next() {
        match part {
            std::path::Component::RootDir => continue,
            std::path::Component::Normal(n) => {
                let name = n.to_string_lossy();
                if name == ".codex"
                    && components.peek().is_some_and(|c| {
                        matches!(
                            c.as_os_str().to_str(),
                            Some("attachments" | "visualizations")
                        )
                    })
                {
                    continue;
                }
                if !safe(&name) {
                    return false;
                }
            }
            _ => return false,
        }
    }
    true
}
pub fn references(text: &str, parts: &[Value]) -> Vec<Value> {
    let mut files = vec![];
    let mut add = |raw: &str| {
        if files.len() >= 24 || raw.len() > 4096 {
            return;
        }
        let raw = raw.trim().trim_matches(['<', '>']);
        let value = raw
            .strip_prefix("file://")
            .unwrap_or(raw)
            .replace("%20", " ");
        let path = Path::new(&value);
        if !permitted(path) || value.starts_with("//") {
            return;
        }
        let Some(name) = path.file_name().and_then(|n| n.to_str()) else {
            return;
        };
        let Ok(mut kind) = kind(name) else { return };
        if kind != "image" {
            kind = if matches!(
                path.extension()
                    .and_then(|s| s.to_str())
                    .unwrap_or("")
                    .to_lowercase()
                    .as_str(),
                "pdf"
                    | "doc"
                    | "docx"
                    | "xls"
                    | "xlsx"
                    | "ppt"
                    | "pptx"
                    | "zip"
                    | "mp4"
                    | "mp3"
                    | "wav"
                    | "odt"
                    | "ods"
                    | "odp"
                    | "rtf"
                    | "apk"
            ) {
                "document"
            } else {
                "text"
            };
        }
        let id = hash(value.as_bytes());
        if !files.iter().any(|r: &Value| r["id"] == id) {
            files.push(json!({"name":name,"kind":kind,"path":value,"id":id}))
        }
    };
    for p in parts {
        if p["type"] == "localImage" {
            if let Some(path) = p["path"].as_str() {
                add(path)
            }
        }
    }
    let attachments = text.contains("# Files mentioned by the user:")
        || text.contains("# Files pasted by the user:");
    for line in text.lines() {
        if attachments && line.starts_with("## ") {
            if let Some((_, p)) = line.split_once(": ") {
                add(p)
            }
        }
        for link in line.split("](").skip(1) {
            if let Some((path, _)) = link.split_once(')') {
                add(path)
            }
        }
    }
    files
}
pub fn download(turns: &[Value], key: &str, cwd: &str) -> Api<Vec<u8>> {
    use std::io::Read;
    let files = turns
        .iter()
        .flat_map(|v| v["timeline"].as_array().into_iter().flatten())
        .flat_map(|v| v["files"].as_array().into_iter().flatten());
    let target = files
        .filter(|v| v["id"] == key)
        .find_map(|v| v["path"].as_str())
        .ok_or(err(403, "此聊天没有该文件"))?;
    let p = Path::new(cwd).join(target);
    if !p.is_absolute() || !permitted(&p) {
        return Err(invalid());
    }
    let resolved = p.canonicalize().map_err(|_| err(404, "文件已移动"))?;
    if !permitted(&resolved) || p.file_name() != resolved.file_name() {
        return Err(invalid());
    }
    let f = fs::OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NONBLOCK | libc::O_NOFOLLOW)
        .open(resolved)
        .map_err(|_| invalid())?;
    let metadata = f.metadata().map_err(|_| invalid())?;
    if !metadata.is_file() || metadata.len() > MAX_FILE as u64 {
        return Err(invalid());
    }
    let mut buf = Vec::with_capacity(metadata.len() as usize + 1);
    f.take(metadata.len() + 1)
        .read_to_end(&mut buf)
        .map_err(|_| invalid())?;
    if buf.len() as u64 != metadata.len() {
        return Err(invalid());
    }
    Ok(buf)
}
#[test]
fn authorized_reference() {
    let dir = tempfile::Builder::new()
        .prefix("chat-test")
        .tempdir()
        .unwrap();
    let cwd = dir.path().to_str().unwrap();
    fs::write(dir.path().join("notes.txt"), "note").unwrap();
    let files = references(
        "[text](notes.txt) [bad](../.ssh/key.txt) [key](file.pem)",
        &[],
    );
    assert_eq!(files.len(), 1);
    let turns = [json!({"timeline":[{"files":files}]})];
    assert!(download(&turns, "bad", cwd).is_err());
    assert_eq!(download(&turns, &hash(b"notes.txt"), cwd).unwrap(), b"note");
    assert!(references("text without links", &[]).is_empty());
}

#[test]
fn staged_attachment_checks_owner_thread_and_contents() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("note.txt");
    fs::write(&path, b"note").unwrap();
    let mut uploads = Uploads::default();
    uploads.0.insert(
        "key".into(),
        File {
            owner: "a".into(),
            thread: "thread".into(),
            path: path.clone(),
            descriptor: json!({"size":4}),
            expires: now() + 60000,
            digest: hash(b"note"),
        },
    );
    let keys = json!(["key"]);
    assert!(uploads.take("b", "thread", &keys).is_err());
    assert!(uploads.take("a", "other", &keys).is_err());
    assert!(uploads.take("a", "thread", &json!(["key", "key"])).is_err());
    fs::write(&path, b"edit").unwrap();
    assert!(uploads.take("a", "thread", &keys).is_err());
    fs::write(&path, b"note").unwrap();
    assert_eq!(uploads.take("a", "thread", &keys).unwrap(), vec![path]);
    assert!(uploads.take("a", "thread", &keys).is_err());
}
