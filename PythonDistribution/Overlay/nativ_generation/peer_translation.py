"""The existing LFM realtime and speech protocol over the app's paired model router."""
import asyncio
import contextlib
import hmac
import ipaddress
import json
import os
import re
import secrets

import aiohttp
import httpx
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

from starlette.datastructures import Headers
from starlette.requests import Request
from starlette.responses import JSONResponse
from starlette.websockets import WebSocket, WebSocketDisconnect

from .contracts import GenerationError

PREFIX = "/v1/amsi/translate/"
PRECISIONS = ("8bit", "6bit", "5bit", "4bit", "bf16")
MODEL = re.compile(r"[\w.-]+/[\w.-]+", re.ASCII)
_WORKER = ThreadPoolExecutor(1, thread_name_prefix="amsi-translation")
_APPS = {}
_SECRET = secrets.token_urlsafe(32)


def matches(scope):
    return ((scope["type"] == "websocket" and scope["path"] == PREFIX + "realtime")
            or (scope["type"] == "http" and scope.get("method") == "POST" and scope["path"] == PREFIX + "tts"))


def precision_of(folder):
    for name in (folder.name, folder.parent.name, folder.parent.parent.name):
        for precision in PRECISIONS:
            if precision == name.lower() or re.search(r"[-_]" + precision + r"(?:[-_]|$)", name.lower()):
                return precision
    try:
        config = json.loads((folder / "config.json").read_text())
        bits = config.get("quantization", {}).get("bits")
        if bits in (4, 5, 6, 8):
            return f"{bits}bit"
        if config.get("torch_dtype") == "bfloat16":
            return "bf16"
    except (OSError, ValueError, AttributeError):
        pass
    return None


def complete(folder):
    return ((folder / "config.json").is_file() and (folder / "tokenizer.json").is_file()
            and any(folder.glob("*.safetensors")) and (folder / "audio_tokenizer/config.json").is_file()
            and any((folder / "audio_tokenizer").glob("*.safetensors")))


def inventory(cache_path=None):
    """Advertise the same pinned revision/precision layout used by TranslationModelStore."""
    cache = cache_path or os.environ.get("HF_HUB_CACHE")
    if not cache:
        return {}
    root = Path(cache) / "nativ-translation"
    found = {}
    for revision in sorted(root.glob("*/*"), reverse=True):
        repo = revision.parent.name.replace("--", "/", 1)
        if not MODEL.fullmatch(repo) or not re.fullmatch(r"[a-fA-F0-9]{40}", revision.name):
            continue
        if repo in found or revision.is_symlink() or revision.parent.is_symlink():
            continue
        folders = {}
        for folder in (revision, *(revision / p for p in PRECISIONS)):
            if folder.is_symlink() or not complete(folder):
                continue
            precision = precision_of(folder)
            if precision:
                folders[precision] = str(folder)
        if folders:
            folder = Path(next(iter(folders.values())))
            size = sum(f.stat().st_size for f in folder.rglob("*.safetensors") if f.is_file())
            found[repo] = dict(id=repo, revision=revision.name, path=str(folder), bytes=size,
                               capabilities=["translation", *("translation:" + p for p in folders)], precisions=folders)
    return found


def _local_auth(scope, headers):
    try:
        if not ipaddress.ip_address(scope["client"][0]).is_loopback:
            return False
    except (TypeError, KeyError, ValueError):
        return False
    given = headers.get("authorization", "").encode()
    return any(key and hmac.compare_digest(given, ("Bearer " + key).encode())
               for key in (os.getenv("MLX_VLM_SERVER_API_KEY"), os.getenv("NATIV_GENERATION_API_KEY")))


async def _reject(scope, receive, send, status, message):
    if scope["type"] == "websocket":
        return await send({"type": "websocket.close", "code": 1008 if status in (400, 403, 404) else 1013,
                           "reason": message[:120]})
    return await JSONResponse({"error": {"message": message}}, status)(scope, receive, send)


