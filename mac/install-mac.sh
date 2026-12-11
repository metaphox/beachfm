#!/bin/bash
# Install the Beach FM agent as a LaunchAgent (runs while you are logged in).
# Usage: bash install-mac.sh
set -euo pipefail
SRC="$(cd "$(dirname "$0")" && pwd)"
DEST="$HOME/.beachfm"
LABEL="jp.beachfm.agent"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
step() { printf '\n==> %s\n' "$*"; }

[[ -x /usr/bin/python3 ]] && /usr/bin/python3 -c 'import sys' 2>/dev/null || {
  echo "Needs Apple's python3 (Xcode or: xcode-select --install)"; exit 1; }

step "Copying files to $DEST"
mkdir -p "$DEST" "$HOME/Library/LaunchAgents"
cp "$SRC/beachfm-agent.py" "$DEST/beachfm-agent.py"
if [[ -f "$DEST/config.json" ]] && ! grep -q '"speakers"' "$DEST/config.json"; then
  mv "$DEST/config.json" "$DEST/config.pyatv-old.json"   # from the earlier pyatv version
fi
[[ -f "$DEST/config.json" ]] || cp "$SRC/config.example.json" "$DEST/config.json"

step "Installing LaunchAgent $LABEL"
cat > "$PLIST" <<PL
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$LABEL</string>
  <key>ProgramArguments</key>
  <array>
    <string>/usr/bin/python3</string>
    <string>$DEST/beachfm-agent.py</string>
    <string>serve</string>
  </array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>StandardOutPath</key><string>$DEST/agent.log</string>
  <key>StandardErrorPath</key><string>$DEST/agent.log</string>
</dict>
</plist>
PL
launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true
launchctl bootstrap "gui/$(id -u)" "$PLIST"
sleep 2
curl -fsS -m 5 http://127.0.0.1:8789/status >/dev/null && echo "Agent is running on http://127.0.0.1:8789"

step "AirPlay speakers Music can see (macOS may ask to let python3 control Music: click OK)"
/usr/bin/python3 "$DEST/beachfm-agent.py" devices || true

cat <<TXT

Next:
  1. Put your stereo pair's name from the list above in $DEST/config.json  ("speakers")
  2. Test:  curl -X POST http://127.0.0.1:8789/start      (approve the "control Music" prompt if it appears)
            curl -X POST http://127.0.0.1:8789/stop
  3. Homebridge (homebridge-script2) switch for Siri:

{
  "platform": "Script2Platform",
  "on_off_switches": [
    {
      "name": "Beach FM",
      "on": "curl -fsS -m 120 -X POST http://127.0.0.1:8789/start",
      "off": "curl -fsS -m 15 -X POST http://127.0.0.1:8789/stop",
      "state": "curl -fsS -m 10 http://127.0.0.1:8789/status",
      "polling": true,
      "polling_interval": 15000,
      "command_timeout": 125000,
      "homekit_set_ack_timeout_ms": 3000,
      "unique_serial": "beachfm-1"
    }
  ]
}
TXT
