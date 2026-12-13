#!/bin/bash
# Makes a self-signed code-signing certificate and puts it in a keychain. setup-signing.sh runs it once, for the real
# one; test-update.sh uses a throwaway keychain.
#
#   ./Scripts/make-certificate.sh <name> <keychain> [backup.p12]
#
# BACKUP_PASSWORD protects the backup. KEYCHAIN_PASSWORD is for the throwaway; without it, macOS asks.
set -euo pipefail
umask 077
NAME=${1:?usage: make-certificate.sh name keychain [backup.p12]}
KEYCHAIN=${2:?usage: make-certificate.sh name keychain [backup.p12]}
# macOS's own: the files from newer versions of OpenSSL can't be imported.
OPENSSL=/usr/bin/openssl
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

cat > "$WORK/certificate.conf" <<CONF
[req]
distinguished_name = name
x509_extensions = signing
prompt = no
[name]
CN = $NAME
[signing]
basicConstraints = critical,CA:false
keyUsage = critical,digitalSignature
extendedKeyUsage = critical,codeSigning
CONF
# Twenty years, because a new certificate makes everyone's Mac ask for its permissions again.
"$OPENSSL" req -x509 -newkey rsa:3072 -sha256 -nodes -days 7300 -config "$WORK/certificate.conf" \
  -keyout "$WORK/key.pem" -out "$WORK/certificate.pem" 2>/dev/null
pack() { P12_PASSWORD=$1 "$OPENSSL" pkcs12 -export -name "$NAME" -inkey "$WORK/key.pem" -in "$WORK/certificate.pem" -passout env:P12_PASSWORD -out "$2"; }
# The backup first, so there's never a certificate without one.
if [ -n "${3:-}" ]; then pack "${BACKUP_PASSWORD:?BACKUP_PASSWORD is empty}" "$3"; fi
ONCE=$("$OPENSSL" rand -hex 16)
pack "$ONCE" "$WORK/import.p12"
# Only codesign may use the key, and it doesn't have to ask each time.
security import "$WORK/import.p12" -k "$KEYCHAIN" -P "$ONCE" -T /usr/bin/codesign >/dev/null
security set-key-partition-list -S apple-tool:,apple:,codesign: -s -l "$NAME" ${KEYCHAIN_PASSWORD:+-k "$KEYCHAIN_PASSWORD"} "$KEYCHAIN" >/dev/null
