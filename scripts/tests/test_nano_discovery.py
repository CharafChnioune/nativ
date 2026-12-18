"""Exercise the bundled model list without downloading weights or starting workers."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from importlib.metadata import PackageNotFoundError, version
from types import SimpleNamespace


def smoke(root):
    sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "PythonDistribution/Overlay"))
    os.environ.update(HF_HUB_OFFLINE="1", HF_HUB_CACHE=str(root / "hub"),
                      NATIV_COMPUTE_LEASE_PATH=str(root / "lease"),
                      NATIV_GENERATION_ROOT=str(root / "jobs"),
                      MLX_PLATFORM_ANALYTICS_DB_PATH=str(root / "analytics"))
    import nativ_server
    from mlx_vlm.server.app import models_endpoint
    from mlx_vlm.server.request_normalization import _build_gen_args
    from mlx_vlm.server.responses_state import _split_thinking, ThinkingStreamState
    from nativ_generation.memory import NANO_REPO, NANO_INDEX

    processor = SimpleNamespace()
    model = SimpleNamespace(config=SimpleNamespace(model_type="mistral5"))
    nativ_server.configure_nano_processor(model, processor)
    args = _build_gen_args(SimpleNamespace(), processor)
    markers = args.thinking_start_token, args.thinking_end_token
    assert _split_thinking("[THINK]test[/THINK]42", *markers) == ("test", "42")
    stream = ThinkingStreamState(False, *markers)
    parts = [stream.feed(chunk) for chunk in ("[TH", "INK]test", "[/THINK]", "42")]
    assert "".join(part.content or "" for part in parts) == "42"
    other = SimpleNamespace()
    nativ_server.configure_nano_processor(SimpleNamespace(config=None), other)
    assert not hasattr(other, "config")

    hub = root / "hub" / ("models--" + NANO_REPO.replace("/", "--"))
    revision = "a" * 40
    folder = hub / "snapshots" / revision
    folder.mkdir(parents=True)
    (hub / "refs").mkdir()
    (hub / "refs/main").write_text(revision)
    params = dict(n_layers=72, n_heads=16, n_kv_heads=1, head_dim=256, dim=3072,
                  gdp={"n_qk_heads": 24}, vision_encoder={"image_size": 1540},
                  hybrid_layer_pattern="ME"*36, moe={"experts_fake_quant": "mxfp4",
                  "num_experts": 512, "expert_hidden_dim": 4096},
                  converted={"PackMxfp4RoutedExperts": True})
    (folder / "params.json").write_text(json.dumps(params))
    (folder / "tekken.json").write_text("{}")
    mapping = {str(i): f"consolidated-{i:05d}-of-00004.safetensors" for i in range(1, 5)}
    (folder / NANO_INDEX).write_text(json.dumps({"metadata": {"total_size": 360}, "weight_map": mapping}))

    def listed():
        return any(model["id"] == NANO_REPO for model in models_endpoint()["data"])

    for shard in mapping.values():
        assert not listed(), "partial download advertised"
        (folder / shard).write_bytes(b"x" * 100)
    assert listed(), "complete Tekken model missing"
    assert not nativ_server.host_admission.memory_status()["loaded_models"]
    (folder / "tekken.json").unlink()
    assert not listed(), "incomplete tokenizer advertised"
    # A converted model has config.json, yet the Tekken processor also requires params.json.
    (folder / "tekken.json").write_text("{}")
    (folder / "params.json").unlink()
    (folder / "config.json").write_text('{"model_type":"mistral5"}')
    assert not listed(), "incomplete converted checkpoint advertised"
    (folder / "config.json").write_text('{"model_type":"ministral3"}')
    assert listed(), "standard config.json discovery regressed"


class NanoDiscoveryTests(unittest.TestCase):
    def test_only_complete_snapshots_appear_without_loading(self):
        try:
            if version("mlx-vlm") != "0.8.4":
                self.skipTest("Requires the pinned mlx-vlm runtime")
        except PackageNotFoundError:
            self.skipTest("Requires the packaged MLX runtime")
        with tempfile.TemporaryDirectory() as root:
            result = subprocess.run([sys.executable, "-I", "-B", __file__, "--smoke", root],
                                    capture_output=True, text=True, timeout=60)
            self.assertEqual(result.returncode, 0, result.stderr)


if __name__ == "__main__":
    if len(sys.argv) == 3 and sys.argv[1] == "--smoke":
        smoke(Path(sys.argv[2]))
    else:
        unittest.main()
