"""Read pinned safetensors headers and materialize an isolated view of one rank's files."""
from __future__ import annotations

import fcntl
import hashlib
import json
import os
import re
import shutil
import struct
import tempfile
from pathlib import Path
from urllib.parse import urlencode

from nativ_cluster_plan import ClusterError

COMMIT = re.compile(r"[0-9a-f]{40}")
REPO = re.compile(r"[A-Za-z0-9_][\w.-]*/[A-Za-z0-9_][\w.-]*")
DIGEST = re.compile(r"(?:[a-f0-9]{64}|[a-f0-9]{40})")
MAX_HEADER = 100_000_000  # safetensors' own maximum header length
SIDECARS = frozenset({
    "config.json", "generation_config.json", "model.safetensors.index.json", "params.json",
    "tokenizer.json", "tokenizer_config.json", "tokenizer.model", "tokenizer.model.v3",
    "tokenizer.model.v3mistral", "tokenizer.tiktoken", "tokenizer.vocab", "vocab.json", "vocab.txt",
    "merges.txt", "special_tokens_map.json", "added_tokens.json", "spiece.model",
    "sentencepiece.model", "sentencepiece.bpe.model", "chat_template.json", "chat_template.jinja",
    "processor_config.json", "preprocessor_config.json", "image_processor_config.json",
    "video_preprocessor_config.json", "audio_preprocessor_config.json", "tekken.json",
})



def valid_identifiers(repo, revision):
    return isinstance(repo, str) and bool(REPO.fullmatch(repo)) and isinstance(revision, str) and bool(COMMIT.fullmatch(revision))


def valid_name(name):
    # mlx-vlm's checkpoint and tokenizer loaders consume top-level files.
    return (isinstance(name, str) and 0 < len(name) < 256 and "/" not in name and "\\" not in name
            and not name.startswith(".") and (name.endswith(".safetensors") or name in SIDECARS))


def hub_cache():
    from huggingface_hub.constants import HF_HUB_CACHE
    return Path(os.environ.get("HF_HUB_CACHE", HF_HUB_CACHE)).expanduser()


def cluster_cache():
    return hub_cache().parent / "nativ-cluster"


def pinned_local(repo, revision=None):
    if not REPO.fullmatch(repo) or (revision and not COMMIT.fullmatch(revision)):
        return None
    root = hub_cache() / ("models--" + repo.replace("/", "--"))
    if revision is None:
        try:
            revision = (root / "refs/main").read_text().strip()
        except OSError:
            return None
    if not COMMIT.fullmatch(revision):
        return None
    path = root / "snapshots" / revision
    return path if path.is_dir() and path.resolve() == hub_cache().resolve() / root.name / "snapshots" / revision else None


def _snapshot_file(snapshot, name):
    if not valid_name(name):
        return None
    p = snapshot / name
    if not p.is_file():
        return None
    # Snapshots legitimately link to blobs in this one HF repo. Never follow an
    # unrelated symlink when a paired Mac asks for a tokenizer or weight file.
    target = p.resolve()
    if target.parent == snapshot.resolve() or (
        target.parent == snapshot.resolve().parent.parent / "blobs" and DIGEST.fullmatch(target.name)
    ):
        return p
    return None


def local_metadata(repo, revision=None):
    path = pinned_local(repo, revision)
    if path is None:
        return None
    return directory_metadata(path, repo, path.name, installed=True)


def directory_metadata(path, repo, revision, *, installed=False):
    config_path = _snapshot_file(path, "config.json") if installed else path / "config.json"
    if not config_path or not config_path.is_file():
        return None
    files, sizes, declared = {}, {}, {}
    config = json.loads(config_path.read_bytes())
    index = path / "model.safetensors.index.json"
    indexed = bool(_snapshot_file(path, index.name)) if installed else index.is_file()
    if indexed:
        declared = json.loads(index.read_bytes()).get("weight_map", {})
    declared_files = set(declared.values())
    for p in path.iterdir():
        if not valid_name(p.name) or not p.is_file() or (installed and not _snapshot_file(path, p.name)):
            continue
        target = p.resolve()
        # The HF cache addresses committed git objects and LFS blobs by content hash.
        digest = target.name if DIGEST.fullmatch(target.name) else None
        files[p.name] = {"size": target.stat().st_size, "digest": digest}
        if p.suffix != ".safetensors" or (declared_files and p.name not in declared_files):
            continue
        with p.open("rb") as f:
            raw = f.read(8)
            if len(raw) != 8:
                raise ClusterError("cluster_invalid_checkpoint", "A cached safetensors header is truncated.")
            length = struct.unpack("<Q", raw)[0]
            if length > min(MAX_HEADER, target.stat().st_size - 8):
                raise ClusterError("cluster_invalid_checkpoint", "A cached safetensors header is invalid.")
            header = json.loads(f.read(length))
        for name, value in header.items():
            if name == "__metadata__":
                continue
            start, end = value["data_offsets"]
            if not (0 <= start <= end <= target.stat().st_size - 8 - length):
                raise ClusterError("cluster_invalid_checkpoint", "A cached tensor has invalid offsets.")
            sizes[name] = end-start
            if not indexed:
                declared[name] = p.name
    return {"repo": repo, "revision": revision, "config": config, "files": files, "weight_map": declared, "sizes": sizes}


