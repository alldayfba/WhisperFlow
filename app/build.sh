#!/bin/bash
# Compile the Swift shell, assemble WhisperShell.app, and codesign it with the stable
# self-signed identity, so macOS permissions survive rebuilds. Calls make_cert.sh.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$HERE"

CN="WhisperShell Dev"
APP="$HERE/build/WhisperFlow.app"   # one name everywhere: app, menu, Spotlight
VERSION="2.0"

bash "$HERE/make_cert.sh"

echo "[build] swift build -c release"
swift build -c release
BIN="$HERE/.build/release/WhisperShell"
[ -x "$BIN" ] || { echo "[build] FATAL: binary not produced" >&2; exit 1; }

echo "[build] assembling $APP"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/WhisperShell"

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleIdentifier</key><string>com.whisperflow.shell</string>
    <key>CFBundleName</key><string>WhisperShell</string>
    <key>CFBundleDisplayName</key><string>WhisperFlow</string>
    <key>CFBundleExecutable</key><string>WhisperShell</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>$VERSION</string>
    <key>CFBundleVersion</key><string>1</string>
    <key>LSMinimumSystemVersion</key><string>13.0</string>
    <key>LSUIElement</key><true/>
    <key>NSPrincipalClass</key><string>NSApplication</string>
    <key>NSHighResolutionCapable</key><true/>
    <key>NSMicrophoneUsageDescription</key>
    <string>WhisperFlow uses the microphone to transcribe your dictation on device.</string>
</dict>
</plist>
PLIST

echo "[build] codesign with '$CN' (stable identity — TCC persists across rebuilds)"
# No hardened runtime: local self-signed identity, launchd-launched, never quarantined.
codesign --force --sign "$CN" --identifier com.whisperflow.shell --timestamp=none "$APP"

echo "[build] verify signature"
codesign -dvvv "$APP" 2>&1 | grep -iE "Authority|Identifier=|Signature" | head
codesign --verify --verbose=2 "$APP" 2>&1 || true

echo "[build] DONE → $APP"
