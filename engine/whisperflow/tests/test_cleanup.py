#!/usr/bin/env python3
"""Pure-stdlib unit tests for whisperflow/cleanup.py. No network, no Mac deps."""

import sys
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent.parent  # engine/
sys.path.insert(0, str(REPO_ROOT))

from whisperflow.cleanup import clean_transcript


class TestCleanTranscript(unittest.TestCase):
    def test_removes_filler_words(self):
        text = "um so I was uh thinking about it, you know, like basically doing this"
        cleaned = clean_transcript(text)
        self.assertNotIn("um", cleaned.lower().split())
        self.assertNotIn("uh", cleaned.lower().split())
        self.assertNotIn("you know", cleaned.lower())

    def test_removes_hmm_variants(self):
        cleaned = clean_transcript("hmm that's interesting ummm okay")
        lowered = cleaned.lower()
        self.assertNotIn("hmm", lowered)
        self.assertNotIn("ummm", lowered)

    def test_capitalizes_first_letter_of_sentences(self):
        cleaned = clean_transcript("hello there. this is a test. another sentence!")
        self.assertTrue(cleaned.startswith("Hello"))
        self.assertIn(". This is a test.", cleaned)
        self.assertIn("! ", cleaned + " ")  # sentence boundary preserved

    def test_fixes_orphaned_punctuation_spacing(self):
        cleaned = clean_transcript("hello , world . how are you ?")
        self.assertNotIn(" ,", cleaned)
        self.assertNotIn(" .", cleaned)
        self.assertNotIn(" ?", cleaned)

    def test_collapses_multiple_spaces(self):
        cleaned = clean_transcript("hello    world     test")
        self.assertNotIn("  ", cleaned)

    def test_removes_ellipsis_from_hesitation(self):
        cleaned = clean_transcript("I was thinking ... maybe we should ... go")
        self.assertNotIn("...", cleaned)

    def test_mode_none_is_passthrough(self):
        raw = "um  so ,  this   is  raw"
        cleaned = clean_transcript(raw, mode="none")
        self.assertEqual(cleaned, raw)

    def test_mode_regex_is_default(self):
        text = "um hello world"
        default_result = clean_transcript(text)
        explicit_result = clean_transcript(text, mode="regex")
        self.assertEqual(default_result, explicit_result)

    def test_empty_string(self):
        self.assertEqual(clean_transcript(""), "")

    def test_mode_api_falls_back_gracefully_without_key(self):
        # No ANTHROPIC_API_KEY / anthropic package guarantee in test env —
        # _api_cleanup must catch and return regex-cleaned text, never raise.
        text = "um hello world"
        try:
            result = clean_transcript(text, mode="api")
        except Exception as e:  # pragma: no cover - should never happen
            self.fail(f"clean_transcript(mode='api') raised: {e}")
        self.assertIsInstance(result, str)


if __name__ == "__main__":
    unittest.main()


# --- CJK hallucination guard (real samples pulled from history.db, 2026-09-19) ---

def test_strips_pure_cjk_hallucination():
    assert clean_transcript("优优独播剧场——YoYo Television Series Exclusive") == "YoYo Television Series Exclusive"
    assert clean_transcript("乱串。") == ""
    assert clean_transcript("アーメンスキーション") == ""
    assert clean_transcript("敬礼:") == ""


def test_strips_cjk_prefix_but_keeps_the_real_speech():
    out = clean_transcript("仁慧: Seems like you just need proper guidance on how to actually scale.")
    assert out == "Seems like you just need proper guidance on how to actually scale."


def test_strips_the_subscribe_boilerplate():
    assert clean_transcript("乘客人来说话,请不吝点赞, 订阅, 转发, 打赏支持明镜与点点栏目") == ""


def test_guard_runs_even_in_none_mode():
    assert clean_transcript("乱串。", mode="none") == ""


def test_plain_english_is_untouched_by_the_guard():
    text = "Send the report to the team — it's ready."
    assert clean_transcript(text, mode="none") == text


# --- punctuation-only output (what room noise decodes to) ---

def test_drops_punctuation_only_output():
    assert clean_transcript(".") == ""
    assert clean_transcript("...") == ""
    assert clean_transcript(" , . ") == ""


def test_keeps_short_real_dictation():
    assert clean_transcript("Ok.") == "Ok."
    assert clean_transcript("yes") == "Yes"
