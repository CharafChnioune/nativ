"""Unified-memory telemetry, model estimates and machine-wide admission for local MLX work."""
from __future__ import annotations

import contextlib
import fcntl
import json
import os
from pathlib import Path
import re
import struct
import subprocess
import sys
import tempfile
import threading
import time
import zipfile

from . import inference
from .contracts import GenerationError

GIB = 1024**3
MIB = 1024**2
TEXT_ROW_OVERHEAD_BYTES = 512 * MIB
MLX_CACHE_LIMIT_BYTES = 4 * GIB
IDLE_TIMEOUT_SECONDS = 900
ADMISSION_WAIT_SECONDS = 3
MAX_WAITING_REQUESTS = 8
NANO_REPO = "mistralai/NemoChonk-Nano-95B-A7B-Preview"
NANO_UNCENSORED_REPO = "OpenUncensored/NemoChonk-Nano-95B-A7B-Uncensored"
NANO_MLX_REPO = "Duckets/NemoChonk-Nano-95B-A7B-MLX-MXFP4"
NANO_INDEX = "consolidated.safetensors.index.json"
NANO_MLX_INDEX = "model.safetensors.index.json"
NANO_INDEXES = {NANO_REPO.lower(): NANO_INDEX, NANO_UNCENSORED_REPO.lower(): NANO_INDEX,
                NANO_MLX_REPO.lower(): NANO_MLX_INDEX}


