#!/bin/bash
# Install WhisperFlow.app to /Applications and run it as a launchd LaunchAgent
# (starts at login, restarts if it ever exits). Idempotent: safe to re-run after a rebuild.
#
# Usage: bash app/install.sh [hotkey_keycode]
#   58 = Left Option (default), 61 = Right Option
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$HERE/.." && pwd)"
SRC_APP="$HERE/build/WhisperFlow.app"
DEST_APP="/Applications/WhisperFlow.app"
PY="$REPO/engine/whisperflow/.venv-engine/bin/python"
ENGINE_CWD="$REPO/engine"
LABEL="com.whisperflow.shell"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
STATE="$HOME/Library/Application Support/WhisperFlow"
HOTKEY="${1:-58}"

[ -d "$SRC_APP" ] || { echo "FATAL: build first (bash app/build.sh)"; exit 1; }
[ -x "$PY" ] || { echo "FATAL: engine venv missing at $PY (run: bash engine/whisperflow/setup_venv.sh)"; exit 1; }

echo "[install] copying app → $DEST_APP"
rm -rf "$DEST_APP"
cp -R "$SRC_APP" "$DEST_APP"
# locally built apps have no quarantine flag, but be safe
xattr -dr com.apple.quarantine "$DEST_APP" 2>/dev/null || true

mkdir -p "$STATE"
chmod -R go-rwx "$STATE"   # transcripts, audio backups and dictionary: owner only
CFG="$STATE/config.json"
if [ ! -f "$CFG" ]; then
  echo "[install] writing default config.json (hotkey=$HOTKEY)"
  cat > "$CFG" <<JSON
{
  "engine": "pywhispercpp",
  "cleanup_mode": "regex",
  "hotkey_keycode": $HOTKEY,
  "pause_hold_seconds": 1.0,
  "preroll_seconds": 0.75,
  "stream_preview": true,
  "stream_interval_ms": 550,
  "python_path": "$PY",
  "engine_cwd": "$ENGINE_CWD"
}
JSON
fi

echo "[install] writing LaunchAgent $PLIST"
mkdir -p "$HOME/Library/LaunchAgents"
cat > "$PLIST" <<PLISTEOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key><string>$LABEL</string>
    <key>ProgramArguments</key>
    <array>
        <string>$DEST_APP/Contents/MacOS/WhisperShell</string>
    </array>
    <key>EnvironmentVariables</key>
    <dict>
        <key>WHISPERSHELL_PYTHON</key><string>$PY</string>
        <key>WHISPERSHELL_ENGINE_CWD</key><string>$ENGINE_CWD</string>
        <key>WHISPERSHELL_HOTKEY</key><string>$HOTKEY</string>
    </dict>
    <key>RunAtLoad</key><true/>
    <key>KeepAlive</key><true/>
    <key>ProcessType</key><string>Interactive</string>
    <key>LimitLoadToSessionType</key><string>Aqua</string>
    <key>StandardErrorPath</key><string>$STATE/launchd.err.log</string>
    <key>StandardOutPath</key><string>$STATE/launchd.out.log</string>
</dict>
</plist>
PLISTEOF

echo "[install] (re)starting the launchd agent"
launchctl bootout "gui/$UID/$LABEL" 2>/dev/null || true
pkill -x WhisperShell 2>/dev/null || true   # a hand-started copy is not launchd's to stop
sleep 1   # let the old instance exit so the single-instance guard doesn't trip
launchctl enable "gui/$UID/$LABEL" 2>/dev/null || true
launchctl bootstrap "gui/$UID" "$PLIST"   # RunAtLoad starts it once

echo "[install] DONE. Hotkey keycode=$HOTKEY ($([ "$HOTKEY" = 61 ] && echo 'Right Option' || echo 'Left Option'))."
echo "[install] Now allow WhisperFlow in System Settings → Privacy & Security:"
echo "          • Microphone   • Accessibility   • Input Monitoring"
echo "[install] Logs:  tail -f \"$STATE/shell.log\" \"$STATE/engine.log\""
