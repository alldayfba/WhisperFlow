#!/usr/bin/env python3
"""
WhisperShell — transcription history (SQLite).

Stored at `paths.history_db_path()`
(~/Library/Application Support/WhisperFlow/history.db). `raw_text` is the
ASR output before cleanup, `cleaned_text` what was pasted. If the DB write
fails, the caller (engine.py) writes an emergency .txt to the state dir so a
dictation is never lost.
"""

from __future__ import annotations

import sqlite3
from datetime import datetime
from pathlib import Path
from typing import Optional

from . import paths


class TranscriptionHistory:
    def __init__(self, db_path: Optional[Path] = None):
        self.db_path = db_path if db_path is not None else paths.history_db_path()
        with sqlite3.connect(str(self.db_path)) as conn:
            conn.execute("""CREATE TABLE IF NOT EXISTS transcriptions (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                timestamp TEXT NOT NULL, duration_s REAL NOT NULL,
                raw_text TEXT NOT NULL, cleaned_text TEXT NOT NULL,
                word_count INTEGER NOT NULL, char_count INTEGER NOT NULL DEFAULT 0)""")
            conn.commit()

    def save(self, duration: float, raw_text: str, cleaned_text: str):
        """Persist one transcription. `raw_text` must be the true pre-cleanup
        ASR output; `cleaned_text` the post-`clean_transcript()`/dictionary
        result. Word/char counts are computed off `cleaned_text`."""
        with sqlite3.connect(str(self.db_path)) as conn:
            conn.execute(
                "INSERT INTO transcriptions (timestamp, duration_s, raw_text, cleaned_text, word_count, char_count) VALUES (?,?,?,?,?,?)",
                (datetime.now().isoformat(), duration, raw_text, cleaned_text, len(cleaned_text.split()), len(cleaned_text)))
            conn.commit()

    def list_recent(self, limit=20):
        with sqlite3.connect(str(self.db_path)) as conn:
            conn.row_factory = sqlite3.Row
            return [dict(r) for r in conn.execute("SELECT * FROM transcriptions ORDER BY id DESC LIMIT ?", (limit,)).fetchall()]

    def search(self, query: str, limit=20):
        with sqlite3.connect(str(self.db_path)) as conn:
            conn.row_factory = sqlite3.Row
            return [dict(r) for r in conn.execute("SELECT * FROM transcriptions WHERE cleaned_text LIKE ? ORDER BY id DESC LIMIT ?", (f"%{query}%", limit)).fetchall()]

    def stats(self):
        """Lightweight stats for the menubar: total_count, total_chars, today_count.

        `full_stats()` gives {total, words, minutes} instead.
        """
        today_prefix = datetime.now().strftime("%Y-%m-%d")
        with sqlite3.connect(str(self.db_path)) as conn:
            total_count, total_chars = conn.execute(
                "SELECT COUNT(*), COALESCE(SUM(char_count),0) FROM transcriptions"
            ).fetchone()
            (today_count,) = conn.execute(
                "SELECT COUNT(*) FROM transcriptions WHERE timestamp LIKE ?",
                (f"{today_prefix}%",),
            ).fetchone()
            return {
                "total_count": total_count,
                "total_chars": total_chars,
                "today_count": today_count,
            }

    def full_stats(self):
        """Total count, total words, total minutes."""
        with sqlite3.connect(str(self.db_path)) as conn:
            r = conn.execute("SELECT COUNT(*), COALESCE(SUM(word_count),0), COALESCE(SUM(duration_s),0) FROM transcriptions").fetchone()
            return {"total": r[0], "words": r[1], "minutes": round(r[2] / 60, 1)}
