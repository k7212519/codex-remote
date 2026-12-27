use anyhow::{Result, ensure};
use openssl::{
    asn1::Asn1Time,
    bn::BigNum,
    hash::MessageDigest,
    pkcs12::Pkcs12,
    pkey::PKey,
    rsa::Rsa,
    ssl::{SslAcceptor, SslMethod, SslVersion},
    x509::{X509, X509NameBuilder, extension::SubjectAlternativeName},
};
use serde_json::{Value, json};
use std::{fs, io::Write, os::unix::fs::PermissionsExt, path::Path};
use uuid::Uuid;

pub fn random<const N: usize>() -> String {
    let mut b = [0; N];
    getrandom::fill(&mut b).expect("system RNG unavailable");
    b.iter().map(|byte| format!("{byte:02x}")).collect()
}
pub fn private(dir: &Path) -> Result<()> {
    fs::create_dir_all(dir)?;
    ensure!(dir.symlink_metadata()?.is_dir(), "配置目录不可使用链接");
    fs::set_permissions(dir, fs::Permissions::from_mode(0o700))?;
    Ok(())
}
pub fn save(path: &Path, bytes: &[u8]) -> Result<()> {
    let mut f = tempfile::NamedTempFile::new_in(path.parent().unwrap())?;
    f.write_all(bytes)?;
    f.as_file().sync_all()?;
    f.persist(path)?;
    Ok(())
}
pub fn read(path: &Path, default: Value) -> Result<Value> {
    match fs::read(path) {
        Ok(b) => Ok(serde_json::from_slice(&b)?),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(default),
        Err(e) => Err(e.into()),
    }
}
pub struct Identity {
    pub tls: SslAcceptor,
    pub id: String,
    pub fingerprint: String,
}
impl Identity {
    pub fn load(root: &Path) -> Result<Self> {
        let dir = root.join("secrets");
        private(&dir)?;
        let file = dir.join("gateway-identity.local.json");
        let archive = dir.join("gateway.p12");
        let public = dir.join("gateway.crt");
        if !file.try_exists()? {
            ensure!(
                !archive.try_exists()? && !public.try_exists()?,
                "原证书不完整，未覆盖"
            );
            let pass = random::<32>();
            let key = PKey::from_rsa(Rsa::generate(3072)?)?;
            let mut name = X509NameBuilder::new()?;
            name.append_entry_by_text("CN", "Codex Remote")?;
            let name = name.build();
            let mut x = X509::builder()?;
            x.set_version(2)?;
            let serial = BigNum::from_hex_str(&random::<16>())?.to_asn1_integer()?;
            x.set_serial_number(&serial)?;
            x.set_subject_name(&name)?;
            x.set_issuer_name(&name)?;
            x.set_pubkey(&key)?;
            x.set_not_before(Asn1Time::days_from_now(0)?.as_ref())?;
            x.set_not_after(Asn1Time::days_from_now(1825)?.as_ref())?;
            let san = SubjectAlternativeName::new()
                .dns("codex-remote.local")
                .build(&x.x509v3_context(None, None))?;
            x.append_extension(san)?;
            x.sign(&key, MessageDigest::sha256())?;
            let cert = x.build();
            let pfx = Pkcs12::builder()
                .name("Codex Remote")
                .pkey(&key)
                .cert(&cert)
                .build2(&pass)?;
            save(&archive, &pfx.to_der()?)?;
            save(&public, &cert.to_pem()?)?;
            save(
                &file,
                &serde_json::to_vec(
                    &json!({"deviceId":Uuid::new_v4().to_string(),"password":pass}),
                )?,
            )?;
        }
        let row = read(&file, Value::Null)?;
        let parsed = Pkcs12::from_der(&fs::read(archive)?)?.parse2(
            row["password"]
                .as_str()
                .ok_or_else(|| anyhow::anyhow!("缺少证书密码"))?,
        )?;
        let cert = parsed.cert.ok_or_else(|| anyhow::anyhow!("缺少证书"))?;
        ensure!(
            cert.to_der()? == X509::from_pem(&fs::read(public)?)?.to_der()?,
            "证书不匹配"
        );
        let mut tls = SslAcceptor::mozilla_intermediate_v5(SslMethod::tls())?;
        tls.set_min_proto_version(Some(SslVersion::TLS1_2))?;
        tls.set_certificate(&cert)?;
        tls.set_private_key(
            parsed
                .pkey
                .as_ref()
                .ok_or_else(|| anyhow::anyhow!("缺少私钥"))?,
        )?;
        tls.check_private_key()?;
        Ok(Self {
            tls: tls.build(),
            id: row["deviceId"]
                .as_str()
                .filter(|v| !v.is_empty())
                .ok_or_else(|| anyhow::anyhow!("缺少设备身份"))?
                .into(),
            fingerprint: crate::hash(&cert.to_der()?),
        })
    }
}
