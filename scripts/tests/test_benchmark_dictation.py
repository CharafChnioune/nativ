"""Portable checks of Dutch scoring, fixtures, isolated execution and retained evidence."""

from __future__ import annotations

import array
import io
import json
import sys
import tempfile
import unittest
import wave
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import benchmark_dictation as bench


class DictationTests(unittest.TestCase):
    def test_edit_distance_preserves_negation_digits_and_diacritics(self):
        self.assertEqual(bench.errors("Één, TWEE!", "e\u0301e\u0301n twee")["word_errors"], 0)
        self.assertEqual(bench.errors("Niet naar Utrecht", "naar Utrecht")["word_errors"], 1)
        self.assertEqual(bench.errors("om 14.00", "om 15.00")["char_errors"], 1)
        self.assertEqual(bench.errors("wél", "wel")["char_errors"], 1)
        self.assertEqual(bench.errors("half vier", "")["word_errors"], 2)

    def test_post_hoc_equivalence_leaves_other_errors_and_primary_score_intact(self):
        item = {"id": "case", "reference": "half vier niet", "condition": "clean", "duration_s": 1}
        cases = [(item, "warm", 1)] * 3
        responses = [
            json.dumps({"transcript": t, "final_ms": v})
            for t, v in [("half 4 niet", 10), ("3:30 uur", 20), ("half uur niet", 30)]
        ]
        report = bench.apple_report(responses, cases)
        rows = report["runs"]
        self.assertEqual(rows[1]["transcript"], "3:30 uur")
        stats = bench.summary(rows + [{"phase": "cold"}], [item])
        self.assertEqual(stats["distinct_inputs"], 1)
        self.assertEqual(stats["wer"], round(5 / 9, 6))
        self.assertEqual(stats["wer_with_time_equivalents"], round(2 / 9, 6))
        self.assertEqual(stats["median_ms"], 20)
        self.assertEqual(stats["p95_ms"], 30)
        self.assertEqual(stats["median_rtf"], 0.02)
        self.assertEqual(bench.summary([], [item]), {"warm_n": 0})
        with self.assertRaises(ValueError):
            bench.apple_report(responses[:-1], cases)

    def test_shuffling_is_seeded_and_complete(self):
        items = list(range(12))
        schedule = list(bench.schedule(items, 3))
        self.assertEqual(schedule[:2], [(0, "cold", 0), (0, "warmup", 0)])
        self.assertEqual(schedule, list(bench.schedule(items, 3)))
        for rep in range(1, 4):
            self.assertEqual(sorted(i for i, phase, n in schedule if phase == "warm" and n == rep), items)

    def test_pcm16_noise_is_reproducible_and_clipped(self):
        pcm = array.array("h", [2000, -32768, 32767] * 100).tobytes()
        data = bench.noisy(pcm, 1)
        self.assertEqual(data, bench.noisy(pcm, 1))
        self.assertNotEqual(data, bench.noisy(pcm, 2))
        with wave.open(io.BytesIO(bench.wav(data)), "rb") as f:
            self.assertEqual(f.getparams()[:4], (1, 2, 16000, 300))
            self.assertEqual(f.readframes(300), data)

    def test_child_environment_is_isolated_and_offline(self):
        with tempfile.TemporaryDirectory() as work:
            folder = Path(work)
            selected = folder / "models--owner--model"
            selected.mkdir()
            env = bench.env_for(folder, selected)
            self.assertEqual(env["HF_HUB_OFFLINE"], "1")
            self.assertEqual(env["TRANSFORMERS_OFFLINE"], "1")
            self.assertNotIn("HF_TOKEN", env)
            self.assertEqual(list(Path(env["HF_HUB_CACHE"]).iterdir()), [folder / "hub" / selected.name])
            self.assertEqual(Path(env["NATIV_COMPUTE_LEASE_PATH"]).parent, folder)

    def test_missing_model_records_unavailability_without_launching_an_engine(self):
        with tempfile.TemporaryDirectory() as tmp:
            out = Path(tmp) / "result.json"
            args = ["bench", "--hub", tmp, "--out", str(out)]
            with (
                patch.object(sys, "argv", args),
                patch.object(bench, "fixtures", return_value=[]),
                patch("inference.run.hardware", return_value={"profile": "other"}),
                patch.object(bench.subprocess, "run") as process,
                patch("builtins.print"),
            ):
                self.assertEqual(bench.main(), 1)
                process.assert_not_called()
            self.assertNotIn(str(tmp), out.read_text())
            report = json.loads(out.read_text())
            self.assertEqual(report["models"][bench.MODELS[0]]["status"], "unavailable")
            self.assertEqual(report["runs"], [])

    def test_failure_retains_the_missing_asset_without_a_private_path(self):
        failure = bench.http_failure(400, "incomplete cached snapshot at /user/private/chat_template.jinja")
        self.assertEqual(
            failure,
            {"error": "incomplete_snapshot", "http_status": 400, "missing_file": "chat_template.jinja"},
        )

    def test_hashes_include_nested_tokenizers_and_record_tensor_storage(self):
        with tempfile.TemporaryDirectory() as work:
            root = Path(work)
            (root / "alignment_tokenizer").mkdir()
            (root / "alignment_tokenizer/tokenizer.json").write_text("{}")
            (root / "vocab.txt").write_text("test")
            header = json.dumps({"__metadata__": {"format": "test"}, "weights": {"dtype": "F16"}}).encode()
            weights = root / "example.safetensors"
            weights.write_bytes(len(header).to_bytes(8, "little") + header)
            record = bench.speech_files(root)
            self.assertIn("alignment_tokenizer/tokenizer.json", record["file_sha256"])
            self.assertIn("vocab.txt", record["file_sha256"])
            self.assertEqual(record["stored_tensor_counts"], {"F16": 1})
            weights.write_bytes(b"\xff" * 8)
            with self.assertRaises(ValueError):
                bench.speech_files(root)

    def test_requested_probe_failures_are_visible(self):
        for probe in ({"disconnect": {"observed": False}}, {"streaming": {"status": "unavailable"}}):
            report = {"models": {}, "runs": [], "fixtures": []}
            bench.add_result(report, {"model": "speech", **probe})
            self.assertEqual(report["models"]["speech"]["status"], "failed")

    def test_saved_summaries_and_transcripts_match_raw_counts(self):
        directory = bench.ROOT / "Docs/development/inference/results/dictation"
        for name in ("reference", "cancellation", "cohere", "disconnect", "apple"):
            record = json.loads((directory / f"m3-{name}.json").read_text())
            fixtures = {f["id"]: f for f in record["fixtures"]}
            self.assertEqual(len(fixtures), 12)
            for model, detail in record["models"].items():
                rows = [r for r in record["runs"] if r["model"] == model]
                for r in rows:
                    counts = bench.errors(fixtures[r["fixture"]]["reference"], r["transcript"])
                    self.assertEqual(counts, {k: r[k] for k in counts})
                self.assertEqual(detail["summary"], bench.summary(rows, record["fixtures"]))
                if detail["status"] == "failed":
                    self.assertEqual((name, detail["error"]), ("reference", "incomplete_snapshot"))
                elif model != bench.APPLE:
                    self.assertEqual(detail["cancel_event"], name != "reference")
                    self.assertTrue(detail["worker_drained"] and detail["unloaded"])
                    self.assertEqual(rows[-1]["phase"], "recovery")


if __name__ == "__main__":
    unittest.main()