def complete(meta):
    weights, sizes = meta.get("weight_map", {}), meta.get("sizes", {})
    return (bool(weights) and set(weights) == set(sizes) and
            all(isinstance(s, int) and s >= 0 for s in sizes.values()) and
            all(valid_name(f) and f in meta["files"] for f in weights.values()))


def merge_metadata(base, other):
    if (other.get("repo"), other.get("revision")) != (base["repo"], base["revision"]):
        raise ClusterError("cluster_revision_mismatch", "The model copies have different revisions.")
    for key in ("files", "sizes", "weight_map"):
        for name, value in other[key].items():
            known = base[key].get(name)
            if known is not None and value != known:
                if key == "files" and known["size"] == value["size"] and (not known["digest"] or not value["digest"]):
                    if value["digest"]:
                        base[key][name] = value
                    continue
                raise ClusterError("cluster_revision_mismatch", "The manifests disagree about a pinned model file.")
            base[key][name] = value


def hub_metadata(repo, revision):
    from huggingface_hub import HfApi, get_safetensors_metadata, hf_hub_download
    info = HfApi().model_info(repo, revision=revision, files_metadata=True)
    sha = info.sha
    if not valid_identifiers(repo, sha) or (revision and sha != revision):
        raise ClusterError("cluster_revision_mismatch", "The Hub did not resolve the requested revision.")
    config = json.loads(Path(hf_hub_download(repo, "config.json", revision=sha)).read_bytes())
    files = {}
    for entry in info.siblings:
        if valid_name(entry.rfilename) and entry.size is not None:
            digest = entry.lfs.sha256 if entry.lfs else entry.blob_id
            if not digest or not DIGEST.fullmatch(digest):
                raise ClusterError("cluster_invalid_checkpoint", "A Hub file lacks its pinned digest.")
            files[entry.rfilename] = {"size": entry.size, "digest": digest}
    data = get_safetensors_metadata(repo, revision=sha)
    sizes = {name: v.data_offsets[1] - v.data_offsets[0] for entry in data.files_metadata.values() for name, v in entry.tensors.items()}
    return {"repo": repo, "revision": sha, "config": config, "files": files, "weight_map": dict(data.weight_map), "sizes": sizes}


def _blob(meta, name):
    if not valid_name(name) or not valid_identifiers(meta.get("repo"), meta.get("revision")):
        raise ClusterError("cluster_invalid_checkpoint", "Invalid checkpoint file or revision.")
    info = meta.get("files", {}).get(name)
    if not info or not isinstance(info.get("size"), int) or info["size"] < 0:
        raise ClusterError("cluster_invalid_checkpoint", "The file is missing from this revision's manifest.")
    digest = info.get("digest")
    if digest and not DIGEST.fullmatch(digest):
        raise ClusterError("cluster_invalid_checkpoint", "A manifest file has an invalid digest.")
    return info, (cluster_cache() / "blobs" / digest) if digest else None


def cached_file(meta, name):
    info, blob = _blob(meta, name)
    local = pinned_local(meta["repo"], meta["revision"])
    if local is not None:
        p = _snapshot_file(local, name)
        if p and p.stat().st_size == info["size"] and (not info["digest"] or p.resolve().name == info["digest"]):
            return p
    if info["digest"]:
        hub_blob = hub_cache() / ("models--" + meta["repo"].replace("/", "--")) / "blobs" / info["digest"]
        expected_blob = hub_cache().resolve() / ("models--" + meta["repo"].replace("/", "--")) / "blobs" / info["digest"]
        if hub_blob.is_file() and hub_blob.resolve() == expected_blob and hub_blob.stat().st_size == info["size"]:
            return hub_blob
    if blob is not None and blob.is_file() and blob.stat().st_size == info["size"]:
        return blob
    return None


def _weight_in_index(path, name):
    index = _snapshot_file(path, "model.safetensors.index.json")
    if index is None:
        return name in {"model.safetensors", "weights.safetensors"}
    return name in json.loads(index.read_bytes()).get("weight_map", {}).values()


def local_served_file(repo, revision, name):
    if not valid_name(name) or not valid_identifiers(repo, revision):
        return None
    path = pinned_local(repo, revision)
    if path:
        p = _snapshot_file(path, name)
        if p and (name in SIDECARS or _weight_in_index(path, name)):
            return p
    # Rank-only caches have no complete marker in the regular HF model directory.
    manifest = cluster_cache() / "manifests" / repo / revision / "files.json"
    if manifest.is_file():
        meta = {"repo": repo, "revision": revision, "files": json.loads(manifest.read_bytes())}
        if name in meta["files"]:
            return cached_file(meta, name)
    return None


