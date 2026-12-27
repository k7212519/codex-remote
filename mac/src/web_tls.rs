use crate::*;
use openssl::{asn1::Asn1Time, pkey::PKey, x509::X509};
const FILE: &str = "secrets/web-tls.local.json";

pub fn load(root: &Path) -> Api<Value> {
    let v = identity::read(&root.join(FILE), json!({"enabled":false}))
        .map_err(|_| err(500, "网页证书配置读取失败"))?;
    if !v["enabled"].is_boolean() {
        return Err(err(500, "网页证书设置无效"));
    }
    Ok(v)
}

fn pem(path: &Value) -> Api<Vec<u8>> {
    let path = Path::new(path.as_str().unwrap_or_default());
    if !path.is_absolute()
        || !path
            .metadata()
            .is_ok_and(|m| m.is_file() && m.len() <= 1024 * 1024)
    {
        return Err(err(
            400,
            "请填写本机 PEM 文件的绝对路径（每个文件不超过 1 MiB）",
        ));
    }
    fs::read(path).map_err(|_| err(400, "无法读取证书或私钥文件"))
}
pub fn validate(v: &Value) -> Api<Option<String>> {
    if v["enabled"] == false {
        return Ok(None);
    }
    let cert = X509::from_pem(&pem(&v["cert"])?)
        .map_err(|_| err(400, "请提供 PEM 证书链，站点证书放在第一项"))?;
    let key = PKey::private_key_from_pem_passphrase(&pem(&v["key"])?, b"")
        .map_err(|_| err(400, "请提供未加密的 PEM 私钥"))?;
    if !cert.public_key().is_ok_and(|k| k.public_eq(&key)) {
        return Err(err(400, "证书和私钥不匹配"));
    }
    let now = Asn1Time::days_from_now(0).map_err(|_| err(500, "系统时间不可用"))?;
    if cert.not_before() > now.as_ref() || cert.not_after() <= now.as_ref() {
        return Err(err(400, "证书已过期或尚未生效"));
    }
    let name = v["domain"].as_str().unwrap_or_default();
    if !name.is_empty() {
        if name.len() > 253
            || name.split('.').any(|s| {
                s.is_empty()
                    || s.len() > 63
                    || s.starts_with('-')
                    || s.ends_with('-')
                    || !s.bytes().all(|c| c.is_ascii_alphanumeric() || c == b'-')
            })
        {
            return Err(err(400, "请输入域名，不含协议、路径或端口"));
        }
        let wildcard = name.split_once('.').map(|(_, tail)| format!("*.{tail}"));
        let matches = cert.subject_alt_names().is_some_and(|names| {
            names.iter().any(|n| {
                n.dnsname().is_some_and(|dns| {
                    dns.eq_ignore_ascii_case(name)
                        || wildcard
                            .as_ref()
                            .is_some_and(|w| dns.eq_ignore_ascii_case(w))
                })
            })
        });
        if !matches {
            return Err(err(400, "证书不包含填写的域名"));
        }
    }
    Ok(Some(hash(
        &cert.to_der().map_err(|_| err(400, "证书无效"))?,
    )))
}
pub fn save(root: &Path, input: &Value) -> Api<()> {
    let v = match input["enabled"].as_bool() {
        Some(true) => {
            json!({"enabled":true,"cert":input["cert"].as_str(),"key":input["key"].as_str(),"domain":input["domain"].as_str().unwrap_or_default().trim().to_ascii_lowercase()})
        }
        Some(false) => json!({"enabled":false}),
        None => return Err(err(400, "请选择网页协议")),
    };
    validate(&v)?;
    identity::private(&root.join("secrets"))
        .and_then(|_| identity::save(&root.join(FILE), &serde_json::to_vec(&v)?))
        .map_err(|_| err(500, "保存网页协议失败"))
}
