#!/usr/bin/env bash
# One-time: create the self-signed "MeetRecorder Dev" code-signing identity in the login keychain.
# A stable identity keeps macOS microphone / system-audio permissions across rebuilds.
set -euo pipefail
NAME="MeetRecorder Dev"

if security find-identity -p codesigning | grep -q "$NAME"; then
    echo "Identity \"$NAME\" sudah ada."
    exit 0
fi

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
cat > "$TMP/cert.cnf" <<EOF
[req]
distinguished_name = dn
x509_extensions = ext
prompt = no
[dn]
CN = $NAME
[ext]
basicConstraints = critical, CA:false
keyUsage = critical, digitalSignature
extendedKeyUsage = critical, codeSigning
EOF

openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -config "$TMP/cert.cnf" \
    -keyout "$TMP/key.pem" -out "$TMP/cert.pem" 2>/dev/null
openssl pkcs12 -export -legacy -name "$NAME" -inkey "$TMP/key.pem" -in "$TMP/cert.pem" \
    -out "$TMP/identity.p12" -passout pass:meetrec
security import "$TMP/identity.p12" -k ~/Library/Keychains/login.keychain-db -P meetrec -T /usr/bin/codesign

security find-identity -p codesigning | grep "$NAME"
echo "Selesai. Build app: ./scripts/build-app.sh"
