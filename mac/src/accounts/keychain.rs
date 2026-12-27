// SecItem APIs use the calling executable's identity. No secrets cross a shell,
// environment variable or command line. Separate test/production data roots.
use super::*;
use security_framework::passwords::{
    delete_generic_password, get_generic_password, set_generic_password,
};

pub(super) struct Keychain(String);

fn unavailable() -> Failure {
    err(
        503,
        "无法访问 macOS 登录钥匙串，请解锁或允许 Codex Remote 访问后重试",
    )
}
const NOT_FOUND: i32 = -25300;

impl Keychain {
    pub fn new(root: &Path) -> Api<Self> {
        let root = root.canonicalize().map_err(|_| storage_error())?;
        Ok(Self(format!(
            "dev.k7212519.codexremote.accounts.v1.{}",
            hash(root.as_os_str().as_encoded_bytes())
        )))
    }
    pub fn read(&self, id: &str) -> Api<Value> {
        let bytes = get_generic_password(&self.0, id).map_err(|e| {
            if e.code() == NOT_FOUND {
                err(409, "钥匙串中没有此账号，请重新登录")
            } else {
                unavailable()
            }
        })?;
        let auth = serde_json::from_slice(&bytes).map_err(|_| storage_error())?;
        if profile(&auth)?.id != id {
            return Err(storage_error());
        }
        Ok(auth)
    }
    pub fn put(&self, id: &str, auth: &Value) -> Api<()> {
        if profile(auth)?.id != id {
            return Err(storage_error());
        }
        let data = serde_json::to_vec(auth).map_err(|_| storage_error())?;
        set_generic_password(&self.0, id, &data).map_err(|_| unavailable())?;
        if self.read(id)? != *auth {
            return Err(unavailable());
        }
        Ok(())
    }
    pub fn remove(&self, id: &str) -> Api<()> {
        match delete_generic_password(&self.0, id) {
            Ok(()) => Ok(()),
            Err(e) if e.code() == NOT_FOUND => Ok(()),
            Err(_) => Err(unavailable()),
        }
    }
}