def _local_service(folder):
    """Only real inference takes the machine-wide lease, on the one speech worker."""
    from . import host_admission
    import nativ_speech_helper as speech

    if folder in _APPS:
        return _APPS[folder][0]

    class AdmittedSpeech(speech.SpeechResident):
        @contextlib.contextmanager
        def admitted(self):
            host = host_admission._MANAGER
            if host is None:
                raise GenerationError("compute_unavailable", "Translation admission is unavailable.", status=503)
            with host.idle_access():
                if self.engine is None:
                    # Other speech checkpoints share this one worker and are idle between calls.
                    for _, other in list(_APPS.values()):
                        if other is not self and other.engine is not None:
                            other.last_used = -float("inf")
                            other.unload_if_idle()
                    host_admission.unload_idle_host_models()
                    speech.set_allocator_limits(self.budget)
                try:
                    engine = super().ready()
                    host_admission.notify_translation(True, engine)
                    yield engine
                finally:
                    self.finish()

        def ready(self):
            with self.admitted() as engine:
                return engine

        def hears(self, clip):
            with self.admitted() as engine:
                return engine.hears(clip)

        def speak(self, *args):
            with self.admitted() as engine:
                yield from engine.speak(*args)

        def respond(self, *args, task=None):
            with self.admitted() as engine:
                yield from self.interpret(engine, *args, task=task)

    resident = AdmittedSpeech(folder)
    app = speech.create_app(resident, _WORKER, _SECRET)
    _APPS[folder] = (app, resident)
    return app


def conversation_worker(folder):
    """Translate and live app conversations share the same resident, lease and MLX thread."""
    _local_service(folder)
    return _WORKER, _APPS[folder][1]


def unload_idle(*, force=False):
    """Maintenance takes a nonblocking exclusive lease before touching the speech executor."""
    from . import host_admission
    host = host_admission._MANAGER
    if not host or not _APPS:
        return False
    def release():
        unloaded = False
        for _, resident in list(_APPS.values()):
            if resident.engine is None:
                continue
            if force:
                resident.last_used = -float("inf")
            resident.unload_if_idle()
            unloaded |= resident.engine is None
        host_admission.notify_translation(any(r.engine is not None for _, r in list(_APPS.values())))
        return unloaded
    try:
        with host.idle_access():
            return _WORKER.submit(release).result()
    except GenerationError:
        return False


async def _forward_ws(scope, receive, send, pair, headers):
    downstream = WebSocket(scope, receive, send)
    endpoint = pair["url"].rstrip("/") + scope["path"]
    async def reject_redirect(*_):
        raise OSError("The paired endpoint redirected its websocket.")
    trace = aiohttp.TraceConfig()
    trace.on_request_redirect.append(reject_redirect)
    async with aiohttp.ClientSession(trust_env=False, trace_configs=[trace]) as client:
        async with client.ws_connect(endpoint, headers=headers, max_msg_size=1 << 20,
                                     autoping=True, autoclose=True) as upstream:
            await downstream.accept()
            async def to_peer():
                while True:
                    message = await downstream.receive()
                    if message["type"] == "websocket.disconnect":
                        return
                    value = message.get("text")
                    if not isinstance(value, str) or len(value.encode()) > 1 << 20:
                        await downstream.close(code=1009)
                        return
                    await upstream.send_str(value)
            async def from_peer():
                async for message in upstream:
                    if message.type != aiohttp.WSMsgType.TEXT:
                        break
                    await downstream.send_text(message.data)
                await downstream.close(code=1000)
            tasks = [asyncio.create_task(to_peer()), asyncio.create_task(from_peer())]
            try:
                done, _ = await asyncio.wait(tasks, return_when=asyncio.FIRST_COMPLETED)
                for task in done:
                    task.result()
            finally:
                for task in tasks:
                    task.cancel()
                await asyncio.gather(*tasks, return_exceptions=True)


