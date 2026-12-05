#!/usr/bin/env python3
"""
WhisperShell — correction tracker (keystroke-based auto-learning).

Watches the keys typed for a few seconds after a paste. If you backspace a
word and retype it the same way enough times, the fix is learned. Keys are
only forwarded by the shell while a watch window is open, are never written
to disk or logs, and only the learned word pair is saved to the dictionary.
Decoupled from the engine/overlay/macOS layer:

- No import of WhisperDictionary's concrete class — takes any object with
  `.add_correction(wrong, right, auto_learned=...)` and a `PROTECTED_WORDS`
  frozenset-like container (duck-typed against dictionary.WhisperDictionary).
- No `_osascript_notify` / overlay coupling. Instead:
    - `on_learn(wrong: str, right: str)` — optional callback fired after a
      correction is actually learned (i.e. NOT skipped), so the shell layer
      can decide how to notify the user (native notification, log, etc.).
    - `on_watch(active: bool)` — optional callback fired True when a watch
      window starts and False when it ends, so the shell can start/stop
      forwarding CGEventTap key events to `on_key_event()` only while a
      watch is actually active (saves the shell from feeding every keystroke
      unconditionally).
- No Quartz/AppKit imports anywhere in this module.
"""

from __future__ import annotations

import threading
import time
from typing import Callable, Optional


