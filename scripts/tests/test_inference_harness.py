"""Portable checks of the offline inference report contract and exact comparison rules."""

import copy
import json
from pathlib import Path
import sys
import unittest

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0,str(ROOT / "PythonDistribution/Overlay"))
sys.path.insert(0,str(ROOT / "scripts"))
from nativ_generation import model_memory
from inference import compare, repairs, run


class ProviderEvidenceTests(unittest.TestCase):
    def test_only_the_loaded_library_identifies_a_provider(self):
        for module, expected in (("mlx_audio.stt", "mlx-audio"), ("mlx_vlm.models", "mlx-vlm"),
                                 ("nativ_earlybird", "nativ-earlybird"), ("mlx_audio_compat", None)):
            instance = type("Model", (), {"__module__":module})()
            self.assertEqual(model_memory.loaded_provider((instance,None,{"provider":"client"})), expected)
        for missing in (None, (), {"provider":"mlx-audio"}):
            self.assertIsNone(model_memory.loaded_provider(missing))

    def test_hardware_never_inferred_from_just_the_chip(self):
        self.assertEqual(run.device_profile("MacBook Air","Apple M5",16), "m5_air_16gb")
        self.assertEqual(run.device_profile("MacBook Pro","Apple M3 Max",128), "m3_max_128gb")
        self.assertEqual(run.device_profile("MacBook Pro","Apple M5",16), "other")
        self.assertEqual(run.device_profile("MacBook Air","Apple M5",32), "other")

    def test_workload_manifest_source_links_and_profiles(self):
        manifest = json.loads((ROOT / "scripts/inference/workloads.json").read_text())
        self.assertEqual(len({w["id"] for w in manifest["workloads"]}),len(manifest["workloads"]))
        for row in manifest["workloads"]:
            for path in row["entry_points"]+row["tests"]:
                self.assertTrue((ROOT/path).exists(), path)
            self.assertEqual(set(row["recommendations"]), set(manifest["profiles"]))
            for selection in row["recommendations"].values():
                for field in ("model", "provider", "precision", "reason", "status", "evidence_scope", "evidence"):
                    self.assertTrue(selection[field], (row["id"],field))
                for path in selection["evidence"]:
                    self.assertTrue((ROOT/manifest["evidence_root"]/path).is_file(),path)

    def test_repairs_are_checked_against_runtime_rules(self):
        examples = {"system_reserve":"max(4*GIB, min((physical+3)//4, 16*GIB))",
                    "image_area":"count * max(edge if edge == pixel_limit else edge * edge, 1048576) * 128",
                    "audio_window":"max(pcm_bytes, min(samples, 30*16000)*4) * 32"}
        cases = repairs.fixtures()
        for name, expr in examples.items():
            self.assertEqual(repairs.score(expr,cases[name]),len(cases[name]))
        rounding = "min(16 * GIB, max(4 * GIB, -(-physical // 4)))"
        self.assertEqual(repairs.score(rounding,cases["system_reserve"]),len(cases["system_reserve"]))
        original = "count * max(edge * edge, 1048576) * 128"
        self.assertLess(repairs.score(original,cases["image_area"]),len(cases["image_area"]))
        for text in ("import os", "f()", "physical.real", "10**99", "1 // 0", "min(2, 1, key=abs)"):
            self.assertEqual(repairs.score(text, [({},1)]), 0)

    def test_input_hash_excludes_location_but_keeps_effective_arguments(self):
        def key(model, length):
            return run.input_digest("/chat",dict(json=dict(model=model,max_tokens=length)))
        self.assertEqual(key("/test",96),key("/elsewhere",96))
        self.assertNotEqual(key("/test",96),key("/test",192))

    def test_stream_tool_arguments_can_arrive_in_pieces(self):
        def event(function):
            payload=dict(choices=[dict(delta=dict(tool_calls=[dict(index=0,function=function)]))])
            return ("data: "+json.dumps(payload)+"\n\n").encode()
        row = dict(case="tools")
        run.chat_metrics(row,[(1,event(dict(name="weather",arguments='{"city":'))),
                              (1.25,event(dict(arguments='"Utrecht"}')))],.75)
        self.assertTrue(row["fixture_pass"])
        self.assertEqual(row["first_delta_ms"],250)
        self.assertEqual(row["delta_intervals_ms"],[250])
        self.assertFalse(run.valid_chat("tools","",{0:dict(name="weather",arguments="{}")}))
        self.assertFalse(run.valid_chat("coding","[2,5]",{}))

    def test_failed_rows_are_never_counted_as_fast_successes(self):
        rows = [dict(phase="warm",ms=t,ok=t>0) for t in (0,10,20,30)]
        self.assertEqual(run.summary(rows),dict(warm_n=3,median_ms=20,p95_ms=30,stdev_ms=10))

    def test_error_after_200_remains_failed_and_does_not_log_private_detail(self):
        row = dict(case="structured_output", status=200)
        run.chat_metrics(row, [(1,b'data: {"error":{"message":"private path"}}')],0)
        self.assertFalse(row["ok"])
        self.assertFalse(row["fixture_pass"])
        self.assertNotIn("private",json.dumps(row))
        rejected = b'data: {"error":"Structured response_format is not supported with speculative decoding."}'
        run.chat_metrics(row, [(1,rejected)],0)
        self.assertEqual(row["stream_error"],"incompatible_speculative_schema")


class ComparisonTests(unittest.TestCase):
    profile = "m3_max_128gb"

    def setUp(self):
        rows = [dict(phase=p,case="chat",ok=True,fixture_pass=True,ms=30, input_sha256="prompt",
                     process_maxrss_bytes=100,peak_mlx_bytes=50) for p in ("first","warm")]
        self.before = dict(hardware=dict(profile=self.profile), profile=self.profile, suite="chat",
                           repetitions=1, runs=rows, settings=dict(max_tokens=96), summary={"chat":{}},
                           model="org/m", model_files=dict(file_sha256={"weights":"123"}),
                           probe_sha256="probe", resident=[dict(model="m",provider=None)],
                           final_memory={"pressure":"normal"})
        self.after = copy.deepcopy(self.before)
        self.after["resident"][0]["provider"]="mlx-vlm"

    def test_even_matched_results_are_screening_only(self):
        result = compare.compare(self.before,self.after,self.profile)
        self.assertEqual(result["status"],"screening_only")
        self.assertTrue(result["provider_verified"])
        self.after["resident"][0]["provider"]=None
        self.after["runs"][1]["fixture_pass"]=False
        result = compare.compare(self.before,self.after,self.profile)
        self.assertFalse(result["provider_verified"])
        self.assertFalse(result["cases"]["chat"]["all_checks_passed"])

    def test_refuse_wrong_host_checkpoint_input_settings_or_partial_report(self):
        for field, value in (("profile","m5_air_16gb"), ("model_files",dict(file_sha256={"weights":"456"})),
                             ("settings",dict(max_tokens=192)),("model","org/other"),("summary",{})):
            with self.subTest(field=field), self.assertRaises(ValueError):
                compare.compare(self.before,self.after|{field:value},self.profile)
        for patch in (dict(input_sha256="another"),dict(route="peer"),dict(phase="first")):
            after = copy.deepcopy(self.after)
            after["runs"][1].update(patch)
            with self.assertRaises(ValueError):
                compare.compare(self.before,after,self.profile)


if __name__ == "__main__":
    unittest.main()
