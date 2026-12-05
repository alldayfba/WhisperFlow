#!/bin/bash
# Remove WhisperFlow: stop the launchd agent, delete the app and the agent plist.
# Pass --all to also delete your dictionary, history and the downloaded model.
set -uo pipefail
LABEL="com.whisperflow.shell"
launchctl bootout "gui/$UID/$LABEL" 2>/dev/null && echo "[uninstall] agent stopped" || echo "[uninstall] agent was not loaded"
pkill -x WhisperShell 2>/dev/null || true
rm -rf /Applications/WhisperFlow.app "$HOME/Library/LaunchAgents/$LABEL.plist"
echo "[uninstall] removed /Applications/WhisperFlow.app and the LaunchAgent"
if [ "${1:-}" = "--all" ]; then
  rm -rf "$HOME/Library/Application Support/WhisperFlow"
  echo "[uninstall] removed ~/Library/Application Support/WhisperFlow (dictionary, history, model)"
else
  echo "[uninstall] kept ~/Library/Application Support/WhisperFlow (run with --all to delete it)"
fi
echo "[uninstall] The 'WhisperShell Dev' signing cert stays in your login keychain; delete it in Keychain Access if you like."