async def _forward_http(scope, receive, send, pair, headers):
    request = Request(scope, receive)
    raw = bytearray()
    async for chunk in request.stream():
        if len(raw) + len(chunk) > 160 * 1024:
            return await _reject(scope, receive, send, 413, "Translation text is too large.")
        raw.extend(chunk)
    headers["content-type"] = "application/json"
    async def stream():
        async with httpx.AsyncClient(trust_env=False, follow_redirects=False, timeout=httpx.Timeout(600, connect=5)) as client:
            async with client.stream("POST", pair["url"].rstrip("/") + scope["path"], headers=headers, content=bytes(raw)) as response:
                await send({"type": "http.response.start", "status": response.status_code, "headers": [
                    (b"content-type", response.headers.get("content-type", "application/json").encode())]})
                async for chunk in response.aiter_bytes():
                    await send({"type": "http.response.body", "body": chunk, "more_body": True})
                await send({"type": "http.response.body", "body": b""})
    import nativ_routing
    await nativ_routing.until_disconnect(request, asyncio.create_task(stream()))


async def dispatch(network, scope, receive, send, *, incoming=False):
    import nativ_routing
    from nativ_cluster_plan import ClusterError
    headers = Headers(scope=scope)
    if "origin" in headers or scope.get("query_string") or (not incoming and not _local_auth(scope, headers)):
        return await _reject(scope, receive, send, 403, "Translation is not authorized.")
    model = headers.get("x-amsi-model", "")
    precision = headers.get("x-amsi-precision", "auto")
    if not MODEL.fullmatch(model) or ".." in model or precision not in (*PRECISIONS, "auto"):
        return await _reject(scope, receive, send, 400, "Invalid translation model or precision.")
    sent_response = False
    async def forward_send(message):
        nonlocal sent_response
        if message["type"] in ("websocket.accept", "http.response.start"):
            sent_response = True
        await send(message)

    try:
        mode = {"mode": "local"} if incoming else await asyncio.to_thread(nativ_routing.choose, network, model, scope["path"], 0)
        if mode["mode"] == "peer":
            pair = network.connected.get(mode["device"])
            if not pair:
                return await _reject(scope, receive, send, 409, "Translation peer disconnected.")
            outbound = {"authorization": "Bearer " + pair["key"], "x-amsi-model": model, "x-amsi-precision": precision}
            if scope["type"] == "websocket":
                return await _forward_ws(scope, receive, forward_send, pair, outbound)
            return await _forward_http(scope, receive, forward_send, pair, outbound)
        known = network.models.get(model)
        record = known if known and "translation" in known.get("capabilities", []) else None
        if not incoming and not record:
            record = (await asyncio.to_thread(inventory)).get(model) or known
        if not record:
            return await _reject(scope, receive, send, 404, "The selected translation model is unavailable on this Mac.")
        precisions = record.get("precisions", {})
        selected = next((precisions[p] for p in PRECISIONS if p in precisions), None) if precision == "auto" else precisions.get(precision)
        folder = Path(selected or record["path"])
        if (not complete(folder) or (precision != "auto" and precision_of(folder) != precision)):
            return await _reject(scope, receive, send, 404, "The selected translation precision is unavailable on this Mac.")
        path = "/v1/realtime" if scope["type"] == "websocket" else "/tts"
        local = dict(scope, path=path, raw_path=path.encode(), amsi_translation_route="peer" if incoming else "local", headers=[
            (b"authorization", ("Bearer " + _SECRET).encode()), (b"content-type", b"application/json")])
        return await _local_service(folder)(local, receive, send)
    except ClusterError as error:
        return await _reject(scope, receive, send, error.status, error.message)
    except (OSError, TimeoutError, WebSocketDisconnect, aiohttp.ClientError, httpx.TransportError):
        if sent_response:
            if scope["type"] == "websocket":
                with contextlib.suppress(RuntimeError, OSError):
                    await send({"type": "websocket.close", "code": 1011})
                return
            raise
        return await _reject(scope, receive, send, 503, "The translation peer disconnected.")