def _verified_copy(response, output, size, wanted):
    h = hashlib.sha256() if len(wanted) == 64 else hashlib.sha1(f"blob {size}\0".encode())
    written = 0
    while block := response.read(1 << 20):
        written += len(block)
        if written > size:
            raise ClusterError("cluster_integrity", "A checkpoint file exceeded its pinned size.")
        h.update(block)
        output.write(block)
    if written != size or h.hexdigest() != wanted:
        raise ClusterError("cluster_integrity", "Checkpoint checksum or length did not match its pinned revision.")


def _atomic_json(path, value):
    path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile(dir=path.parent, delete=False) as f:
        f.write(json.dumps(value).encode())
    os.replace(f.name, path)


def remember(meta):
    folder = cluster_cache() / "manifests" / meta["repo"] / meta["revision"]
    # Preserve files known from other sessions and ranks of the same immutable revision.
    folder.mkdir(mode=0o700, parents=True, exist_ok=True)
    with (folder / "inventory.lock").open("ab") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        path = folder / "files.json"
        files = json.loads(path.read_bytes()) if path.exists() else {}
        files.update(meta["files"])
        _atomic_json(path, files)


def save_layout(meta):
    folder = cluster_cache() / "manifests" / meta["repo"] / meta["revision"]
    folder.mkdir(mode=0o700, parents=True, exist_ok=True)
    layout = folder / "layout.json"
    with (folder / "inventory.lock").open("ab") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        known = json.loads(layout.read_bytes()) if layout.is_file() else {k: meta[k] for k in ("repo", "revision", "config", "files", "weight_map", "sizes")}
        merge_metadata(known, meta)
        _atomic_json(layout, known)
    _atomic_json(folder.parent / "last-revision.json", meta["revision"])


def saved_metadata(repo, revision):
    if not isinstance(repo, str) or not REPO.fullmatch(repo):
        return None
    root = cluster_cache() / "manifests" / repo
    if not revision and (root / "last-revision.json").is_file():
        revision = json.loads((root / "last-revision.json").read_bytes())
    if not valid_identifiers(repo, revision):
        return None
    path = root / revision / "layout.json"
    if not path.is_file():
        return None
    meta = json.loads(path.read_bytes())
    meta["present"] = [name for name in meta["files"] if cached_file(meta, name)]
    return meta


def free_disk():
    path = cluster_cache()
    while not path.exists():
        path = path.parent
    return shutil.disk_usage(path).free


def check_disk(required, *, available=None):
    available = free_disk() if available is None else available
    if required > available:
        raise ClusterError("cluster_insufficient_disk", "The missing pinned model files exceed free disk space on this Mac.",
                           details={"required_bytes": required, "available_bytes": available})


def materialize(meta, names, directory, source_urls, opener, allow_hub):
    """Reuse exact files or stream into a content-addressed cache under an exclusive file lock."""
    directory = Path(directory)
    directory.mkdir(mode=0o700, parents=True, exist_ok=True)
    check_disk(sum(meta["files"][name]["size"] for name in names if not cached_file(meta, name)))
    remember(meta)
    for name in sorted(names):
        info, blob = _blob(meta, name)
        target = cached_file(meta, name)
        if target is None:
            if blob is None:
                raise ClusterError("cluster_missing_digest", f"No verified hash is available for {name}.")
            blob.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
            with (blob.parent / (blob.name + ".lock")).open("ab") as lock:
                fcntl.flock(lock, fcntl.LOCK_EX)
                target = cached_file(meta, name)
                if target is None:
                    params = urlencode({"repo": meta["repo"], "revision": meta["revision"], "name": name})
                    integrity_error = None
                    for url in source_urls:
                        try:
                            with opener(url, params) as response, tempfile.NamedTemporaryFile(dir=blob.parent, delete=False) as out:
                                try:
                                    _verified_copy(response, out, info["size"], blob.name)
                                    out.flush()
                                    os.replace(out.name, blob)
                                finally:
                                    Path(out.name).unlink(missing_ok=True)
                            target = blob
                            break
                        except ClusterError as error:
                            if error.code == "cluster_integrity":
                                integrity_error = error
                        except OSError:
                            continue
                    if target is None:
                        if not allow_hub:
                            if integrity_error:
                                raise integrity_error
                            raise ClusterError("cluster_download_approval_required", f"Approve the missing file {name} for this revision.")
                        from huggingface_hub import hf_hub_download
                        p = Path(hf_hub_download(meta["repo"], name, revision=meta["revision"],
                                                cache_dir=cluster_cache() / "hub"))
                        # Verify new bytes once; use a hardlink when possible to avoid storing two copies.
                        with p.open("rb") as f, open(os.devnull, "wb") as out:
                            _verified_copy(f, out, info["size"], blob.name)
                        os.link(p.resolve(), blob)
                        target = blob
        staged = directory / name
        if not staged.exists():
            staged.symlink_to(target.resolve())
    return directory
