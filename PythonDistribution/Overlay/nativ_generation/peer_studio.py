"""Publish the running Mac app's Studio snapshot to its active, paired Macs.

The local control session is the only writer. A peer can only read the latest
publication. The gateway already verifies the Tailscale owner, source address
and pair credential. No separate listener, shared directory or disk cache.
"""
import asyncio
import base64
import hashlib
import json
import os
from pathlib import Path
import re
import stat
import time

import httpx
from starlette.responses import JSONResponse, Response

NODE = re.compile(r"[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}", re.IGNORECASE | re.ASCII)
TAG = re.compile(r"[0-9a-f]{64}")
MAX_SNAPSHOT = 16 * 1024**2
MAX_REQUEST = 4 * (MAX_SNAPSHOT // 3 + 1) + MAX_SNAPSHOT
CHUNK = 1024**2
LIFETIME = 60


def read_publication(network, request):
    publication = network.studio_publication
    identity = request.scope["amsi_peer"]
    if not publication or time.monotonic() >= publication["expires"]:
        return Response(status_code=204)
    if identity not in publication["paired"] or not network.active_pair(identity):
        return Response(status_code=403)
    tag = '"' + publication["tag"] + '"'
    headers = {"Cache-Control": "no-store", "ETag": tag, "X-Amsi-Studio-Node": publication["node"]}
    if request.headers.get("if-none-match") == tag:
        return Response(status_code=304, headers=headers)
    return Response(publication["body"], media_type="application/octet-stream", headers=headers)


async def _pull(client, network, identity, seen):
    pair = network.active_pair(identity)
    if not pair:
        return None
    headers = {"Authorization": "Bearer " + pair["key"], "Accept-Encoding": "identity"}
    if isinstance(seen, str) and TAG.fullmatch(seen):
        headers["If-None-Match"] = '"' + seen + '"'
    try:
        # Never follow a redirect or accept a destination supplied by the app.
        async with asyncio.timeout(5), client.stream(
            "GET", pair["url"] + "/v1/amsi/studio", headers=headers
        ) as reply:
            current = network.active_pair(identity)
            if not current or current["key"] != pair["key"] or current["url"] != pair["url"]:
                return None
            node = reply.headers.get("x-amsi-studio-node", "")
            tag = reply.headers.get("etag", "").strip('"')
            memory = current.get("catalog", {}).get("memory", {}).get("physical_bytes")
            if not NODE.fullmatch(node) or not TAG.fullmatch(tag) or type(memory) is not int or memory <= 0:
                return None
            result = dict(id=identity, node=node, tag=tag, memory=memory)
            if reply.status_code == 304 and tag == seen:
                return result
            if reply.status_code != 200 or reply.headers.get("content-encoding", "identity") != "identity":
                return None
            body = bytearray()
            async for chunk in reply.aiter_bytes():
                if len(body) + len(chunk) > MAX_SNAPSHOT:
                    return None
                body.extend(chunk)
            if not body or hashlib.sha256(body).hexdigest() != tag:
                return None
            result["snapshot"] = base64.b64encode(body).decode("ascii")
            return result
    except (TimeoutError, httpx.HTTPError):
        return None


async def exchange(network, request):
    if request.headers.get("origin") or not network.enabled or not network.private:
        return Response(status_code=403)
    raw = bytearray()
    async for chunk in request.stream():
        if len(raw) + len(chunk) > MAX_REQUEST:
            return Response(status_code=413)
        raw.extend(chunk)
    data = json.loads(raw)
    if not isinstance(data, dict):
        return Response(status_code=422)
    node, snapshot, seen = data.get("node"), data.get("snapshot"), data.get("seen", {})
    if not (isinstance(node, str) and NODE.fullmatch(node) and isinstance(snapshot, str)
            and snapshot and isinstance(seen, dict)):
        return Response(status_code=422)
    # Reject a late publication after a configuration change. Adding a peer
    # never gives it access to an older publication made for other devices.
    paired = sorted(network.private)
    if not network.enabled or not paired or data.get("paired") != paired:
        return Response(status_code=409)
    body = base64.b64decode(snapshot, validate=True)
    if len(body) > MAX_SNAPSHOT:
        return Response(status_code=413)
    files = _offers(data.get("files", []), node)
    if files is None:
        return Response(status_code=422)
    publication = dict(node=node, paired=paired, body=body, files=files, tag=hashlib.sha256(body).hexdigest(),
                       expires=time.monotonic() + LIFETIME)
    network.studio_publication = publication
    # Network.watch refreshes catalog objects while requests are in flight.
    # Check the credential and endpoint again after all peers have replied.
    pairs = {key: pair for key in paired if (pair := network.active_pair(key))}
    if not pairs:
        return JSONResponse({"peers": []})
    async with httpx.AsyncClient(trust_env=False, timeout=4, follow_redirects=False) as client:
        records = await asyncio.gather(*(_pull(client, network, key, seen.get(key)) for key in pairs))
    if network.studio_publication is not publication or not network.enabled or sorted(network.private) != paired:
        return Response(status_code=409)
    peers = []
    for identity, record in zip(pairs, records):
        current = network.active_pair(identity)
        if (record and current and current["key"] == pairs[identity]["key"]
                and current["url"] == pairs[identity]["url"]):
            peers.append(record)
    return JSONResponse({"peers": peers}, headers={"Cache-Control": "no-store"})


def _manifest(file):
    """Bind the request to one immutable descriptor, regardless of key order."""
    if not isinstance(file, dict) or not all(isinstance(file.get(key), str) and NODE.fullmatch(file[key])
                                             for key in ("id", "project", "version", "run", "source")):
        return None
    size, digest, name = (file.get(key) for key in ("bytes", "digest", "name"))
    if (type(size) is not int or not 0 < size <= 1 << 50
            or not isinstance(digest, str) or not TAG.fullmatch(digest)
            or not isinstance(name, str) or not name or name.startswith(".")
            or any(c in name for c in "/\\:\x00") or len(name.encode("utf-8")) > 255):
        return None
    return hashlib.sha256(json.dumps(file, sort_keys=True, separators=(",", ":")).encode()).hexdigest()


def _offers(items, node):
    # Only the local control session registers paths. A peer can ask for a
    # manifest and byte offset. It cannot provide or receive an absolute path.
    if not isinstance(items, list):
        return None
    result = {}
    for item in items:
        if not isinstance(item, dict):
            return None
        file, raw = item.get("file"), item.get("path")
        token = _manifest(file)
        if not token or not isinstance(raw, str):
            return None
        path = Path(raw)
        if (not path.is_absolute() or ".." in path.parts or "\x00" in raw
                or path.parts[-5:] != ("AgentStudio", "Bestanden", file["project"], file["id"], file["name"])):
            return None
        result[token] = (path, file["bytes"])
    return result


def _read(path, offset, size):
    # Pin every managed directory. Do not follow a link swapped in after
    # verification by the native file vault.
    fd = os.open(path.parents[4], os.O_RDONLY | os.O_DIRECTORY)
    try:
        for directory in path.parts[-5:-1]:
            child = os.open(directory, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=fd)
            os.close(fd)
            fd = child
        handle = os.open(path.name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=fd)
        try:
            info = os.fstat(handle)
            if info.st_size != size or not stat.S_ISREG(info.st_mode):
                return None
            return os.pread(handle, min(CHUNK, size - offset), offset)
        finally:
            os.close(handle)
    finally:
        os.close(fd)


async def read_chunk(network, request):
    publication = network.studio_publication
    identity = request.scope["amsi_peer"]
    if (not publication or time.monotonic() >= publication["expires"] or identity not in publication["paired"]
            or not network.active_pair(identity)):
        return Response(status_code=403)
    token = request.headers.get("x-amsi-file", "")
    item = publication["files"].get(token)
    if not item:
        return Response(status_code=404)
    path, size = item
    position = request.headers.get("x-amsi-offset", "")
    if not re.fullmatch(r"[0-9]{1,16}", position) or int(position) >= size:
        return Response(status_code=416)
    offset = int(position)
    try:
        data = await asyncio.to_thread(_read, path, offset, size)
    except OSError:
        return Response(status_code=409)
    current = network.studio_publication
    if (not data or len(data) != min(CHUNK, size - offset) or not current or not network.active_pair(identity)
            or identity not in current["paired"] or current["files"].get(token) != item):
        return Response(status_code=409)
    return Response(data, media_type="application/octet-stream",
                    headers={"X-Amsi-File": token, "X-Amsi-Offset": position, "Cache-Control": "no-store"})


async def fetch_chunk(network, request):
    if request.headers.get("origin") or not network.enabled:
        return Response(status_code=403)
    raw = bytearray()
    async for chunk in request.stream():
        if len(raw) + len(chunk) > 8192:
            return Response(status_code=413)
        raw.extend(chunk)
    data = json.loads(raw)
    if not isinstance(data, dict):
        return Response(status_code=422)
    identity, file, offset = (data.get(key) for key in ("id", "file", "offset"))
    token = _manifest(file)
    if not token or type(offset) is not int or not 0 <= offset < file["bytes"] or not isinstance(identity, str):
        return Response(status_code=422)
    pair = network.active_pair(identity)
    if not pair:
        return Response(status_code=403)
    size = min(CHUNK, file["bytes"] - offset)
    headers = {"Authorization": "Bearer " + pair["key"], "Accept-Encoding": "identity",
               "X-Amsi-File": token, "X-Amsi-Offset": str(offset)}
    try:
        async with asyncio.timeout(12), httpx.AsyncClient(trust_env=False, timeout=10, follow_redirects=False) as client:
            async with client.stream("GET", pair["url"] + "/v1/amsi/studio-file", headers=headers) as reply:
                if (reply.status_code != 200 or reply.headers.get("content-encoding", "identity") != "identity"
                        or reply.headers.get("x-amsi-file") != token or reply.headers.get("x-amsi-offset") != str(offset)):
                    return Response(status_code=409)
                body = bytearray()
                async for chunk in reply.aiter_bytes():
                    if len(chunk) + len(body) > size:
                        return Response(status_code=409)
                    body.extend(chunk)
        current = network.active_pair(identity)
        if not current or current["key"] != pair["key"] or current["url"] != pair["url"] or len(body) != size:
            return Response(status_code=409)
        return JSONResponse({"chunk": base64.b64encode(body).decode("ascii"), "offset": offset},
                            headers={"Cache-Control": "no-store"})
    except (TimeoutError, httpx.HTTPError):
        return Response(status_code=503)
