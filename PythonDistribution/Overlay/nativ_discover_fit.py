"""Metadata-only Discover fit previews against the live admission and placement policies."""
from __future__ import annotations

import asyncio
from concurrent.futures import ThreadPoolExecutor
import json
import re
import shutil
import threading
from urllib.parse import urlencode

from nativ_generation.contracts import GenerationError
from nativ_discover_metadata import HubMetadata, classify, runtime_capabilities, snapshot_file, valid_repo
from nativ_generation.memory import (NANO_INDEXES, NANO_MLX_INDEX, TEXT_ROW_OVERHEAD_BYTES,
                                     MemoryBudget, model_estimate, nano_config)
import nativ_cluster as cluster
import nativ_cluster_assets as assets
from nativ_cluster_plan import ClusterError, MAX_RANKS, PIPELINE_FAMILIES

SOURCE = HubMetadata()
BATCH = 12
WORKERS = 4
_BATCH_SLOT = threading.BoundedSemaphore(1)
_PEER_SLOTS = threading.BoundedSemaphore(2)


def invalid():
    return ClusterError("invalid_fit_request", "Supply normal repository IDs and a supported fit mode.", status=422)


def normalize(body):
    if not isinstance(body,dict) or set(body) - {"repos","revisions","mode","context_tokens"}:
        raise invalid()
    repos, mode = body.get("repos"), body.get("mode")
    revisions, context = body.get("revisions",{}), body.get("context_tokens",4096)
    if (mode not in ("local","split") or not isinstance(repos,list) or not 1 <= len(repos) <= BATCH
            or not all(valid_repo(r) for r in repos) or len(set(repos)) != len(repos)
            or not isinstance(revisions,dict) or not revisions.keys() <= set(repos)
            or any(not assets.valid_identifiers(k,v) for k,v in revisions.items())
            or type(context) is not int or not 1 <= context <= 2**27):
        raise invalid()
    return repos, revisions, mode, context


async def bounded_json(request, limit):
    body = bytearray()
    async for chunk in request.stream():
        if len(body) + len(chunk) > limit:
            raise ClusterError("fit_request_too_large", "The preview request exceeds its size limit.", status=413)
        body.extend(chunk)
    try:
        return json.loads(body)
    except (ValueError,UnicodeError,RecursionError):
        raise invalid() from None


def verdict(state, code, *, required=None, download=None, **extra):
    return dict(state=state,code=code,required_bytes=required,download_bytes=download,**extra)


def capacity_snapshot():
    from nativ_generation.host_admission import memory_status
    status = memory_status()
    try:
        disk = assets.free_disk()
    except OSError:
        disk = None
    try:
        cache=assets.hub_cache()
        while not cache.exists():
            cache=cache.parent
        local_disk=shutil.disk_usage(cache).free
    except OSError:
        local_disk=None
    return dict(memory=status,disk=disk,local_disk=local_disk)


def compute_busy(memory):
    if memory.get("active_count"):
        return True
    # Media workers and remote ranks run outside the host request tracker.
    return any(claim.get("owner") in {"music", "video", "image-request"}
               or str(claim.get("owner", "")).startswith("cluster:")
               for claim in memory.get("reservations", ()))


def pressure_result(memory):
    try:
        MemoryBudget.validate(memory,0)
    except GenerationError as error:
        return verdict("unknown" if error.code=="memory_telemetry_unavailable" else "does_not_fit",error.code)
    return None


_TOKENIZERS = {"tokenizer.json","tokenizer.model","tokenizer.tiktoken","tokenizer.model.v3","tokenizer.model.v3mistral",
               "vocab.json","vocab.txt","spiece.model","sentencepiece.model","tokenizer.vocab","tekken.json"}
_SHARD = re.compile(r"^(.*)-(\d+)-of-(\d+)\.safetensors$")


def checkpoint_problem(record, config, kind):
    files = record["files"]
    weights = [name for name, info in files.items() if name.endswith(".safetensors") and info["size"] > 8]
    if not weights:
        if any(name.endswith(".npz") for name in files):
            return verdict("unknown","weight_size_unknown")
        return verdict("does_not_fit","unsupported_weight_format")
    groups = {}
    for name in weights:
        match = _SHARD.fullmatch(name)
        if match:
            numbers = groups.setdefault((match[1],int(match[3])),set())
            numbers.add(int(match[2]))
    if any(n <= 0 or len(numbers) != n or min(numbers) != 1 or max(numbers) != n for (_,n),numbers in groups.items()):
        return verdict("unknown","checkpoint_incomplete")
    if kind in {"text_generation","embedding","reranker"} and not any(name.rsplit("/",1)[-1] in _TOKENIZERS for name in files):
        return verdict("unknown","tokenizer_unverified")
    if kind in {"image_generation","image_edit"}:
        for component, spec in config.items():
            if not component.startswith("_") and isinstance(spec,list) and len(spec)==2 and all(isinstance(v,str) for v in spec):
                if not any(n.startswith(component+"/") for n in files):
                    return verdict("unknown","checkpoint_incomplete")
    return None


