"""Offline MLX regression tests. No downloads by default.

Set EARLYBIRD_MODEL to the pinned snapshot to test real weights. For reference
parity, run this script directly with --fetch-fixtures to extract the author's
six WAV / log JSON pairs into build/earlybird-tests.
"""

import base64
import json
import os
from pathlib import Path
import re
import sys
import time
import unittest
import urllib.request
import wave

ROOT = Path(__file__).resolve().parents[2]
OVERLAY = ROOT / "PythonDistribution/Overlay"
FIXTURES = Path(os.environ.get("EARLYBIRD_FIXTURES", ROOT / "build/earlybird-tests"))
REVISION = "b24d6bd6b92ab2a0ef31e438b775662d495c0860"
CACHE = Path.home() / ".cache/huggingface/hub/models--sahilmahendrakar--Earlybird-29M/snapshots"
MODEL = Path(os.environ.get("EARLYBIRD_MODEL", CACHE / REVISION))
DEMO = ("https://huggingface.co/spaces/sahilmahendrakar/earlybird/resolve/"
        "2c65c24c8b8a458251ac6aa0533f8bd1e587ede6/")
CLIPS = ("l3", "l4", "s2", "s4", "s7", "s9")
sys.path.insert(0, str(OVERLAY))

try:
    import mlx.core as mx
    import numpy as np
    import tokenizers
except ImportError:
    HAS_MLX = False
else:
    HAS_MLX = True
    from nativ_earlybird import Earlybird
    from nativ_earlybird.model import _Packed
    from nativ_earlybird.stream import FRAME, MAX_SAMPLES, RATE, STEP


if __name__ == "__main__" and sys.argv[1:] == ["--fetch-fixtures"]:
    sys.argv.pop()
    FIXTURES.mkdir(parents=True, exist_ok=True)
    for clip in CLIPS:
        with urllib.request.urlopen(DEMO + f"clip-{clip}.html", timeout=30) as response:
            html = response.read().decode()
        data = json.loads(re.search(r"const D = (.*);", html)[1])
        audio = data.pop("audio").removeprefix("data:audio/wav;base64,")
        (FIXTURES / f"clip-{clip}.wav").write_bytes(base64.b64decode(audio, validate=True))
        (FIXTURES / f"clip-{clip}.json").write_text(json.dumps(data))


def pcm_at(path):
    with wave.open(str(path)) as audio:
        if (audio.getframerate(), audio.getnchannels(), audio.getsampwidth()) != (RATE, 1, 2):
            raise ValueError(f"{path} is not 16 kHz mono PCM16")
        return np.frombuffer(audio.readframes(audio.getnframes()), dtype="<i2").astype(np.float32) / 32768


@unittest.skipUnless(HAS_MLX, "Requires the app's MLX runtime")
class PackedTests(unittest.TestCase):
    def test_signed_bias_short_groups_and_low_nibble_first(self):
        for bits, width in [(4, 320), (8, 80)]:
            with self.subTest(bits=bits):
                codes = np.arange(2 * width, dtype=np.uint8).reshape(2, width) & ((1 << bits) - 1)
                packed = codes if bits == 8 else codes[:, ::2] | (codes[:, 1::2] << 4)
                scales = np.arange(1, (width + 127) // 128 + 1, dtype=np.float32)[None, :].repeat(2, 0)
                tensors = {"w.q": mx.array(packed.flatten()), "w.s": mx.array(scales), "w.z": mx.array(-scales)}
                weight = _Packed(tensors, "w", {"bits": bits, "group": 128, "n": width})
                want = (codes.astype(np.float32) - 1) * np.repeat(scales, 128, axis=1)[:, :width]
                np.testing.assert_array_equal(np.array(weight.rows(slice(None))), want)
                result = weight(mx.ones((1, 1, width)))
                np.testing.assert_allclose(np.array(result).reshape(-1), want.sum(axis=1))


@unittest.skipUnless(HAS_MLX and (MODEL / "earlybird.safetensors").is_file(), "Requires local Earlybird weights")
class EarlybirdTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.model = Earlybird.from_pretrained(MODEL)

    def test_silence_partial_frame_reset_and_idempotent_finish(self):
        stream = self.model.stream()
        self.assertEqual(stream.feed([]), [])
        self.assertEqual(stream.feed(np.zeros(STEP - 1)), [])
        first = stream.feed(np.zeros(STEP + 1))
        self.assertEqual([u.time for u in first], [0.08, 0.16])
        self.assertTrue(all(not u.words and not u.guess for u in first))
        stream.feed(np.zeros(4 * STEP + FRAME - 1))
        final = stream.finish()
        self.assertEqual(final.time, 0.485)
        self.assertFalse(final.text)
        self.assertEqual(final, stream.finish())
        with self.assertRaises(RuntimeError):
            stream.feed([0])
        stream.reset()
        self.assertEqual(stream.finish().time, 0)

    def test_bad_pcm_and_utterance_limit(self):
        stream = self.model.stream()
        for pcm in ([[0, 0]], [float("nan")], [float("inf")], np.zeros(MAX_SAMPLES + 1)):
            with self.assertRaises(ValueError):
                stream.feed(pcm)
        with self.assertRaises(ValueError):
            self.model.stream(guess=3)
        self.assertEqual(stream.finish().time, 0)

    @unittest.skipUnless((FIXTURES / "clip-s2.wav").is_file(), "No local demo audio")
    def test_uneven_input_independent_sessions_and_batch(self):
        pcm = pcm_at(FIXTURES / "clip-s2.wav")
        reference = self.model.stream(guess=2)
        streaming = self.model.stream()
        expected = reference.feed(pcm)
        actual = []
        for i in range(0, len(pcm), 601):
            actual.extend(streaming.feed(pcm[i:i + 601]))
        self.assertTrue(any(u.guess for u in expected))
        self.assertFalse(any(u.guess for u in actual))
        self.assertEqual([u.text for u in actual], [u.text for u in expected])
        self.assertEqual(streaming.finish().text, self.model.transcribe(pcm))
        self.assertEqual(reference.finish().text, "How many meetings do I have next week?")

    @unittest.skipUnless((FIXTURES / "clip-s2.json").is_file(), "No local reference logs")
    def test_demo_updates(self):
        # The publisher ran one second of trailing silence in the logged traces.
        timings = []
        n = 0
        for key in CLIPS:
            path = FIXTURES / f"clip-{key}.wav"
            pcm = np.pad(pcm_at(path), (0, RATE))
            demo = json.loads(path.with_suffix(".json").read_text())
            reference = next(m for m in demo["models"] if m["name"] == "Earlybird")
            stream = self.model.stream(guess=2)
            observed = {}
            for i in range(0, len(pcm), STEP):
                start = time.perf_counter()
                for u in stream.feed(pcm[i:i + STEP]):
                    timings.append((time.perf_counter() - start) * 1000)
                    observed[round(u.time * 1000)] = u
            last = stream.finish()
            observed[round(last.time * 1000)] = last
            for event in reference["log"]:
                with self.subTest(clip=key, ms=event["t_ms"]):
                    u = observed[event["t_ms"]]
                    for actual, field in ((u.words, "words"), (u.guess, "guesses")):
                        self.assertEqual([word for word, _ in actual], [v["w"] for v in event[field]])
                        for (_, p), word in zip(actual, event[field]):
                            self.assertAlmostEqual(p, word["conf"], delta=0.001)
                    n += 1
        self.assertEqual(n, 632)
        print(f"Earlybird, {n} updates: p50={np.median(timings):.2f} ms, p95={np.percentile(timings, 95):.2f} ms")


if __name__ == "__main__":
    unittest.main()
