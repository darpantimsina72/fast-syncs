#!/usr/bin/env python3
"""Auto Sync on a 1-hour video: uploads survive, matching goes in parts.

Offline — ElevenLabs and Gemini are fakes, waits are zeroed.

Run:  venv/bin/python tests/test_one_hour_sync.py
"""
import contextlib
import io
import json
import math
import os
import random
import re
import shutil
import struct
import subprocess
import sys
import tempfile
import time
import unittest
import urllib.error
import wave

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
import sync_matcher as m  # noqa: E402


def quiet(fn, *a, **k):
    out = io.StringIO()
    with contextlib.redirect_stdout(out):
        r = fn(*a, **k)
    return r, out.getvalue()


def hour_job(n_en=950, seed=1):
    """EN clips w1…wN; each DUB clip carries the id(s) of its true EN clip."""
    rnd = random.Random(seed)
    en, dub, t = [], [], 0.0
    for i in range(1, n_en + 1):
        d = rnd.uniform(2, 5)
        en.append({"id": i, "position": t, "duration": d, "speech_start": 0.0,
                   "transcript": f"w{i} " + "english words here " * 3})
        t += d + 0.3
        for _ in range(rnd.choice([1, 1, 1, 2])):
            if rnd.random() < 0.03:
                continue                                  # line never dubbed
            dub.append({"transcript": f"m{i} " + "hindi words here " * 3,
                        "duration": d * rnd.uniform(0.4, 1.1),
                        "speech_start": 0.0})
    return en, dub


def number(dub):
    t = 0.0
    for k, d in enumerate(dub, 1):
        d["id"], d["position"] = k, t
        t += d["duration"] + 0.2
    return dub


class FakeGemini:
    """Answers a match prompt perfectly, but refuses prompts over `limit`."""

    def __init__(self, limit=80000, fail_calls=()):
        self.limit, self.fail_calls = limit, set(fail_calls)
        self.sizes = []

    def __call__(self, prompt, *a, **k):
        self.sizes.append(len(prompt))
        if len(prompt) > self.limit or len(self.sizes) in self.fail_calls:
            return None
        en  = {w: int(i) for i, w in re.findall(r'EN\[(\d+)\][^"]*"w(\d+) ', prompt)}
        dub = re.findall(r'DUB\[(\d+)\][^"]*"m(\d+) ', prompt)
        secs, lost = {}, []
        for did, w in dub:
            if w in en:
                secs.setdefault(en[w], []).append(int(did))
            else:
                lost.append(int(did))
        return json.dumps({"sections": [{"en": [e], "dub": d}
                                        for e, d in sorted(secs.items())],
                           "unmatched_dub": lost, "unmatched_en": []})


