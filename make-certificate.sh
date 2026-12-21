#!/bin/bash
# Run once, so macOS stops asking about Bluetooth after every rebuild.
# Creates a certificate for signing code on this Mac only and keeps it in your login keychain. It isn't added to
# the trusted certificates. To undo, delete "ThermoScan Local Signing" in Keychain Access.
set -euo pipefail
name="ThermoScan Local Signing"
if security find-identity -p codesigning | grep -q "\"$name\""; then echo "You already have it."; exit; fi
umask 077
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
cat > "$tmp/config" <<END
[req]
distinguished_name = dn
x509_extensions = ext
prompt = no
[dn]
CN = $name
[ext]
basicConstraints = critical, CA:false
keyUsage = critical, digitalSignature
extendedKeyUsage = critical, codeSigning
END
pass="$(uuidgen)"
/usr/bin/openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -config "$tmp/config" -keyout "$tmp/key" -out "$tmp/cert" 2>/dev/null
/usr/bin/openssl pkcs12 -export -inkey "$tmp/key" -in "$tmp/cert" -name "$name" -passout "pass:$pass" -out "$tmp/both.p12"
security import "$tmp/both.p12" -k "$(security login-keychain | tr -d ' "')" -P "$pass" -T /usr/bin/codesign
echo "Done. Now run ./build.sh. If macOS asks whether codesign may use the key, choose Always Allow."