def prepare(source, repo, revision, caps, mode):
    record = None
    try:
        record = source.inventory(repo,revision)
        files = record["files"]
        nano_index = NANO_INDEXES.get(repo.lower())
        if nano_index:
            if nano_index not in files or "params.json" not in files:
                return record,None,verdict("unknown","checkpoint_incomplete")
            if ("config.json" in files) != (nano_index == NANO_MLX_INDEX):
                return record,None,verdict("does_not_fit","unsupported_architecture")
            if not files.get("tekken.json", {}).get("size"):
                return record,None,verdict("unknown","tokenizer_unverified")
            config = nano_config(source.document(record, "params.json"),
                                 source.document(record, "config.json") if "config.json" in files else None)
        else:
            document = "config.json" if "config.json" in files else "model_index.json"
            config = source.document(record,document)
        kind, family = classify(record,config,caps)
        if family == "mistral5" and not nano_index:
            return record,None,verdict("does_not_fit","unsupported_architecture")
        if not kind:
            state = "does_not_fit" if family == "unsupported_architecture" else "unknown"
            return record,None,verdict(state,family)
        if mode == "split" and (kind != "text_generation" or family not in PIPELINE_FAMILIES):
            return record,None,verdict("does_not_fit","cluster_model_unsupported",rank_count=0)
        problem = checkpoint_problem(record,config,kind)
        if problem:
            return record,None,problem
        if mode == "split":
            metadata = source.layout(record,config)
        else:
            for name in record["files"]:
                if name.endswith(".safetensors.index.json"):
                    source.verify_index(record, name)
            metadata = dict(kind=kind,config=config)
        return record,metadata,None
    except (ClusterError,GenerationError) as error:
        return record,None,verdict("unknown",error.code)
    except Exception:
        # A gated, removed or malformed Hub entry does not invalidate its neighbors.
        return record,None,verdict("unknown","metadata_unavailable")


def local_fit(record, details, snapshot, context):
    memory, free = snapshot["memory"], snapshot.get("local_disk",snapshot["disk"])
    weights = sum(info["size"] for name,info in record["files"].items() if name.endswith(".safetensors"))
    estimate = model_estimate(weights,details["config"],details["kind"],context_tokens=context)
    required = estimate["estimated_bytes"]
    if details["config"].get("model_type") == "mistral5":
        # A cold Nano request holds the one-token resident lease and a separate text row.
        required += TEXT_ROW_OVERHEAD_BYTES + estimate["kv_bytes"] // context
    total = sum(info["size"] for info in record["files"].values())
    root = assets.hub_cache() / ("models--" + record["repo"].replace("/","--"))
    if root.is_dir():
        total -= sum(info["size"] for name,info in record["files"].items()
                     if snapshot_file(record["repo"],record["revision"],name,info["size"],info["digest"]))
    args = dict(required=required,download=total)
    if free is None and total:
        return verdict("unknown","disk_telemetry_unavailable",**args)
    if total and total > free:
        return verdict("does_not_fit","insufficient_disk",**args)
    # A revision-named snapshot positively identifies an already-admitted cache.
    # No credit is granted for another owner's identically named repository.
    resident = any(item.get("model")==record["revision"] and item.get("kind")=={
        "audio_stt":"stt","audio_tts":"tts"}.get(details["kind"],details["kind"]) for item in memory.get("loaded_models",[]))
    additional = (estimate["kv_bytes"] + TEXT_ROW_OVERHEAD_BYTES if details["kind"]=="text_generation" else 0) if resident else required
    if additional > memory["capacity_bytes"]:
        return verdict("does_not_fit","insufficient_memory",**args)
    return verdict("fits","fits",**args)


