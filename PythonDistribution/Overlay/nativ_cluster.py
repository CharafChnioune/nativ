"""Run one model across several Macs with Nativ (pipeline parallel over the MLX ring backend).

The ring backend speaks plain TCP, so any reachable address works (e.g. Tailscale).
Rank 0 is the host's normal server: every API keeps working there. Each decoder
forward call on the host is mirrored to the node workers, which run their own
layers in lockstep; tokens are only sampled on the host. Nodes download only the
weight files of their layers. Cluster mode needs one sequence at a time and no
prefix cache or drafter, so the cache lifecycle is creation + forward updates only;
every mirrored call checks that cache offsets still agree.
"""
from __future__ import annotations

import atexit
import concurrent.futures
import contextlib
import errno
import inspect
import ipaddress
import json
import os
import re
import secrets
import signal
import socket
import struct
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path
from urllib.parse import urlencode, urlsplit

import nativ_cluster_assets as assets
import nativ_cluster_transport as transport
from nativ_cluster_plan import (
    ClusterError, MAX_RANKS, PIPELINE_FAMILIES, decide, layer_bytes, layer_of,
    layer_range, shard_files, weighted_split,
)
from nativ_cluster_transport import require_trusted, trusted_address

PROTOCOL = 2
CONFIG_ENV = "NATIV_CLUSTER_CONFIG"
NODE_ENV = "NATIV_CLUSTER_NODE"
BASE_PORT = 32400  # protocol 1 hostfile format (no longer bound by protocol 2)
HEADER_BYTES = 1 << 16
CONNECT_TIMEOUT = 1800
LEASE_SECONDS = 75
IDLE_SECONDS = 900
_ARRAY_DTYPES = {"int32", "uint32", "int64", "float16", "bfloat16", "float32"}
MAX_ARRAY_ELEMENTS = 1 << 28


def ring_hostfile(addresses):
    return [[f"{address}:{BASE_PORT + rank}"] for rank, address in enumerate(addresses)]


def encode(message: dict) -> bytes:
    data = json.dumps(message, separators=(",", ":")).encode()
    if len(data) + 4 > HEADER_BYTES:
        raise ClusterError("cluster_message_too_large", "A cluster control message exceeded its buffer.")
    return struct.pack("<I", len(data)) + data + bytes(HEADER_BYTES - 4 - len(data))


def decode(buffer: bytes) -> dict:
    try:
        (length,) = struct.unpack("<I", buffer[:4])
        if length > min(HEADER_BYTES - 4, len(buffer) - 4):
            raise ValueError()
        message = json.loads(buffer[4:4 + length])
        if not isinstance(message, dict):
            raise ValueError()
        return message
    except (ValueError, struct.error):
        raise ClusterError("cluster_invalid_message", "A cluster control header is invalid.") from None


def repo_and_revision(path: str) -> tuple[str, str | None]:
    """'org/name' stays a repo id; an HF cache snapshot path maps back to its repo and revision."""
    m = re.search(r"models--([^/]+)--([^/]+)/snapshots/([0-9a-f]{40})", str(path))
    if m:
        return f"{m.group(1)}/{m.group(2)}", m.group(3)
    if re.fullmatch(r"[\w.-]+/[\w.-]+", str(path)) and not Path(path).exists():
        return str(path), None
    raise ClusterError("cluster_model_not_on_hub", "Cluster models must come from Hugging Face so every Mac can download its part.")


# ---- MLX side ----------------------------------------------------------------------

def _mx():
    import mlx.core as mx
    return mx


def _budget():
    from nativ_generation.memory import memory_budget
    return memory_budget()


def capacity_bytes():
    return _budget().capacity()


def versions() -> dict:
    import importlib.metadata as m
    return {"protocol": PROTOCOL, "mlx": m.version("mlx"), "mlx-vlm": m.version("mlx-vlm")}


def install_pipeline_split(split: list[int]) -> None:
    from mlx_vlm.models.pipeline import PipelineMixin

    def pipeline(self, group):  # mlx-vlm 0.7.12 drops a layer on uneven splits; use an explicit one
        self.pipeline_rank, self.pipeline_size = group.rank(), group.size()
        self.start_idx, self.end_idx = layer_range(split, self.pipeline_rank)
        self.layers = self.layers[: self.end_idx]
        self.layers[: self.start_idx] = [None] * self.start_idx

    PipelineMixin.pipeline = pipeline


def load_shard(model_path, split, group):
    """Use mlx-vlm's own model implementation on an isolated directory of assigned files."""
    from mlx_vlm.utils import load_image_processor, load_model, load_processor
    mx = _mx()
    install_pipeline_split(split)
    model = load_model(model_path, lazy=True, strict=False)
    lm = model.language_model
    inner = lm.model if hasattr(lm, "model") else lm
    if not hasattr(inner, "pipeline"):
        raise ClusterError("cluster_model_unsupported", "This model family cannot be split across Macs yet.")
    inner.pipeline(group)
    processor = load_processor(model_path, True, eos_token_ids=model.config.to_dict().get("eos_token_id"))
    image_processor = load_image_processor(model_path)
    if image_processor is not None:
        processor.image_processor = image_processor
    mx.eval(lm.parameters())
    model.eval()
    mx.eval(mx.distributed.all_sum(mx.array(1.0), group=group, stream=mx.cpu))
    return model, processor, inner


