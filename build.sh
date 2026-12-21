#!/bin/bash
# Compile thermo.swift into ThermoScan.app. Not needed after editing dashboard.html; just restart.
set -euo pipefail
cd "$(dirname "$0")"
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
swiftc -O thermo.swift -o "$tmp/scan"
mkdir -p ThermoScan.app/Contents/MacOS
cp Info.plist ThermoScan.app/Contents/Info.plist
cp "$tmp/scan" ThermoScan.app/Contents/MacOS/scan
codesign -s - -f ThermoScan.app 2>/dev/null
echo "Built ThermoScan.app. macOS will ask you to allow Bluetooth again, because the app changed."
