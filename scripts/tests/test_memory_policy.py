"""Local RAM admission with deterministic sensors, a real interprocess ledger and fake model work."""
import asyncio
import json
import multiprocessing
import os
import queue
from pathlib import Path
import tempfile
import threading
import time
from types import SimpleNamespace
import unittest
from unittest.mock import Mock, patch
import sys

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "PythonDistribution/Overlay"))
from nativ_generation import host_admission as host
from nativ_generation import model_memory
from nativ_generation.contracts import GenerationError
from nativ_generation.memory import NANO_MLX_REPO, NANO_REPO, NANO_UNCENSORED_REPO
from nativ_generation.memory import GIB, IDLE_TIMEOUT_SECONDS, MemoryBudget, MemoryGuard, checkpoint_estimate, fit_expert_cache, media_estimate, memory_budget, model_estimate
from nativ_generation.model_memory import ModelMemory, PendingRows, check_loading_memory, guarded
from nativ_generation.workload_memory import audio_workspace, embedding_workspace
from nativ_generation.resources import ComputeAdmission


def sensor(physical=64, available=48, device=42, pressure="normal"):
    return dict(physical_memory_bytes=physical * GIB, available_bytes=available * GIB,
                device_limit_bytes=device * GIB, pressure=pressure, system_free_percent=55, system_swap_bytes=GIB)


def contend(root, ready, start, release, result):
    budget = MemoryBudget(root, read=sensor)
    ready.put(True)
    start.wait(8)
    try:
        lease = budget.reserve("worker", 24 * GIB)
    except GenerationError as error:
        result.put(error.code)
    else:
        result.put("acquired")
        release.wait(8)
        # Simulate SIGKILL: neither a destructor nor lease.close removes the record.
        os._exit(0)


