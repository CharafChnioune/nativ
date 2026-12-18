"""Read-only, bounded checkpoint metadata for Discover. No weights or download approvals."""
from __future__ import annotations

from collections import OrderedDict
from functools import lru_cache
import json
from pathlib import Path
import re
import struct
import sys
import threading
import time

import nativ_cluster_assets as assets
from nativ_cluster_plan import ClusterError, layer_of
from nativ_generation.memory import NANO_INDEX, NANO_INDEXES, NANO_UNCENSORED_REPO, nano_shards_complete

MAX_FILES = 8192
MAX_DOCUMENT = 4 << 20
MAX_NANO_INDEX = 6 << 20  # The native Nano index has 60,861 entries (~5 MiB).
MAX_LAYOUT_BYTES = 16 << 20
MAX_SHARDS = 256
REPO = re.compile(r"[A-Za-z0-9_][A-Za-z0-9_.-]*/[A-Za-z0-9_][A-Za-z0-9_.-]*")


def valid_repo(value):
    return (isinstance(value, str) and len(value) <= 191 and REPO.fullmatch(value) is not None
            and not any(part.endswith((".", "-", ".git")) or len(part) > 96 for part in value.split("/"))
            and "--" not in value and ".." not in value and not value.startswith("external/"))


def filename(name):
    return (isinstance(name, str) and 0 < len(name) < 512 and "\\" not in name
            and not name.startswith("/") and not any(p in {"", ".", ".."} for p in name.split("/")))


def unavailable(message):
    return ClusterError("metadata_unavailable", message)


class MetadataCache:
    def __init__(self, maximum, ttl):
        self.items = OrderedDict()
        self.lock = threading.Lock()
        self.maximum, self.ttl = maximum, ttl

    def get(self, key, read):
        now = time.monotonic()
        with self.lock:
            item = self.items.get(key)
            if item and now - item[0] < self.ttl:
                self.items.move_to_end(key)
                return item[1]
        value = read()
        with self.lock:
            self.items[key] = (time.monotonic(), value)
            self.items.move_to_end(key)
            while len(self.items) > self.maximum:
                self.items.popitem(last=False)
        return value


def snapshot_file(repo, revision, name, size, digest=None):
    """Count only the corresponding immutable HF snapshot or its exact cached blob."""
    base = assets.hub_cache() / ("models--" + repo.replace("/", "--"))
    root = base / "snapshots" / revision
    blobs = base / "blobs"
    path = root / name
    try:
        if path.is_file() and path.stat().st_size == size:
            real = path.resolve()
            if real == assets.hub_cache().resolve() / base.name / "snapshots" / revision / name:
                return path
            if (real.parent == assets.hub_cache().resolve() / base.name / "blobs"
                    and assets.DIGEST.fullmatch(real.name) and (not digest or real.name == digest)):
                return path
        if digest and assets.DIGEST.fullmatch(digest):
            blob = blobs / digest
            if (blob.is_file() and blob.stat().st_size == size
                    and blob.resolve() == assets.hub_cache().resolve() / base.name / "blobs" / digest):
                return blob
    except OSError:
        pass
    return None


