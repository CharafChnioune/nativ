"""Discover placement and control tests without Hub access, downloads or model loads."""
import json
import sys
import tempfile
import threading
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import Mock, patch

import httpx
from starlette.responses import Response

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "PythonDistribution/Overlay"))
import nativ_discover_fit as fit
import nativ_discover_metadata as metadata
import nativ_peers
import nativ_routing
from nativ_generation.memory import NANO_MLX_REPO, NANO_REPO, NANO_UNCENSORED_REPO, checkpoint_estimate

GIB = 1 << 30
SHA = "a" * 40
CAPS = {"language": {"generation_model_types": ["glm4_moe_lite", "qwen2"]},
        "speech_to_text": {"model_types": ["parakeet"]},
        "image_generation": {"model_types": ["qwen_image"]}}
CONFIG = {"model_type": "glm4_moe_lite", "num_hidden_layers": 4, "hidden_size": 64,
          "num_attention_heads": 4, "num_key_value_heads": 2, "max_position_embeddings": 4096}
URL = "http://100.64.1.2:32490"
PAIR = {"url": URL, "key": "paired-key"}


def fileinfo(size):
    return {"size": size, "digest": "1" * 64}


def record(repo, revision=None):
    return {"repo": repo, "revision": revision or SHA, "tags": [], "pipeline": "text-generation",
            "files": {"config.json": fileinfo(160), "tokenizer.json": fileinfo(724),
                      "model.safetensors": fileinfo(4 * GIB)}}


def layout(repo_record, config):
    names = {f"model.layers.{i}.w": "model.safetensors" for i in range(4)}
    return metadata.compact_layout(repo_record,config,repo_record["files"],names,dict.fromkeys(names,GIB))


def snapshot(room=16 * GIB, disk=32 * GIB, **overrides):
    status = dict(pressure="normal", capacity_bytes=room, available_bytes=20*GIB, headroom_bytes=4*GIB,
                  budget_usage_bytes=0, budget_bytes=20*GIB, loaded_models=[], active_count=0)
    return dict(memory=dict(status,**overrides), local_disk=disk, disk=disk)


def reply(layouts, room=3*GIB, disk=16*GIB, busy=False):
    return dict(busy=busy, pressure="normal", capacity=room, disk=disk,
                present={model["repo"]: [] for model in layouts})


