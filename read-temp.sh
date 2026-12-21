#!/bin/bash
# Read the ThermoPro TP920. Usage: ./read-temp.sh [readings, default 5; 0 = until Ctrl-C]
# macOS only grants Bluetooth to an app, so this launches ThermoScan.app and relays its output.
# The log sits outside ~/Documents because launchd isn't allowed to open files there.
here="$(cd "$(dirname "$0")" && pwd)"
[ -d "$here/ThermoScan.app" ] || "$here/build.sh" >&2 || exit 1
log="$(mktemp -t thermo)" || exit 1
open -n --stdout "$log" --stderr "$log" "$here/ThermoScan.app" --args "${1:-5}" --log "$log" || exit 1
trap 'pkill -f -- "--log $log"; rm -f "$log"' EXIT
trap 'exit 130' INT TERM
tail -n +1 -f "$log" | while IFS= read -r line; do
  [ "$line" = DONE ] && { pkill -f "tail -n \+1 -f $log"; break; }
  printf '%s\n' "$line"
done
