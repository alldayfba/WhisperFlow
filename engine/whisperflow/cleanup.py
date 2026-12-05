#!/usr/bin/env python3
"""
WhisperShell — transcript cleanup.

Modes: "regex" (default, fully local), "api" (regex + an optional Claude Haiku
polish that SENDS the transcript text to the Anthropic API; needs the
`anthropic` package and ANTHROPIC_API_KEY, falls back to regex otherwise),
and "none".
"""

from __future__ import annotations

import re

# Whisper (large-v3-turbo especially) was trained on subtitled video, so when it is
# handed NON-SPEECH — silence, room noise, music bleeding from the laptop speakers —
# it emits subtitle boilerplate from that training data, most often Chinese. Forcing
# language="en" biases the decoder but never forbids CJK tokens, so it still lands
# now and then, e.g. "优优独播剧场——YoYo Television Series Exclusive" and
# "请不吝点赞, 订阅, 转发". Dictation is English-only, so any CJK run is
# a hallucination by definition — strip it rather than paste it into the focused app.
CJK_RUN = re.compile(
    r'[\u3040-\u30ff'      # hiragana + katakana
    r'\u3400-\u4dbf'       # CJK ext A
    r'\u4e00-\u9fff'       # CJK unified
    r'\uf900-\ufaff'       # CJK compatibility
    r'\uac00-\ud7af'       # hangul
    r'\u3000-\u303f'       # CJK punctuation
    r'\uff00-\uff65]+'     # fullwidth forms
)


def strip_hallucinated_script(text: str) -> str:
    """Drop CJK runs from an English-only transcript, and whatever punctuation the
    removal leaves stranded. Returns "" when nothing but the hallucination was there
    (better to paste nothing than to paste subtitle spam)."""
    if not text or not CJK_RUN.search(text):
        return text
    cleaned = CJK_RUN.sub(' ', text)
    # "敬礼:" → ":" and "——YoYo…" → "YoYo…": only runs on already-hallucinated text,
    # so stripping leading punctuation cannot damage a real dictation.
    cleaned = re.sub(r'^[\s\W_]+', '', cleaned)
    cleaned = re.sub(r'\s{2,}', ' ', cleaned).strip()
    return '' if not re.search(r'[A-Za-z0-9]', cleaned) else cleaned


FILLER_PATTERNS = [
    re.compile(r'\b(um+|uh+m?|er+m?|ah+|eh+|hm+|hmm+)\b', re.IGNORECASE),
    re.compile(r'\b(you know,?\s*|I mean,?\s*|like,?\s+(?=you know|basically|literally))', re.IGNORECASE),
    re.compile(r'\s*\.\.\.\s*'),  # ellipsis from hesitation
]


def clean_transcript(text: str, mode: str = "regex") -> str:
    """Clean up transcription: remove filler words, fix punctuation, capitalize.

    mode: "regex" (default, always-on cleanup), "api" (regex + Claude Haiku
    polish), or "none" (no-op passthrough).
    """
    # Runs in every mode, "none" included: a hallucinated CJK block is never wanted.
    text = strip_hallucinated_script(text)

    if mode == "none":
        return text

    # Regex cleanup (always runs for 'regex' and 'api' modes)
    for pattern in FILLER_PATTERNS:
        text = pattern.sub(' ', text)

    # Collapse multiple spaces
    text = re.sub(r'\s{2,}', ' ', text)
    # Fix orphaned punctuation (space before comma/period)
    text = re.sub(r'\s+([,.\?!;:])', r'\1', text)
    # Capitalize first letter of sentences
    text = re.sub(r'(^|[.!?]\s+)([a-z])', lambda m: m.group(1) + m.group(2).upper(), text)
    text = text.strip()

    # Room noise decodes to bare punctuation ("." / "..." / ","). Never a dictation,
    # and bailing here also saves the API polish call.
    if not re.search(r'[A-Za-z0-9]', text):
        return ''

    # Optional Claude Haiku API polish
    if mode == "api" and text:
        text = _api_cleanup(text)

    return text


def _api_cleanup(text: str) -> str:
    """Use Claude Haiku to polish transcription. ~$0.001 per call."""
    try:
        import anthropic
        client = anthropic.Anthropic()
        response = client.messages.create(
            model="claude-haiku-4-5-20251001",
            max_tokens=1024,
            messages=[{
                "role": "user",
                "content": (
                    "Clean up this voice transcription. Remove filler words, fix grammar, "
                    "add proper punctuation and capitalization. Keep the meaning identical. "
                    "Return ONLY the cleaned text, nothing else.\n\n" + text
                ),
            }],
        )
        return response.content[0].text.strip()
    except Exception as e:
        print(f"[WhisperFlow] API cleanup failed: {e}, using regex-only")
        return text
