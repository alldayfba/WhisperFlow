#!/usr/bin/env python3
"""Pure-stdlib unit tests for whisperflow/corrections.py. No network, no Mac deps."""

import shutil
import sys
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent.parent  # engine/
sys.path.insert(0, str(REPO_ROOT))

from whisperflow.corrections import CorrectionTracker
from whisperflow.dictionary import WhisperDictionary


def _type_word(tracker: CorrectionTracker, word: str):
    """Simulate typing a word one printable-char key-event at a time."""
    for ch in word:
        tracker.on_key_event(keycode=0, char=ch)


def _backspace(tracker: CorrectionTracker, n: int):
    for _ in range(n):
        tracker.on_key_event(keycode=CorrectionTracker.BACKSPACE_KEYCODE, char=None)


def _space(tracker: CorrectionTracker):
    tracker.on_key_event(keycode=CorrectionTracker.SPACE_KEYCODE, char=" ")


class TestCorrectionTracker(unittest.TestCase):
    def setUp(self):
        self.tmpdir = Path(tempfile.mkdtemp(prefix="wf_corr_test_"))
        self.dict_path = self.tmpdir / "dictionary.json"
        self.dictionary = WhisperDictionary(path=self.dict_path)
        self.learned = []
        self.watch_events = []
        self._trackers = []

    def tearDown(self):
        # Cancel any live watch timers so tests don't wait out WATCH_SECONDS.
        for tracker in self._trackers:
            if tracker._watch_timer:
                tracker._watch_timer.cancel()
        shutil.rmtree(self.tmpdir, ignore_errors=True)

    def _make_tracker(self):
        tracker = CorrectionTracker(
            self.dictionary,
            on_learn=lambda wrong, right: self.learned.append((wrong, right)),
            on_watch=lambda active: self.watch_events.append(active),
        )
        self._trackers.append(tracker)
        return tracker

    def _simulate_correction(self, tracker, pasted_text, wrong_len, right_word):
        """Simulate: paste `pasted_text`, backspace `wrong_len` chars off the
        end, type `right_word`, then hit space to finalize."""
        tracker.on_paste(pasted_text)
        _backspace(tracker, wrong_len)
        _type_word(tracker, right_word)
        _space(tracker)

    def test_frequency_gate_learns_after_three_occurrences(self):
        tracker = self._make_tracker()

        # "kabrin" (6 chars) mistranscribed, corrected to "cabreen" 3x.
        for _ in range(3):
            self._simulate_correction(tracker, "I talked to kabrin", 6, "cabreen")

        self.assertEqual(len(self.learned), 1)
        self.assertEqual(self.learned[0], ("kabrin", "cabreen"))
        self.assertEqual(self.dictionary.corrections.get("kabrin"), "cabreen")

    def test_frequency_gate_does_not_learn_before_threshold(self):
        tracker = self._make_tracker()
        for _ in range(2):
            self._simulate_correction(tracker, "I talked to kabrin", 6, "cabreen")
        self.assertEqual(len(self.learned), 0)
        self.assertNotIn("kabrin", self.dictionary.corrections)

    def test_protected_word_never_learned(self):
        tracker = self._make_tracker()
        # "that" (last word, 4 chars) -> "cats" repeated 5x — "that" is in
        # PROTECTED_WORDS so it must never be learned, no matter the count.
        for _ in range(5):
            self._simulate_correction(tracker, "I saw thing that", 4, "cats")
        self.assertEqual(len(self.learned), 0)
        self.assertNotIn("that", self.dictionary.corrections)

    def test_alpha_guard_rejects_non_alphabetic(self):
        tracker = self._make_tracker()
        # Correction target "abc1" is not alpha — should never accumulate/learn.
        for _ in range(5):
            tracker.on_paste("some number here")
            _backspace(tracker, 4)
            _type_word(tracker, "abc1")
            _space(tracker)
        self.assertEqual(len(self.learned), 0)

    def test_min_word_len_guard_rejects_short_fragments(self):
        tracker = self._make_tracker()
        # Wrong word "hi" (2 chars) is below MIN_WORD_LEN(3) — should be
        # ignored entirely even after many repeats.
        for _ in range(5):
            tracker.on_paste("please say hi")
            _backspace(tracker, 2)
            _type_word(tracker, "yo")
            _space(tracker)
        self.assertEqual(len(self.learned), 0)
        self.assertNotIn("hi", self.dictionary.corrections)

    def test_on_watch_fires_true_then_false(self):
        tracker = self._make_tracker()
        tracker.on_paste("hello world")
        self.assertIn(True, self.watch_events)
        tracker._stop_watching()
        self.assertIn(False, self.watch_events)
        self.assertFalse(tracker.watching)

    def test_watching_property_reflects_state(self):
        tracker = self._make_tracker()
        self.assertFalse(tracker.watching)
        tracker.on_paste("hello")
        self.assertTrue(tracker.watching)
        tracker._stop_watching()
        self.assertFalse(tracker.watching)

    def test_arrow_key_cancels_pending_without_crash(self):
        tracker = self._make_tracker()
        tracker.on_paste("I talked to kabrin")
        _backspace(tracker, 6)
        _type_word(tracker, "cabr")
        # Arrow key interrupts — should finalize/clear without raising.
        tracker.on_key_event(keycode=123, char=None)
        self.assertEqual(tracker._typed_chars, [])
        self.assertEqual(tracker._backspace_count, 0)

    def test_ignored_when_not_watching(self):
        tracker = self._make_tracker()
        # No on_paste() called — on_key_event should be a no-op.
        _backspace(tracker, 6)
        _type_word(tracker, "cabreen")
        self.assertEqual(len(self.learned), 0)
        self.assertFalse(tracker.watching)


if __name__ == "__main__":
    unittest.main()
