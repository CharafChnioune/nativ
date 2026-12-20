"""Install the hooks against the pinned server and drive its normal FastAPI load/management paths."""
import importlib
from importlib.metadata import PackageNotFoundError, version
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import threading
import unittest


def automatic_output_smoke():
    """Run the pinned token budget and argument code, replacing only the tokenizer and GPU queue."""
    import asyncio
    from types import SimpleNamespace
    from unittest.mock import patch
    import mlx.core as mx
    from mlx_vlm.server import generation, openai, compaction
    from mlx_vlm.server.schemas import ChatRequest
    from nativ_generation import automatic_output
    from nativ_routing import Invocation

    def build(**options):
        body = dict(model="test/model", messages=[{"role": "user", "content": "hello"}],
                    nativ_max_output=True, max_tokens=262144, presence_penalty=1.5, frequency_penalty=0.25)
        return openai._build_gen_args(ChatRequest(**{**body, **options}))

    with patch.dict(os.environ, {"MLX_VLM_THINKING_BUDGET": "64"}):
        for enabled, effort in ((False, "off"), (True, "max"), (True, "xhigh")):
            args = build(enable_thinking=enabled, reasoning_effort=effort)
            assert args.thinking_budget is None
            assert args.to_template_kwargs()["reasoning_effort"] == effort
            assert args.to_template_kwargs()["enable_thinking"] is enabled
            assert args.to_generate_kwargs()["presence_penalty"] == 1.5
            assert args.to_generate_kwargs()["frequency_penalty"] == 0.25
        assert build(thinking_budget=128).thinking_budget == 128

    queued = []
    def acknowledge(request):
        queued.append((request.prompt_tokens, request.args.max_tokens))
        request.rqueue.put(generation.GenerationContext(1, request.prompt_tokens))
    generator = generation.ResponseGenerator.__new__(generation.ResponseGenerator)
    generator.config = SimpleNamespace(text_config={"max_position_embeddings": 256})
    generator.wait_until_ready = lambda: None
    generator.draft_model = None
    # mlx-vlm 0.8.5 checks these before it queues a request.
    generator._stop, generator._admission_lock = False, threading.Lock()
    generator._cancel = lambda uid: None
    generator._preprocess_request = lambda text, *_: {"input_ids": mx.array(list(range(len(text))))}
    generator.requests = SimpleNamespace(put=acknowledge)
    case = unittest.TestCase()
    with patch.object(generation, "get_configured_context_limit", return_value=128):
        args = build()
        generator.validate_context_budget("x"*35, args=args)
        assert args.max_tokens == 93
        # A resumed generation may include a new prefix. Recalculate rather than double subtract.
        generator.generate("x"*40, None, None, args)[1].close()
        assert queued[-1] == (40, 88)
        with case.assertRaises(generation.PromptTooLongError):
            generator.validate_context_budget("x"*128, args=build())
        with case.assertRaises(generation.PromptTooLongError):
            generator.validate_context_budget("x"*40, args=build(nativ_max_output=False))
        # Compacted chat and its token count use OpenAIRequest via this distinct parser.
        responses = openai._parse_response_request(dict(
            model="test/model", input="hello", nativ_max_output=True, max_output_tokens=262144,
            nativ_context_limit=120, context_management=[{"type": "compaction", "compact_threshold": 90}],
            enable_thinking=True, reasoning_effort="high", stream=True,
        ))
        args = openai._build_gen_args(responses)
        assert args.max_tokens == 262144
        assert args.to_template_kwargs()["reasoning_effort"] == "high"
        generator.validate_context_budget("x"*35, args=args)
        assert args.max_tokens == 85
        args.max_tokens = 78  # The responses compactor can return a smaller ceiling.
        generator.generate("x"*40, args=args)[1].close()
        assert queued[-1] == (40, 78)
        assert Invocation(responses.model_dump_json().encode(), "application/json").context() == 120

        async def compact(_):
            await asyncio.sleep(0)
            return compaction._context_limit(generator.config)

        async def paired():
            return await asyncio.gather(*(automatic_output.forward(None, compact, size)
                                          for size in (120, 400, True, 40)))

        assert asyncio.run(paired()) == [120, 128, 128, 40]
    with patch.object(generation, "get_configured_context_limit", return_value=None):
        for ceiling, expected in ((262144, 216), (32, 32)):
            generator.generate("x"*40, args=build(max_tokens=ceiling))[1].close()
            assert queued[-1] == (40, expected)
        generator.generate("x"*40, args=build(nativ_context_limit=60))[1].close()
        assert queued[-1] == (40, 20)


