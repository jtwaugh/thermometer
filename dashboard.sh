#!/bin/bash
# ./dashboard.sh         start the dashboard and open it
# ./dashboard.sh start   start it without opening a browser
# ./dashboard.sh stop    stop it and release the thermometer
# ./dashboard.sh phone   let your phone open the dashboard, over your Tailscale network (phone off to undo)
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
if [ "$1" = phone ]; then
  ts="$(command -v tailscale || echo /Applications/Tailscale.app/Contents/MacOS/Tailscale)"
  [ -x "$ts" ] || { echo "Install Tailscale on this Mac and your phone, and sign in to both with the same account: https://tailscale.com/download" >&2; exit 1; }
  if [ "$2" = off ]; then
    defaults delete local.thermoscan phoneAddress 2>/dev/null; defaults delete local.thermoscan phoneLogin 2>/dev/null
    "$ts" serve --https=443 off && echo "Your phone can't open the dashboard any more"; exit
  fi
  who="$("$ts" status --json | python3 -c 'import json, sys; s = json.load(sys.stdin); me = s["Self"]; print(me["DNSName"].rstrip("."), s["User"][str(me["UserID"])]["LoginName"])')" \
    && [ -n "${who% *}" ] || { echo "Open Tailscale and sign in first" >&2; exit 1; }
  serving="$("$ts" serve status --json)" || exit 1
  if printf '%s' "$serving" | grep -q '"Proxy"\|"Path"\|"Text"\|"TCPForward"' && ! printf '%s' "$serving" | grep -q '127.0.0.1:8920'; then
    echo "Tailscale is already sharing something else from this Mac, and this would replace it. See: tailscale serve status" >&2; exit 1
  fi
  "$ts" serve --bg 8920 || exit 1  # to your own private network only, never the internet
  defaults write local.thermoscan phoneAddress "${who% *}"; defaults write local.thermoscan phoneLogin "${who#* }"
  "$0" start || exit 1
  echo "On your phone, open https://${who% *} and tap \"Get alerts here\". Only ${who#* } can open it."
  exit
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