class Mirror:
    """Broadcasts each decoder call from rank 0 and replays it on the other ranks."""

    def __init__(self, inner, group):
        self.inner, self.group, self.mx = inner, group, _mx()
        self.original = type(inner).__call__
        self.signature = inspect.signature(self.original)
        self.cache_key, self.caches, self.pending = None, None, None

    def _send(self, message: dict) -> dict:
        mx = self.mx
        import numpy as np
        if self.group.rank() == 0:
            payload = mx.array(np.frombuffer(encode(message), dtype=np.uint8))
        else:
            payload = mx.zeros((HEADER_BYTES,), dtype=mx.uint8)
        out = mx.distributed.all_sum(payload, group=self.group, stream=mx.cpu)
        mx.eval(out)
        return decode(bytes(memoryview(out)))

    def _array(self, value=None, shape=None, dtype=None):
        mx = self.mx
        local = value if value is not None else mx.zeros(shape, dtype=getattr(mx, dtype))
        out = mx.distributed.all_sum(local, group=self.group)
        mx.eval(out)
        return out

    @staticmethod
    def _cache_state(cache) -> dict | None:
        if not cache:
            return None
        first = cache[0]
        def plain(value):
            return value.tolist() if hasattr(value, "tolist") else value
        return {"cls": type(first).__name__, "offset": plain(getattr(first, "offset", 0)),
                "left_padding": plain(getattr(first, "left_padding", None))}

    def host_call(self, *args, **kwargs):
        try:
            return self._host_call(*args, **kwargs)
        except RuntimeError as error:
            if "[ring]" not in str(error):
                raise
            raise ClusterError("cluster_node_lost", "A Mac left the cluster. Load the model again to reconnect the Macs.") from None

    def _host_call(self, *args, **kwargs):
        mx = self.mx
        bound = self.signature.bind(self.inner, *args, **kwargs)
        params = dict(list(bound.arguments.items())[1:])
        cache = params.pop("cache", None)
        arrays = {k: v for k, v in params.items() if isinstance(v, mx.array)}
        scalars = {k: v for k, v in params.items() if k not in arrays}
        if any(not isinstance(v, (int, float, bool, str, type(None))) for v in scalars.values()):
            raise ClusterError("cluster_call_unsupported", "This model passes values the cluster cannot mirror.")
        # Collectives must run in the same order on every rank. The batcher builds call k+1
        # before call k ran (prefill chunks, lazy next-token inputs): finish call k first.
        mx.eval(*arrays.values(), *([self.pending] if self.pending is not None else []))
        self.pending = None
        state = self._cache_state(cache)
        if state is not None:
            state["key"] = id(cache)
        self._send({"op": "forward", "cache": state, "scalars": scalars,
                    "arrays": {k: [list(v.shape), str(v.dtype).split(".")[-1]] for k, v in arrays.items()}})
        for value in arrays.values():
            self._array(value)
        self.pending = self.original(self.inner, **arrays, **scalars, cache=cache)
        return self.pending

    def _worker_caches(self, state: dict):
        from mlx_vlm.generate.ar import _make_cache
        from mlx_vlm.models import cache as cache_module
        lm = self.model.language_model
        if state["cls"].startswith("Batch"):
            return _make_cache(lm, state["left_padding"] or [0])
        return cache_module.make_prompt_cache(lm)

    def serve(self, model) -> None:
        mx = self.mx
        self.model = model
        while True:
            message = self._send({})
            if message.get("op") == "stop":
                return
            state = message.get("cache")
            if state is None:
                cache = None
            else:
                fresh = state["key"] != self.cache_key or (state["offset"] in (0, [0]) and self._cache_state(self.caches)["offset"] not in (0, [0]))
                if fresh:
                    self.caches, self.cache_key = self._worker_caches(state), state["key"]
                mine = self._cache_state(self.caches)
                if mine["cls"] != state["cls"] or mine["offset"] != state["offset"]:
                    raise ClusterError("cluster_desync", f"Cache state diverged from the host ({mine} vs {state}).")
                cache = self.caches
            for shape, dtype in message["arrays"].values():
                count = 1
                for size in shape:
                    count *= int(size)
                if dtype not in _ARRAY_DTYPES or count > MAX_ARRAY_ELEMENTS or min(shape, default=1) < 0:
                    raise ClusterError("cluster_invalid_message", "The host sent an array the node will not allocate.")
            arrays = {k: self._array(shape=shape, dtype=dtype) for k, (shape, dtype) in message["arrays"].items()}
            out = self.original(self.inner, **arrays, **message["scalars"], cache=cache)
            mx.eval(out)

    def stop(self) -> None:
        self._send({"op": "stop"})


def mirror_on_host(inner, group) -> Mirror:
    mirror = Mirror(inner, group)
    inner.__class__ = type(type(inner).__name__, (type(inner),), {"__call__": lambda self, *a, **k: mirror.host_call(*a, **k)})
    return mirror


# ---- placement and model inventory -----------------------------------------------

def _peers():
    """Configured legacy nodes and paired gateways share placement, with keys kept private."""
    import nativ_peers
    pairs = dict(nativ_peers.peers())
    config = json.loads(os.environ.get(CONFIG_ENV, "{}"))
    for url in config.get("nodes", []):
        pairs.setdefault(url.rstrip("/"), os.environ.get("MLX_VLM_SERVER_API_KEY"))
    return pairs


def _key(url):
    from nativ_peers import key_for
    return key_for(url) or _peers().get(url)


def _call(url, action, body=None, timeout=15, *, cleanup_key=None):
    key = cleanup_key if action == "leave" and cleanup_key else _key(url)
    return transport.request(url, "/v1/cluster/" + action, key, body, timeout)


def _parallel(nodes, operation):
    if not nodes:
        return []
    with concurrent.futures.ThreadPoolExecutor(max_workers=min(len(nodes), 16)) as pool:
        return list(pool.map(operation, nodes))


def _optional(call):
    try:
        return call()
    except (ClusterError, OSError, ValueError):
        return None


def _repo_and_path(model_path):
    try:
        return repo_and_revision(str(model_path))
    except ClusterError:
        # A local user-converted model can still run unsplit through the normal server.
        from nativ_peers import model_path as local_path
        if assets.REPO.fullmatch(str(model_path)):
            path = local_path(str(model_path))
            if path:
                return repo_and_revision(path)
        raise


def _usable_snapshot(meta):
    if not meta or not meta.get("whole_cached", True) or not assets.complete(meta):
        return False
    return set(meta["weight_map"].values()) <= set(meta.get("present", meta["files"]))


def _local_meta(repo, revision):
    meta = assets.local_metadata(repo, revision)
    if meta:
        meta["present"] = list(meta["files"])
        meta["whole_cached"] = _usable_snapshot(meta)
    cached = assets.saved_metadata(repo, revision or (meta or {}).get("revision"))
    if cached:
        cached["whole_cached"] = False
    if meta and cached:
        assets.merge_metadata(meta, cached)
        meta["present"] = sorted(set(meta["present"]) | set(cached["present"]))
    return meta or cached


_decision_lock = threading.Lock()
_decisions = {}


def _remember(decision, meta, sources):
    with _decision_lock:
        now = time.monotonic()
        for key in list(_decisions):
            if now - _decisions[key][0] > 600:
                del _decisions[key]
        if len(_decisions) >= 64:
            del _decisions[next(iter(_decisions))]
        key = secrets.token_hex(16)
        decision = dict(decision, plan_id=key, required_context=decision["context_tokens"])
        _decisions[key] = (now, json.loads(json.dumps(decision)), meta, sources)
        return decision