class Parts(unittest.TestCase):
    def setUp(self):
        self.keep = m._call_gemini, m._PART_WAITS
        m._PART_WAITS = (0, 0, 0)

    def tearDown(self):
        m._call_gemini, m._PART_WAITS = self.keep

    def run_parts(self, en, dub, fake, **k):
        m._call_gemini = fake
        return quiet(m._gemini_in_parts, en, dub, "hi", "key", **k)

    def assert_right(self, dub, sections, unmatched, at_least=1.0):
        word = {d["id"]: int(d["transcript"].split()[0][1:]) for d in dub}
        got = [(i, x["en"]) for x in sections for i in x["dub"]]
        self.assertEqual(len(got), len({i for i, _ in got}), "a DUB used twice")
        for i, ens in got:
            self.assertIn(word[i], ens)
        self.assertEqual(len(got) + len(unmatched), len(dub))
        self.assertGreaterEqual(len(got) / len(dub), at_least)

    def test_hour_long_video_matches_fully_in_a_few_small_calls(self):
        en, dub = hour_job()
        number(dub)
        fake = FakeGemini()
        (secs, lost), log = self.run_parts(en, dub, fake)
        self.assert_right(dub, secs, lost)
        self.assertLess(len(fake.sizes), 9)
        self.assertLess(max(fake.sizes), 80000)
        self.assertRegex(log, r"PART 950/950")

    def test_dub_recorded_out_of_order_is_still_found(self):
        en, dub = hour_job()
        third = len(dub) // 3
        number(dub[2 * third:] + dub[:third] + dub[third:2 * third])
        dub.sort(key=lambda d: d["id"])
        (secs, lost), _ = self.run_parts(en, dub, FakeGemini(limit=200000))
        self.assert_right(dub, secs, lost, at_least=0.95)

    def test_one_failed_call_does_not_lose_the_run(self):
        en, dub = hour_job()
        number(dub)
        (secs, lost), _ = self.run_parts(en, dub, FakeGemini(fail_calls=[3]))
        self.assert_right(dub, secs, lost)

    def test_parts_shrink_when_the_gateway_refuses_big_prompts(self):
        en, dub = hour_job()
        number(dub)
        (secs, lost), _ = self.run_parts(en, dub, FakeGemini(limit=32000))
        self.assert_right(dub, secs, lost)

    def test_dead_gateway_is_a_hard_failure_not_a_guess(self):
        en, dub = hour_job(300)
        number(dub)
        fake = FakeGemini(limit=0)
        (secs, lost), _ = self.run_parts(en, dub, fake)
        self.assertIsNone(secs)
        self.assertLessEqual(len(fake.sizes), 4)

    def test_section_across_the_join_is_kept_whole(self):
        en, dub = hour_job(500)
        number(dub)
        base = FakeGemini()

        def pairs(prompt, *a, **k):        # EN clips always come in pairs
            r = json.loads(base(prompt))
            by = {}
            for x in r["sections"]:
                by.setdefault((x["en"][0] + 1) // 2, []).append(x)
            r["sections"] = [{"en": [e for x in v for e in x["en"]],
                              "dub": [d for x in v for d in x["dub"]]}
                             for v in by.values()]
            return json.dumps(r)
        (secs, lost), _ = self.run_parts(en, dub, pairs)
        self.assert_right(dub, secs, lost)

    def test_script_is_cut_to_the_part(self):
        dubs = [{"transcript": "x" * 10} for _ in range(100)]
        script = " ".join(f"s{i:03d}" for i in range(1000))
        part = m._script_window(script, dubs, 40, 59)
        self.assertIn("s400", part)
        self.assertIn("s599", part)
        self.assertLess(len(part), len(script) // 2)
        self.assertEqual(m._script_window(script, dubs, 0, 99), script)


class ShortDub(unittest.TestCase):
    """A few minutes of dub against a 1-hour English (0.15.23)."""

    def setUp(self):
        self.keep = m._call_gemini, m._PART_WAITS
        m._PART_WAITS = (0, 0, 0)
        self.en, whole = hour_job()
        inside = {e["id"] for e in self.en if 2400 <= e["position"] < 2580}
        self.dub = number([d for d in whole
                           if int(d["transcript"].split()[0][1:]) in inside])
        self.first, self.last = min(inside), max(inside)

    def tearDown(self):
        m._call_gemini, m._PART_WAITS = self.keep

    def run_match(self, locate_reply):
        base = self.fake = FakeGemini()
        self.locates = 0

        def fake(prompt, *a, **k):
            if '"ranges"' in prompt:
                self.locates += 1
                return locate_reply
            return base(prompt)
        m._call_gemini = fake
        texts = {("en", e["id"]): e["transcript"] for e in self.en}
        texts.update({("dub", d["id"]): d["transcript"] for d in self.dub})
        keep = m.get_audio_for_item, m.transcribe
        m.get_audio_for_item = lambda i, w, o, d, side=None: (side, i)
        m.transcribe = lambda p, **k: {"text": texts[p], "speech_start": 0.0}
        try:
            job = [[dict(x, wav_path="x") for x in t] for t in (self.en, self.dub)]
            return quiet(m.match_gemini, *job, "hi", "k")
        finally:
            m.get_audio_for_item, m.transcribe = keep

    def assert_placed(self, results, located=False):
        pos = {e["id"]: e["position"] for e in self.en}
        word = {d["id"]: int(d["transcript"].split()[0][1:]) for d in self.dub}
        good = [r for r in results if r["status"] == "matched"]
        self.assertGreater(len(good), len(results) * 0.6)
        for r in good:
            self.assertLess(abs(r["new_position"] - pos[word[r["dub_id"]]]), 6)
        if located:                  # leftovers lie beside the part, not at 0
            for r in results:
                self.assertGreater(r["new_position"], 2300)

    def test_two_small_requests_when_the_part_is_found(self):
        r, _ = self.run_match(json.dumps({"ranges": [[self.first, self.last]]}))
        self.assert_placed(r, located=True)
        self.assertEqual((self.locates, len(self.fake.sizes)), (1, 1))

    def test_wrong_stretch_still_ends_in_the_right_place(self):
        r, _ = self.run_match('{"ranges": [[1, 60]]}')
        self.assert_placed(r)

    def test_no_or_broken_answer_looks_through_everything(self):
        for reply in (None, "sorry", '{"ranges": []}', '{"ranges": [[9999, 1]]}',
                      '{"ranges": [5]}'):
            r, _ = self.run_match(reply)
            self.assert_placed(r)

    def test_empty_answer_for_a_whole_video_is_still_a_failure(self):
        m._call_gemini = lambda *a, **k: '{"sections": [], "unmatched_dub": [1]}'
        en, dub = self.en[:5], self.dub[:5]
        r, _ = quiet(m._call_gemini_sections, en, dub, "hi", "k")
        self.assertIsNone(r)
        (secs, _), _ = quiet(m._gemini_in_parts, en, dub, "hi", "k")
        self.assertIsNone(secs)


class Upload(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.mkdtemp()
        self.keep = m._urlopen, m._STT_WAITS, m._USE_PROXY
        m._STT_WAITS, m._USE_PROXY, m._STT_GAVE_UP = (0, 0, 0), False, 0

    def tearDown(self):
        m._urlopen, m._STT_WAITS, m._USE_PROXY = self.keep
        shutil.rmtree(self.tmp, ignore_errors=True)

    def wav(self, seconds, rate=48000):
        p = os.path.join(self.tmp, f"{seconds}.wav")
        block = b"".join(struct.pack("<hh", v, v) for v in (
            int(9000 * math.sin(i / 20.0)) for i in range(rate)))
        with wave.open(p, "wb") as w:
            w.setnchannels(2); w.setsampwidth(2); w.setframerate(rate)
            for _ in range(seconds):
                w.writeframes(block)
        return p

    def server(self, *answers):
        self.sent = []
        answers = list(answers)

        def fake(req, timeout=0):
            self.sent.append((len(req.data), timeout, req.data[:900]))
            a = answers.pop(0) if len(answers) > 1 else answers[0]
            if isinstance(a, Exception):
                raise a
            return io.BytesIO(json.dumps(a).encode())
        m._urlopen = fake

    OK = {"text": "hi", "words": [{"text": "hi", "start": 1, "end": 2}]}

    def test_timeout_is_tried_again(self):
        self.server(TimeoutError("The read operation timed out"), self.OK)
        r, _ = quiet(m.transcribe_elevenlabs, self.wav(2), "en", "k")
        self.assertEqual((r["text"], len(self.sent)), ("hi", 2))

    def test_bad_key_is_not_tried_again(self):
        self.server(urllib.error.HTTPError("u", 401, "no", {}, io.BytesIO(b"")))
        r, _ = quiet(m.transcribe_elevenlabs, self.wav(2), "en", "k")
        self.assertEqual((r["text"], len(self.sent)), ("", 1))

    def test_dead_network_stops_retrying_every_clip(self):
        self.server(ConnectionError("down"))
        p = self.wav(1)
        for _ in range(20):
            quiet(m.transcribe_elevenlabs, p, "en", "k")
        self.assertLess(len(self.sent), 32)

    @unittest.skipUnless(m.FFMPEG_PATH, "no ffmpeg")
    def test_long_clip_goes_up_small_with_a_long_wait(self):
        self.server(self.OK)
        p = self.wav(200)
        quiet(m.transcribe_elevenlabs, p, "en", "k")
        size, timeout, head = self.sent[0]
        self.assertLess(size, os.path.getsize(p) // 4)
        self.assertIn(b"audio/flac", head)
        self.assertEqual(timeout, 400)
        self.assertEqual(m._stt_timeout_for(3600), 1800)

    @unittest.skipUnless(m.FFMPEG_PATH and m.HAS_SOUNDFILE, "needs ffmpeg")
    def test_fast_m4a_cut_lands_on_the_same_audio(self):
        # A rising tone: the pitch says exactly which second was cut out.
        src = os.path.join(self.tmp, "sweep.m4a")
        subprocess.run([m.FFMPEG_PATH, "-loglevel", "error", "-y", "-f", "lavfi",
                        "-i", "aevalsrc=sin(2*PI*(200*t+2*t*t)):d=300:s=48000",
                        src], check=True)
        for off in (40.0, 151.25, 290.5):
            out = os.path.join(self.tmp, "c.wav")
            m.extract_chunk_ffmpeg(src, off, 1.0, out)
            data, sr = m.sf.read(out)
            self.assertAlmostEqual(len(data) / sr, 1.0, places=2)
            ups = sum(1 for a, b in zip(data, data[1:]) if a <= 0 < b)
            want = 200 + 4 * (off + 0.5)
            self.assertLess(abs(ups - want), 3, f"cut at {off}s is misplaced")


class CacheSave(unittest.TestCase):
    def test_quiet_flush_writes_a_whole_file(self):
        d = tempfile.mkdtemp()
        try:
            p = os.path.join(d, "c.json")
            c = m.TranscriptCache(p)
            c.set_raw("k", "v")
            _, log = quiet(c.flush, quiet=True)
            with open(p) as f:
                self.assertEqual((log, json.load(f)), ("", {"k": "v"}))
            self.assertEqual(os.listdir(d), ["c.json"])
        finally:
            shutil.rmtree(d)


if __name__ == "__main__":
    unittest.main(verbosity=1)