class HubMetadata:
    def __init__(self):
        self.inventories = MetadataCache(96, 120)
        self.documents = MetadataCache(96, 900)
        self.shards = MetadataCache(96, 900)
        # Retain layer totals and shard names, never the transient per-tensor
        # headers or index. Several full Discover pages can refresh live budgets.
        self.layouts = MetadataCache(96, 900)

    def inventory(self, repo, revision):
        def read():
            from huggingface_hub import HfApi
            info = HfApi().model_info(repo, revision=revision, files_metadata=True, timeout=5)
            if not assets.valid_identifiers(repo, info.sha) or (revision and info.sha != revision):
                raise unavailable("The Hub did not verify the requested revision.")
            if not info.siblings or len(info.siblings) > MAX_FILES:
                raise unavailable("The file inventory exceeds the preview limit.")
            files = {}
            for file in info.siblings:
                name = file.rfilename
                if not filename(name) or type(file.size) is not int or file.size < 0:
                    raise unavailable("The repository has an incomplete file inventory.")
                # This optional edit is already applied to the four published Nano shards.
                if repo.lower() == NANO_UNCENSORED_REPO.lower() and name == "abliteration_edit.safetensors":
                    continue
                if not name.lower().endswith(".gguf"):
                    digest = file.lfs.sha256 if file.lfs else file.blob_id
                    files[name] = dict(size=file.size, digest=digest if isinstance(digest,str) and assets.DIGEST.fullmatch(digest) else None)
            return dict(repo=repo, revision=info.sha, files=files, pipeline=info.pipeline_tag, tags=info.tags or [])
        return self.inventories.get((repo,revision), read)

    def read(self, record, name, start=None, end=None):
        info = record["files"][name]
        size = info["size"]
        length = size if start is None else end - start + 1
        native_index = name == NANO_INDEX == NANO_INDEXES.get(record["repo"].lower())
        limit = MAX_NANO_INDEX if native_index else MAX_DOCUMENT
        if length <= 0 or length > limit or (start is not None and not 0 <= start <= end < size):
            raise unavailable("The metadata document exceeds the bounded preview size.")
        local = snapshot_file(record["repo"], record["revision"], name, size, info["digest"])
        if local is not None:
            with local.open("rb") as stream:
                stream.seek(start or 0)
                data = stream.read(length)
        else:
            from huggingface_hub import hf_hub_url
            from huggingface_hub.utils import build_hf_headers, get_session
            url = hf_hub_url(record["repo"],name,revision=record["revision"])
            headers = dict(build_hf_headers(), **{"accept-encoding":"identity"})
            if start is not None:
                headers["range"] = f"bytes={start}-{end}"
            with get_session().stream("GET", url, headers=headers, follow_redirects=True, timeout=5) as response:
                response.raise_for_status()
                if start is not None and (response.status_code != 206 or response.headers.get("content-range") != f"bytes {start}-{end}/{size}"):
                    # Refuse the body before reading anything: a server ignoring Range
                    # must never turn a metadata request into a weight transfer.
                    raise unavailable("The host did not honor the exact safetensors header range.")
                if response.headers.get("content-encoding","identity") != "identity":
                    raise unavailable("The metadata uses an unexpected transfer encoding.")
                data = bytearray()
                for part in response.iter_raw(chunk_size=min(64 << 10,length)):
                    if len(data) + len(part) > length:
                        raise unavailable("The metadata response exceeds its declared length.")
                    data.extend(part)
        if len(data) != length:
            raise unavailable("The metadata response was incomplete.")
        return data

    def document(self, record, name):
        if name not in record["files"]:
            return {}
        def read():
            value = json.loads(self.read(record,name))
            if not isinstance(value,dict):
                raise unavailable("The checkpoint configuration is malformed.")
            return value
        if name.endswith(".safetensors.index.json"):
            return read()
        return self.documents.get((record["repo"],record["revision"],name),read)

    def verify_index(self, record, name):
        def read():
            index = self.document(record, name)
            mapping = index.get("weight_map")
            if not isinstance(mapping, dict) or not mapping:
                raise unavailable("The checkpoint index is incomplete.")
            directory = name.rpartition("/")[0]
            shards = set(mapping.values())
            for shard in shards:
                if not filename(shard) or not shard.endswith(".safetensors"):
                    raise unavailable("An indexed shard is invalid.")
                key = f"{directory}/{shard}" if directory else shard
                if key not in record["files"] or record["files"][key]["size"] <= 8:
                    raise ClusterError("checkpoint_incomplete", "An indexed checkpoint file is missing.")
            if name == NANO_INDEXES.get(record["repo"].lower()):
                sizes = {file:info["size"] for file,info in record["files"].items() if file.endswith(".safetensors")}
                if shards != sizes.keys() or not nano_shards_complete(name, index, sizes):
                    raise ClusterError("checkpoint_incomplete", "The Mistral 5 Nano checkpoint is incomplete.")
            return True
        return self.shards.get((record["repo"], record["revision"], name), read)

    def layout(self, record, config):
        def read():
            files = {name: info for name, info in record["files"].items() if assets.valid_name(name)}
            saved = assets.saved_metadata(record["repo"],record["revision"])
            if (saved and assets.complete(saved) and all(
                    name in files and files[name]["size"] == info["size"] and files[name]["digest"] == info["digest"]
                    for name,info in saved["files"].items()) and set(saved["files"]) == set(files)):
                return compact_layout(record,config,files,saved["weight_map"],saved["sizes"])
            if "model.safetensors.index.json" in files:
                expected = self.document(record,"model.safetensors.index.json").get("weight_map")
                if not isinstance(expected,dict) or not expected:
                    raise unavailable("The checkpoint index is incomplete.")
                shards = set(expected.values())
            else:
                expected = None
                shards = {name for name in files if name.endswith(".safetensors")}
                if len(shards) != 1:
                    raise unavailable("The multi-file checkpoint has no authoritative index.")
            if not shards or len(shards) > MAX_SHARDS or not shards <= files.keys():
                raise unavailable("The indexed safetensors files cannot be verified.")
            weights, sizes, used = {}, {}, 0
            for name in sorted(shards):
                if not name.endswith(".safetensors"):
                    raise unavailable("An indexed file is not a safetensors checkpoint.")
                length, = struct.unpack("<Q", self.read(record,name,0,7))
                used += length
                if length < 2 or used > MAX_LAYOUT_BYTES:
                    raise unavailable("The checkpoint headers exceed the preview limit.")
                header = json.loads(self.read(record,name,8,length+7))
                if not isinstance(header,dict):
                    raise unavailable("The safetensors header is malformed.")
                for tensor, item in header.items():
                    if tensor == "__metadata__":
                        continue
                    a,b = item["data_offsets"]
                    if (tensor in weights or type(a) is not int or type(b) is not int
                            or not 0 <= a <= b <= files[name]["size"]-8-length):
                        raise unavailable("The checkpoint tensor boundaries cannot be verified.")
                    sizes[tensor], weights[tensor] = b-a, name
            if expected is not None and weights != expected:
                raise unavailable("The safetensors headers disagree with the checkpoint index.")
            return compact_layout(record,config,files,weights,sizes)
        return self.layouts.get((record["repo"],record["revision"]),read)