def plan_model(model_path, nodes=None, *, context_tokens=4096, force_split=False, allow_hub=False, revision=None,
               flexible=False):
    """Return a JSON-safe, non-mutating placement decision. Planning never downloads weights."""
    from nativ_generation.contracts import GenerationError
    from nativ_generation.memory import model_estimate as full_estimate
    def model_estimate(*args, **kwargs):
        try:
            return full_estimate(*args, **kwargs)
        except GenerationError as error:
            raise ClusterError(error.code, str(error), status=error.status) from error
    repo, path_revision = _repo_and_path(model_path)
    if revision is not None and (not assets.valid_identifiers(repo, revision) or (path_revision and path_revision != revision)):
        raise ClusterError("cluster_revision_mismatch", "The requested revision differs from this snapshot.")
    revision = revision or path_revision
    local = _local_meta(repo, revision)
    if local:
        revision = local["revision"]
    host = {"local": True, "node": None, "cached": _usable_snapshot(local), "capacity": capacity_bytes()}
    if host["cached"] and not force_split:
        per, shared = layer_bytes(local["sizes"])
        result = decide(repo, revision, local["config"], per, shared, [host], model_estimate, context_tokens)
        if result["mode"] == "local":
            return dict(result, cached=True, download_bytes=0)
    urls = list(dict.fromkeys(nodes if nodes is not None else _peers()))
    if len(urls) >= MAX_RANKS:
        raise ClusterError("cluster_too_many_nodes", "A cluster accepts at most 64 candidate Macs.")
    query = "artifacts?" + urlencode({k: v for k, v in {"repo": repo, "revision": revision}.items() if v})
    def inspect_peer(url):
        status = _optional(lambda: _call(url, "status", timeout=4))
        if not status or status.get("versions") != versions():
            return None
        inventory = _optional(lambda: _call(url, query, timeout=12))
        return {"node": url, "capacity": int(status["capacity_bytes"]), "disk": status.get("disk_free_bytes"),
                "busy": status.get("state") != "idle"}, inventory
    replies = list(filter(None, _parallel(urls, inspect_peer)))
    meta = local
    candidates, sources = [host], []
    for candidate, inventory in replies:
        if inventory and (revision is None or inventory["revision"] == revision):
            revision = inventory["revision"]
            candidate["cached"] = _usable_snapshot(inventory)
            if meta is None:
                meta = inventory
            else:
                assets.merge_metadata(meta, inventory)
            sources.append(candidate["node"])
        candidates.append(candidate)
    if not meta or not assets.complete(meta):
        if not allow_hub:
            return {"mode": "unavailable", "repo": repo, "revision": revision, "ranks": [], "context_tokens": context_tokens,
                    "code": "cluster_metadata_required", "reason": "Look up the pinned checkpoint metadata before placing this model.",
                    "download_bytes": None}
        try:
            hub = assets.hub_metadata(repo, revision)
        except Exception as error:
            raise ClusterError("cluster_metadata_unavailable", "Pinned model metadata is unavailable in the caches, peers and Hub.") from error
        if meta:
            assets.merge_metadata(meta, hub)
        else:
            meta = hub
    if not assets.valid_identifiers(repo, meta["revision"]) or not assets.complete(meta):
        raise ClusterError("cluster_invalid_checkpoint", "Cannot verify the pinned checkpoint layout.")
    known = {None: set(local.get("present", [])) if local else set()}
    known.update({c["node"]: set(i.get("present", [])) if i and i["revision"] == meta["revision"] else set() for c, i in replies})
    disks = {c["node"]: c.get("disk") for c in candidates}
    disks[None] = assets.free_disk()
    if flexible:
        from nativ_generation.automatic_output import context_limit
        context_tokens = context_limit(meta["config"], context_tokens)
    result = placement(meta, candidates, known, disks, model_estimate, context_tokens, force_split)
    if flexible and result.get("code") == "cluster_insufficient_memory":
        # Split ranks reserve their KV before loading. Reuse the same measured
        # capacities and metadata to find the largest viable shared window.
        low, high = 1, context_tokens - 1
        while low <= high:
            size = (low + high) // 2
            attempt = placement(meta, candidates, known, disks, model_estimate, size, force_split)
            if attempt["mode"] == "unavailable":
                high = size - 1
            else:
                result, low = attempt, size + 1
    return _remember(result, meta, sources) if result["mode"] == "split" else result


def placement(meta, candidates, known, disks, model_estimate, context_tokens, force_split):
    """Compute ranks and required transfers without registering a runnable plan."""
    repo = meta["repo"]
    compact = meta.get("layout")
    per, shared = (compact["layers"], compact["shared"]) if compact else layer_bytes(meta["sizes"])
    available = set().union(*known.values())
    disk_error = None
    while candidates:
        result = decide(repo, meta["revision"], meta["config"], per, shared, candidates, model_estimate, context_tokens, force_split)
        if result["mode"] != "split":
            if disk_error and result["mode"] == "unavailable":
                result.update(disk_error)
            break
        required, excluded = set(), []
        host_disk_error = None
        for rank in result["ranks"]:
            if compact:
                names = set(compact["shared_files"])
                for layer in range(rank["start_layer"], rank["end_layer"]):
                    names.update(compact["layer_files"][layer])
            else:
                names = shard_files(meta["weight_map"], rank["start_layer"], rank["end_layer"])
            names.update(n for n in meta["files"] if n in assets.SIDECARS)
            required.update(names)
            dest = rank["node"]
            transfer = sum(meta["files"][n]["size"] for n in names - known.get(dest, set()))
            rank.update(transfer_bytes=transfer, file_count=len(names), file_bytes=sum(meta["files"][n]["size"] for n in names))
            if disks.get(dest) is not None and transfer > disks[dest]:
                disk_error = {"code": "cluster_insufficient_disk", "reason": "A rank lacks disk space for the missing files.",
                              "node": dest, "required_bytes": transfer, "available_bytes": disks[dest]}
                excluded.append(dest)
                if dest is None:
                    host_disk_error = disk_error
        if host_disk_error:
            return dict(result, **host_disk_error, mode="unavailable")
        if excluded:
            candidates = [c for c in candidates if c["node"] not in excluded]
            continue
        result["download_bytes"] = sum(meta["files"][n]["size"] for n in required - available)
        result["peer_transfer_bytes"] = sum(r["transfer_bytes"] for r in result["ranks"])
        return result
    if result["mode"] in ("local", "peer"):
        destination = next(c for c in candidates if c.get("node") == result.get("endpoint"))
        result["cached"] = destination.get("cached", False)
        result["download_bytes"] = 0 if result["cached"] else sum(info["size"] for info in meta["files"].values())
    return result


# ---- owned rank worker ------------------------------------------------------------

def _write(path, value):
    path = Path(path)
    with tempfile.NamedTemporaryFile(mode="w", dir=path.parent, delete=False) as f:
        json.dump(value, f)
    os.replace(f.name, path)


def _read(path):
    try:
        return json.loads(Path(path).read_bytes())
    except FileNotFoundError:
        return {}


def _terminate(process):
    if process and process.poll() is None:
        process.terminate()
        try:
            process.wait(3)
        except subprocess.TimeoutExpired:
            process.kill()
            process.wait()