class FitTests(unittest.TestCase):
    def setUp(self):
        cache = tempfile.TemporaryDirectory()
        self.addCleanup(cache.cleanup)
        self.enterContext(patch.object(fit.assets,"hub_cache",return_value=Path(cache.name)))
        self.enterContext(patch.object(fit.assets,"cached_file",return_value=None))
        self.register = self.enterContext(patch.object(fit.cluster,"_remember"))
        self.source = Mock()
        self.source.inventory.side_effect = record
        self.source.document.return_value = CONFIG
        self.source.layout.side_effect = layout
        self.telemetry = Mock(return_value=snapshot())
        self.probe = Mock(side_effect=lambda pair,layouts:reply(layouts))
        self.preview = fit.DiscoverFit(source=self.source, capabilities=lambda:CAPS,
                                       snapshot=self.telemetry, probe=self.probe)

    def tearDown(self):
        self.register.assert_not_called()

    def results(self, mode, repos=("org/a",), pairs=(PAIR,), connected=lambda p: True):
        inputs = fit.normalize(dict(mode=mode, repos=list(repos), revisions=dict.fromkeys(repos,SHA)))
        return self.preview.batch(inputs,pairs,connected)["results"]

    def test_strict_repo_revision_mode_and_batch_bounds(self):
        for body in [
            {"repos": [name], "mode": "local"} for name in
            ["/a/b", "https://hub.example.org/a/b", "a/b/../c", "a/b.git", "a/..", "external/local", None]
        ] + [
            {"repos":["a/b"], "mode":"both"}, {"repos":["a/b"]},
            {"repos":["a/b"], "mode":"local", "revisions":{"a/b":"main"}},
            {"repos":["a/b"], "mode":"local", "revisions":{"other/b":SHA}},
            {"repos":["a/b","a/b"], "mode":"local"}, {"repos":[], "mode":"split"},
            {"repos":[f"a/b{i}" for i in range(fit.BATCH+1)], "mode":"split"},
            {"repos":["a/b"], "mode":"local", "context_tokens":True},
        ]:
            with self.subTest(body=body), self.assertRaises(fit.ClusterError):
                fit.normalize(body)

    def test_local_rechecks_memory_disk_and_uses_no_split_metadata(self):
        out = self.results("local", pairs=())[0]
        self.assertEqual(set(out),{"repo","revision","local"})
        self.assertEqual(out["local"]["state"],"fits")
        self.assertEqual(out["local"]["required_bytes"],fit.model_estimate(4*GIB,CONFIG,context_tokens=4096)["estimated_bytes"])
        self.assertEqual(out["local"]["download_bytes"],4*GIB+884)
        for live,code,state in [
            (snapshot(room=1),"insufficient_memory","does_not_fit"),
            (snapshot(disk=1),"insufficient_disk","does_not_fit"),
            (snapshot(pressure="critical"),"system_memory_pressure","does_not_fit"),
            (snapshot(room=None),"memory_telemetry_unavailable","unknown"),
        ]:
            self.telemetry.return_value = live
            value=self.results("local")[0]["local"]
            self.assertEqual((value["state"],value["code"]),(state,code))
        self.probe.assert_not_called()
        self.source.layout.assert_not_called()

    def test_local_checks_index_and_reports_rows_independently(self):
        def inventory(repo, revision):
            if repo.endswith("gated"):
                raise OSError()
            result = record(repo,revision)
            if repo.endswith("missing"):
                result["files"]["model.safetensors.index.json"] = fileinfo(30)
            return result
        self.source.inventory.side_effect = inventory
        self.source.verify_index.side_effect = fit.ClusterError("checkpoint_incomplete","Missing a shard.")
        repos = ("org/gated","org/missing","org/working")
        rows=self.results("local",repos)
        self.assertEqual([r["repo"] for r in rows],list(repos))
        self.assertEqual([r["local"]["code"] for r in rows],["metadata_unavailable","checkpoint_incomplete","fits"])
        self.source.verify_index.assert_called_once()

    def test_native_nano_mxfp4_has_local_fit_only_with_founder_runtime(self):
        sizes = [19_998_636_842, 19_978_548_978, 19_998_712_196, 3_314_684_526]
        files = {f"consolidated-{i:05d}-of-00004.safetensors": fileinfo(size)
                 for i,size in enumerate(sizes,1)}
        files.update({"params.json": fileinfo(3908), "tekken.json": fileinfo(33_528_416),
                      metadata.NANO_INDEX: fileinfo(5_169_469)})
        item = dict(record(NANO_REPO), pipeline=None, tags=["vLLM"], files=files)
        params = dict(n_layers=72, n_heads=16, n_kv_heads=1, head_dim=256, dim=3072,
                      gdp={"n_qk_heads":24}, vision_encoder={"image_size":1540},
                      hybrid_layer_pattern="ME"*28 + "M-"*8,
                      moe={"experts_fake_quant":"mxfp4","num_experts":512,"expert_hidden_dim":4096,
                           "num_experts_per_tok":10,"expert_latent_dim":768},
                      converted={"PackMxfp4RoutedExperts":True})
        self.source.inventory.side_effect = None
        self.source.inventory.return_value = item
        self.source.document.return_value = params
        self.telemetry.return_value = snapshot(room=80*GIB, disk=100*GIB)
        def result(mode="local"):
            return self.results(mode, (item["repo"],))[0][mode]
        self.assertEqual(result()["code"], "unsupported_architecture")
        self.preview.capabilities = lambda: {"language": {"generation_model_types": ["mistral5"]}}
        local = result()
        self.assertEqual(local["state"], "fits")
        self.assertEqual(local["required_bytes"], 72_268_197_778)
        self.assertEqual(local["download_bytes"], sum(info["size"] for info in files.values()))
        self.source.document.assert_called_with(item, "params.json")
        self.source.verify_index.assert_called_once_with(item, metadata.NANO_INDEX)
        with patch.dict(item, repo=NANO_UNCENSORED_REPO, pipeline="image-text-to-text", tags=["uncensored"]):
            self.assertEqual(result()["required_bytes"], local["required_bytes"])
            self.assertEqual(result("split")["code"], "cluster_model_unsupported")
        self.telemetry.return_value = snapshot(room=local["required_bytes"]-1, disk=100*GIB)
        self.assertEqual(result()["code"], "insufficient_memory")
        self.assertEqual(result("split")["code"], "cluster_model_unsupported")
        self.probe.assert_not_called()
        self.source.layout.assert_not_called()
        for change in ({"converted":{}}, {"dim":4096}, {"n_layers":76}, {"n_kv_heads":8}):
            with self.subTest(change=change), patch.dict(params, change):
                self.assertEqual(result()["code"], "memory_estimate_unknown")
        with patch.dict(files, {"config.json":fileinfo(100)}):
            self.source.document.return_value = dict(params, model_type="mistral5")
            self.assertEqual(result()["code"], "unsupported_architecture")
        del files["tekken.json"]
        self.assertEqual(result()["code"], "tokenizer_unverified")
        del files[metadata.NANO_INDEX]
        self.assertEqual(result()["code"], "checkpoint_incomplete")

    def test_nano_mlx_export_uses_same_depth_at_preview_and_admission(self):
        moe = dict(experts_fake_quant="mxfp4", num_experts=512, expert_hidden_dim=4096)
        params = dict(n_layers=72, n_heads=16, n_kv_heads=1, head_dim=256, dim=3072,
                      gdp={"n_qk_heads":24}, vision_encoder={"image_size":1540},
                      hybrid_layer_pattern="ME"*36, moe=moe, converted={"PackMxfp4RoutedExperts":True})
        text = dict(num_attention_heads=16, num_key_value_heads=1, head_dim=256, hidden_size=3072,
                    hybrid_layer_pattern=params["hybrid_layer_pattern"], moe=moe)
        config = dict(model_type="mistral5", text_config=text, vision_config={"model_type":"pixtral"})
        mapping = {str(i):f"model-{i:05d}-of-00014.safetensors" for i in range(1,15)}
        docs = {"params.json":params, "config.json":config, "tekken.json":{},
                "model.safetensors.index.json":{"metadata":{"total_size":1250}, "weight_map":mapping}}
        source = self.preview.source = metadata.HubMetadata()
        with tempfile.TemporaryDirectory() as path:
            root = Path(path)
            for name in mapping.values():
                (root / name).write_bytes(b"x"*100)
            for name,doc in docs.items():
                (root / name).write_text(json.dumps(doc))
            files = {f.name:fileinfo(f.stat().st_size) for f in root.iterdir()}
            source.inventory = Mock(return_value=dict(record(NANO_MLX_REPO), files=files))
            source.read = Mock(side_effect=lambda _,name:(root/name).read_bytes())
            self.preview.capabilities = lambda: {"language": {"generation_model_types": ["mistral5"]}}
            result = self.results("local", (NANO_MLX_REPO,))[0]["local"]
            self.assertEqual(result["state"], "fits")
            estimate = checkpoint_estimate(root,"text_generation",context_tokens=4096)
            self.assertEqual(estimate["kv_bytes"], 301_989_888)
            resident = checkpoint_estimate(root,"text_generation",context_tokens=1)
            self.assertEqual(result["required_bytes"], resident["estimated_bytes"] + estimate["kv_bytes"] + 512*(1<<20))
            self.assertEqual(self.results("split", (NANO_MLX_REPO,))[0]["split"]["code"],
                             "cluster_model_unsupported")
            text["hidden_size"] = 4096
            (root / "config.json").write_text(json.dumps(config))
            with self.assertRaises(fit.GenerationError):
                checkpoint_estimate(root,"text_generation",context_tokens=4096)

    def test_requires_supported_model_and_tokenizer(self):
        self.source.document.return_value = dict(CONFIG,model_type="unsupported")
        self.assertEqual(self.results("local")[0]["local"]["code"],"unsupported_architecture")
        self.source.document.return_value = dict(CONFIG,model_type="qwen2")
        self.assertEqual(self.results("split")[0]["split"]["code"],"cluster_model_unsupported")
        self.source.layout.assert_not_called()
        missing=record("org/a")
        del missing["files"]["tokenizer.json"]
        self.source.inventory.side_effect=None
        self.source.inventory.return_value=missing
        self.assertEqual(self.results("local")[0]["local"]["code"],"tokenizer_unverified")

    def test_local_speech_and_images_budget_their_own_workspace(self):
        for kind, mod, pipeline in [("audio_stt","parakeet","automatic-speech-recognition"),
                                    ("image_generation","qwen_image","text-to-image")]:
            with self.subTest(kind=kind):
                item=dict(record("org/a"),pipeline=pipeline)
                del item["files"]["tokenizer.json"]
                self.source.inventory.side_effect=None
                self.source.inventory.return_value=item
                self.source.document.return_value={"model_type":mod}
                result=self.results("local",pairs=())[0]["local"]
                self.assertEqual(result["state"],"fits")
                self.assertEqual(result["required_bytes"],fit.model_estimate(4*GIB,{},kind)["estimated_bytes"])

    def test_group_placement_estimates_all_ranks_and_checks_disk_once_per_batch(self):
        self.telemetry.return_value=snapshot(room=3*GIB)
        rows=self.results("split",("org/b","org/a"))
        self.assertEqual([r["split"]["state"] for r in rows],["fits","fits"])
        self.assertEqual(rows[0]["split"]["rank_count"],2)
        expected=fit.model_estimate(2*GIB,CONFIG,context_tokens=4096)
        self.assertEqual(rows[0]["split"]["required_bytes"],2*(2*GIB+expected["workspace_bytes"])+expected["kv_bytes"])
        self.assertEqual(rows[0]["split"]["download_bytes"],4*GIB+884)
        self.probe.assert_called_once()
        self.probe.side_effect=lambda pair,layouts:reply(layouts,disk=1)
        self.assertEqual(self.results("split")[0]["split"]["code"],"cluster_insufficient_disk")
        self.probe.side_effect=lambda pair,layouts:reply(layouts,busy=True)
        self.assertEqual(self.results("split")[0]["split"]["code"],"no_available_peers")
        self.probe.reset_mock()
        self.assertEqual(self.results("split",pairs=())[0]["split"]["code"],"no_paired_macs")
        self.probe.assert_not_called()

    def test_revocation_during_probe_and_busy_local_external_worker(self):
        connected=Mock(side_effect=[True,False])
        value=self.results("split",connected=connected)[0]["split"]
        self.assertEqual(value["state"],"unknown")
        self.telemetry.return_value=snapshot(reservations=[dict(owner="video")])
        self.assertEqual(self.results("split")[0]["split"]["code"],"host_busy")

    def test_warm_split_requires_same_revision_context_and_still_connected_ranks(self):
        self.telemetry.return_value=snapshot(room=0,active_count=1)
        self.probe.side_effect=lambda p,layouts:reply(layouts,room=0,disk=0,busy=True)
        ranks=[{"node":None,"estimated_bytes":112},{"node":URL,"estimated_bytes":230}]
        with patch.object(fit.cluster,"active_plan",return_value={"ranks":ranks}) as active:
            value=self.results("split")[0]["split"]
            self.assertEqual(value,dict(state="fits",code="fits",required_bytes=342,download_bytes=0,rank_count=2))
            active.assert_called_once_with("org/a",4096,revision=SHA)
            self.probe.side_effect=lambda p,layouts:None
            self.assertNotEqual(self.results("split")[0]["split"]["state"],"fits")

    def test_cache_credit_is_revision_scoped(self):
        self.telemetry.return_value=snapshot(room=GIB,loaded_models=[dict(model="other",kind="text_generation")])
        self.assertEqual(self.results("local")[0]["local"]["code"],"insufficient_memory")
        self.telemetry.return_value=snapshot(room=GIB,loaded_models=[dict(model=SHA,kind="text_generation")])
        self.assertEqual(self.results("local")[0]["local"]["state"],"fits")

    def test_pair_inventory_rejects_paths_and_returns_names_only(self):
        node=SimpleNamespace(lock=threading.Lock(),rank=None)
        request={k:record("org/a")[k] for k in ("repo","revision","files")}
        with patch.object(fit,"capacity_snapshot",return_value=snapshot()), \
                patch.object(fit.cluster,"versions",return_value={"protocol":1,"mlx":"test","mlx-vlm":"test"}), \
                patch.object(fit.assets,"cached_file",side_effect=lambda r,n:n=="config.json"):
            result=fit.peer_inventory({"models":[request]},node)
            self.assertEqual(result["present"],{"org/a":["config.json"]})
            self.assertEqual(result["versions"]["mlx"],"test")
            request["files"]["../config.json"]=fileinfo(160)
            with self.assertRaises(fit.ClusterError):
                fit.peer_inventory({"models":[request]},node)


