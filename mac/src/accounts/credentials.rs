// Only the local manager reads these files. The scheduler can scan the index
// without loading credentials for unrelated accounts.
use super::*;
use std::os::unix::fs::PermissionsExt;

pub(super) struct Credentials(PathBuf);

impl Credentials {
    pub fn new(root: &Path) -> Api<Self> {
        let secrets = root.join("secrets");
        identity::private(&secrets).map_err(|_| storage_error())?;
        let dir = secrets.join("accounts");
        identity::private(&dir).map_err(|_| storage_error())?;
        Ok(Self(dir))
    }

    // Callers pass a validated index key or a freshly computed profile ID.
    fn path(&self, id: &str) -> PathBuf {
        self.0.join(format!("{id}.local.json"))
    }

    pub fn exists(&self, id: &str) -> bool {
        self.path(id).symlink_metadata().is_ok_and(|m| m.is_file())
    }

    pub fn read(&self, id: &str) -> Api<Value> {
        let file = fs::OpenOptions::new()
            .read(true)
            .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
            .open(self.path(id))
            .map_err(|e| match e.kind() {
                std::io::ErrorKind::NotFound => err(409, "缺少本地登录，请重新添加该账号"),
                _ => storage_error(),
            })?;
        let meta = file.metadata().map_err(|_| storage_error())?;
        if !meta.is_file() || meta.permissions().mode() & 0o077 != 0 {
            return Err(storage_error());
        }
        let auth =
            serde_json::from_reader(std::io::BufReader::new(file)).map_err(|_| storage_error())?;
        if profile(&auth)?.id != id {
            return Err(storage_error());
        }
        Ok(auth)
    }

    pub fn put(&self, id: &str, auth: &Value) -> Api<()> {
        if profile(auth)?.id != id {
            return Err(storage_error());
        }
        identity::save(&self.path(id), auth.to_string().as_bytes()).map_err(|_| storage_error())?;
        if self.read(id)? != *auth {
            return Err(storage_error());
        }
        Ok(())
    }

    pub fn remove(&self, id: &str) -> Api<()> {
        match fs::remove_file(self.path(id)) {
            Ok(()) => Ok(()),
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(()),
            Err(_) => Err(storage_error()),
        }
    }
}
