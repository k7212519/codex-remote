#!/bin/bash
# One per user. Never rotate a previously provisioned signing identity implicitly.
set -euo pipefail
umask 077
name="Codex Remote Local Signing"
if security find-certificate -c "$name" >/dev/null 2>&1; then
  echo "已存在本机签名证书，保留原身份。"
  exit 0
fi
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cd "$tmp"
cat > profile.cnf <<'EOF'
[req]
distinguished_name = dn
prompt = no
x509_extensions = signing
[dn]
CN = Codex Remote Local Signing
[signing]
basicConstraints = critical,CA:false
keyUsage = critical,digitalSignature
extendedKeyUsage = critical,codeSigning
subjectKeyIdentifier = hash
EOF
openssl req -config profile.cnf -newkey rsa:3072 -nodes -x509 -days 3650 -sha256 -keyout local.key -out local.crt 2>generate.log
# Only accessible inside the private temporary directory. macOS imports PKCS#12.
secret=$(openssl rand -hex 24)
openssl pkcs12 -export -inkey local.key -in local.crt -out local.p12 -name "$name" -passout "pass:$secret" -keypbe PBE-SHA1-3DES -certpbe PBE-SHA1-3DES -macalg sha1
security import local.p12 -k "$HOME/Library/Keychains/login.keychain-db" -P "$secret" -T /usr/bin/codesign