class RouteTests(unittest.IsolatedAsyncioTestCase):
    async def test_only_authenticated_nonbrowser_loopback_control_works_with_sharing_off(self):
        network=nativ_peers.Network(Response(status_code=404),"control")
        router=nativ_routing.Router(network.app,network)
        body=dict(repos=["org/model"],mode="local")
        value=dict(results=[dict(repo="org/model",revision=SHA,local={"state":"fits"})])
        with patch.object(fit.DiscoverFit,"batch",return_value=value) as batch:
            for host,headers,status in [
                ("127.0.0.1",{},403),("100.64.1.2",{"x-amsi-control":"control"},403),
                ("127.0.0.1",{"x-amsi-control":"control","Origin":"https://outside.test"},403),
                ("::1",{"x-amsi-control":"control"},200),
            ]:
                transport=httpx.ASGITransport(app=router,client=(host,1234))
                async with httpx.AsyncClient(transport=transport,base_url="http://localhost") as client:
                    result=await client.post("/v1/amsi/discover-fit",headers=headers,json=body)
                    self.assertEqual(result.status_code,status)
                    if status==200:
                        self.assertEqual(result.json(),value)
                        invalid=await client.post("/v1/amsi/discover-fit",headers=headers,json=dict(body,repos=["/tmp/model"]))
                        self.assertEqual(invalid.status_code,422)
            batch.assert_called_once()
            self.assertEqual(batch.call_args.args[1],[])