def _reserve(owner, amount):
    try:
        return _budget().reserve(owner, amount)
    except Exception as error:
        raise ClusterError(getattr(error, "code", "cluster_insufficient_memory"), str(error)) from error


def _watch_parent():
    original = int(os.environ["NATIV_CLUSTER_PARENT"])
    def watch():
        while os.getppid() == original:
            time.sleep(.5)
        os._exit(1)
    threading.Thread(target=watch, daemon=True).start()


def _fetch(source, params):
    keys = json.loads(os.environ["NATIV_CLUSTER_SOURCE_KEYS"]) if "NATIV_CLUSTER_SOURCE_KEYS" in os.environ else None
    return transport.open_peer(source, "/v1/cluster/file?" + params, keys.get(source) if keys is not None else _key(source), timeout=30)


class OwnedRank:
    """The node server owns reservations until the child exits, including failed launches."""
    def __init__(self, owner, session, address, amount):
        self.owner, self.session, self.amount = owner, session, amount
        self.process, self.budget, self.inbound = None, None, None
        self.compute, self.resident, self.guard = None, False, None
        self.work = tempfile.TemporaryDirectory(prefix="nativ-cluster-rank-")
        self.directory = Path(self.work.name)
        self.deadline = time.monotonic() + LEASE_SECONDS
        try:
            from nativ_generation.memory import MemoryGuard
            self.budget = _reserve("cluster:" + session, amount)
            self.guard = MemoryGuard()
            self.inbound = transport.listener(address)
        except BaseException:
            self.close()
            raise

    def close(self):
        _terminate(self.process)
        if self.inbound:
            self.inbound.close()
        if getattr(self, "http", None):
            self.http.close()
        if self.budget:
            self.budget.close()
        if self.compute:
            self.compute.close()
        self.work.cleanup()

    def status(self):
        try:
            self.guard.check()
        except Exception as error:
            return {"state": "failed", "error": {"code": getattr(error, "code", "cluster_memory_pressure"), "message": str(error)}}
        state = _read(self.directory / "state.json")
        if self.process and self.process.poll() is not None and state.get("state") != "failed":
            return {"state": "failed", "error": {"code": "cluster_node_lost", "message": "The rank worker exited."}}
        if state.get("state") == "serving" and not self.resident:
            self.budget.mark_resident(state["weight_bytes"])
            self.resident = True
        return state or {"state": "reserved"}

    def start(self, job, *, host=False, api_key=None):
        if self.process is not None:
            return
        _write(self.directory / "job.json", job)
        env = dict(os.environ, NATIV_CLUSTER_DIR=str(self.directory), NATIV_CLUSTER_PARENT=str(os.getpid()),
                   NATIV_CLUSTER_SOCKET=str(self.inbound.fileno()), MLX_RANK=str(job["rank"]),
                   MLX_HOSTFILE=str(self.directory / "hosts.json"))
        memory_fd = self.budget.file.fileno()
        env["NATIV_CLUSTER_MEMORY_FD"] = str(memory_fd)
        inherited = [self.inbound.fileno(), memory_fd]
        if self.compute:
            compute_fd = self.compute.file.fileno()
            env["NATIV_CLUSTER_COMPUTE_FD"] = str(compute_fd)
            inherited.append(compute_fd)
        env["NATIV_CLUSTER_SOURCE_KEYS"] = json.dumps({u: _key(u) for u in job["sources"]})
        for key in list(env):
            if key.startswith("MLX_VLM_PRELOAD_") or key in {
                "MLX_VLM_DRAFT_MODEL", "KV_BITS", "NATIV_INHERITED_SERVER_SOCKET", CONFIG_ENV, NODE_ENV,
                "NATIV_MODEL_CONFIGS", "NATIV_TRANSLATE_PRELOAD_MODEL", "MLX_VLM_KV_BITS",
            }:
                env.pop(key)
        if host:
            # Port ownership extends through process creation. The normal Nativ entrypoint
            # adopts the parent's listener over SCM_RIGHTS just as it does when Swift starts it.
            import array
            with transport.listener("127.0.0.1") as http:
                self.endpoint = f"http://127.0.0.1:{http.getsockname()[1]}"
                with contextlib.ExitStack() as stack:
                    channel, receiver = socket.socketpair(type=socket.SOCK_DGRAM)
                    stack.enter_context(channel); stack.enter_context(receiver)
                    channel.sendmsg([b"\x01"], [(socket.SOL_SOCKET, socket.SCM_RIGHTS, array.array("i", [http.fileno()]))])
                    env.update(NATIV_SPLIT_CHILD="1", APC_ENABLED="0", NATIV_INHERITED_SERVER_SOCKET="1",
                               NATIV_GENERATION_ROOT=str(self.directory / "service"),
                               MLX_VLM_SERVER_API_KEY=api_key)
                    self.process = subprocess.Popen(
                        [sys.executable, "-m", "nativ_cluster", "--supervise", "--host-server", "--host", "127.0.0.1",
                         "--port", str(http.getsockname()[1]), "--max-num-seqs", "1",
                         "--max-kv-size", str(job["context_tokens"]), "--model", job["repo"]],
                        stdin=receiver, env=env, pass_fds=tuple(inherited))
                self.http = http.dup()  # Darwin retains SCM_RIGHTS transfers while the original listener stays live.
        else:
            self.process = subprocess.Popen([sys.executable, "-m", "nativ_cluster", "--supervise"],
                                            env=env, pass_fds=tuple(inherited))


