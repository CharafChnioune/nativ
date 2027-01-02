"""Contract checks without voices, MLX, a model download or access to the user's cache."""
import json
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[2]))
from scripts.inference import translation as probe


class Stub:
    def __init__(self, caption, *, speech=True, complete=True, samples=(0.2, -0.2)):
        self.caption, self.speech, self.complete, self.samples = caption, speech, complete, samples
        self.calls = []

    def hears(self, clip):
        self.calls.append("vad")
        return self.speech

    def respond(self, prompt, clip, spoken, limit, stop):
        self.calls.append(("respond", prompt, spoken, limit))
        yield "text", self.caption[:2]
        if spoken:
            yield "audio", self.samples
        yield "text", self.caption[2:]
        yield "done", self.complete

    def speak(self, text, target, voice, limit, seed, stop):
        self.calls.append(("speak", text, target, voice, limit, seed))
        yield self.samples


class TranslationProbeTests(unittest.TestCase):
    def measure(self, engine, route="direct", target="es"):
        source = "nl" if target == "es" else "es"
        case = dict(fixture="appointment", source=source, target=target)
        return probe.turn(engine, [0.2], case, route, "prompt")

    def test_direct_and_fixed_use_distinct_contracts(self):
        for target in ("es", "nl"):
            caption = probe.FIXTURES["appointment"][target]
            direct = Stub(caption)
            row = self.measure(direct, target=target)
            self.assertEqual(direct.calls, ["vad", ("respond", "prompt", True, 512)])
            self.assertTrue(row["fixture_pass"])
            self.assertEqual(row["case"], "translation")
            self.assertIsNone(row["audible_ms"])
            self.assertLessEqual(row["vad_ms"], row["first_text_ms"])
            self.assertLessEqual(row["first_pcm_ms"], row["ms"])
            fixed = Stub(caption)
            row = self.measure(fixed, "fixed", target=target)
            self.assertEqual(fixed.calls, ["vad", ("respond", "prompt", False, 512),
                                           ("speak", caption, target, "female", 512, 42)])
            self.assertEqual(row["case"], "translation_fixed_voice")
            self.assertTrue(row["fixture_pass"])
            self.assertLessEqual(row["response_ms"], row["first_pcm_ms"])

    def test_vad_rejection_and_failed_text_do_not_synthesize(self):
        for engine in (Stub("unused", speech=False), Stub(" "), Stub("truncated", complete=False)):
            row = self.measure(engine, "fixed")
            self.assertEqual(len(engine.calls), 2 if engine.speech else 1)
            self.assertFalse(row["ok"])
            self.assertIsNone(row["first_pcm_ms"])
        self.assertFalse(self.measure(Stub("text", samples=(0.0,)))["ok"])

    def test_critical_terms_and_equivalent_forms_in_both_directions(self):
        for name, pair in probe.FIXTURES.items():
            for language, text in pair.items():
                self.assertEqual(probe.missing_markers(name, language, text), [])
                self.assertEqual(probe.chrf2(text, text), 100)
                self.assertEqual(probe.chrf2("", text), 0)
        self.assertEqual(probe.missing_markers("appointment", "es", "Jueves 15:30, no a las 16:00."), [])
        self.assertEqual(probe.missing_markers("appointment", "nl", "Donderdag 3.30, niet om 4."), [])
        swapped = "Donderdag om vier, niet om half vier."
        self.assertIn("time", probe.missing_markers("appointment", "nl", swapped))
        self.assertIn("negative_4", probe.missing_markers("appointment", "es", "Jueves a las tres y media."))
        self.assertEqual(set(probe.missing_markers("books", "es", "El 13 de mayo Ana lleva dos libros a Madrid.")),
                         {"date", "name", "quantity"})
        self.assertEqual(probe.missing_markers("books", "nl", "Op 12 mei brengt Sofía 3 boeken naar Madrid."), [])

    def test_summaries_do_not_pool_directions_warmups_or_failed_turns(self):
        passed = self.measure(Stub(probe.FIXTURES["appointment"]["es"]))
        failed = self.measure(Stub("unused", speech=False))
        wrong = self.measure(Stub("Una cita."))
        summaries = probe.summarize([passed | {"phase": "warmup"}, passed | {"phase": "warm"},
                                     failed | {"phase": "warm"}, wrong | {"phase": "warm"}])
        result = summaries["direct_nl_es"]
        self.assertEqual(result["attempts"], 3)
        self.assertEqual(result["fixture_passes"], 1)
        self.assertEqual(result["first_pcm"]["warm_n"], 2)
        self.assertEqual(summaries["fixed_nl_es"]["attempts"], 0)
        self.assertEqual(summaries["direct_es_nl"]["complete"]["warm_n"], 0)

    def test_missing_model_records_unqualified_without_starting_synthesis(self):
        with tempfile.TemporaryDirectory() as tmp:
            out = Path(tmp) / "missing.json"
            args = ["translation.py", "--out", str(out), "--hub", tmp]
            with patch.object(sys, "argv", args), patch.object(probe.run, "hardware", return_value={}), \
                    patch.object(probe, "synthetic_inputs") as synthetic:
                with self.assertRaises(FileNotFoundError):
                    probe.main()
                synthetic.assert_not_called()
            report = json.loads(out.read_text())
            self.assertEqual(report["status"], "unqualified")
            self.assertEqual(report["human_turns"], 0)
            self.assertEqual(report["runs"], [])
            self.assertEqual(report["unavailable"], "FileNotFoundError")


if __name__ == "__main__":
    unittest.main()
