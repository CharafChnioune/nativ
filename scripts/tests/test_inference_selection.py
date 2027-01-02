"""Contract tests for release-owned local adapters. No model or network required."""
import asyncio
from dataclasses import replace
from pathlib import Path
import sys
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import Mock, patch

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "PythonDistribution/Overlay"))
from nativ_generation import inference as policy
from nativ_generation.memory import CheckpointEstimate


class SelectionTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.folder = Path(tmp.name).resolve() / "models--owner--model" / "snapshots" / ("a" * 40)
        self.folder.mkdir(parents=True)
        pins = []
        for name in ("config.json", "model.safetensors", "tokenizer.json", "nested/template.jinja"):
            path = self.folder / name
            path.parent.mkdir(exist_ok=True)
            path.write_bytes(b"{}")
            pins.append((name, policy.file_digest(path)))
        self.mac = policy.Mac("test", "chip", 2**34)
        self.task = policy.Task("chat", frozenset({"completions"}))
        self.estimate = CheckpointEstimate(estimated_bytes=100)
        self.estimate.snapshot = policy.checkpoint(self.folder, {"quantization": {"bits": 4}}, 2)
        self.item = policy.Implementation(self.task, self.mac, self.estimate.snapshot, tuple(pins),
                                          "settings", Mock(), True, 0, 0, 1.5, 100)
        local = patch.object(policy, "serving_mac", return_value=self.mac)
        local.start()
        self.addCleanup(local.stop)

    def choose(self, *items):
        with patch.object(policy, "IMPLEMENTATIONS", items):
            return policy.for_model(self.task, self.estimate, "settings")

    def test_quality_and_full_compatibility_precede_speed(self):
        self.assertIsNone(self.choose())
        winner = replace(self.item, speedup=2)
        for changes in (dict(compatible=False), dict(critical_regressions=1),
                        dict(quality_delta_lower_bound=-.0001), dict(quality_delta_lower_bound=float("nan")),
                        dict(speedup=float("inf")), dict(peak_bytes=101), dict(peak_bytes=0),
                        dict(settings="other"), dict(mac=replace(self.mac, memory=2**35)),
                        dict(task=policy.Task("chat", frozenset({"stream"}))),
                        dict(checkpoint=replace(self.item.checkpoint, precision="8bit")),
                        dict(checkpoint=replace(self.item.checkpoint, revision="b"*40))):
            rival = replace(replace(self.item, speedup=10), **changes)
            with self.subTest(changes=changes):
                self.assertIs(self.choose(self.item, rival, winner), winner)
        self.assertIsNone(self.choose(replace(self.item, speedup=1)))
        self.assertIsNone(self.choose(replace(self.item, files_sha256=self.item.files_sha256[:-1])))
        (self.folder / "tokenizer.json").write_bytes(b"xx")
        self.assertIsNone(self.choose(self.item))

    def test_only_verified_local_folder_is_passed_and_failure_does_not_change_models(self):
        original = Mock()
        item = self.choose(self.item)
        self.assertIsNotNone(item)
        item.run.side_effect = ValueError("load failed")
        with self.assertRaises(ValueError):
            policy.load_model(item, original, self.estimate, "owner/model", (), {"revision": "a"*40})
        item.run.assert_called_once_with(self.folder, cache_model="owner/model", revision="a"*40)
        original.assert_not_called()
        policy.load_model(None, original, self.estimate, "owner/model", (), {})
        original.assert_called_once_with("owner/model")

    def test_translation_requires_acoustic_evidence_in_both_directions(self):
        meta = dict(source="nl", target="es", input="microphone", mode="direct", voice="default")
        task = policy.translation_task(meta, ["text", "audio"], "local")
        self.assertIsNotNone(task)
        self.assertIsNone(policy.translation_task(meta, ["text"], "local"))
        self.assertIsNone(policy.translation_task(dict(meta, mode="captions"), ["text"], "local"))
        self.assertIsNone(policy.translation_task(dict(meta, target="en"), ["audio"], "local"))
        review = policy.DirectionReview(30, .90, 0, 100, 10, 800, 1500, True)
        entry = replace(self.item, task=task, nl_es=review, es_nl=review)
        self.assertTrue(entry.qualifies())
        for changes in (dict(distinct_human_clips=29), dict(meaning_preserved=.89), dict(critical_errors=1),
                        dict(cold=9), dict(warm=99), dict(median_ms=801), dict(p95_ms=1501),
                        dict(complete_acoustic_review=False)):
            for direction in ("nl_es", "es_nl"):
                with self.subTest(direction=direction, changes=changes):
                    self.assertFalse(replace(entry, **{direction: replace(review, **changes)}).qualifies())

    def test_features_and_explicit_choices(self):
        payload = dict(messages=[dict(role="user", content="secret")])
        observed = SimpleNamespace(endpoint="/v1/chat/completions", stream=True, structured_output=True,
                                   thinking_enabled=False, image_count=1, audio_count=0)
        task = policy.chat_task(dict(payload, tools=[{}], response_format=dict(type="json_schema")), observed)
        self.assertEqual(task.features, {"completions", "stream", "vision", "tools", "output=json_schema"})
        for key in ("provider", "draft_model", "kv_bits", "adapter_path", "chat_template_kwargs"):
            self.assertEqual(policy.chat_task(dict(payload, **{key: 1}), observed).keep, "explicit_configuration")
        observed.endpoint = "/v1/responses"
        self.assertEqual(policy.chat_task(payload, observed).keep, "session")
        self.assertEqual(policy.chat_task(dict(payload, store=False, previous_response_id="r"), observed).keep, "session")

    def test_concurrent_requests_and_nonstandard_routes_stay_separate(self):
        def task(group, adapter=None, draft=None, distributed=False):
            return policy.model_task(group, adapter=adapter, draft=draft, distributed=distributed)
        async def route(name, group):
            chosen = policy.Task(name)
            with policy.request_task(chosen):
                await asyncio.sleep(0)
                self.assertEqual(task(group), chosen)
                self.assertEqual(task(group, adapter="custom").keep, "adapter")
                self.assertEqual(task(group, draft="draft").keep, "draft")
                self.assertEqual(task(group, distributed=True).keep, "split")
                self.assertEqual(task("embeddings").keep, "existing_pipeline")
            self.assertEqual(task(group).keep, "existing_pipeline")
        async def both():
            await asyncio.gather(route("chat", "text_generation"), route("dictation", "stt"))
        asyncio.run(both())