def _rank_main(host):
    directory = Path(os.environ["NATIV_CLUSTER_DIR"])
    job = _read(directory / "job.json")
    state = directory / "state.json"
    try:
        _write(state, {"state": "downloading"})
        # The coordinator's explicit revision approval covers just this pinned set.
        model_path = assets.materialize(job, job["files"], directory / "snapshot", job["sources"], _fetch, job["allow_hub"])
        layout = assets.directory_metadata(model_path, job["repo"], job["revision"])
        if not layout:
            raise ClusterError("cluster_invalid_checkpoint", "The staged shard has no model configuration.")
        _verify_rank_layout(job, layout)
        assets.save_layout(layout)
        _write(state, {"state": "ready"})
        while not (directory / "go").exists():
            time.sleep(.05)
        _write(state, {"state": "connecting"})
        # MLX can hold Python's GIL while its native ring connects. A separate
        # transport process must keep relaying during those blocking collectives.
        fd = int(os.environ["NATIV_CLUSTER_SOCKET"])
        bridge = subprocess.Popen([sys.executable, "-m", "nativ_cluster", "--relay"],
                                  env=dict(os.environ, NATIV_CLUSTER_PARENT=str(os.getpid())), pass_fds=(fd,))
        while not (directory / "relay-ready").is_file():
            if bridge.poll() is not None:
                raise ClusterError("cluster_transport_failed", "The MLX ring relay could not start.")
            time.sleep(.025)
        group = _mx().distributed.init(backend="ring", strict=True)
        if group.size() != len(job["split"]) or group.rank() != job["rank"]:
            raise ClusterError("cluster_desync", "MLX initialized a different rank topology.")
        model, processor, inner = load_shard(model_path, job["split"], group)
        _write(state, {"state": "serving", "weight_bytes": job["weight_bytes"]})
        if host:
            mirror_on_host(inner, group)
            return model, processor
        try:
            Mirror(inner, group).serve(model)
        finally:
            _terminate(bridge)
    except BaseException as error:
        if isinstance(error, OSError) and error.errno == errno.ENOSPC:
            error = ClusterError("cluster_insufficient_disk", "The rank ran out of disk while staging files.")
        # Downstream exceptions may contain a private path or a signed Hub URL.
        # Peers receive a typed status; the original traceback stays on this Mac.
        if isinstance(error, ClusterError):
            detail = error.as_dict()
        else:
            detail = {"code": "cluster_node_failed", "message": f"The rank could not load its checkpoint ({type(error).__name__})."}
        _write(state, {"state": "failed", "error": detail})
        raise

def _verify_rank_layout(job, layout):
    from nativ_generation.memory import model_estimate
    config = layout["config"]
    if config.get("model_type") not in PIPELINE_FAMILIES:
        raise ClusterError("cluster_model_unsupported", "The staged model family does not have a qualified pipeline.")
    start, end = layer_range(job["split"], job["rank"])
    expected = {name for name in layout["weight_map"] if (i := layer_of(name)) is None or start <= i < end}
    if not expected or not expected <= layout["sizes"].keys():
        raise ClusterError("cluster_invalid_checkpoint", "The staged checkpoint is missing tensors for this rank.")
    layers = {i for name in layout["weight_map"] if (i := layer_of(name)) is not None}
    if layers != set(range(sum(job["split"]))):
        raise ClusterError("cluster_invalid_checkpoint", "The pinned index and the layer allocation disagree.")
    weights = sum(layout["sizes"][name] for name in expected)
    est = model_estimate(weights, config, context_tokens=job["context_tokens"])
    kv_per_layer = (est["kv_bytes"] + len(layers) - 1) // len(layers)
    required = weights + est["workspace_bytes"] + kv_per_layer * (end - start)
    if weights != job["weight_bytes"] or required > job["estimated_bytes"]:
        raise ClusterError("cluster_insufficient_memory", "The staged checkpoint exceeds the rank reservation.")


def _validate_job(body, amount):
    if (not assets.valid_identifiers(body.get("repo"), body.get("revision"))
            or body.get("versions") != versions() or body.get("estimated_bytes") != amount):
        raise ClusterError("cluster_invalid_plan", "The job does not match the reserved revision, version and budget.")
    split, rank = body.get("split"), body.get("rank")
    if (not isinstance(split, list) or not 2 <= len(split) <= MAX_RANKS
            or any(type(n) != int or not 1 <= n <= 8192 for n in split)
            or type(rank) != int or not 0 <= rank < len(split)
            or not isinstance(body.get("endpoints"), list) or len(body["endpoints"]) != len(split)
            or not re.fullmatch(r"[a-f0-9]{64}", str(body.get("secret")))
            or type(body.get("weight_bytes")) != int or not 0 < body["weight_bytes"] <= amount):
        raise ClusterError("cluster_invalid_plan", "Invalid rank, bounds or ring secret.")
    for endpoint in body["endpoints"]:
        if not isinstance(endpoint, list) or len(endpoint) != 2 or type(endpoint[1]) != int or not 0 < endpoint[1] < 65536:
            raise ClusterError("cluster_invalid_plan", "Invalid ring endpoint.")
        require_trusted(endpoint[0])
    aliases = body.get("allowed_ips")
    if not isinstance(aliases, list) or len(aliases) != len(split) or any(
        not isinstance(row, list) or len(row) > 16 or not all(trusted_address(ip) for ip in row) for row in aliases
    ):
        raise ClusterError("cluster_invalid_plan", "Invalid rank address list.")
    if not isinstance(body.get("files"), dict) or not 1 <= len(body["files"]) <= 50000 or "config.json" not in body["files"]:
        raise ClusterError("cluster_invalid_checkpoint", "Invalid or incomplete rank file manifest.")
    for name in body["files"]:
        assets._blob(body, name)
    if not isinstance(body.get("sources"), list) or len(body["sources"]) > MAX_RANKS:
        raise ClusterError("cluster_invalid_plan", "Invalid shard sources.")
    if type(body.get("allow_hub")) != bool or type(body.get("context_tokens")) != int or body["context_tokens"] <= 0:
        raise ClusterError("cluster_invalid_plan", "Invalid download or context policy.")