def compact_layout(record, config, files, weights, sizes):
    layers, layer_files, shared, shared_files = {}, {}, 0, set()
    for tensor,size in sizes.items():
        layer = layer_of(tensor)
        if layer is None:
            shared += size
            shared_files.add(weights[tensor])
        else:
            layers[layer] = layers.get(layer,0) + size
            layer_files.setdefault(layer,set()).add(weights[tensor])
    language = config.get("text_config") or config.get("language_config") or config
    expected = language.get("num_hidden_layers") or language.get("n_layer") or language.get("n_layers")
    if type(expected) is not int or expected < 1 or expected > 10000 or set(layers) != set(range(expected)):
        raise unavailable("The ordered decoder layers cannot be verified against the model configuration.")
    names = set(weights.values()) | (files.keys() & assets.SIDECARS)
    if any(not files[name]["digest"] for name in names):
        raise unavailable("The immutable identities of the required rank files are missing.")
    return dict(repo=record["repo"],revision=record["revision"],config=config,files={n:files[n] for n in names},
                layout=dict(layers=layers,layer_files=layer_files,shared=shared,shared_files=shared_files))


@lru_cache(maxsize=1)
def runtime_capabilities():
    path = Path(sys.prefix).parent / "model-capabilities.json"
    try:
        return json.loads(path.read_bytes())["capabilities"]
    except (OSError,ValueError,TypeError,KeyError):
        return {}


KINDS = {"language":"text_generation","embeddings":"embedding","reranking":"reranker",
         "speech_to_text":"audio_stt","text_to_speech":"audio_tts","image_generation":"image_generation",
         "image_editing":"image_edit","voice_activity_detection":"vad"}
PIPELINES = {"feature-extraction":"embeddings","sentence-similarity":"embeddings",
             "text-ranking":"reranking","automatic-speech-recognition":"speech_to_text",
             "text-to-speech":"text_to_speech","text-to-image":"image_generation","image-to-image":"image_editing"}


def classify(record, config, caps):
    if (config.get("auto_map") or config.get("model_file")
            or {"custom_code","trust_remote_code"} & set(record["tags"])):
        return None, "custom_code_unknown"
    family = str(config.get("model_type") or "").lower()
    declared = str(config.get("_class_name") or "").removesuffix("Pipeline")
    if not family and declared:
        # Match the entire declared Diffusers pipeline name against a supported
        # image family. Prefix guesses can silently accept unrelated architectures.
        families = {name for cap in ("image_generation","image_editing") for name in caps.get(cap,{}).get("model_types",[])}
        family = next((name for name in families if name.replace("_","")==declared.lower()),"")
    if not caps or not family:
        return None, "architecture_unknown"
    preferred = PIPELINES.get(record["pipeline"])
    for capability in dict.fromkeys([preferred,*KINDS]):
        if not capability:
            continue
        data = caps.get(capability,{})
        supported = data.get("generation_model_types" if capability=="language" else "model_types",[])
        if data.get("aliases",{}).get(family,family) in supported:
            return KINDS[capability], family
    return None, "unsupported_architecture"
