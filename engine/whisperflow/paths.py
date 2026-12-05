#!/usr/bin/env python3
"""
WhisperShell — state path resolution.

Single source of truth for where WhisperShell state lives on disk: the
standard macOS per-user app-support directory:

    ~/Library/Application Support/WhisperFlow/

This keeps WhisperShell state independent of the repo checkout (so it
survives `git clean`, repo moves, reinstalls, etc.) and off iCloud sync.

No import-time side effects beyond function definitions — directories are
only created when their accessor is actually called.
"""

from __future__ import annotations

import os
from pathlib import Path

APP_NAME = "WhisperFlow"


def state_dir() -> Path:
    """Root state directory: ~/Library/Application Support/WhisperFlow/

    Created on first call if missing.
    """
    d = Path.home() / "Library" / "Application Support" / APP_NAME
    d.mkdir(mode=0o700, parents=True, exist_ok=True)
    try:
        os.chmod(d, 0o700)   # transcripts, audio backups and the dictionary live here: owner only
    except OSError:
        pass
    return d


def dictionary_path() -> Path:
    """Path to the custom-dictionary JSON store."""
    return state_dir() / "dictionary.json"


def history_db_path() -> Path:
    """Path to the transcription-history SQLite DB."""
    return state_dir() / "history.db"


def config_path() -> Path:
    """Path to the engine config JSON."""
    return state_dir() / "config.json"


def backups_dir() -> Path:
    """Directory for corruption-recovery / long-recording backups. Created."""
    d = state_dir() / "backups"
    d.mkdir(parents=True, exist_ok=True)
    return d


def models_dir() -> Path:
    """Directory for locally-cached Whisper model weights. Created."""
    d = state_dir() / "models"
    d.mkdir(parents=True, exist_ok=True)
    return d


def log_path(name: str) -> Path:
    """Path to a named log file under the state dir, e.g. log_path('engine')."""
    return state_dir() / f"{name}.log"


def rotate_log(path: Path, max_bytes: int = 2_000_000) -> bool:
    """Rotate a log file if it exceeds max_bytes.

    Renames `path` -> `path.with_suffix(path.suffix + ".1")`, overwriting any
    prior `.1` file. Returns True if a rotation happened, False otherwise
    (missing file, under threshold, or rename failure — never raises).
    """
    try:
        if not path.exists():
            return False
        if path.stat().st_size <= max_bytes:
            return False
        rotated = path.with_suffix(path.suffix + ".1")
        os.replace(path, rotated)
        return True
    except OSError:
        return False