class NodeState:
    def __init__(self):
        self.lock = threading.RLock()
        self.rank = None
        self.last_error, self.failed_owner = None, None
        self.epochs = {}

    def _owned(self, owner, session):
        if not self.rank and self.failed_owner == (owner, session) and self.last_error:
            raise ClusterError(self.last_error["code"], self.last_error["message"])
        if not self.rank or self.rank.owner != owner or self.rank.session != session:
            raise ClusterError("cluster_lease_mismatch", "The session does not own this rank.")
        return self.rank

    def reserve(self, owner, body):
        session, amount = body.get("session"), body.get("estimated_bytes")
        if (not re.fullmatch(r"[a-f0-9]{32}", str(session)) or type(amount) != int or amount <= 0
                or body.get("versions") != versions()):
            raise ClusterError("cluster_version_mismatch", "The rank reservation is invalid or incompatible.")
        with self.lock:
            self._expire()
            if self.rank:
                rank = self._owned(owner, session)
                if amount != rank.amount:
                    raise ClusterError("cluster_lease_mismatch", "The reservation size changed.")
            else:
                self.last_error = None
                rank = OwnedRank(owner, session, body["address"], amount)
                try:
                    from nativ_generation.resources import ComputeAdmission
                    path = os.environ.get("NATIV_COMPUTE_LEASE_PATH", "~/Library/Application Support/io.github.charafchnioune.nativ/compute-admission.lock")
                    rank.compute = ComputeAdmission(Path(path).expanduser()).try_acquire("cluster-node")
                    if rank.compute is None:
                        raise ClusterError("compute_busy", "This Mac is serving another compute session.")
                except BaseException:
                    rank.close()
                    raise
                self.rank = rank
                threading.Thread(target=self._watch, args=(rank,), daemon=True).start()
            return {"endpoint": list(rank.inbound.getsockname()[:2])}

    def _expire(self):
        if self.rank:
            state = self.rank.status()
            if state["state"] == "failed" or self.rank.deadline < time.monotonic():
                self.last_error = state.get("error") or {"code": "cluster_lease_expired", "message": "The coordinator stopped renewing this rank."}
                self.failed_owner = (self.rank.owner, self.rank.session)
                self.close()

    def _watch(self, rank):
        while True:
            time.sleep(2)
            with self.lock:
                if self.rank is not rank:
                    return
                self._expire()

    def status(self):
        with self.lock:
            self._expire()
            state = self.rank.status() if self.rank else {"state": "idle"}
            if self.last_error:
                state = dict(state, last_error=self.last_error)
            return state

    def epoch(self, owner):
        with self.lock:
            return self.epochs.get(owner, 0)

    def revoke(self, owner):
        with self.lock:
            self.epochs[owner] = self.epochs.get(owner, 0) + 1
            if self.rank and self.rank.owner == owner:
                self.close()

    def command(self, operation, owner, body, epoch=None):
        with self.lock:
            if epoch is not None and epoch != self.epochs.get(owner, 0):
                raise ClusterError("cluster_pair_revoked", "The pairing changed while the command was in flight.")
            if operation == "reserve":
                return self.reserve(owner, body)
            if operation == "leave" and not self.rank:
                return {"state": "idle"}
            rank = self._owned(owner, body.get("session"))
            rank.deadline = time.monotonic() + LEASE_SECONDS
            if operation == "join":
                if body.get("phase") == "connect":
                    (rank.directory / "go").touch()
                else:
                    _validate_job(body, rank.amount)
                    if list(rank.inbound.getsockname()[:2]) != body["endpoints"][body["rank"]]:
                        raise ClusterError("cluster_invalid_plan", "The reserved address cannot be changed.")
                    # Accept only configured paired sources. The coordinator can proxy a third Mac's shard.
                    body = dict(body, sources=[s for s in body["sources"] if s in _peers()])
                    rank.start(body)
            elif operation == "leave":
                self.close()
                return {"state": "idle"}
            return rank.status()

    def close(self):
        with self.lock:
            if self.rank:
                self.rank.close()
                self.rank = None


# ---- coordinator -------------------------------------------------------------------

class SplitSession:
    def __init__(self, decision, meta, sources):
        self.decision, self.meta, self.sources = decision, meta, sources
        self.id, self.secret = secrets.token_hex(16), secrets.token_hex(32)
        self.api_key = os.environ.get("MLX_VLM_SERVER_API_KEY") or secrets.token_urlsafe(32)
        self.ranks = decision["ranks"]
        self.nodes = [r["node"] for r in self.ranks[1:]]
        self.identities, self.cleanup_keys = set(), {}
        self.host = None
        self.closed = threading.Event()
        self.last_use = time.monotonic()
        self.users = 0
        self.failure = None
        self.ready = threading.Event()
        self.ready_error = None
        self.remote_owned = set()
        self.confirmed = set()
        self.life = threading.RLock()
        self.start_time = time.monotonic()

    def accepts(self, decision):
        return all(decision[k] == self.decision[k] for k in ("repo", "revision", "context_tokens", "split")) and (
            [r["node"] for r in decision["ranks"]] == [r["node"] for r in self.ranks])

    def _remote(self, node, action, body=None, timeout=10):
        args = {"cleanup_key": self.cleanup_keys.get(node)} if action == "leave" else {}
        return _call(node, action, dict(body or {}, session=self.id), timeout=timeout, **args)

    def start(self):
        import nativ_peers
        from nativ_peers import approved, local_url
        identify = getattr(nativ_peers, "identity_for", lambda _: None)
        self.identities.update(i for u in self.nodes + self.sources if (i := identify(u)))
        # Retain this session's credentials solely for best-effort release if the
        # pairing is locally revoked before its remote leave is delivered.
        self.cleanup_keys = {u: _key(u) for u in self.nodes}
        approved_download = bool(approved(self.meta["repo"], self.meta["revision"]))
        if self.decision.get("download_bytes", 0) > 0 and not approved_download:
            fields = {k: self.decision[k] for k in ("repo", "revision", "download_bytes")}
            raise ClusterError("cluster_download_approval_required", "Approve the missing Hub shards for this revision first.", details=fields)
        assets.save_layout(self.meta)
        address = transport.toward(urlsplit(self.nodes[0]).hostname)
        self.host = OwnedRank("coordinator", self.id, address, self.ranks[0]["estimated_bytes"])
        endpoints = [list(self.host.inbound.getsockname()[:2])]
        threading.Thread(target=self._heartbeat, daemon=True).start()
        def reserve(r):
            node = r["node"]
            with self.life:
                self.remote_owned.add(node)  # Lost responses are also explicitly released.
            reply = self._remote(node, "reserve", {
                "versions": versions(), "address": transport.resolve(urlsplit(node).hostname),
                "estimated_bytes": r["estimated_bytes"]})
            with self.life:
                self.confirmed.add(node)
            return reply["endpoint"]
        endpoints.extend(_parallel(self.ranks[1:], reserve))
        sidecars = {name for name in self.meta["files"] if name in assets.SIDECARS}
        remote_source = local_url(ipv6=":" in address)
        aliases = getattr(nativ_peers, "addresses_for", lambda _: [])
        allowed_ips = [aliases(u) if u else [] for u in [remote_source, *self.nodes]]
        def stage(r):
            node = r.get("node")
            names = sidecars | shard_files(self.meta["weight_map"], r["start_layer"], r["end_layer"])
            job = {k: self.decision[k] for k in ("repo", "revision", "split", "context_tokens")}
            job.update({k: r[k] for k in ("rank", "weight_bytes", "estimated_bytes")})
            job.update(session=self.id, secret=self.secret, versions=versions(), endpoints=endpoints,
                       allow_hub=approved_download, allowed_ips=allowed_ips, files={name: self.meta["files"][name] for name in names},
                       sources=list(dict.fromkeys(u for u in [*self.sources, remote_source] if u and u != node)))
            if node:
                self._remote(node, "join", job)
            else:
                self.host.start(job, host=True, api_key=self.api_key)
        _parallel(self.ranks, stage)
        self._await("ready")
        _parallel(self.nodes, lambda n: self._remote(n, "join", {"phase": "connect"}))
        (self.host.directory / "go").touch()
        self._await("serving")
        return self.host.endpoint

    def _await(self, expected):
        while not self.closed.wait(.15):
            if self.failure:
                raise self.failure
            if time.monotonic() - self.start_time > CONNECT_TIMEOUT:
                raise ClusterError("cluster_timeout", "The ranks did not reach the next loading stage in time.")
            states = [self.host.status(), *_parallel(self.nodes, lambda n: self._remote(n, "renew", timeout=5))]
            for node, state in zip([None, *self.nodes], states):
                if state["state"] == "failed":
                    err = state.get("error") or {}
                    raise ClusterError(err.get("code", "cluster_node_failed"), err.get("message", "The rank failed."), node=node)
            if all(state["state"] == expected for state in states):
                return
            self.closed.wait(.7)
        raise self.failure or ClusterError("cluster_cancelled", "The cluster session was stopped.")

    def _should_evict(self, now, pressure):
        return self.users == 0 and (now - self.last_use >= IDLE_SECONDS or pressure != "normal")

    def _heartbeat(self):
        while not self.closed.wait(8):
            with self.life:
                nodes = list(self.confirmed)
            try:
                states = _parallel(nodes, lambda n: self._remote(n, "renew", timeout=5))
                if any(s.get("state") == "failed" for s in states):
                    raise ClusterError("cluster_node_lost", "A cluster node stopped.")
                if self.host and self.host.status()["state"] == "failed":
                    raise ClusterError("cluster_node_lost", "The coordinating rank stopped.")
            except ClusterError as e:
                self.failure = e
                self.closed.set()
                break
            pressure = _budget().status().get("pressure") if self.ready.is_set() else "normal"
            with _session_lock:
                if self.ready.is_set() and self._should_evict(time.monotonic(), pressure):
                    self.closed.set()
                    break
        if self.ready.is_set():
            _retire(self)

    def close(self):
        self.closed.set()
        with self.life:
            if self.host:
                self.host.close()
                self.host = None
            nodes = tuple(self.remote_owned)
            self.remote_owned.clear()
        _parallel(nodes, lambda n: _optional(lambda: self._remote(n, "leave", timeout=3)))
        self.cleanup_keys.clear()