def peer_inventory(body, node):
    """Paired read-only batch query. Probe files by validated digest, never read their payloads."""
    if not isinstance(body,dict) or set(body)!={"models"}:
        raise invalid()
    models = body["models"]
    if not isinstance(models,list) or not 1 <= len(models) <= BATCH:
        raise invalid()
    present, count = {}, 0
    for model in models:
        if not isinstance(model,dict) or set(model)!={"repo","revision","files"}:
            raise invalid()
        repo, revision, files = model["repo"],model["revision"],model["files"]
        if not valid_repo(repo) or not assets.valid_identifiers(repo,revision) or repo in present or not isinstance(files,dict):
            raise invalid()
        count += len(files)
        if count > 4096:
            raise invalid()
        for name, info in files.items():
            if (not assets.valid_name(name) or not isinstance(info,dict) or set(info)!={"size","digest"}
                    or type(info["size"]) is not int or not 0 <= info["size"] < 2**63
                    or not isinstance(info["digest"],str) or not assets.DIGEST.fullmatch(info["digest"])):
                raise invalid()
        present[repo] = [name for name in files if assets.cached_file(model,name)]
    snapshot = capacity_snapshot()
    with node.lock:
        busy = node.rank is not None
    memory = snapshot["memory"]
    return dict(versions=cluster.versions(),busy=bool(busy or compute_busy(memory)),disk=snapshot["disk"],
                capacity=memory.get("capacity_bytes"),pressure=memory.get("pressure"),present=present)


def paired_probe(pair, records):
    url,key = pair["url"],pair["key"]
    models = [{k:layout[k] for k in ("repo","revision","files")} for layout in records]
    try:
        reply = cluster.transport.request(url,"/v1/cluster/discover-files",key,{"models":models},timeout=5)
    except Exception:
        # Older paired builds expose the same live facts via separate read-only routes.
        try:
            status = cluster.transport.request(url,"/v1/cluster/status",key,timeout=3)
            if status.get("versions") != cluster.versions():
                return None
            memory = status.get("memory",{})
            reply = dict(versions=status["versions"],busy=status.get("state")!="idle" or bool(pair.get("catalog",{}).get("memory",{}).get("active_count")),
                         capacity=memory.get("capacity_bytes"),pressure=memory.get("pressure"),disk=status.get("disk_free_bytes"),present={})
            for model in models:
                query = urlencode({"repo":model["repo"],"revision":model["revision"]})
                try:
                    remote = cluster.transport.request(url,"/v1/cluster/artifacts?"+query,key,timeout=3)
                    if remote.get("revision") == model["revision"]:
                        reply["present"][model["repo"]] = list(set(remote.get("present",[])) & model["files"].keys())
                except Exception:
                    # Only a positively identified absent snapshot proves all files missing.
                    # Unknown inventories can still fit if the complete rank fits on disk.
                    pass
        except Exception:
            return None
    if not isinstance(reply,dict) or reply.get("versions") != cluster.versions():
        return None
    return reply


def split_fit(layout, snapshot, peers, context):
    memory = snapshot["memory"]
    active = cluster.active_plan(layout["repo"], context, revision=layout["revision"])
    if active:
        # The ready ranks already own their memory and files. Only a current,
        # reachable, still-paired rank may contribute this resident capacity.
        reachable = {url for url, peer in peers if peer and peer.get("pressure") in {"normal", "warning"}}
        ranks = active["ranks"]
        if len(ranks) >= 2 and all(rank["node"] in reachable for rank in ranks[1:]):
            return verdict("fits","fits",required=sum(rank["estimated_bytes"] for rank in ranks),
                           download=0,rank_count=len(ranks))
    if snapshot["disk"] is None:
        return verdict("unknown","disk_telemetry_unavailable",rank_count=0)
    if compute_busy(memory):
        return verdict("does_not_fit","host_busy",rank_count=0)
    candidates = [dict(local=True,node=None,capacity=memory["capacity_bytes"])]
    known = {None:{name for name in layout["files"] if assets.cached_file(layout,name)}}
    disks = {None:snapshot["disk"]}
    uncertain = False
    for url, peer in peers:
        if not peer:
            uncertain = True
            continue
        if peer.get("busy") or peer.get("pressure")=="critical":
            continue
        room, disk = peer.get("capacity"), peer.get("disk")
        if type(room) is not int or type(disk) is not int or peer.get("pressure") not in {"normal","warning"}:
            uncertain = True
            continue
        files = peer.get("present",{}).get(layout["repo"])
        if not isinstance(files,list):
            uncertain = True
            files = []
        known[url] = set(files) & layout["files"].keys()
        candidates.append(dict(local=False,node=url,capacity=room))
        disks[url] = disk
    if len(candidates)<2:
        return verdict("unknown" if uncertain else "does_not_fit",
                       "peer_telemetry_unavailable" if uncertain else "no_available_peers",rank_count=0)
    result = cluster.placement(layout,candidates,known,disks,model_estimate,context,True)
    if result["mode"]=="split":
        return verdict("fits","fits",required=sum(rank["estimated_bytes"] for rank in result["ranks"]),
                       download=result["download_bytes"],rank_count=len(result["ranks"]))
    state = "unknown" if uncertain else "does_not_fit"
    return verdict(state,result.get("code","cluster_unavailable"),required=result.get("estimated_bytes"),rank_count=0)