def system_reserve(physical):
    """RAM left to macOS and other apps: a quarter of the Mac's memory, at least 4 GiB, at most 16 GiB."""
    # Uncapped, a 128 GiB Mac kept 32 GiB free and refused a 63 GB model beside ordinary apps.
    return max(4 * GIB, min((physical + 3) // 4, 16 * GIB))


def snapshot():
    if sys.platform != "darwin":
        return None
    try:
        from . import darwin_memory
        value = darwin_memory.sample()
    except (ImportError, OSError, AttributeError, ValueError):
        value = _command_snapshot()
    if value is None:
        return None
    try:
        import mlx.core as mx
        value["device_limit_bytes"] = int(mx.device_info()["max_recommended_working_set_size"])
        value["active_mlx_bytes"] = int(mx.get_active_memory())
        value["cache_bytes"] = int(mx.get_cache_memory())
    except (ImportError, AttributeError, KeyError, RuntimeError, TypeError, ValueError):
        pass
    return value


def _command_snapshot():
    env = dict(os.environ, LC_ALL="C")

    def read(*command):
        return subprocess.check_output(command, text=True, timeout=2, stderr=subprocess.DEVNULL, env=env)

    try:
        # memory_pressure's percentage describes system pressure. vm_stat provides page counts.
        pressure = read("/usr/bin/memory_pressure", "-Q")
        report = read("/usr/sbin/sysctl", "vm.swapusage", "hw.memsize")
        free = re.search(r"System-wide memory free percentage:\s*(\d+)%", pressure)
        used = re.search(r"used\s*=\s*([\d.]+)([KMG])", report)
        physical = re.search(r"hw.memsize:\s*(\d+)", report)
        if not (free and used and physical):
            return None
        value = {
            "physical_memory_bytes": int(physical[1]),
            "system_free_percent": int(free[1]),
            "system_swap_bytes": int(float(used[1]) * {"K": 1024, "M": MIB, "G": GIB}[used[2]]),
        }
        pages = read("/usr/bin/vm_stat")
        page_size = re.search(r"page size of (\d+) bytes", pages)
        counts = dict(re.findall(r"^([^:\n]+):\s*(\d+)\.", pages, re.M))
        if page_size and {"Pages free", "File-backed pages"} <= counts.keys():
            # File-backed pages are reclaimable whether macOS lists them as active or inactive. Capping them
            # at the inactive count dropped 6 GB during a generation and refused a 2.4 GB row on a 128 GiB Mac.
            value["available_bytes"] = int(page_size[1]) * (int(counts["Pages free"]) + int(counts["File-backed pages"]))
        try:
            level = int(read("/usr/sbin/sysctl", "-n", "kern.memorystatus_vm_pressure_level").strip())
            value["pressure"] = {1: "normal", 2: "warning", 4: "critical"}.get(level, "unknown")
        except (ValueError, OSError, subprocess.SubprocessError):
            pass
        if int(free[1]) < 5:
            value["pressure"] = "critical"
        return value
    except (OSError, ValueError, subprocess.SubprocessError):
        return None


class MemoryGuard:
    """Stop a supervised worker under critical system pressure or material new swap."""

    def __init__(self, read=snapshot, clock=time.monotonic, *, strict=False):
        self.read = read
        self.clock = clock
        self.strict = strict
        self.initial = self.current = read()
        self.last = clock()
        self._validate(self.initial)

    def _validate(self, value):
        if self.strict and (not value or value.get("pressure") not in {"normal", "warning", "critical"} or "available_bytes" not in value):
            raise GenerationError("memory_telemetry_unavailable", "The worker cannot confirm current available memory.", status=503, retryable=True)
        if value and (value.get("pressure") == "critical" or value["system_free_percent"] < 5):
            raise GenerationError("system_memory_pressure", "macOS reports critical memory pressure. Free memory before retrying.", status=409, retryable=True)
        if value and self.initial and value["system_swap_bytes"] - self.initial["system_swap_bytes"] > 512 * MIB:
            raise GenerationError("system_swap_growth", "System swap grew by more than 512 MiB during this attempt. The worker was stopped.", status=409, retryable=True)
        if self.strict and value["available_bytes"] < system_reserve(value["physical_memory_bytes"]):
            raise GenerationError("insufficient_memory", "Available RAM fell below this Mac's reserved headroom. The worker was stopped.", status=409, retryable=True)

    def check(self):
        if self.clock() - self.last >= 2:
            self.last = self.clock()
            self.current = self.read()
            self._validate(self.current)


def _positive(value):
    return type(value) is int and value > 0


def _unknown(message):
    return GenerationError("memory_estimate_unknown", message, status=409)


def nano_config(params, config=None):
    """Budget Mistral 5 Nano from params.json without importing a model during Discover."""
    pattern = params.get("hybrid_layer_pattern")
    moe = params.get("moe", {})
    if not (params.get("gdp") and params.get("vision_encoder") and isinstance(pattern, str)
            and len(pattern) == params.get("n_layers") == 72 and params.get("dim") == 3072
            and params.get("n_heads") == 16 and params.get("n_kv_heads") == 1 and params.get("head_dim") == 256
            and moe.get("num_experts") == 512 and moe.get("expert_hidden_dim") == 4096
            and moe.get("experts_fake_quant") == "mxfp4"
            and params.get("converted", {}).get("PackMxfp4RoutedExperts") is True):
        raise _unknown("The native Mistral 5 Nano MXFP4 configuration could not be verified.")
    # Keep every hybrid slot in the conservative KV estimate, using the native MQA head count.
    if config is None:
        return dict(params, model_type="mistral5", num_key_value_heads=params["n_kv_heads"])
    # The founder's MLX export derives depth dynamically, so config.json omits it.
    text = config.get("text_config", {})
    if not (config.get("model_type") == "mistral5" and config.get("vision_config")
            and not config.get("quantization") and text.get("hybrid_layer_pattern") == pattern
            and text.get("moe") == moe and text.get("hidden_size") == params["dim"]
            and text.get("num_attention_heads") == params["n_heads"]
            and text.get("num_key_value_heads") == params["n_kv_heads"] and text.get("head_dim") == params["head_dim"]):
        raise _unknown("The MLX configuration does not match the Mistral 5 Nano checkpoint.")
    return dict(config, text_config=dict(text, num_hidden_layers=params["n_layers"]))


def nano_shards_complete(index, metadata, sizes):
    count = 4 if index == NANO_INDEX else 14
    expected = {f"{index.split('.')[0]}-{i:05d}-of-{count:05d}.safetensors" for i in range(1, count+1)}
    size = metadata.get("metadata", {}).get("total_size")
    return (_positive(size) and sizes.keys() == expected and min(sizes.values()) > 8
            and sum(sizes.values()) >= size)


def nano_workspace(weights_bytes, text, fallback):
    """Reserve every weight, but size scratch for the packed MXFP4 execution path."""
    moe = text.get("moe")
    pattern = text.get("hybrid_layer_pattern")
    if not (isinstance(moe, dict) and isinstance(pattern, str) and pattern.count("E") == 28
            and moe.get("experts_fake_quant") == "mxfp4" and moe.get("num_experts") == 512
            and moe.get("num_experts_per_tok") == 10 and moe.get("expert_latent_dim") == 768
            and moe.get("expert_hidden_dim") == 4096):
        return fallback
    # PR 3013 gathers packed expert rows directly. Each of the two projections stores
    # 16 bytes of nibbles and a scale per 32 values. These never expand as a whole.
    elements = pattern.count("E") * 2 * moe["num_experts"] * moe["expert_latent_dim"] * moe["expert_hidden_dim"]
    packed = elements // 32 * 17
    # Any change to the two qualified shard inventories uses the generic estimate.
    if weights_bytes not in (63_290_582_542, 62_862_029_057):
        return fallback
    # Include the entire allocator cache plus the usual 25% for dense work and staging.
    return MLX_CACHE_LIMIT_BYTES + (weights_bytes - packed + 3) // 4


def model_estimate(weights_bytes, config, kind="text_generation", context_tokens=None):
    """Estimate resident weights and runtime headroom separately. No disk cache is counted as RAM."""
    if not _positive(weights_bytes):
        raise _unknown("The local checkpoint size is unknown. Complete its download before loading it.")
    config = config if isinstance(config, dict) else {}
    text = config.get("text_config") or config.get("language_config") or config
    kv = 0
    workspace = max(512 * MIB, (weights_bytes + 3) // 4)
    if kind in {"auto", "text_generation", "translation"}:
        if not isinstance(text, dict):
            raise _unknown("The text checkpoint configuration is missing.")
        depth = text.get("num_hidden_layers") or text.get("n_layer") or text.get("n_layers")
        heads = text.get("num_attention_heads") or text.get("n_head") or text.get("n_heads")
        kv_heads = text.get("num_key_value_heads") or heads
        hidden = text.get("hidden_size") or text.get("n_embd") or text.get("dim")
        head_dim = text.get("head_dim")
        if not _positive(head_dim) and _positive(hidden) and _positive(heads):
            head_dim = (hidden + heads - 1) // heads
        context = text.get("max_position_embeddings") or text.get("n_positions") or config.get("max_position_embeddings")
        if _positive(context_tokens):
            context = context_tokens
        if not all(_positive(x) for x in (depth, kv_heads, head_dim, context)):
            raise _unknown("The checkpoint does not describe the layers, attention dimensions and context needed to budget its KV cache.")
        # Full K and V at FP16. Quantized/rotating caches may use less, and hybrid
        # attention can retain fewer layers. Budget full layers for both cases.
        precision = 4 if str(text.get("torch_dtype") or text.get("dtype")).lower() in {"float32", "fp32"} else 2
        kv = 2 * precision * depth * kv_heads * head_dim * context
        if config.get("model_type") == "mistral5" and depth == 72 and hidden == 3072 and kv_heads == 1:
            workspace = nano_workspace(weights_bytes, text, workspace)
        if _positive(hidden):
            workspace = max(workspace, min(2048, context) * hidden * 16)
    elif kind in {"image_generation", "image_edit"}:
        # Measured 2026-12-20, Qwen-Image-2.1 bf16 (33.1 GB) at 1024x1024: a picture peaks at 46.4 GB, an edit at 47.9 GB.
        workspace = max(2 * GIB, weights_bytes // 2)
    elif kind in {"mesh_generation", "video"}:
        # Diffusion retains activations/decoder buffers alongside checkpoint weights.
        workspace = max(2 * GIB, 2 * weights_bytes)
    elif kind in {"music", "audio", "audio_tts", "audio_stt", "audio_speaker_embedding", "audio_diarization"}:
        workspace = max(GIB, weights_bytes)
    elif kind == "vad":
        workspace = max(32 * MIB, weights_bytes)
    return dict(weights_bytes=weights_bytes, kv_bytes=kv, workspace_bytes=workspace,
                estimated_bytes=weights_bytes + kv + workspace)


def local_checkpoint(model, revision=None):
    """Resolve only already-downloaded snapshots. A preflight never initiates a download."""
    path = Path(model).expanduser()
    if path.is_dir():
        return path
    if isinstance(model, str) and not path.is_absolute():
        try:
            from huggingface_hub import snapshot_download
            # Nativ downloads selected files. Hub also checks unrelated files (e.g. the
            # Parakeet README) unless we scope its offline check to memory inputs.
            patterns = ["config.json", "*.safetensors", "*.safetensors.index.json", "*.npz"]
            if model.lower() in NANO_INDEXES:
                patterns.extend(["params.json", "tekken.json"])
            return Path(snapshot_download(model, revision=revision, local_files_only=True,
                                          allow_patterns=patterns))
        except (ImportError, ValueError, OSError):
            pass
    raise _unknown("The local checkpoint is unavailable for memory estimation. Download it before loading it.")


def expert_offload(folder, physical=None):
    """(resident bytes, expert cache bytes) of an mlx_vlm.moe_offload folder, or None for any other folder.

    Its routed experts stay on disk behind a cache of a set size, and mlx-vlm reads the rows of DeepSeek V4.1's
    Engram tables from their file, so neither is resident: a 410 GB folder holds about 80 GB in memory.
    """
    if not (folder / "offload_index.json").is_file():
        return None
    resident = 0
    for shard in folder.glob("*.safetensors"):
        with shard.open("rb") as handle:
            header = json.loads(handle.read(struct.unpack("<Q", handle.read(8))[0]))
        resident += sum(tensor["data_offsets"][1] - tensor["data_offsets"][0] for name, tensor in header.items()
                        if name != "__metadata__" and ".engram.embed." not in name)
    experts = sum(path.stat().st_size for path in (folder / "experts").glob("*.safetensors"))
    if physical is None:
        physical = os.sysconf("SC_PAGE_SIZE") * os.sysconf("SC_PHYS_PAGES")
    # shortcut: the cache gets half of the Mac's memory, make it a setting when someone needs another split.
    # Measured on 128 GB with 70 GB: 86% of the experts asked for were in the cache, 4 tokens/s.
    return resident, min(experts, physical // 2)


# shortcut: 8 GiB is a conversation of about 100,000 tokens with DeepSeek V4.1, make it follow the context limit
# when an offload model needs more.
EXPERT_REQUEST_ROOM = 8 * GIB


def fit_expert_cache(estimate, capacity, room=EXPERT_REQUEST_ROOM):
    """Shrinks the expert cache of an offload model, by half at most, until a request has `room` beside it.

    A cache can be smaller; nothing else in the estimate can. With other apps open, half of the Mac's memory for the
    cache let the model load and then refused every request (2026-12-23, 128 GB: 82.5 GB wanted, 83.6 GB free).
    """
    cut = max(0, min(estimate["estimated_bytes"] + room - capacity, (estimate.get("expert_cache_bytes") or 0) // 2))
    if cut:
        for name in ("expert_cache_bytes", "weights_bytes", "estimated_bytes"):
            estimate[name] -= cut
    return estimate


class CheckpointEstimate(dict):
    """Keep local identity out of the byte counters serialized by the memory API."""
    snapshot = None


def checkpoint_estimate(model, kind, *, revision=None, context_tokens=None):
    folder = local_checkpoint(model, revision)
    offload = None
    try:
        config_path = folder / "config.json"
        config = json.loads(config_path.read_text()) if config_path.is_file() else {}
        nano_index = None
        if (kind in {"auto", "text_generation", "translation"} and
                (config.get("model_type") == "mistral5" or
                 (not config_path.is_file() and (folder / "params.json").is_file()))):
            nano_index = NANO_MLX_INDEX if config_path.is_file() else NANO_INDEX
            config = nano_config(json.loads((folder / "params.json").read_text()), config or None)
            if not (folder / nano_index).is_file() or not (folder / "tekken.json").stat().st_size:
                raise _unknown("Download the Mistral 5 Nano index and Tekken tokenizer before loading.")
        offload = expert_offload(folder)
        weights = offload[0] if offload else sum(path.stat().st_size for path in folder.rglob("*.safetensors") if path.is_file())
        if not weights:
            # MLX also supports NumPy archives. Their compressed disk bytes can
            # be much smaller than the tensor storage needed by the allocator.
            for archive in folder.rglob("*.npz"):
                with zipfile.ZipFile(archive) as tensors:
                    weights += sum(item.file_size for item in tensors.infolist() if item.filename.endswith(".npy"))
        # A partial snapshot can expose only a subset of a sharded checkpoint.
        for index in folder.glob("*.safetensors.index.json"):
            metadata = json.loads(index.read_text())
            shards = set(metadata["weight_map"].values())
            if index.name == nano_index:
                sizes = {file.name:file.stat().st_size for file in folder.glob("*.safetensors") if file.is_file()}
                if shards != sizes.keys() or not nano_shards_complete(index.name, metadata, sizes):
                    raise _unknown("The Mistral 5 Nano checkpoint is incomplete.")
            if not all((folder / shard).is_file() for shard in shards):
                raise _unknown("The local checkpoint is incomplete. Download all indexed shards before loading it.")
    except (AttributeError, KeyError, ValueError, TypeError, OSError, zipfile.BadZipFile, struct.error):
        raise _unknown("The local checkpoint inventory could not be read.") from None
    estimate = CheckpointEstimate(model_estimate(weights, config, kind, context_tokens))
    if not offload and not nano_index and kind in ("text_generation", "audio_stt", "translation"):
        estimate.snapshot = inference.checkpoint(folder, config, weights)
    if offload:
        # The cache fills while the model answers. It is weights; the workspace is sized on the resident part.
        estimate["expert_cache_bytes"] = offload[1]
        estimate["weights_bytes"] += offload[1]
        estimate["estimated_bytes"] += offload[1]
    return estimate


_LTX25_STAGES = (
    {"gemma4-12b-ltx-v1/model.safetensors": 23_814_788_105, "connector.safetensors": 6_344_495_770},
    {"transformer-distilled.safetensors": 20_595_218_444, "vae_encoder.safetensors": 637_885_335,
     "spatial_upscaler_x2_v1_1.safetensors": 995_745_061},
    {"vae_decoder.safetensors": 814_349_515, "audio_vae.safetensors": 106_509_020,
     "vocoder.safetensors": 258_314_115},
)


def _ltx25_peak(manifest, payload, folder, total):
    """Only the pinned low_memory text pipeline releases each stage before loading the next."""
    request = payload["request"]
    if (manifest.get("id") != "ltx-2-mlx-8ebae0a" or manifest.get("provider") != "ltx25_mlx" or
            manifest.get("source", {}).get("revision") != "8ebae0a7cb08312fbf884790b91b4d155e714cdc" or
            manifest.get("models", {}).get("revision") != "891eef810a598b93817afd2b592501a911290e21" or
            payload["profile"].get("id") != "ltx-2.5-distilled-local" or
            request.get("operation") != "text_to_video" or request.get("inputs") or
            payload["prepared"].get("inputs") or
            tuple(request.get(k) for k in ("width", "height", "frame_count", "fps")) != (1280, 704, 121, 24)):
        return None
    expected = {name: size for stage in _LTX25_STAGES for name, size in stage.items()}
    if total != sum(expected.values()):
        return None
    try:
        if any((Path(folder) / name).stat().st_size != size for name, size in expected.items()):
            return None
    except OSError:
        return None
    return max(sum(stage.values()) for stage in _LTX25_STAGES)


def media_estimate(manifest, payload):
    kind = payload["profile"]["modality"]
    prepared = payload["prepared"]
    folder = prepared.get("model_path") or prepared.get("checkpoints_dir")
    if not folder:
        raise _unknown("The prepared media checkpoint is unavailable for memory estimation.")
    estimate = checkpoint_estimate(folder, kind)
    indexed = sum(f.get("bytes", 0) for f in manifest.get("models", {}).get("files", [])
                  if str(f.get("path", "")).endswith(".safetensors"))
    if indexed > estimate["weights_bytes"]:
        estimate = model_estimate(indexed, {}, kind)
    request = payload["request"]
    if kind == "video":
        dimensions = [request.get(key) for key in ("width", "height", "frame_count")]
        if not all(_positive(value) for value in dimensions):
            raise _unknown("The frame size and count are required to estimate video working memory.")
        pixels = dimensions[0] * dimensions[1] * dimensions[2]
        peak = _ltx25_peak(manifest, payload, folder, estimate["weights_bytes"])
        if peak is not None:
            # At 121 HD frames this exact worker peaked at 31.87 GB in MLX.
            # Reserve two peak stages plus all frame planes (67.30 GB). The
            # OS headroom, cross-process ledger and live worker guard still apply.
            estimate = dict(weights_bytes=peak, kv_bytes=0, workspace_bytes=peak, estimated_bytes=2 * peak)
        # Decode and encode keep multiple frame planes live; a larger clip must
        # reserve extra working space even with an identical checkpoint.
        extra = pixels * 64
    else:
        seconds = request.get("duration_seconds") or request.get("duration") or 0
        extra = int(seconds * 48000 * 2 * 4 * 16)
    estimate["workspace_bytes"] += extra
    estimate["estimated_bytes"] += extra
    return estimate


def memory_budget():
    # A rank or another local service can have its own media store. The shared
    # compute lock always identifies the machine-wide admission ledger.
    path = os.environ.get("NATIV_COMPUTE_LEASE_PATH", "~/Library/Application Support/io.github.charafchnioune.nativ/compute-admission.lock")
    root = Path(path).expanduser().parent
    return MemoryBudget(root / "memory-reservations")


class MemoryReservation:
    def __init__(self, budget, file, record):
        self.budget = budget
        self.file = file
        self.record = record
        self.lock = threading.Lock()

    def mark_resident(self, actual_bytes=None):
        """Real allocations are already reflected in VM availability. Keep future KV/workspace pending."""
        with self.lock:
            if self.file is None:
                return
            with self.budget.transaction():
                size = self.record["estimated_bytes"]
                self.record["resident_bytes"] = size if actual_bytes is None else min(size, max(0, int(actual_bytes)))
                self.budget.write(self.file, self.record)

    def close(self):
        with self.lock:
            if self.file is not None:
                with self.budget.transaction():
                    Path(self.file.name).unlink(missing_ok=True)
                    self.file.close()
                    self.file = None

    def __enter__(self):
        return self

    def __exit__(self, *args):
        self.close()


class MemoryBudget:
    """The transaction flock serializes compare-and-reserve. Each live claim has its own OS flock."""

    def __init__(self, root, read=snapshot):
        self.root = Path(root)
        self.read = read

    @contextlib.contextmanager
    def transaction(self):
        self.root.mkdir(mode=0o700, parents=True, exist_ok=True)
        with (self.root / "ledger.lock").open("a+b") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            yield

    @staticmethod
    def write(file, record):
        file.seek(0)
        json.dump(record, file)
        file.truncate()
        file.flush()

    def _reservations(self):
        reservations = []
        for path in self.root.glob("claim-*.json"):
            with path.open() as file:
                try:
                    fcntl.flock(file, fcntl.LOCK_EX | fcntl.LOCK_NB)
                except BlockingIOError:
                    # Fail closed on damaged active records. Dead processes lose
                    # their locks automatically, even across a crash or restart.
                    try:
                        record = json.load(file)
                        if not _positive(record["estimated_bytes"]) or not 0 <= record["resident_bytes"] <= record["estimated_bytes"]:
                            raise ValueError()
                    except (KeyError, TypeError, ValueError):
                        raise GenerationError("memory_ledger_unavailable", "An active memory reservation could not be read.", status=503) from None
                    reservations.append(record)
                else:
                    path.unlink()
        return reservations

    def _status(self):
        value = self.read() or {}
        reservations = self._reservations()
        reserved = sum(item["estimated_bytes"] for item in reservations)
        pending = reserved - sum(item["resident_bytes"] for item in reservations)
        # Live model buffers, APC/KV and the allocator cache share unified memory.
        # Only the excess beyond this process's existing claims consumes extra budget.
        local = sum(item["estimated_bytes"] for item in reservations if item.get("pid") == os.getpid())
        local_used = value.get("active_mlx_bytes", 0) + value.get("cache_bytes", 0)
        unreserved = max(0, local_used - local)
        physical = value.get("physical_memory_bytes")
        available = value.get("available_bytes")
        device = value.get("device_limit_bytes")
        pressure = value.get("pressure", "unknown")
        reserve = system_reserve(physical) if _positive(physical) else None
        budget = min(device, max(0, physical - reserve)) if reserve is not None and _positive(device) else None
        capacity = None
        if budget is not None and type(available) is int and pressure in {"normal", "warning", "critical"}:
            capacity = 0 if pressure == "critical" else max(0, min(budget - reserved - unreserved, available - reserve - pending))
        return dict(physical_bytes=physical, available_bytes=available, device_limit_bytes=device, budget_bytes=budget,
                    reserved_bytes=reserved, pending_bytes=pending, headroom_bytes=reserve, capacity_bytes=capacity,
                    budget_usage_bytes=reserved+unreserved,
                    unreserved_mlx_bytes=unreserved, pressure=pressure,
                    reservations=[{k: v for k, v in dict(r, resident=r["resident_bytes"] > 0).items() if k != "pid"} for r in reservations])

    def status(self):
        with self.transaction():
            return self._status()

    def capacity(self):
        return self.status()["capacity_bytes"] or 0

    def split_claim(self, model, context_tokens=None):
        if os.environ.get("NATIV_SPLIT_CHILD") != "1":
            return False
        try:
            job = json.loads((Path(os.environ["NATIV_CLUSTER_DIR"]) / "job.json").read_text())
            fd = int(os.environ["NATIV_CLUSTER_MEMORY_FD"])
            actual = os.fstat(fd)
            if (job["rank"] != 0 or job["repo"] != str(model) or not _positive(job["estimated_bytes"])
                    or (context_tokens is not None and not 0 <= context_tokens <= job["context_tokens"])):
                raise ValueError()
            with self.transaction():
                for path in self.root.glob("claim-*.json"):
                    if not os.path.samestat(path.stat(), actual):
                        continue
                    with path.open() as independent:
                        try:
                            fcntl.flock(independent, fcntl.LOCK_EX | fcntl.LOCK_NB)
                        except BlockingIOError:
                            record = json.load(independent)
                            # An independently reopened descriptor cannot borrow
                            # the parent's lock. Retain the inherited description.
                            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
                            if record["owner"] == "cluster:" + job["session"] and record["estimated_bytes"] == job["estimated_bytes"]:
                                return True
                    break
        except (OSError, KeyError, TypeError, ValueError):
            pass
        raise GenerationError("cluster_memory_reservation_missing", "This split worker has no matching live reservation for its model and context.", status=409)

    @staticmethod
    def validate(status, size):
        if status["pressure"] == "critical":
            raise GenerationError("system_memory_pressure", "macOS reports critical memory pressure. Free memory before retrying.", status=409, retryable=True)
        capacity = status["capacity_bytes"]
        if capacity is None:
            raise GenerationError("memory_telemetry_unavailable", "Available RAM, macOS pressure or the MLX working-set limit could not be measured.", status=503, retryable=True)
        if size > capacity or status["available_bytes"] < status["headroom_bytes"] or status["budget_usage_bytes"] > status["budget_bytes"]:
            error = GenerationError("insufficient_memory", f"This operation needs an estimated {size} additional bytes; {capacity} bytes are available after reservations.", status=409, retryable=True)
            error.can_wait = size <= status["budget_bytes"] and status["reserved_bytes"] > 0
            raise error

    def reserve(self, owner, estimated_bytes, *, flexible_output=None):
        if not _positive(estimated_bytes):
            raise _unknown("A positive local memory estimate is required.")
        with self.transaction():
            status = self._status()
            if flexible_output is not None:
                # Choose the largest safe number of KV rows and claim them in the
                # same cross-process transaction. Prompt, media and workspace are fixed.
                output_tokens, token_bytes = flexible_output
                if not _positive(output_tokens) or not _positive(token_bytes):
                    raise _unknown("A positive output and KV estimate are required.")
                fixed = estimated_bytes - output_tokens * token_bytes
                if fixed < 0:
                    raise _unknown("Invalid generation memory estimate.")
                fit = ((status["capacity_bytes"] or 0) - fixed) // token_bytes
                estimated_bytes = fixed + min(output_tokens, max(1, fit)) * token_bytes
            self.validate(status, estimated_bytes)
            file = tempfile.NamedTemporaryFile(mode="w+", prefix="claim-", suffix=".json", dir=self.root, delete=False)
            try:
                fcntl.flock(file, fcntl.LOCK_EX)
                record = dict(owner=owner, pid=os.getpid(), estimated_bytes=estimated_bytes, resident_bytes=0)
                self.write(file, record)
                return MemoryReservation(self, file, record)
            except BaseException:
                Path(file.name).unlink(missing_ok=True)
                file.close()
                raise