_session_lock = threading.RLock()
_session = None
_node = None


def revoke(identity):
    """Stop only a session whose coordinator, rank or file source is the revoked peer."""
    if _node:
        _node.revoke(identity)
    with _session_lock:
        current = _session
        if current and identity in current.identities:
            current.failure = ClusterError("cluster_pair_revoked", "A participating Mac was unpaired.")
            release_split_backend()


def active_plan(repo, context_tokens=4096, revision=None):
    with _session_lock:
        current = _session
        if (current and not current.closed.is_set() and current.ready.is_set() and not current.ready_error and
                current.decision["repo"] == repo and (not revision or current.decision["revision"] == revision) and
                current.decision["context_tokens"] >= context_tokens):
            return dict(current.decision)
    return None


def _retire(current):
    global _session
    with _session_lock:
        if current is not _session:
            return False
        # No replacement can race with the previous nodes' final leave and reservations.
        current.close()
        _session = None
        return True


def release_split_backend(idle_only=False):
    with _session_lock:
        current = _session
        if current is None or (idle_only and current.users):
            return False
        current.closed.set()
    if not current.ready.is_set():
        # The startup owner unwinds in-flight reservations before it publishes completion.
        return True
    return _retire(current)


@contextlib.contextmanager
def use_split_backend(decision):
    """Keep the loopback backend and rank leases alive for the entire forwarded stream."""
    global _session
    if decision.get("mode") != "split" or not decision.get("ranks"):
        raise ClusterError("cluster_invalid_plan", "A split backend requires a valid split decision.")
    with _session_lock:
        current = _session
        if current and (current.closed.is_set() or not current.accepts(decision)):
            if current.users:
                raise ClusterError("cluster_busy", "Another cluster session is active.", status=409)
            _retire(current)
            current = None
        first = current is None
        if first:
            with _decision_lock:
                saved = _decisions.get(decision.get("plan_id"))
            if not saved or decision != saved[1] or time.monotonic() - saved[0] > 600:
                raise ClusterError("cluster_plan_expired", "Refresh the cluster plan before starting it.")
            meta, sources = saved[2:]
            current = _session = SplitSession(decision, meta, sources)
        current.users += 1
    try:
        if first:
            try:
                current.start()
            except BaseException as error:
                current.ready_error = error
                _retire(current)
            finally:
                current.ready.set()
        else:
            current.ready.wait()
        if current.ready_error:
            raise current.ready_error
        if current.closed.is_set() or current.failure:
            raise current.failure or ClusterError("cluster_node_lost", "The cluster session ended.")
        yield current.host.endpoint
    finally:
        with _session_lock:
            current.users -= 1
            current.last_use = time.monotonic()


def split_api_key(decision):
    with _session_lock:
        if _session is None or _session.closed.is_set() or not _session.accepts(decision):
            raise ClusterError("cluster_node_lost", "The split session no longer exists.")
        return _session.api_key


def ensure_split_backend(decision):
    with use_split_backend(decision) as endpoint:
        return endpoint

# ---- API installation --------------------------------------------------------------

