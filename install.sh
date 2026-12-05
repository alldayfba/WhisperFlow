#!/bin/bash
# One-shot install: engine venv → build the app → install + start it.
# Usage: bash install.sh [hotkey_keycode]   (58 = Left Option, default; 61 = Right Option)
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

command -v swift >/dev/null 2>&1 || { echo "Need Apple's command line tools: xcode-select --install"; exit 1; }
command -v brew  >/dev/null 2>&1 || { echo "Need Homebrew: https://brew.sh"; exit 1; }
brew list uv >/dev/null 2>&1 || brew install uv
brew list openssl@3 >/dev/null 2>&1 || brew install openssl@3

bash "$ROOT/engine/whisperflow/setup_venv.sh"
bash "$ROOT/app/build.sh"
bash "$ROOT/app/install.sh" "${1:-58}"