class CorrectionTracker:
    """Monitors keystrokes after paste to detect word corrections.

    After a paste, if the user backspaces over a word and retypes it
    differently, auto-learns the correction into the dictionary (once the
    same correction has been seen FREQUENCY_THRESHOLD times). Works in any
    app — no Accessibility API needed by this module itself; the caller is
    responsible for actually feeding key events via `on_key_event()`.
    """

    WATCH_SECONDS = 10.0     # how long to monitor after paste
    IDLE_TIMEOUT = 1.5       # seconds of no typing = finalize pending correction
    MIN_WORD_LEN = 3         # ignore fragments shorter than this
    BACKSPACE_KEYCODE = 51
    SPACE_KEYCODE = 49
    ARROW_KEYCODES = {123, 124, 125, 126}   # left, right, down, up
    RETURN_KEYCODES = {36, 76}              # return, numpad enter

    FREQUENCY_THRESHOLD = 3  # must see same correction N times before learning

    def __init__(
        self,
        dictionary,
        on_learn: Optional[Callable[[str, str], None]] = None,
        on_watch: Optional[Callable[[bool], None]] = None,
    ):
        self.dictionary = dictionary
        self.on_learn = on_learn
        self.on_watch = on_watch
        self._watching = False
        self._pasted_text = ""
        self._backspace_count = 0
        self._typed_chars: list = []
        self._last_keystroke_time = 0.0
        self._watch_timer: Optional[threading.Timer] = None
        self._lock = threading.Lock()
        self._pending_corrections: dict = {}  # key → {"right": str, "count": int}

    def on_paste(self, text: str):
        """Start monitoring keystrokes for corrections after a paste."""
        with self._lock:
            self._pasted_text = text
            self._watching = True
            self._backspace_count = 0
            self._typed_chars = []
            self._last_keystroke_time = time.time()

        if self._watch_timer:
            self._watch_timer.cancel()
        self._watch_timer = threading.Timer(self.WATCH_SECONDS, self._stop_watching)
        # Daemon so a live watch window never blocks process shutdown/exit
        # (matters for tests and for clean quit of the shell).
        self._watch_timer.daemon = True
        self._watch_timer.start()
        print(f"[WhisperFlow] Correction watch active ({self.WATCH_SECONDS}s)")
        if self.on_watch:
            self.on_watch(True)

    @property
    def watching(self) -> bool:
        return self._watching

    def on_key_event(self, keycode: int, char: Optional[str] = None):
        """Called from the shell's key-event source on each key-down while watching."""
        with self._lock:
            if not self._watching:
                return

            now = time.time()

            # Idle gap with pending data = finalize the correction
            if (self._typed_chars and self._backspace_count > 0
                    and (now - self._last_keystroke_time) > self.IDLE_TIMEOUT):
                self._analyze_and_notify()
                self._backspace_count = 0
                self._typed_chars = []

            self._last_keystroke_time = now

            # Arrow keys = cursor moved away from end, can't track position
            if keycode in self.ARROW_KEYCODES:
                if self._typed_chars and self._backspace_count > 0:
                    self._analyze_and_notify()
                self._backspace_count = 0
                self._typed_chars = []
                return

            # Return/Enter = finalize pending correction
            if keycode in self.RETURN_KEYCODES:
                if self._typed_chars and self._backspace_count > 0:
                    self._analyze_and_notify()
                self._backspace_count = 0
                self._typed_chars = []
                return

            # Backspace
            if keycode == self.BACKSPACE_KEYCODE:
                if self._typed_chars:
                    # Backspacing over their own new typing
                    self._typed_chars.pop()
                else:
                    self._backspace_count += 1
                return

            # Space after a correction = word boundary, finalize
            if keycode == self.SPACE_KEYCODE and self._backspace_count > 0 and self._typed_chars:
                self._analyze_and_notify()
                self._backspace_count = 0
                self._typed_chars = []
                return

            # Printable character
            if char and len(char) == 1 and char.isprintable():
                self._typed_chars.append(char)

    def _analyze_and_notify(self):
        """Check if backspace+retype was a word correction. Caller must hold _lock."""
        if not self._typed_chars or self._backspace_count == 0 or not self._pasted_text:
            return

        typed_text = "".join(self._typed_chars).strip()
        if not typed_text:
            return

        # What was deleted from the end of the pasted text?
        if self._backspace_count > len(self._pasted_text):
            return
        deleted = self._pasted_text[-self._backspace_count:].strip()
        if not deleted or deleted.lower() == typed_text.lower():
            return

        # Extract last word deleted vs first word typed
        deleted_words = deleted.split()
        typed_words = typed_text.split()
        if not deleted_words or not typed_words:
            return

        wrong = deleted_words[-1].strip(".,!?;:\"'()")
        right = typed_words[0].strip(".,!?;:\"'()")

        # Guard: both words must be real words (not fragments)
        protected = self.dictionary.PROTECTED_WORDS
        if (wrong and right
                and wrong.lower() != right.lower()
                and len(wrong) >= self.MIN_WORD_LEN
                and len(right) >= self.MIN_WORD_LEN
                and wrong.lower() not in protected
                and right.lower() not in protected
                and wrong.isalpha() and right.isalpha()):

            # Frequency gate: must see same correction multiple times before learning
            key = wrong.lower()
            if key in self._pending_corrections and self._pending_corrections[key]["right"] == right:
                self._pending_corrections[key]["count"] += 1
            else:
                self._pending_corrections[key] = {"right": right, "count": 1}

            count = self._pending_corrections[key]["count"]
            if count >= self.FREQUENCY_THRESHOLD:
                msg = self.dictionary.add_correction(key, right, auto_learned=True)
                del self._pending_corrections[key]
                if msg.startswith("Skipped"):
                    print("[WhisperFlow] Auto-learn skipped")
                    return
                print(f"[WhisperFlow] Auto-learned a correction (confirmed {count}x)")
                if self.on_learn:
                    self.on_learn(key, right)
            else:
                print(f"[WhisperFlow] Pending correction ({count}/{self.FREQUENCY_THRESHOLD})")

            # Update pasted text to reflect correction
            self._pasted_text = self._pasted_text[:-self._backspace_count] + typed_text

    def _stop_watching(self):
        """End correction watch window. Finalize any pending correction."""
        with self._lock:
            if self._typed_chars and self._backspace_count > 0:
                self._analyze_and_notify()
            self._watching = False
            self._backspace_count = 0
            self._typed_chars = []
        print("[WhisperFlow] Correction watch ended")
        if self.on_watch:
            self.on_watch(False)
