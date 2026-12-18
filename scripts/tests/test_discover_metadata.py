"""Discover metadata contract, exercised without a real Hub, cache or model weights."""
import json
import struct
import sys
import tempfile
import unittest
from contextlib import nullcontext
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import Mock, patch

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "PythonDistribution/Overlay"))
import nativ_discover_metadata as metadata
from nativ_generation.memory import NANO_REPO, NANO_UNCENSORED_REPO


class DiscoverMetadataTests(unittest.TestCase):
    repo = "test/tiny-ministral"
    weight = "model.safetensors"
    revision = "a" * 40

    def setUp(self):
        self.source = metadata.HubMetadata()
        self.hub = Mock()
        self.session = Mock()
        self.hub.hf_hub_url.side_effect = lambda repo, name, revision: f"{repo}/{revision}/{name}"
        utils = SimpleNamespace(build_hf_headers=lambda: {}, get_session=lambda: self.session)
        fake_hub = {"huggingface_hub": self.hub, "huggingface_hub.utils": utils}
        cache = tempfile.TemporaryDirectory()
        self.addCleanup(cache.cleanup)
        for context in (patch.dict(sys.modules, fake_hub),
                        patch.object(metadata.assets, "hub_cache", return_value=Path(cache.name)),
                        patch.object(metadata.assets, "cluster_cache", return_value=Path(cache.name))):
            context.start()
            self.addCleanup(context.stop)

    def record(self, size, revision=None):
        return {"repo": self.repo, "revision": revision or self.revision,
                "files": {self.weight: {"size": size, "digest": "1" * 64}}}

    def test_only_exact_safetensors_headers_are_read_and_cached_across_24_revisions(self):
        header = json.dumps({
            "model.layers.0.proj.weight": {"data_offsets": [0, 4]},
            "model.layers.1.proj.weight": {"data_offsets": [4, 12]},
            "lm_head.weight": {"data_offsets": [12, 16]},
        }).encode()
        size = 8 + len(header) + 16
        allowed = {"bytes=0-7": struct.pack("<Q", len(header)),
                   f"bytes=8-{7 + len(header)}": header}
        reads = []

        def stream(method, url, *, headers, **options):
            self.assertEqual(method, "GET")
            self.assertEqual(headers["accept-encoding"], "identity")
            byte_range = headers["range"]
            payload = allowed[byte_range]  # No tensor bytes are available to return.
            response = Mock(status_code=206, headers={"content-range": f"{byte_range.replace('=', ' ')}/{size}"})
            response.iter_raw.return_value = [payload]
            reads.append((url, byte_range))
            return nullcontext(response)

        self.session.stream.side_effect = stream
        records = [self.record(size, f"{i:040x}") for i in range(24)]
        for _ in range(2):
            for record in records:
                layout = self.source.layout(record, {"num_hidden_layers": 2})
                self.assertEqual(layout["revision"], record["revision"])
                self.assertEqual(layout["layout"], {"layers": {0: 4, 1: 8},
                                 "layer_files": {0: {self.weight}, 1: {self.weight}},
                                 "shared": 4, "shared_files": {self.weight}})
                self.assertNotIn("weight_map", layout)
                self.assertNotIn("sizes", layout)
            self.assertCountEqual(reads, [(f"{self.repo}/{r['revision']}/{self.weight}", key)
                                          for r in records for key in allowed])

    def test_bad_range_and_encoded_responses_are_rejected_before_body_read(self):
        for status, content_range, encoding in (
                (200, None, "identity"), (206, None, "identity"),
                (206, "bytes 0-7/99", "identity"), (206, "bytes 1-8/100", "identity"),
                (206, "bytes 0-7/100", "gzip")):
            with self.subTest(status=status, range=content_range, encoding=encoding):
                response = Mock(status_code=status, headers={
                    "content-range": content_range, "content-encoding": encoding})
                self.session.stream.return_value = nullcontext(response)
                with self.assertRaises(metadata.ClusterError):
                    self.source.read(self.record(100), self.weight, 0, 7)
                response.iter_raw.assert_not_called()

    def test_malformed_header_body_lengths_are_rejected(self):
        for chunks in ([b"1234"], [b"12345678", b"9"]):
            with self.subTest(chunks=chunks):
                response = Mock(status_code=206, headers={"content-range": "bytes 0-7/100"})
                response.iter_raw.return_value = chunks
                self.session.stream.return_value = nullcontext(response)
                with self.assertRaises(metadata.ClusterError):
                    self.source.read(self.record(100), self.weight, 0, 7)

    def test_only_native_nano_index_allows_five_mib_and_requires_complete_shards(self):
        index = metadata.NANO_INDEX
        files = {f"consolidated-{i:05d}-of-00004.safetensors": {"size":100} for i in range(1,5)}
        mapping = {str(i):name for i,name in enumerate(files)}
        files[index] = {"size":5_169_469, "digest":None}
        record = {"repo":NANO_REPO, "revision":self.revision, "files":files}
        response = Mock(headers={})
        self.session.stream.return_value = nullcontext(response)
        def verify(total):
            payload = json.dumps({"metadata":{"total_size":total}, "weight_map":mapping}).encode()
            response.iter_raw.return_value = [payload.ljust(files[index]["size"])]
            return self.source.verify_index(record,index)
        with self.assertRaises(metadata.ClusterError):
            verify(401)
        with patch.dict(mapping, clear=True, first=next(iter(files))):
            with self.assertRaises(metadata.ClusterError):
                verify(90)
        self.assertTrue(verify(390))
        with patch.dict(record, repo=NANO_UNCENSORED_REPO):
            self.assertTrue(verify(390))
        self.session.stream.reset_mock()
        with self.assertRaises(metadata.ClusterError):
            self.source.read(dict(record, repo="other/copy"), index)
        files[index]["size"] = metadata.MAX_NANO_INDEX + 1
        with self.assertRaises(metadata.ClusterError):
            self.source.read(record,index)
        self.session.stream.assert_not_called()

    def test_only_openuncensored_omits_its_unindexed_edit_from_download(self):
        edit = "abliteration_edit.safetensors"
        other = "unexpected.safetensors"
        self.hub.HfApi.return_value.model_info.return_value = SimpleNamespace(
            sha=self.revision, pipeline_tag="image-text-to-text", tags=["uncensored"],
            siblings=[SimpleNamespace(rfilename=name, size=100, lfs=SimpleNamespace(sha256="b" * 64))
                      for name in (self.weight, edit, other)])
        self.assertEqual(set(self.source.inventory(NANO_UNCENSORED_REPO, self.revision)["files"]),
                         {self.weight, other})
        self.assertIn(edit, self.source.inventory(NANO_REPO, self.revision)["files"])

    def test_inventory_preserves_immutable_identity_and_rejects_pin_mismatch(self):
        info = SimpleNamespace(sha=self.revision, pipeline_tag="text-generation", tags=["mlx"], siblings=[
            SimpleNamespace(rfilename=self.weight, size=400, lfs=SimpleNamespace(sha256="b" * 64)),
            SimpleNamespace(rfilename="config.json", size=22, lfs=None, blob_id="c" * 40),
            SimpleNamespace(rfilename="legacy.GGUF", size=700),
        ])
        lookup = self.hub.HfApi.return_value.model_info
        lookup.return_value = info
        result = self.source.inventory(self.repo, self.revision)
        self.assertEqual(result["files"], {
            self.weight: {"size": 400, "digest": "b" * 64},
            "config.json": {"size": 22, "digest": "c" * 40}})
        self.assertEqual(self.source.inventory(self.repo, self.revision), result)
        lookup.assert_called_once_with(self.repo, revision=self.revision, files_metadata=True, timeout=5)
        with self.assertRaises(metadata.ClusterError):
            self.source.inventory(self.repo, "0" * 40)
        self.session.stream.assert_not_called()

    def test_architecture_is_confirmed_by_config_and_runtime_capabilities(self):
        caps = {"language": {"generation_model_types": ["ministral3"]},
                "image_generation": {"model_types": ["flux"]}}
        record = {"pipeline": "text-generation", "tags": []}
        for config, expected in (
                ({"model_type": "ministral3"}, ("text_generation", "ministral3")),
                ({"model_type": "unknown"}, (None, "unsupported_architecture")),
                ({"model_type": "ministral3", "auto_map": {"AutoModel": "custom.Code"}},
                 (None, "custom_code_unknown")),
                ({"_class_name": "FluxPipeline"}, ("image_generation", "flux")),
                ({"_class_name": "FluxDifferentPipeline"}, (None, "architecture_unknown"))):
            with self.subTest(config=config):
                self.assertEqual(metadata.classify(record, config, caps), expected)


if __name__ == "__main__":
    unittest.main()
