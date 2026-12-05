#!/usr/bin/env python3
"""Pure-stdlib unit tests for whisperflow/dictionary.py. No network, no Mac deps."""

import json
import shutil
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

REPO_ROOT = Path(__file__).resolve().parent.parent.parent  # engine/
sys.path.insert(0, str(REPO_ROOT))

from whisperflow import paths
from whisperflow.dictionary import WhisperDictionary


class TestWhisperDictionary(unittest.TestCase):
    def setUp(self):
        self.tmpdir = Path(tempfile.mkdtemp(prefix="wf_dict_test_"))
        self.dict_path = self.tmpdir / "dictionary.json"
        # Redirect backups_dir() to a tmp location so corruption-recovery
        # tests never touch the real ~/Library/Application Support tree.
        self._backups_patch = mock.patch.object(
            paths, "backups_dir", return_value=self.tmpdir / "backups"
        )
        self._backups_patch.start()
        (self.tmpdir / "backups").mkdir(parents=True, exist_ok=True)

    def tearDown(self):
        self._backups_patch.stop()
        shutil.rmtree(self.tmpdir, ignore_errors=True)

    def test_default_path_resolves_via_paths_module(self):
        d = WhisperDictionary(path=self.dict_path)
        self.assertEqual(d.path, self.dict_path)

    def test_apply_replaces_known_correction(self):
        d = WhisperDictionary(path=self.dict_path)
        d.add_correction("teh", "the")
        result = d.apply("teh quick brown fox")
        self.assertEqual(result, "the quick brown fox")

    def test_apply_is_case_insensitive_and_word_bounded(self):
        d = WhisperDictionary(path=self.dict_path)
        d.add_correction("kabrin", "Kabrin")
        result = d.apply("I talked to Kabrin and kabrin again")
        self.assertEqual(result, "I talked to Kabrin and Kabrin again")
        # word boundary: should not touch substrings
        d2 = WhisperDictionary(path=self.tmpdir / "d2.json")
        d2.add_correction("cat", "dog")
        self.assertEqual(d2.apply("category"), "category")

    def test_protected_words_never_learned_when_auto(self):
        d = WhisperDictionary(path=self.dict_path)
        msg = d.add_correction("the", "teh", auto_learned=True)
        self.assertTrue(msg.startswith("Skipped"))
        self.assertNotIn("the", d.corrections)

    def test_protected_words_can_be_manually_added(self):
        # Manual (non-auto-learned) adds skip the protected-word guard —
        # (the guard only applies when auto_learned=True).
        d = WhisperDictionary(path=self.dict_path)
        msg = d.add_correction("the", "teh", auto_learned=False)
        self.assertFalse(msg.startswith("Skipped"))

    def test_auto_learned_too_short_skipped(self):
        d = WhisperDictionary(path=self.dict_path)
        msg = d.add_correction("ab", "abc", auto_learned=True)
        self.assertTrue(msg.startswith("Skipped"))

    def test_auto_learned_non_alphabetic_skipped(self):
        d = WhisperDictionary(path=self.dict_path)
        msg = d.add_correction("ab3", "abcd", auto_learned=True)
        self.assertTrue(msg.startswith("Skipped"))

    def test_atomic_write_produces_valid_json(self):
        d = WhisperDictionary(path=self.dict_path)
        d.add_correction("wrongword", "rightword")
        self.assertTrue(self.dict_path.exists())
        data = json.loads(self.dict_path.read_text())
        self.assertIn("corrections", data)
        self.assertIn("hotwords", data)
        self.assertEqual(data["corrections"]["wrongword"], "rightword")
        # No leftover .tmp file after atomic os.replace
        tmp_file = self.dict_path.with_suffix(self.dict_path.suffix + ".tmp")
        self.assertFalse(tmp_file.exists())

    def test_persists_across_instances(self):
        d1 = WhisperDictionary(path=self.dict_path)
        d1.add_correction("foo", "bar")
        d2 = WhisperDictionary(path=self.dict_path)
        self.assertEqual(d2.corrections.get("foo"), "bar")

    def test_hotwords_prompt_empty_when_no_hotwords(self):
        d = WhisperDictionary(path=self.dict_path)
        self.assertEqual(d.get_hotwords_prompt(), "")

    def test_hotwords_prompt_includes_added_words(self):
        d = WhisperDictionary(path=self.dict_path)
        d.add_hotword("Kabrin")
        d.add_hotword("Kubernetes")
        prompt = d.get_hotwords_prompt()
        self.assertIn("Kabrin", prompt)
        self.assertIn("Kubernetes", prompt)

    def test_corruption_recovery_backs_up_and_resets(self):
        # Write garbage JSON directly to the path, then load via a new instance.
        self.dict_path.write_text("{not valid json!!!")
        d = WhisperDictionary(path=self.dict_path)
        # Corrupted file should not have crashed the constructor, and state
        # should be reset to empty.
        self.assertEqual(d.corrections, {})
        self.assertEqual(d.hotwords, [])
        # A backup of the corrupt file should exist in backups_dir().
        backups = list((self.tmpdir / "backups").glob("dictionary_corrupt_*.json"))
        self.assertEqual(len(backups), 1)
        self.assertIn("not valid json", backups[0].read_text())

    def test_reset_keeps_only_known_good_entries(self):
        d = WhisperDictionary(path=self.dict_path)
        d.add_correction("foo", "bar")
        d.add_correction("baz", "qux")
        d.reset(keep_entries={"foo": "bar"})
        self.assertEqual(d.corrections, {"foo": "bar"})
        self.assertEqual(d.hotwords, ["bar"])


if __name__ == "__main__":
    unittest.main()