class MemoryPolicyTests(unittest.TestCase):
    def test_pinned_ltx25_low_memory_peak_is_scoped_to_the_verified_stages(self):
        manifest = json.loads((Path(__file__).resolve().parents[2] /
            "PythonDistribution/VideoRuntimes/ltx-2.5-distilled-local.json").read_text())
        for item in manifest["models"]["files"]:
            if not item["path"].endswith(".safetensors"):
                continue
            blob = self.root / item["path"]
            blob.parent.mkdir(parents=True, exist_ok=True)
            # Sparse files exercise the real inventory without loading any weights.
            with blob.open("wb") as stream:
                stream.truncate(item["bytes"])
        request = dict(operation="text_to_video", width=1280, height=704, frame_count=121, fps=24)
        payload = dict(request=request, prepared=dict(model_path=str(self.root)),
                       profile=dict(id=manifest["profile_id"], modality="video"))
        estimate = media_estimate(manifest, payload)
        self.assertEqual(estimate["weights_bytes"], 30_159_283_875)
        self.assertEqual(estimate["estimated_bytes"], 2 * 30_159_283_875 + 1280 * 704 * 121 * 64)
        self.assertGreater(estimate["estimated_bytes"], 2 * 31_873_251_974)
        for altered in (dict(operation="image_to_video"), dict(fps=25), dict(inputs=["first_frame"]),
                        dict(frame_count=129), dict(width=1344)):
            self.assertGreater(media_estimate(manifest, dict(payload, request=request | altered))["estimated_bytes"],
                               150_000_000_000)
        self.assertGreater(media_estimate(dict(manifest, source={}), payload)["estimated_bytes"], 150_000_000_000)
        (self.root / "connector.safetensors").unlink()
        self.assertGreater(media_estimate(manifest, payload)["estimated_bytes"], 150_000_000_000)

    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.value = sensor()
        self.budget = MemoryBudget(self.root / "ledger", read=lambda: dict(self.value))
        self.config = dict(num_hidden_layers=16, num_key_value_heads=4, num_attention_heads=16,
                           hidden_size=1024, max_position_embeddings=16384)

    def test_independent_device_physical_and_current_headroom_limits(self):
        self.assertEqual(self.budget.capacity(), 32 * GIB)
        self.value.update(sensor(physical=8, available=8, device=7))
        self.assertEqual(self.budget.capacity(), 4 * GIB)
        self.value.update(sensor(physical=128, available=96, device=40))
        self.assertEqual(self.budget.capacity(), 40 * GIB)
        self.value["available_bytes"] = 34 * GIB
        self.assertEqual(self.budget.capacity(), 18 * GIB)

    def test_available_ram_counts_file_cache_that_macos_still_lists_as_active(self):
        from nativ_generation import memory
        outputs = {"/usr/bin/memory_pressure": "System-wide memory free percentage: 40%\n",
                   "/usr/sbin/sysctl": "vm.swapusage: total = 1024.00M  used = 0.25M  free = 1023.75M\nhw.memsize: 137438953472\n",
                   "/usr/bin/vm_stat": "Mach Virtual Memory Statistics: (page size of 16384 bytes)\nPages free: 100.\nPages inactive: 10.\nFile-backed pages: 300.\n"}
        with patch.object(memory.sys, "platform", "darwin"), \
                patch("nativ_generation.darwin_memory.sample", side_effect=OSError), \
                patch.object(memory.subprocess, "check_output", side_effect=lambda command, **_: outputs[command[0]]):
            self.assertEqual(memory.snapshot()["available_bytes"], 400 * 16384)

    def test_system_reserve_is_a_quarter_of_memory_between_4_and_16_gib(self):
        for physical, reserve in [(8, 4), (16, 4), (32, 8), (64, 16), (96, 16), (128, 16), (512, 16)]:
            self.value.update(sensor(physical=physical, available=physical, device=physical))
            self.assertEqual(self.budget.status()["headroom_bytes"], reserve * GIB, physical)
        # The refused load of 2026-12-19: the Nano estimate on a 128 GiB Mac with 101,287,968,768 bytes available.
        self.value.update(sensor(physical=128, device=107), available_bytes=101_287_968_768)
        self.budget.reserve("text_generation", 71_429_336_978).close()
        MemoryGuard(read=lambda: dict(self.value, available_bytes=16 * GIB), strict=True)
        with self.assertRaises(GenerationError):
            MemoryGuard(read=lambda: dict(self.value, available_bytes=16 * GIB - 1), strict=True)

    def test_unknown_telemetry_and_critical_or_drained_ram_refuse_cached_and_new_work(self):
        for field in ("physical_memory_bytes", "available_bytes", "device_limit_bytes", "pressure"):
            self.value = sensor()
            del self.value[field]
            with self.assertRaises(GenerationError) as failure:
                self.budget.reserve("stt", GIB)
            self.assertEqual(failure.exception.code, "memory_telemetry_unavailable")
        self.value = sensor(available=10)
        with self.assertRaises(GenerationError):
            self.budget.validate(self.budget.status(), 0)
        self.value = sensor(pressure="critical")
        with self.assertRaises(GenerationError) as critical:
            self.budget.reserve("embedding", 1)
        self.assertEqual(critical.exception.code, "system_memory_pressure")

    def test_allocated_weights_are_not_charged_twice_but_future_kv_is_still_reserved(self):
        with self.budget.reserve("text", 20 * GIB) as lease:
            self.assertEqual(self.budget.capacity(), 12 * GIB)
            self.value["available_bytes"] -= 12 * GIB
            lease.mark_resident(12 * GIB)
            status = self.budget.status()
            self.assertEqual(status["pending_bytes"], 8 * GIB)
            self.assertEqual(status["capacity_bytes"], 12 * GIB)
            self.assertEqual(status["reserved_bytes"], 20 * GIB)
            self.assertNotIn("pid", status["reservations"][0])
            self.value.update(active_mlx_bytes=30 * GIB, cache_bytes=4 * GIB)
            self.assertEqual(self.budget.capacity(), 8 * GIB)
        self.assertEqual(self.budget.status()["reserved_bytes"], 0)

    def test_cross_process_compare_and_reserve_and_abnormal_exit(self):
        ctx = multiprocessing.get_context("spawn")
        ready, results = ctx.Queue(), ctx.Queue()
        start, release = ctx.Event(), ctx.Event()
        children = [ctx.Process(target=contend, args=(self.budget.root, ready, start, release, results))
                    for _ in range(2)]
        try:
            for child in children:
                child.start()
            for _ in children:
                ready.get(timeout=8)
            start.set()
            outcomes = sorted(results.get(timeout=8) for _ in children)
            self.assertEqual(outcomes, ["acquired", "insufficient_memory"])
            self.assertEqual(self.budget.status()["reserved_bytes"], 24 * GIB)
        finally:
            release.set()
            for child in children:
                child.join(8)
                if child.is_alive():
                    child.kill()
                    child.join()
            ready.close()
            results.close()
        self.assertEqual(self.budget.status()["reservations"], [])

    def test_split_worker_checks_inherited_rank_claim_and_uses_the_canonical_ledger(self):
        with patch.dict(os.environ, {"HOME":str(self.root),"NATIV_GENERATION_ROOT":str(self.root/"isolated"/"media")},clear=True):
            self.assertEqual(memory_budget().root,self.root/"Library/Application Support/io.github.charafchnioune.nativ/memory-reservations")
        job = dict(session="fixture",repo="local/test",rank=0,estimated_bytes=GIB,context_tokens=128)
        (self.root/"job.json").write_text(json.dumps(job))
        with self.budget.reserve("cluster:fixture",GIB) as lease, patch.dict(os.environ, {
            "NATIV_SPLIT_CHILD":"1","NATIV_CLUSTER_DIR":str(self.root),"NATIV_CLUSTER_MEMORY_FD":str(lease.file.fileno())}):
            self.assertTrue(self.budget.split_claim("local/test",128))
            for model,context in [("local/other",10),("local/test",129)]:
                with self.assertRaises(GenerationError):
                    self.budget.split_claim(model,context)
            with open(lease.file.name) as different:
                os.environ["NATIV_CLUSTER_MEMORY_FD"]=str(different.fileno())
                with self.assertRaises(GenerationError):
                    self.budget.split_claim("local/test",10)

    def test_model_estimate_uses_local_tensor_inventory_and_effective_context(self):
        (self.root / "config.json").write_text(json.dumps(self.config))
        (self.root / "model.safetensors").write_bytes(b"x" * 100)
        one = checkpoint_estimate(self.root, "text_generation", context_tokens=10)
        two = checkpoint_estimate(self.root, "text_generation", context_tokens=20)
        self.assertEqual(one["weights_bytes"], 100)
        self.assertEqual(one["kv_bytes"] * 2, two["kv_bytes"])
        self.assertEqual(one["kv_bytes"], 2 * 2 * 16 * 4 * 64 * 10)
        (self.root / "model.safetensors.index.json").write_text(json.dumps({"weight_map": {"a": "missing.safetensors"}}))
        with self.assertRaises(GenerationError) as error:
            checkpoint_estimate(self.root, "embedding")
        self.assertEqual(error.exception.code, "memory_estimate_unknown")
        with self.assertRaises(GenerationError):
            model_estimate(1024, {}, context_tokens=12)

    def test_expert_offload_folder_counts_its_resident_part_and_its_cache_not_every_file(self):
        import struct
        from nativ_generation.memory import expert_offload

        def safetensors(path, tensors):
            header, offset = {}, 0
            for name, size in tensors.items():
                header[name] = {"dtype": "U8", "shape": [size], "data_offsets": [offset, offset + size]}
                offset += size
            head = json.dumps(header).encode()
            path.write_bytes(struct.pack("<Q", len(head)) + head + b"x" * offset)

        (self.root / "config.json").write_text(json.dumps(self.config))
        self.assertIsNone(expert_offload(self.root))
        # The layout mlx_vlm.moe_offload writes: resident shards, one file of experts per layer, an index.
        safetensors(self.root / "resident-0001.safetensors", {"language_model.layers.0.attn.wkv.weight": 100,
                                                              "language_model.layers.1.engram.embed.weight": 5000})
        (self.root / "experts").mkdir()
        safetensors(self.root / "experts/layer_0000.safetensors", {"e0.gate_proj.weight": 3000})
        experts = (self.root / "experts/layer_0000.safetensors").stat().st_size
        (self.root / "model.safetensors.index.json").write_text(json.dumps({"weight_map": {"a": "resident-0001.safetensors"}}))
        (self.root / "offload_index.json").write_text(json.dumps({"layers": [0], "num_experts": 1}))
        self.assertEqual(expert_offload(self.root, physical=128 * GIB), (100, experts))
        self.assertEqual(expert_offload(self.root, physical=2000), (100, 1000))
        plain = model_estimate(100, self.config, "text_generation", 10)
        estimate = checkpoint_estimate(self.root, "text_generation", context_tokens=10)
        self.assertEqual(estimate["expert_cache_bytes"], experts)
        self.assertEqual(estimate["weights_bytes"], 100 + experts)
        self.assertEqual(estimate["workspace_bytes"], plain["workspace_bytes"])
        self.assertEqual(estimate["estimated_bytes"], plain["estimated_bytes"] + experts)
        (self.root / "resident-0001.safetensors").write_bytes(b"\x01")
        with self.assertRaises(GenerationError) as error:
            checkpoint_estimate(self.root, "text_generation", context_tokens=10)
        self.assertEqual(error.exception.code, "memory_estimate_unknown")

    def test_the_expert_cache_gives_way_until_a_request_fits_beside_it(self):
        estimate = lambda: dict(estimated_bytes=82 * GIB, weights_bytes=80 * GIB, expert_cache_bytes=64 * GIB)
        self.assertEqual(fit_expert_cache(estimate(), 100 * GIB), estimate())   # room enough
        self.assertEqual(fit_expert_cache(estimate(), 84 * GIB),
                         dict(estimated_bytes=76 * GIB, weights_bytes=74 * GIB, expert_cache_bytes=58 * GIB))
        # Never below half. The model then loads with less room for a request, or not at all.
        self.assertEqual(fit_expert_cache(estimate(), 10 * GIB)["expert_cache_bytes"], 32 * GIB)
        plain = dict(estimated_bytes=GIB, weights_bytes=GIB)
        self.assertEqual(fit_expert_cache(dict(plain), 0), plain)

    def test_selective_hub_download_is_measured_offline_without_repository_docs(self):
        from fnmatch import fnmatch
        (self.root / "model.safetensors").write_bytes(b"x" * 100)

        def selective(repo, *, revision, local_files_only, allow_patterns=("*",)):
            self.assertEqual((repo, revision, local_files_only), ("local/parakeet", "a" * 40, True))
            for name in ("config.json", "model.safetensors", "model.safetensors.index.json", "weights.npz"):
                self.assertTrue(any(fnmatch(name, p) for p in allow_patterns))
            if any(fnmatch("README.md", p) for p in allow_patterns):
                raise OSError("Unselected repository file")
            return self.root

        with patch.dict(sys.modules, huggingface_hub=SimpleNamespace(snapshot_download=selective)):
            result = checkpoint_estimate("local/parakeet", "audio_stt", revision="a" * 40)
            self.assertEqual(result["weights_bytes"], 100)
            (self.root / "model.safetensors").unlink()
            with self.assertRaises(GenerationError):
                checkpoint_estimate("local/parakeet", "audio_stt", revision="a" * 40)

    def test_native_nano_estimate_counts_all_packed_experts_and_one_kv_head_per_slot(self):
        repo = "mistralai/NemoChonk-Nano-95B-A7B-Preview"
        params = dict(n_layers=72, n_heads=16, n_kv_heads=1, head_dim=256, dim=3072,
                      gdp={"n_qk_heads":24}, vision_encoder={"image_size":1540},
                      hybrid_layer_pattern="ME"*36,
                      moe={"experts_fake_quant":"mxfp4","num_experts":512,"expert_hidden_dim":4096},
                      converted={"PackMxfp4RoutedExperts":True})
        (self.root / "params.json").write_text(json.dumps(params))
        (self.root / "tekken.json").write_text("{}")
        index = self.root / "consolidated.safetensors.index.json"
        mapping = {str(i):f"consolidated-{i:05d}-of-00004.safetensors" for i in range(1,5)}
        for shard in mapping.values():
            (self.root / shard).write_bytes(b"x"*100)
        index.write_text(json.dumps({"metadata":{"total_size":360}, "weight_map":mapping}))
        def selective(model, *, revision, local_files_only, allow_patterns):
            self.assertEqual((model, revision, local_files_only), (repo, "a"*40, True))
            self.assertTrue({"params.json", "tekken.json"} <= set(allow_patterns))
            return self.root
        with patch.dict(sys.modules, huggingface_hub=SimpleNamespace(snapshot_download=selective)):
            result = checkpoint_estimate(repo, "text_generation", revision="a"*40, context_tokens=1)
        self.assertEqual(result["weights_bytes"], 400)
        self.assertEqual(result["kv_bytes"], 4*72*1*256)
        self.assertEqual(checkpoint_estimate(self.root, "auto", context_tokens=4096)["kv_bytes"],
                         result["kv_bytes"]*4096)
        (self.root / mapping["4"]).write_bytes(b"x")
        with self.assertRaises(GenerationError):
            checkpoint_estimate(self.root, "text_generation", context_tokens=1)
        (self.root / mapping["4"]).write_bytes(b"x"*100)
        index.unlink()
        with self.assertRaises(GenerationError):
            checkpoint_estimate(self.root, "text_generation", context_tokens=1)

    def test_video_budget_increases_with_frame_count_before_worker_dispatch(self):
        (self.root / "model.safetensors").write_bytes(b"x" * 100)
        payload = dict(profile={"modality": "video"}, prepared={"model_path": self.root},
                       request=dict(width=1024,height=640,frame_count=17))
        short = media_estimate({}, payload)
        payload["request"]["frame_count"] = 97
        longer = media_estimate({}, payload)
        self.assertGreater(longer["workspace_bytes"], short["workspace_bytes"])
        self.value["available_bytes"] = 16 * GIB
        with self.assertRaises(GenerationError):
            self.budget.reserve("video", longer["estimated_bytes"])

    def test_packed_nano_workspace_retains_weights_allocator_and_dense_scratch(self):
        moe = dict(experts_fake_quant="mxfp4", num_experts=512, expert_hidden_dim=4096,
                   num_experts_per_tok=10, expert_latent_dim=768)
        text = dict(num_hidden_layers=72, num_attention_heads=16, num_key_value_heads=1,
                    head_dim=256, hidden_size=3072, hybrid_layer_pattern="ME"*28 + "M-"*8, moe=moe)
        config = dict(model_type="mistral5", text_config=text)
        # Sum of the U32 expert tensors and U8 scale tensors of the 14-shard release.
        packed = 45_097_156_608 + 2_818_572_288
        for size in (62_862_029_057, 63_290_582_542):
            estimate = model_estimate(size, config, context_tokens=4096)
            self.assertEqual(estimate["weights_bytes"], size)
            self.assertEqual(estimate["workspace_bytes"], 4*GIB + (size-packed+3)//4)
            self.assertEqual(estimate["kv_bytes"], 301_989_888)
            with patch.dict(moe, num_experts_per_tok=64):
                self.assertEqual(model_estimate(size, config, context_tokens=4096)["workspace_bytes"], (size+3)//4)
            self.assertEqual(model_estimate(size+1, config, context_tokens=4096)["workspace_bytes"], (size+4)//4)

    def test_a_picture_model_claims_one_and_a_half_times_its_weights(self):
        # Qwen-Image-2.1 bf16: 33.1 GB of weights, measured peaks 46.4 GB (picture) and 47.9 GB (edit).
        for kind in ("image_generation", "image_edit"):
            estimate = model_estimate(33_100_000_000, {}, kind)
            self.assertEqual(estimate["estimated_bytes"], 49_650_000_000)
            self.assertGreater(estimate["estimated_bytes"], 47_900_000_000)
        self.assertEqual(model_estimate(GIB, {}, "image_generation")["workspace_bytes"], 2*GIB)
        self.assertEqual(model_estimate(33_100_000_000, {}, "video")["workspace_bytes"], 66_200_000_000)

    def test_pressure_guard_rechecks_actual_headroom_while_a_media_worker_runs(self):
        now = [0]
        guard = MemoryGuard(read=lambda: dict(self.value), clock=lambda: now[0], strict=True)
        self.value["available_bytes"] = 15 * GIB
        now[0] = 3
        with self.assertRaises(GenerationError) as error:
            guard.check()
        self.assertEqual(error.exception.code, "insufficient_memory")

    def test_audio_and_embedding_estimates_scale_with_actual_inputs(self):
        pcm = SimpleNamespace(nbytes=2048)
        task = SimpleNamespace(payload=SimpleNamespace(audio=pcm,request=SimpleNamespace(max_tokens=64)))
        first = audio_workspace(task)
        pcm.nbytes *= 4
        self.assertGreater(audio_workspace(task),first)
        model = SimpleNamespace(config=SimpleNamespace(hidden_size=1024))
        processor = SimpleNamespace(model_max_length=128)
        one = embedding_workspace(model,processor,["brief text"])
        self.assertEqual(embedding_workspace(model,processor,["brief text"]*3),3*one)
        self.assertGreater(embedding_workspace(model,processor,["x"*10000]),one)
        self.assertEqual(embedding_workspace(model,processor,["x"*10000]),128*1024*16)

    def test_qwen_image_processor_reports_an_area_while_other_processors_use_an_edge(self):
        area = 1_310_720
        image = SimpleNamespace(size={"longest_edge":area, "shortest_edge":4096}, max_pixels=area)
        processor = SimpleNamespace(image_processor=image)
        self.assertEqual(embedding_workspace(None,processor,["image"],images=True), area*128)
        self.assertEqual(embedding_workspace(None,processor,["a","b"],images=True), 2*area*128)
        image.size = {"longest_edge":2048}
        self.assertEqual(embedding_workspace(None,processor,["image"],images=True), 2048**2*128)
        image.size = {"longest_edge":512}
        del image.max_pixels
        self.assertEqual(embedding_workspace(None,processor,["image"],images=True), 1024**2*128)

    def test_auth_requires_known_launch_key_including_when_global_inference_is_open(self):
        try:
            import fastapi
        except ImportError:
            self.skipTest("Requires packaged FastAPI")
        request = SimpleNamespace(headers={})
        with patch.dict(os.environ, {}, clear=True):
            with self.assertRaises(fastapi.HTTPException) as unavailable:
                host._require_memory_key(request)
            self.assertEqual(unavailable.exception.status_code, 503)
            os.environ["NATIV_GENERATION_API_KEY"] = "launch"
            with self.assertRaises(fastapi.HTTPException) as wrong:
                host._require_memory_key(request)
            self.assertEqual(wrong.exception.status_code, 401)
            request.headers["authorization"] = "Bearer launch"
            host._require_memory_key(request)


class ModelLifecycleTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        root = Path(self.temp.name)
        self.now = [0]
        self.budget = MemoryBudget(root / "ledger", read=sensor)
        self.policy = ModelMemory(self.budget, clock=lambda: self.now[0])
        self.host = host.HostAdmission(ComputeAdmission(root / "compute"), models=self.policy)
        def unload(group):
            self.policy.release_group(group)
            return True
        self.policy.unload = unload

    def add(self, group, touched=0):
        lease = self.budget.reserve(group, GIB)
        self.policy.models[group] = dict(lease=lease, identity=("model",), touched=touched,
                                         estimate={"kv_bytes": 64, "weights_bytes": GIB})
        self.addCleanup(lease.close)

    def test_authenticated_metrics_keep_upstream_fields_and_follow_unload(self):
        app = SimpleNamespace(_server_runtime_snapshot=lambda: {"queue_depth": 7})
        host._install_provider_metrics(app)
        with patch.object(host, "_MANAGER", self.host):
            self.add("stt")
            self.policy.models["stt"]["provider"] = "mlx-audio"
            self.assertEqual(app._server_runtime_snapshot(),
                             {"queue_depth": 7, "loaded_providers": {"stt": "mlx-audio"}})
            self.policy.retire("stt")
            self.assertEqual(app._server_runtime_snapshot()["loaded_providers"], {})

    def test_cancellation_retires_only_new_audio_weights(self):
        request = SimpleNamespace(cancel_event=threading.Event())
        self.add("stt")
        with self.policy.scope(audio_request=request):
            self.policy.pin("stt")
            self.add("tts")
            self.policy.pin("tts")
            model_memory._scope.get().new_audio_groups.add("tts")
            request.cancel_event.set()
        self.assertEqual(set(self.policy.models), {"stt"})

    def test_auto_output_reserves_only_safe_tokens_including_prompt_and_media(self):
        from nativ_generation.memory import MIB, TEXT_ROW_OVERHEAD_BYTES
        self.add("text_generation")
        self.policy.models["text_generation"]["estimate"]["kv_bytes"] = MIB
        generator = SimpleNamespace(model_path="model")
        args = SimpleNamespace(max_tokens=262144)
        request = SimpleNamespace(args=args, prompt_tokens=1300, session=None, rqueue=object(),
                                  raw_inputs={"image": SimpleNamespace(nbytes=2*MIB+5)})
        with self.assertRaises(GenerationError) as denied:
            self.policy.reserve_row(generator, request)
        self.assertEqual(denied.exception.code, "insufficient_memory")
        self.assertEqual(args.max_tokens, 262144)
        args._nativ_max_output = True
        initial = self.budget.capacity()
        self.policy.reserve_row(generator, request)
        self.addCleanup(self.policy.rows[id(request.rqueue)][1].close)
        expected = (initial - TEXT_ROW_OVERHEAD_BYTES - 2*MIB - 5) // MIB - request.prompt_tokens
        self.assertEqual(args.max_tokens, expected)
        self.assertEqual(self.budget.capacity(), MIB - 5)
        # A second simultaneous request cannot consume even one unreserved token.
        with self.assertRaises(GenerationError) as denied:
            self.policy.reserve_row(generator, request)
        self.assertEqual(denied.exception.code, "insufficient_memory")
        self.assertEqual(len(self.policy.rows), 1)

    def test_experts_in_the_cache_stop_counting_as_memory_to_come(self):
        self.add("text_generation")
        entry = self.policy.models["text_generation"]
        entry["materialized"] = GIB // 8
        held = [GIB // 2]
        store = SimpleNamespace(stats=lambda: {"resident_bytes": held[0]})
        generator = SimpleNamespace(model_path="model", model=SimpleNamespace(moe_offload_store=store))
        for expected in (GIB // 8 + GIB // 2, GIB):  # never more than the model's reservation
            request = SimpleNamespace(args=SimpleNamespace(max_tokens=16), prompt_tokens=16, session=None,
                                      rqueue=object(), raw_inputs={})
            self.policy.reserve_row(generator, request)
            self.addCleanup(self.policy.rows[id(request.rqueue)][1].close)
            self.assertEqual(entry["lease"].record["resident_bytes"], expected)
            held[0] = 2 * GIB

    def test_idle_models_go_before_the_expert_cache_shrinks(self):
        try:
            import fastapi  # noqa: F401
        except ImportError:
            self.skipTest("Requires packaged FastAPI")
        idle = self.budget.reserve("image_generation", 10 * GIB)
        self.addCleanup(idle.close)
        self.policy.models["image_generation"] = dict(lease=idle, identity=("picture",), touched=0,
                                                      estimate={"kv_bytes": 0, "weights_bytes": 10 * GIB})
        app = Mock()
        app.is_image_generation_model.return_value = False
        app.runtime.config.draft_model = None
        app.runtime.config.apc_enabled = False
        cache = {}
        app._model_cache_registry.return_value.for_kind.return_value = cache
        def load(path, **kwargs):
            cache["cache_key"] = (path, None)
            return path
        estimate = lambda *_, **__: dict(estimated_bytes=26 * GIB, weights_bytes=24 * GIB, kv_bytes=64, expert_cache_bytes=20 * GIB)
        self.addCleanup(self.policy.release_group, "text_generation")
        with patch.dict(os.environ, MLX_VLM_DRAFT_MODEL=""), \
                patch.object(model_memory, "checkpoint_estimate", side_effect=estimate), \
                patch.object(model_memory, "mlx_usage", return_value={"active_mlx_bytes": 0}), \
                patch.object(host, "_MANAGER", self.host), patch.object(host, "mlx_usage", return_value={}):
            self.assertEqual(self.policy.cached(app, Mock(side_effect=load), "/models/offload", (), {}), "/models/offload")
            # 22 GiB were free beside the idle picture model and 32 without it: the cache gives 2, not 10.
            self.assertNotIn("image_generation", self.policy.models)
            self.assertEqual(float(os.environ["EXPERT_CACHE_GB"]), 18 * GIB / 1e9)

    def test_auto_output_preserves_smaller_caps_and_requires_telemetry(self):
        self.add("text_generation")
        generator = SimpleNamespace(model_path="model")
        args = SimpleNamespace(max_tokens=1024, _nativ_max_output=True)
        request = SimpleNamespace(args=args, prompt_tokens=112, session=None, rqueue=object(), raw_inputs={})
        for failure, value in (("memory_telemetry_unavailable", None), ("system_memory_pressure", sensor(pressure="critical"))):
            with patch.object(self.budget, "read", return_value=value), self.assertRaises(GenerationError) as denied:
                self.policy.reserve_row(generator, request)
            self.assertEqual(denied.exception.code, failure)
            self.assertFalse(self.policy.rows)
        self.policy.reserve_row(generator, request)
        self.addCleanup(self.policy.rows[id(request.rqueue)][1].close)
        self.assertEqual(args.max_tokens, 1024)

    def test_nano_load_and_admission_use_one_offline_snapshot(self):
        try:
            import fastapi
        except ImportError:
            self.skipTest("Requires packaged FastAPI")
        app = Mock()
        app.is_image_generation_model.return_value = False
        app.runtime.config.draft_model = None
        app.runtime.config.apc_enabled = False
        cache = {}
        app._model_cache_registry.return_value.for_kind.return_value = cache
        def load(path, **kwargs):
            cache["cache_key"] = (path, None)
            return path
        loader = Mock(side_effect=load)
        hub = Mock()
        estimate = dict(estimated_bytes=GIB, weights_bytes=GIB-64, kv_bytes=64)
        self.addCleanup(self.policy.release_group, "text_generation")
        with patch.dict(sys.modules, huggingface_hub=hub), patch.dict(os.environ, MLX_VLM_DRAFT_MODEL=""), \
                patch.object(model_memory, "checkpoint_estimate", return_value=estimate) as measure, \
                patch.object(model_memory, "mlx_usage", return_value={"active_mlx_bytes":0}), \
                patch.object(host, "_MANAGER", self.host), patch.object(host, "mlx_usage", return_value={}):
            for repo, revision in ((NANO_REPO, None), (NANO_MLX_REPO, "a"*40), (NANO_UNCENSORED_REPO, "c"*40)):
                snapshot = Path(self.temp.name) / "snapshots" / (revision or "b"*40)
                snapshot.mkdir(parents=True)
                hub.snapshot_download.reset_mock()
                hub.snapshot_download.return_value = str(snapshot)
                measure.reset_mock()
                kwargs = {"revision":revision}
                self.assertEqual(self.policy.cached(app,loader,repo,(),kwargs), str(snapshot))
                hub.snapshot_download.assert_called_once()
                self.assertTrue(hub.snapshot_download.call_args.kwargs["local_files_only"])
                self.assertEqual(hub.snapshot_download.call_args.kwargs["revision"], revision)
                app.is_image_generation_model.assert_called_with(str(snapshot))
                loader.assert_called_with(str(snapshot), **kwargs)
                self.assertEqual(host.memory_status()["loaded_models"][0]["model"], snapshot.name)
                # The absolute path reuses the same warm cache with no Hub lookup or new estimate.
                self.assertEqual(self.policy.cached(app,loader,str(snapshot),(),kwargs), str(snapshot))
                hub.snapshot_download.assert_called_once()
                measure.assert_called_once_with(str(snapshot),"text_generation",revision=revision,context_tokens=1)
            hub.snapshot_download.reset_mock()
            hub.snapshot_download.side_effect = OSError("offline")
            with self.assertRaises(fastapi.HTTPException):
                self.policy.cached(app,loader,NANO_REPO,(),{})
            self.assertEqual(self.policy.cached(app,loader,"org/other",(),{}), "org/other")
            hub.snapshot_download.assert_called_once()

    def test_ttl_is_per_group_and_starts_after_actual_completion(self):
        self.add("text_generation")
        self.add("embedding")
        started, release = threading.Event(), threading.Event()
        def work():
            with self.host.acquire(), self.policy.scope():
                self.policy.pin("text_generation")
                started.set()
                release.wait(3)
        thread = threading.Thread(target=work)
        thread.start()
        self.assertTrue(started.wait(3))
        try:
            self.now[0] = IDLE_TIMEOUT_SECONDS
            self.assertTrue(host._unload_idle(self.host, due=True))
            self.assertEqual(set(self.policy.models), {"text_generation"})
        finally:
            release.set()
            thread.join(3)
        self.assertFalse(host._unload_idle(self.host, due=True))
        self.now[0] += IDLE_TIMEOUT_SECONDS - 1
        self.assertFalse(host._unload_idle(self.host, due=True))
        self.now[0] += 1
        self.assertTrue(host._unload_idle(self.host, due=True))
        self.assertFalse(self.policy.models)

    def test_pressure_trims_idle_and_explicit_release_preserves_a_live_row(self):
        self.add("text_generation")
        self.add("embedding")
        row = self.budget.reserve("text-request", GIB)
        self.addCleanup(row.close)
        owner = object()
        self.policy.rows[1] = (owner,row)
        self.assertTrue(host._unload_idle(self.host, due=True, pressure=True))
        with patch("nativ_cluster.release_split_backend",return_value=True) as split:
            self.assertTrue(host._unload_idle(self.host))
            split.assert_called_once_with(idle_only=True)
        self.assertIn("text_generation",self.policy.models)
        with patch.object(host,"_synchronize"), patch("nativ_cluster.release_split_backend",return_value=False):
            self.policy.reconcile_rows(owner,set())
            self.assertTrue(host._unload_idle(self.host))

    def test_status_and_empty_application_do_not_reset_the_idle_clock_or_poll_sensors(self):
        self.add("embedding")
        self.now[0] = 875
        with patch.object(host,"_MANAGER",self.host),patch.object(host,"mlx_usage",return_value={}):
            self.assertEqual(host.memory_status()["idle_seconds"],875)
            self.assertEqual(self.policy.models["embedding"]["touched"],0)
        self.policy.release_group("embedding")
        stop = threading.Event()
        self.budget.read = Mock(side_effect=RuntimeError("should sleep until a model loads"))
        thread = threading.Thread(target=host._watch_idle,args=(self.host,stop))
        thread.start()
        try:
            time.sleep(.025)
            self.budget.read.assert_not_called()
        finally:
            stop.set()
            self.policy.changed.set()
            thread.join(2)
        self.assertFalse(thread.is_alive())

    def test_disconnected_executor_retains_model_pins_until_completion(self):
        self.add("embedding")
        async def run():
            entered, finish = threading.Event(), threading.Event()
            def worker():
                self.policy.pin("embedding")
                entered.set()
                finish.wait(3)
            async def app(*_):
                await host.scoped_to_thread(self.host, worker)
            wrapped = host.HostAdmissionMiddleware(app, self.host)
            task = asyncio.create_task(wrapped({"type":"http","method":"POST","path":"/v1/embeddings"},None,None))
            try:
                await asyncio.to_thread(entered.wait,2)
                task.cancel()
                with self.assertRaises(asyncio.CancelledError):
                    await task
                self.assertFalse(host._unload_idle(self.host,due=True,pressure=True))
            finally:
                finish.set()
                for _ in range(100):
                    if self.host.idle():
                        break
                    await asyncio.sleep(.005)
            self.assertTrue(host._unload_idle(self.host,due=True,pressure=True))
        asyncio.run(run())

    def test_active_stream_pressure_cooperatively_stops_at_next_eval_boundary(self):
        sample = sensor()
        self.budget.read = Mock(side_effect=lambda: dict(sample))
        with guarded(self.policy.guard()):
            check_loading_memory()
            sample["pressure"] = "critical"
            self.now[0] = 1
            check_loading_memory()
            self.assertEqual(self.budget.read.call_count,1)
            self.now[0] = 2
            with self.assertRaises(GenerationError) as failure:
                check_loading_memory()
            self.assertEqual(failure.exception.code,"system_memory_pressure")
        # A detached or unrelated thread must not inherit the aborted request's guard.
        check_loading_memory()

    def test_queue_retries_after_other_row_can_finish_and_bounds_wait_time_and_length(self):
        try:
            import fastapi
        except ImportError:
            self.skipTest("Requires packaged FastAPI")
        waiting = PendingRows(self.policy,clock=lambda:self.now[0])
        error = GenerationError("insufficient_memory","Waiting for memory",status=409)
        error.can_wait = True
        requests = [SimpleNamespace(session=None,rqueue=queue.Queue()) for _ in range(9)]
        for request in requests:
            waiting.defer(request,None,error)
        self.assertEqual(self.policy.waiting,8)
        self.assertEqual(requests[8].rqueue.get(timeout=1).status_code,409)
        self.assertEqual(waiting.take([],capacity=1),[])
        self.now[0] = .25
        released = waiting.take([],capacity=1)
        self.assertIs(released[0][0],requests[0])
        self.assertEqual(self.policy.waiting,7)
        self.now[0] = 3
        self.assertEqual(waiting.take([]),[])
        self.assertEqual(self.policy.waiting,0)
        self.assertEqual(requests[1].rqueue.get(timeout=1).status_code,409)

    def test_a_stopped_answer_gives_its_memory_to_a_request_that_waits_for_it(self):
        waiting = PendingRows(self.policy,clock=lambda:self.now[0])
        short = GenerationError("insufficient_memory","Waiting for memory",status=409)
        short.can_wait = True
        stopped = Mock()
        waiting.defer(SimpleNamespace(session=None,rqueue=queue.Queue()),None,short,paused=[stopped])
        stopped.dispose.assert_called_once()
        self.assertEqual(self.policy.waiting,1)
        # A request that no wait can help is refused, and costs the stopped answer nothing.
        kept, refused = Mock(), SimpleNamespace(session=None,rqueue=Mock())
        with patch.object(PendingRows,"reject") as reject:
            waiting.defer(refused,None,GenerationError("memory_estimate_unknown","Too large",status=409),paused=[kept])
            reject.assert_called_once()
            with patch.object(model_memory, "MAX_WAITING_REQUESTS", 1):
                waiting.defer(refused, None, short, paused=[kept])
            self.assertEqual(reject.call_count, 2)
            waiting.close()
        kept.dispose.assert_not_called()
        self.assertEqual(self.policy.waiting,0)