class DiscoverFit:
    def __init__(self, *, source=SOURCE, capabilities=runtime_capabilities, snapshot=capacity_snapshot, probe=paired_probe):
        self.source,self.capabilities,self.snapshot,self.probe=source,capabilities,snapshot,probe

    def batch(self, normalized, pairs, connected):
        repos,revisions,mode,context=normalized
        def row(repo, revision, value):
            if mode=="split":
                value.setdefault("rank_count",0)
            return dict(repo=repo,revision=revision,**{mode:value})
        early=None
        if mode=="split" and not pairs:
            early=verdict("does_not_fit","no_paired_macs",rank_count=0)
        if mode=="split" and len(pairs)>=MAX_RANKS:
            early=verdict("unknown","cluster_too_many_nodes",rank_count=0)
        if early:
            return {"results":[row(repo,revisions.get(repo),dict(early)) for repo in repos]}
        caps=self.capabilities()
        with ThreadPoolExecutor(max_workers=WORKERS,thread_name_prefix="Discover metadata") as pool:
            checked=list(pool.map(lambda repo:prepare(self.source,repo,revisions.get(repo),caps,mode),repos))
            peers=[]
            layouts=[detail for _,detail,error in checked if detail and not error and mode=="split"]
            if layouts:
                def probe(pair):
                    reply=self.probe(pair,layouts) if connected(pair) else None
                    return pair["url"],reply if connected(pair) else None
                peers=list(pool.map(probe,pairs))
        # Fetch current local telemetry after external IO. Cached model metadata
        # must not turn a prior RAM or disk decision into a current fit.
        local=self.snapshot()
        pressure=pressure_result(local["memory"])
        results=[]
        for repo,(record,detail,error) in zip(repos,checked):
            try:
                result=error or (dict(pressure) if pressure else None) or (local_fit(record,detail,local,context) if mode=="local"
                                 else split_fit(detail,local,peers,context))
            except (GenerationError,ClusterError) as exc:
                result=verdict("unknown",exc.code)
            except (KeyError,ValueError,TypeError,OSError):
                result=verdict("unknown","metadata_unavailable")
            results.append(row(repo,record["revision"] if record else revisions.get(repo),result))
        return {"results":results}


async def preview(request, network):
    from starlette.responses import JSONResponse
    if request.headers.get("origin"):
        return JSONResponse({"error":{"code":"forbidden"}},status_code=403)
    normalized=normalize(await bounded_json(request,8192))
    if not _BATCH_SLOT.acquire(blocking=False):
        return JSONResponse({"error":{"code":"fit_preview_busy"}},status_code=429,headers={"Retry-After":"1"})
    pairs=list(network.connected.values()) if normalized[2]=="split" and network.enabled else []
    def run():
        try:
            return DiscoverFit().batch(normalized,pairs,lambda p: network.enabled and any(
                current["url"]==p["url"] and current["key"]==p["key"] for current in list(network.connected.values())))
        finally:
            _BATCH_SLOT.release()
    # Cancelling the UI request detaches the observer. The bounded worker pool
    # retains its slot until the outstanding metadata operations have ended.
    result=await asyncio.shield(asyncio.to_thread(run))
    return JSONResponse(result)


async def remote_inventory(request, node):
    from fastapi import HTTPException
    if not request.scope.get("amsi_peer"):
        raise HTTPException(403,"A paired Mac is required.")
    body=await bounded_json(request,1<<20)
    if not _PEER_SLOTS.acquire(blocking=False):
        raise HTTPException(429,"A metadata preview is in progress.")
    def run():
        try:
            return peer_inventory(body,node)
        finally:
            _PEER_SLOTS.release()
    return await asyncio.shield(asyncio.to_thread(run))