def smoke(root):
    sys.path.insert(0,str(Path(__file__).resolve().parents[2] / "PythonDistribution/Overlay"))
    from fastapi import FastAPI
    from starlette.testclient import TestClient
    from types import SimpleNamespace
    from unittest.mock import patch
    from nativ_generation import host_admission as host
    from nativ_generation.memory import GIB, MemoryBudget
    from nativ_generation import model_memory
    from nativ_generation.api import install_routes

    app = importlib.import_module("mlx_vlm.server.app")
    os.environ["NATIV_COMPUTE_LEASE_PATH"] = str(root / "compute")
    os.environ["NATIV_GENERATION_API_KEY"] = "launch-test"
    os.environ.pop("MLX_VLM_SERVER_API_KEY",None)
    value = dict(physical_memory_bytes=64*GIB,available_bytes=48*GIB,device_limit_bytes=48*GIB,
                 system_free_percent=55,system_swap_bytes=0,pressure="normal")
    budget = MemoryBudget(root / "ledger",read=lambda: dict(value))
    usage = {"active_mlx_bytes":0,"cache_bytes":0,"peak_mlx_bytes":0}
    model = root / "tiny"
    model.mkdir()
    (model / "model.safetensors").write_bytes(b"weights")
    loads = []
    def factory(path,*args,**kwargs):
        loads.append(path)
        key = (path,None,"embedding",app.runtime.config.fingerprint(kinds={"embedding"}))
        result = (object(),object(),object())
        app._model_cache_registry().set("embedding",dict(model=result[0],processor=result[1],config=result[2],
                                                        cache_key=key,model_path=path,model_kind="embedding"))
        return result

    base = SimpleNamespace(app=FastAPI(),__version__="0.8.5")
    install_routes(base.app,lambda: None)
    with patch.object(host,"memory_budget",return_value=budget),patch.object(host,"_synchronize"), \
            patch.object(host,"set_allocator_limits"),patch.object(host,"mlx_usage",return_value=usage), \
            patch.object(model_memory,"mlx_usage",return_value=usage),patch.object(app,"_get_cached_model",factory):
        manager = host.install(base)
        automatic_output_smoke()
        @base.app.post("/test-load")
        def load():
            base.get_cached_model(str(model),model_kind="embedding")
            return {"ok":True}

        with TestClient(base.app) as client:
            headers = {"Authorization":"Bearer launch-test"}
            assert client.get("/v1/amsi/memory").status_code == 401
            assert client.post("/v1/amsi/unload-idle").status_code == 401
            with patch.object(app,"_unload_model_cache_group",wraps=app._unload_model_cache_group):
                loaded = client.post("/test-load")
                assert loaded.status_code == 200, loaded.text
                assert len(loads) == 1
                status = client.get("/v1/amsi/memory",headers=headers)
                assert status.status_code == 200,status.text
                status = status.json()
                assert status["loaded_models"][0]["kind"] == "embedding",status
                assert status["reserved_bytes"] > 0 and status["active_count"] == 0,status
                released = client.post("/v1/amsi/unload-idle",headers=headers)
                assert released.status_code == 200,released.text
                assert released.json()["unloaded"] and released.json()["reserved_bytes"] == 0,released.text
                value["available_bytes"] = 16*GIB
                denied = client.post("/test-load")
                assert denied.status_code == 409,denied.text
                assert len(loads) == 1
                assert not manager.models.models


class PinnedHostIntegrationTests(unittest.TestCase):
    def test_pinned_server_load_and_authenticated_status_and_offload(self):
        try:
            if version("mlx-vlm") != "0.8.5":
                self.skipTest("Requires pinned mlx-vlm 0.8.5")
        except PackageNotFoundError:
            self.skipTest("Requires the packaged MLX runtime")
        # Installing monkey patches in a fresh interpreter preserves other tests' global state.
        with tempfile.TemporaryDirectory() as root:
            result = subprocess.run([sys.executable,"-I","-B",__file__,"--smoke",root],
                                    capture_output=True,text=True,timeout=60)
            self.assertEqual(result.returncode,0,result.stderr)


if __name__ == "__main__":
    if len(sys.argv)==3 and sys.argv[1]=="--smoke":
        smoke(Path(sys.argv[2]))
    else:
        unittest.main()
