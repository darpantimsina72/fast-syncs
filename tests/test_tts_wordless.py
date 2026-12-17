#!/usr/bin/env python3
"""No ElevenLabs request may be wordless.

A pasted script that starts with the accent tag on its own line, followed by
a paragraph too long for one request, used to send the tag alone. ElevenLabs
answers that with HTTP 400 "Input at position 0 has empty text" and the whole
dub run failed. Breaking the long paragraph by hand hid the bug.

Offline, deterministic, no API calls.

Run:  dubbing/venv/bin/python tests/test_tts_wordless.py
"""
import os
import sys

sys.path.insert(0, os.path.join(os.path.dirname(
    os.path.dirname(os.path.abspath(__file__))), "dubbing", "engine"))
from pipeline import tts  # noqa: E402

BIG = " ".join(["यो एउटा लामो वाक्य हो।"] * 80)      # ~1.8k chars, one paragraph


def test_accent_tag_above_long_paragraph():
    chunks = tts._split_text_for_elevenlabs("[nepali accent]\n" + BIG)
    assert len(chunks) > 1
    assert all(tts._has_words(c) for c in chunks), chunks
    assert chunks[0].startswith("[nepali accent]\n")


def test_nothing_lost_or_reordered():
    text = "[nepali accent]\n" + BIG + "\n\nछोटो अनुच्छेद।"
    chunks = tts._split_text_for_elevenlabs(text)
    assert "".join(" ".join(chunks).split()) == "".join(text.split())


def test_merge_rules():
    m = tts._merge_wordless_chunks
    assert m(["[pause]", "a", "—", "b", "[calm]"]) == ["[pause]\na", "—\nb\n[calm]"]
    assert m(["a", "b"]) == ["a", "b"]
    assert m(["[x]"]) == ["[x]"]              # all wordless: left for the caller


if __name__ == "__main__":
    for name, fn in list(globals().items()):
        if name.startswith("test_"):
            fn()
            print("ok", name)
    print("ALL PASS")
