#!/bin/bash
# WhisperShell engine venv provisioning — Python 3.12 (uv-managed), dedicated.
# Idempotent.
#
# Primary engine: pywhispercpp (whisper.cpp, Metal) + large-v3-turbo q8_0.
# Fallback engine: mlx-whisper large-v3-turbo.
#
# Usage: bash engine/whisperflow/setup_venv.sh
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
VENV="$HERE/.venv-engine"          # lives beside the engine code, git-ignored
STATE="$HOME/Library/Application Support/WhisperFlow"
MODELS="$STATE/models"
LOG="$HERE/setup_venv.log"

mkdir -p "$MODELS"
: > "$LOG"
say_() { echo "[setup] $*" | tee -a "$LOG"; }

command -v uv >/dev/null 2>&1 || { say_ "FATAL: uv not found. Install it: brew install uv"; exit 1; }
say_ "uv: $(uv --version 2>&1)"
say_ "Creating Python 3.12 venv at $VENV (uv downloads 3.12 if missing)"
uv venv --python 3.12 "$VENV" >>"$LOG" 2>&1 || { say_ "FATAL: uv venv failed"; exit 1; }
PY="$VENV/bin/python"
say_ "python: $("$PY" --version 2>&1)"

# Core deps. numpy for array handling; pywhispercpp primary; mlx-whisper fallback.
say_ "Installing numpy + pywhispercpp (primary) ..."
uv pip install --python "$PY" "numpy==2.4.6" >>"$LOG" 2>&1
PRIMARY_OK=0
if uv pip install --python "$PY" "pywhispercpp==1.5.0" >>"$LOG" 2>&1; then
  say_ "pywhispercpp installed"
  PRIMARY_OK=1
else
  say_ "pywhispercpp install FAILED (see log) — will rely on mlx fallback"
fi

say_ "Installing mlx-whisper (fallback) ..."
if uv pip install --python "$PY" "mlx-whisper==0.4.3" >>"$LOG" 2>&1; then
  say_ "mlx-whisper installed"
else
  say_ "mlx-whisper install FAILED"
fi

echo "PRIMARY_OK=$PRIMARY_OK" | tee -a "$LOG"
say_ "venv provisioning done. PY=$PY"