def install(base, base_generation):
    """Expose the node protocol. Only explicitly started split children override the normal loader."""
    import asyncio
    from fastapi import HTTPException, Request
    from starlette.responses import FileResponse, StreamingResponse
    from nativ_peers import accepting
    globals()["Request"] = Request
    if os.environ.get("NATIV_SPLIT_CHILD") == "1":
        job = _read(Path(os.environ["NATIV_CLUSTER_DIR"]) / "job.json")
        def load(model_path, *args, **kwargs):
            if str(model_path) != job["repo"]:
                raise ClusterError("cluster_model_mismatch", "The split backend serves only its reserved model.")
            return _rank_main(True)
        base_generation.load = load
        return

    global _node
    node = _node = NodeState()
    require = getattr(base, "_require_management_api_key", None)

    def authorized(request):
        identity = request.scope.get("amsi_peer")
        if identity and accepting():
            return str(identity)
        client = request.client.host if request.client else ""
        if os.environ.get(NODE_ENV) != "1" or not trusted_address(client):
            raise HTTPException(404, {"code": "cluster_not_shared", "message": "This Mac is not sharing cluster ranks."})
        if not os.environ.get("MLX_VLM_SERVER_API_KEY") or require is None:
            raise HTTPException(403, {"code": "cluster_key_required", "message": "Set a server API key on both Macs."})
        require(request)
        return "legacy:" + client

    def http(error):
        raise HTTPException(error.status, error.as_dict()) from None

    @base.app.get("/v1/cluster/status", include_in_schema=False)
    async def status(request: Request):
        authorized(request)
        state, memory = await asyncio.gather(asyncio.to_thread(node.status), asyncio.to_thread(_budget().status))
        summary = {k: memory.get(k) for k in ("physical_bytes", "budget_bytes", "available_bytes", "reserved_bytes",
                                               "headroom_bytes", "capacity_bytes", "pressure")}
        return dict(state, capacity_bytes=summary["capacity_bytes"] or 0, disk_free_bytes=assets.free_disk(), memory=summary, versions=versions())

    @base.app.post("/v1/cluster/discover-files", include_in_schema=False)
    async def discover_files(request: Request):
        authorized(request)
        from nativ_discover_fit import remote_inventory
        try:
            return await remote_inventory(request, node)
        except ClusterError as error:
            http(error)

    @base.app.get("/v1/cluster/artifacts", include_in_schema=False)
    async def inventory(request: Request, repo: str, revision: str | None = None):
        authorized(request)
        if not assets.REPO.fullmatch(repo) or (revision and not assets.COMMIT.fullmatch(revision)):
            raise HTTPException(422, "Invalid model repository or revision.")
        meta = await asyncio.to_thread(_local_meta, repo, revision)
        if not meta:
            raise HTTPException(404, {"code": "cluster_snapshot_missing", "message": "This pinned checkpoint is not cached."})
        return meta

    @base.app.get("/v1/cluster/file", include_in_schema=False)
    async def model_file(request: Request, repo: str, revision: str, name: str, local_only: bool = False):
        authorized(request)
        if not assets.valid_identifiers(repo, revision) or not assets.valid_name(name):
            raise HTTPException(422, "Invalid model file.")
        disk = await asyncio.to_thread(assets.local_served_file, repo, revision, name)
        if disk:
            return FileResponse(disk, media_type="application/octet-stream")
        # A rank may only be paired to the coordinator. Relay just a file of this
        # active model from an already known source; the second hop is local-only.
        with _session_lock:
            current = _session
            sources = list(current.sources) if (not local_only and current and not current.closed.is_set()
                and current.meta["repo"] == repo and current.meta["revision"] == revision and name in current.meta["files"]) else []
        params = urlencode(dict(repo=repo, revision=revision, name=name, local_only=1))
        for source in sources:
            response = await asyncio.to_thread(_optional, lambda: _fetch(source, params))
            if response:
                def stream(response=response):
                    try:
                        while block := response.read(1 << 20):
                            yield block
                    finally:
                        response.close()
                return StreamingResponse(stream(), media_type="application/octet-stream")
        raise HTTPException(404, {"code": "cluster_file_missing", "message": "No cached copy of the requested shard is available."})

    def add_command(operation):
        async def handler(request: Request):
            owner = authorized(request)
            epoch = node.epoch(owner)
            try:
                body = await request.json()
                if not isinstance(body, dict):
                    raise ValueError()
                return await asyncio.to_thread(node.command, operation, owner, body, epoch)
            except ClusterError as error:
                http(error)
            except (KeyError, ValueError, TypeError):
                raise HTTPException(422, {"code": "cluster_invalid_plan", "message": "Invalid cluster command."}) from None
        base.app.add_api_route("/v1/cluster/" + operation, handler, methods=["POST"], include_in_schema=False)
    for operation in ("reserve", "join", "renew", "leave"):
        add_command(operation)

    @base.app.post("/v1/cluster/plan", include_in_schema=False)
    async def preview(request: Request):
        client = request.client.host if request.client else ""
        if (request.scope.get("amsi_peer") or request.headers.get("origin") or not trusted_address(client)
                or not ipaddress.ip_address(client).is_loopback):
            raise HTTPException(403, "Cluster planning is managed on the host.")
        if require and os.environ.get("MLX_VLM_SERVER_API_KEY"):
            require(request)
        try:
            body = await request.json()
            return await asyncio.to_thread(plan_model, body["model"], context_tokens=body.get("context_tokens", 4096),
                                           force_split=body.get("force_split") is True, allow_hub=body.get("allow_hub") is True,
                                           revision=body.get("revision"))
        except ClusterError as error:
            http(error)
        except (KeyError, TypeError, ValueError):
            raise HTTPException(422, "Invalid cluster plan request.") from None

    def close():
        node.close()
        release_split_backend()
    # FastAPI upstream supplies its own lifespan, so router on_shutdown handlers
    # are not sufficient. atexit and child parent-death watchers also handle quits.
    from contextlib import asynccontextmanager
    before = base.app.router.lifespan_context
    @asynccontextmanager
    async def lifespan(app):
        try:
            async with before(app) as state:
                yield state
        finally:
            await asyncio.to_thread(close)
    base.app.router.lifespan_context = lifespan
    atexit.register(close)


def _supervise(args):
    # A worker stuck inside a native collective may hold the GIL. This independent
    # guardian can always reap the complete MLX + relay process group if its server dies.
    parent = int(os.environ["NATIV_CLUSTER_PARENT"])
    stopping = threading.Event()
    signal.signal(signal.SIGTERM, lambda *_: stopping.set())
    signal.signal(signal.SIGINT, lambda *_: stopping.set())
    inherited = tuple(int(os.environ[k]) for k in ("NATIV_CLUSTER_SOCKET", "NATIV_CLUSTER_MEMORY_FD", "NATIV_CLUSTER_COMPUTE_FD")
                      if k in os.environ)
    child = subprocess.Popen([sys.executable, "-m", "nativ_cluster", *args], pass_fds=inherited, start_new_session=True,
                             env=dict(os.environ, NATIV_CLUSTER_PARENT=str(os.getpid())))
    try:
        while child.poll() is None and os.getppid() == parent and not stopping.wait(.2):
            pass
    finally:
        # Keep the group ID private to this operation and also reap a surviving relay.
        with contextlib.suppress(ProcessLookupError):
            os.killpg(child.pid, signal.SIGTERM)
        try:
            child.wait(1)
        except subprocess.TimeoutExpired:
            pass
        with contextlib.suppress(ProcessLookupError):
            os.killpg(child.pid, signal.SIGKILL)
        child.wait()
    return child.returncode


if __name__ == "__main__":
    if "--supervise" in sys.argv:
        sys.exit(_supervise(sys.argv[2:]))
    _watch_parent()
    if "--relay" in sys.argv:
        directory = Path(os.environ["NATIV_CLUSTER_DIR"])
        job = _read(directory / "job.json")
        inbound = socket.socket(fileno=int(os.environ["NATIV_CLUSTER_SOCKET"]))
        bridge = transport.RingBridge(inbound, job["endpoints"], job["rank"], job["secret"], os.environ["MLX_HOSTFILE"], job.get("allowed_ips"))
        (directory / "relay-ready").touch()
        threading.Event().wait()
    elif "--host-server" in sys.argv:
        sys.argv.remove("--host-server")
        import nativ_server
        nativ_server.main()
    else:
        _rank_main(False)
