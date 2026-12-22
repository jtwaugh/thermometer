#!/bin/bash
# Compile the Swift files into ThermoScan.app. Not needed after editing dashboard.html; just restart.
# Nothing is installed unless the checks pass.
set -euo pipefail
cd "$(dirname "$0")"
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
swiftc -O *.swift -o "$tmp/scan" & compiling=$!
if command -v node >/dev/null; then node check_page.mjs || { wait $compiling; exit 1; }
else echo "Node isn't installed, so the page's checks were SKIPPED. The Mac app's own checks still run."; fi
wait $compiling
"$tmp/scan" check
mkdir -p ThermoScan.app/Contents/MacOS
cp Info.plist ThermoScan.app/Contents/Info.plist
rm -f ThermoScan.app/Contents/MacOS/scan  # macOS kills a running copy, such as one an AI app started, if its file changes
cp "$tmp/scan" ThermoScan.app/Contents/MacOS/scan
# With the certificate from make-certificate.sh, macOS recognises each rebuild as the same app.
identity="$(security find-identity -p codesigning | awk '/"ThermoScan Local Signing"/ {print $2; exit}')"
codesign -s "${identity:--}" -f ThermoScan.app 2>/dev/null || { echo "Signing failed" >&2; exit 1; }
if [ -n "$identity" ]; then echo "Built ThermoScan.app."
else echo "Built ThermoScan.app. macOS will ask you to allow Bluetooth again, because the app changed. ./make-certificate.sh stops that."; fi
