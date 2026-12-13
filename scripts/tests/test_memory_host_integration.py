"""Install the hooks against the pinned server and drive its normal FastAPI load/management paths."""
import importlib
from importlib.metadata import PackageNotFoundError, version
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest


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

    base = SimpleNamespace(app=FastAPI(),__version__="0.8.4")
    install_routes(base.app,lambda: None)
    with patch.object(host,"memory_budget",return_value=budget),patch.object(host,"_synchronize"), \
            patch.object(host,"set_allocator_limits"),patch.object(host,"mlx_usage",return_value=usage), \
            patch.object(model_memory,"mlx_usage",return_value=usage),patch.object(app,"_get_cached_model",factory):
        manager = host.install(base)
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
            if version("mlx-vlm") != "0.8.4":
                self.skipTest("Requires pinned mlx-vlm 0.8.4")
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
