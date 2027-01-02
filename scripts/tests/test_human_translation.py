"""Artificial in-memory values exercise the acceptance rules. They are never benchmark results."""
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[2]))
from scripts.inference import human_translation as probe


def example():
    sheet = probe.template("m3_max_128gb", "direct", "unit-test")
    for number, row in enumerate(sheet["trials"]):
        cold = row["phase"] == "cold"
        row.update(trial_id=f"take-{number}", recording_id=row["direction"] + row["fixture"],
                   cold_start_id=f"process-{number}" if cold else None, source="human", consent=True,
                   includes_endpoint_and_playback=True, source_end_ms=1000, first_audible_ms=6000 if cold else 1800,
                   completed=True)
        if row["review"] is not None:
            row["review"].update(reviewer="R", meaning_preserved=True, reference_checked=True,
                                 spoken_matches_caption=True, critical_errors=[])
    return sheet


class HumanTranslationTests(unittest.TestCase):
    def assert_rejected(self, sheet):
        result = probe.score(sheet)
        self.assertEqual(result["status"], "unqualified")
        return result

    def test_pairs_have_distinct_sources_and_no_scores(self):
        data = json.loads(probe.PAIRS)
        self.assertEqual(data["status"], "unrecorded_unreviewed")
        self.assertEqual(len(set(probe.IDS)), 30)
        for language in ("nl", "es"):
            self.assertEqual(len({pair[language] for pair in data["pairs"]}), 30)
        self.assertTrue(any("code_switch" in pair["tags"] for pair in data["pairs"]))

    def test_inclusive_limits_and_cold_starts_stay_separate(self):
        sheet = example()
        rows = sheet["trials"]
        for row in rows[:3]:
            row["review"]["meaning_preserved"] = False
        for row in rows[94:100]:
            row["first_audible_ms"] = 2500
        result = probe.score(sheet)
        self.assertEqual(result["status"], "thresholds_met")
        nl = result["directions"]["nl-es"]
        self.assertEqual(nl["meaning_preserved"], .9)
        self.assertEqual(nl["warm"], {"n": 100, "median_ms": 800, "p95_ms": 1500})
        self.assertEqual(nl["cold"], {"n": 10, "median_ms": 5000, "p95_ms": None})
        rows[3]["review"]["meaning_preserved"] = False
        self.assert_rejected(sheet)

    def test_median_and_nearest_rank_tail_fail_independently(self):
        for slow_count, duration in ((51, 801), (6, 1501)):
            sheet = example()
            for row in sheet["trials"][:slow_count]:
                row["first_audible_ms"] = 1000 + duration
            result = self.assert_rejected(sheet)
            self.assertIn("warm_latency_exceeded", result["directions"]["nl-es"]["reasons"])
            self.assertTrue(result["directions"]["es-nl"]["passed"])

    def test_missing_and_repeated_reviews_do_not_create_more_human_samples(self):
        sheet = example()
        first, second = sheet["trials"][:2]
        second.update(fixture=first["fixture"], recording_id=first["recording_id"])
        result = self.assert_rejected(sheet)
        self.assertEqual(result["directions"]["nl-es"]["distinct_reviewed"], 29)
        sheet = example()
        sheet["trials"][0]["review"]["critical_errors"] = ["negation"]
        sheet["trials"][30]["review"] = sheet["trials"][1]["review"].copy()
        self.assertEqual(self.assert_rejected(sheet)["directions"]["nl-es"]["critical_errors"], 1)

    def test_missing_and_failed_trials_are_retained(self):
        for index in (70, 105, 150, 219):
            sheet = example()
            sheet["trials"].pop(index)
            self.assert_rejected(sheet)
        sheet = example()
        sheet["trials"].append(dict(sheet["trials"][80], trial_id="another-take", completed=False))
        result = self.assert_rejected(sheet)
        self.assertEqual(result["directions"]["nl-es"]["reasons"]["failed_or_incomplete"], 1)

    def test_mixed_evidence_and_reused_ids_block_the_sheet(self):
        for changes in ({"mode": "fixed"}, {"configuration": "other"}, {"profile": "m5_air_16gb"},
                        {"direction": "es-en"}, {"trial_id": "take-1"}, {"recording_id": "es-nl01"},
                        {"cold_start_id": "process-101"}):
            with self.subTest(changes=changes):
                sheet = example()
                sheet["trials"][0].update(changes)
                self.assertTrue(self.assert_rejected(sheet)["invalid"])
        sheet = example()
        sheet["trials"][100]["cold_start_id"] = "process-101"
        self.assert_rejected(sheet)

    def test_synthetic_unconsented_or_nonacoustic_input_cannot_pass(self):
        for changes in ({"source": "synthetic"}, {"consent": False}, {"includes_endpoint_and_playback": False},
                        {"first_audible_ms": None}, {"first_audible_ms": float("nan")},
                        {"first_audible_ms": 995}, {"source_end_ms": False}):
            with self.subTest(changes=changes):
                sheet = example()
                sheet["trials"][82].update(changes)
                self.assert_rejected(sheet)
        for changes in ({"critical_errors": None}, {"reference_checked": False}, {"reviewer": ""},
                        {"spoken_matches_caption": False}, {"meaning_preserved": 1}):
            sheet = example()
            sheet["trials"][0]["review"].update(changes)
            self.assert_rejected(sheet)

    def test_fixture_revision_and_unknown_schema_fail_closed(self):
        for sheet in ({"schema_version": 1}, example() | {"fixture_sha256": "stale"}, []):
            with self.assertRaises(ValueError):
                probe.score(sheet)

    def test_cli_blank_sheet_and_reviewer_privacy(self):
        command = [sys.executable, "-I", "-B", probe.__file__]
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "sheet.json"
            blank = subprocess.check_output(command + ["template", "--profile", "m5_air_16gb", "--mode", "fixed",
                                                       "--configuration", "unit-test"])
            path.write_bytes(blank)
            self.assertEqual(len(json.loads(blank)["trials"]), 220)
            result = subprocess.run(command + ["score", str(path)], capture_output=True)
            self.assertEqual(result.returncode, 1)
            blank_report = json.loads(result.stdout)
            self.assertEqual(blank_report["status"], "unqualified")
            for direction in blank_report["directions"].values():
                self.assertIsNone(direction["meaning_preserved"])
                self.assertIsNone(direction["critical_errors"])
                self.assertIsNone(direction["warm"]["p95_ms"])
            path.write_text(json.dumps(example()))
            output = subprocess.check_output(command + ["score", str(path)])
            self.assertNotIn(b"reviewer", output)
            self.assertNotIn(b"recording_id", output)
            self.assertEqual(json.loads(output)["status"], "thresholds_met")


if __name__ == "__main__":
    unittest.main()
