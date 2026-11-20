#!/bin/bash
# Creates a self-signed code signing certificate, "Sharpen Development", in
# the login keychain. scripts/build.sh signs with it, so that macOS keeps
# the screen recording permission across rebuilds (it is tied to the
# signature, and an ad-hoc signature changes with every build).
#
# Run once, outside any sandbox. Afterwards, rebuild and allow screen
# recording one last time.
set -euo pipefail

NAME="Sharpen Development"
if security find-certificate -c "$NAME" >/dev/null 2>&1; then
    echo "'$NAME' already exists"
    exit 0
fi

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
cat > "$tmp/cert.cnf" <<CONF
[req]
distinguished_name = dn
x509_extensions = ext
prompt = no
[dn]
CN = $NAME
[ext]
basicConstraints = critical,CA:false
keyUsage = critical,digitalSignature
extendedKeyUsage = critical,codeSigning
CONF

# The system's LibreSSL writes PKCS#12 files that `security import` reads.
/usr/bin/openssl req -x509 -newkey rsa:2048 -nodes -days 3650 \
    -keyout "$tmp/key.pem" -out "$tmp/cert.pem" -config "$tmp/cert.cnf" 2>/dev/null
/usr/bin/openssl pkcs12 -export -inkey "$tmp/key.pem" -in "$tmp/cert.pem" \
    -out "$tmp/identity.p12" -passout pass:sharpen
security import "$tmp/identity.p12" -k "$HOME/Library/Keychains/login.keychain-db" \
    -P sharpen -T /usr/bin/codesign
echo "Created '$NAME'. Rebuild with scripts/build.sh."
