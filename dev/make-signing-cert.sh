#!/bin/bash
# Creates a self-signed code-signing certificate called "DataArm Dev" in your login keychain.
#
# Why: without a fixed certificate every build of DataArm looks like a different app to macOS,
# so the Keychain asks again for every password DataArm saved. With it, a new build is the same app
# and the Keychain does not ask.
#
# Run it yourself, once:   bash dev/make-signing-cert.sh
# Every DMG you share must be built on the Mac that has this certificate. If the certificate is lost,
# people are asked once more for each saved password after the next update.
# It only affects this Mac. To undo: delete "DataArm Dev" in Keychain Access.
set -euo pipefail

NAME="DataArm Dev"
if security find-identity -p codesigning | grep -q "\"$NAME\""; then
    echo "\"$NAME\" already exists. Nothing to do."
    exit 0
fi

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

cat > "$WORK/cert.cnf" <<EOF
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
EOF

# The key never leaves this Mac. The .p12 password only protects the temp file for a few seconds.
P12_PASS="$(uuidgen)"
/usr/bin/openssl req -x509 -newkey rsa:2048 -nodes -days 3650 \
    -keyout "$WORK/key.pem" -out "$WORK/cert.pem" -config "$WORK/cert.cnf" 2>/dev/null
/usr/bin/openssl pkcs12 -export -inkey "$WORK/key.pem" -in "$WORK/cert.pem" \
    -name "$NAME" -out "$WORK/id.p12" -passout "pass:$P12_PASS" 2>/dev/null

KEYCHAIN="$HOME/Library/Keychains/login.keychain-db"
security import "$WORK/id.p12" -k "$KEYCHAIN" -P "$P12_PASS" -T /usr/bin/codesign

# The certificate is not marked as trusted. Signing works without that, and the Keychain only
# compares the certificate itself, so no Mac password is needed here.
if security find-identity -p codesigning | grep -q "\"$NAME\""; then
    echo "Done. Now run:  make app"
    echo "The first build asks once to let codesign use the new key. Choose \"Always Allow\"."
else
    echo "The certificate was added but macOS does not list it for code signing."
    exit 1
fi
