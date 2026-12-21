#!/bin/bash
# ./dashboard.sh         start the dashboard and open it
# ./dashboard.sh start   start it without opening a browser
# ./dashboard.sh stop    stop it and release the thermometer
# ./dashboard.sh web     try the hosted version: Chrome talks to the thermometer itself (Ctrl-C to end)
here="$(cd "$(dirname "$0")" && pwd)"
url=http://127.0.0.1:8920
running() { curl -s -m 2 -o /dev/null "$url/api/state"; }
if [ "$1" = stop ]; then pkill -f 'ThermoScan.app/Contents/MacOS/scan serve' && echo "Stopped" || echo "Not running"; exit; fi
if [ "$1" = web ]; then
  pkill -f 'ThermoScan.app/Contents/MacOS/scan serve'  # only one program can hold the thermometer
  dir="$(mktemp -d)" && cp "$here/dashboard.html" "$dir/index.html" || exit 1
  (sleep 1; open -a "Google Chrome" http://localhost:8921) &
  echo "Hosted version: http://localhost:8921"
  exec python3 -m http.server 8921 --bind 127.0.0.1 --directory "$dir"
fi
if ! running; then
  app="$here/ThermoScan.app/Contents/MacOS/scan"  # rebuild if the code is newer, because the page and the app must match
  [ -x "$app" ] && [ -z "$(find "$here" -maxdepth 1 -name '*.swift' -newer "$app")" ] || "$here/build.sh" || exit 1
  # The app isn't allowed to read ~/Documents, so hand it a copy of the page.
  page="${TMPDIR:-/tmp}/thermometer-dashboard.html"
  cp "$here/dashboard.html" "$page" || exit 1
  open -n "$here/ThermoScan.app" --args serve 8920 "$page" || exit 1
  for _ in $(seq 50); do running && break; sleep 0.2; done
  running || { echo "The dashboard didn't start" >&2; exit 1; }
fi
echo "Dashboard: $url"
[ "$1" = start ] || open "$url"
