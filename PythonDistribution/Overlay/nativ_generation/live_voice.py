"""Private transport for signed app voice requests. Each session executes entirely on one Mac."""
from __future__ import annotations

import asyncio
import contextlib
import functools
import io
import json
from pathlib import Path
import re
import subprocess
import wave

import httpx
from starlette.requests import Request
from starlette.responses import JSONResponse, StreamingResponse

from . import computer, peer_translation
from .contracts import GenerationError

PREFIX = "/v1/amsi/voice/"
OMNI = "LiquidAI/LFM3-Omni-2B"
VARIANT = "abliter8-ai/lfm3-2b-omni-abliter8-mlx"
PHONON = "gradium/phonon-40m-nl"
VOICES = (PHONON, "gradium/phonon-40m-en")
PCM = dict(format="pcm_s16le", sample_rate=24000, channels=1)
AUDIO_HEADERS = {"x-amsi-audio-format": PCM["format"], "x-amsi-sample-rate": "24000", "x-amsi-channels": "1"}
CLIENT = "x-amsi-live-client"
# These maps are private to the server event loop. An app has at most one live conversation.
_sessions = {}
_routes = {}


def invalid(message, status=400, code="invalid_voice_request"):
    return GenerationError(code, message, status=status)


def failure(error):
    return JSONResponse(dict(ok=False, error=error.message, code=error.code), error.status)


@functools.lru_cache(maxsize=1)
def hardware():
    # Report the executing machine, never infer a Pro from its editable name or the chosen destination.
    try:
        raw = subprocess.check_output(["/usr/sbin/system_profiler", "SPHardwareDataType", "-json"],
                                      timeout=5, stderr=subprocess.DEVNULL, env={"LC_ALL": "C", "PATH": "/usr/bin:/bin"})
        info = json.loads(raw)["SPHardwareDataType"][0]
        return info["machine_name"], info["machine_model"]
    except (OSError, ValueError, LookupError, TypeError, subprocess.SubprocessError):
        return "Unknown", ""


def installed(network, repo):
    """Only allow named installed checkpoints. No paths, downloads or model-provided code."""
    if repo not in (OMNI, VARIANT, *VOICES):
        raise invalid("Choose an advertised voice model.")
    record = peer_translation.inventory().get(repo) if repo == VARIANT else None
    record = record or network.models.get(repo)
    folder = Path(record["path"]) if record else None
    if not folder:
        from huggingface_hub import snapshot_download
        try:
            # The cache can deliberately omit alternate formats and remote Python modules.
            folder = Path(snapshot_download(repo, local_files_only=True, token=False,
                                            allow_patterns=["config.json", "model.safetensors"]))
        except (ValueError, OSError):
            pass
    if not folder or not (folder / "config.json").is_file() or not any(folder.glob("*.safetensors")):
        raise invalid("Install the selected model on the compute Mac.", 409, "model_unavailable")
    if repo in (OMNI, VARIANT) and not peer_translation.complete(folder):
        raise invalid("The selected Omni model needs its audio tokenizer.", 409, "model_unavailable")
    return folder


def pcm(chunk):
    """mlx-audio emits one self-contained WAV per inference chunk. Remove every RIFF header."""
    try:
        with wave.open(io.BytesIO(chunk)) as source:
            if (source.getframerate(), source.getnchannels(), source.getsampwidth()) != (24000, 1, 2):
                raise ValueError()
            samples = source.readframes(source.getnframes())
            if len(samples) != source.getnframes() * 2:
                raise ValueError()
            return samples
    except (EOFError, wave.Error, ValueError) as error:
        raise invalid("Unexpected Phonon audio format.", 502, "voice_format") from error


async def phonon(network, model, text):
    import nativ_routing
    if model not in VOICES or not isinstance(text, str) or not text.strip() or len(text) > 4000:
        raise invalid("Use an installed Phonon voice and 1 to 4000 characters.")
    folder = await asyncio.to_thread(installed, network, model)
    name = nativ_routing.local_model_argument(model, {"path": str(folder)}, "/v1/audio/speech")
    body = json.dumps(dict(model=name, input=text, stream=True, response_format="wav", streaming_interval=0.16)).encode()
    # Invoke the existing audio queue with normal host admission. No second placement decision.
    path = "/v1/audio/speech"
    scope = dict(type="http", asgi={"version": "3.0"}, http_version="1.1", method="POST", scheme="http",
                 server=("127.0.0.1", 0), client=("127.0.0.1", 0), path=path, raw_path=path.encode(),
                 query_string=b"", headers=[(b"content-type", b"application/json")], amsi_voice_local=True)
    nativ_routing.local_auth(scope)
    events = asyncio.Queue(2)
    sent = False

    async def receive():
        nonlocal sent
        if not sent:
            sent = True
            return dict(type="http.request", body=body, more_body=False)
        await asyncio.Future()

    async def invoke():
        try:
            await network.app(scope, receive, events.put)
        except Exception:
            await events.put({"type": "failed"})
        else:
            await events.put(None)

    task = asyncio.create_task(invoke())
    try:
        start = await events.get()
        if not start or start.get("status") != 200:
            status = (start or {}).get("status", 502)
            raise invalid("Phonon could not start on this Mac.", status, "voice_unavailable")
        while (item := await events.get()) is not None:
            if item["type"] != "http.response.body":
                raise invalid("Speech generation was interrupted.", 502, "voice_interrupted")
            if item.get("body") and (samples := pcm(item["body"])):
                yield samples
            if not item.get("more_body"):
                break
    finally:
        task.cancel()
        await asyncio.gather(task, return_exceptions=True)


async def speak(network, body, request, send, headers):
    if (set(body) - {"text", "input", "model", "stream", "response_format", "require_macbook_pro", "allow_local_fallback"}
            or body.get("stream") is not True or body.get("response_format", "pcm") not in ("pcm", "pcm_s16le")
            or ("text" in body and "input" in body)):
        raise invalid("Use stream=true with text or input. Output is pcm_s16le at 24000 Hz, mono.")
    async with contextlib.aclosing(phonon(network, body.get("model", PHONON), body.get("text", body.get("input")))) as audio:
        first = await anext(audio, None)
        if not first:
            raise invalid("Phonon returned no audio.", 502, "empty_voice")

        async def chunks():
            yield first
            async for chunk in audio:
                yield chunk

        response = StreamingResponse(chunks(), media_type="audio/pcm", headers={**headers, **AUDIO_HEADERS})
        await response(request.scope, request.receive, send)


async def remote(network, request, send, client, target, pair, body):
    """Relay only this app's voice operation, using the existing authenticated peer channel."""
    headers = {"authorization": "Bearer " + pair["key"], CLIENT: client, "content-type": "application/json"}
    started = False
    task = asyncio.current_task()
    network.calls[task] = target
    try:
        async with httpx.AsyncClient(trust_env=False, follow_redirects=False, timeout=httpx.Timeout(120, connect=5)) as http:
            async with http.stream("POST", pair["url"] + request.scope["path"], headers=headers, json=body) as reply:
                allowed = {"content-type", "x-amsi-hardware", "x-amsi-route", *AUDIO_HEADERS}
                out = {k: v for k, v in reply.headers.items() if k in allowed}
                started = True
                await StreamingResponse(reply.aiter_bytes(), status_code=reply.status_code, headers=out)(
                    request.scope, request.receive, send)
    except httpx.HTTPError as error:
        if started:
            raise
        raise invalid("The compute Mac disconnected.", 503, "peer_unavailable") from error
    finally:
        network.calls.pop(task, None)


def destination(network, body):
    if network.starting:
        raise invalid("Checking the preferred Mac.", 503, "peer_starting")
    target = network.target
    if network.enabled and target not in ("local", "auto", "split"):
        if not (pair := network.active_pair(target)):
            raise invalid("The selected Mac disconnected.", 503, "peer_unavailable")
        return target, pair
    if network.preferred and body.get("allow_local_fallback") is False:
        raise invalid("Local fallback is disabled.", 409, "fallback_disabled")
    return None, None


async def dispatch(network, scope, receive, send, *, incoming=False):
    started = False

    async def tracked_send(message):
        nonlocal started
        if message["type"] == "http.response.start":
            started = True
        await send(message)

    request = Request(scope, receive)
    operation = scope["path"][len(PREFIX):]
    client = request.headers.get(CLIENT, "")
    if (request.method != "POST" or operation not in {"speak", "realtime", "events"} or request.url.query
            or not re.fullmatch(r"[a-fA-F0-9-]{36}", client) or "origin" in request.headers
            or (not incoming and not computer.authorized(network, request))
            or (incoming and not scope.get("amsi_peer"))):
        return await JSONResponse({"ok": False}, 403)(scope, receive, send)
    owner = (network, scope.get("amsi_peer"), client)
    limit = 262144 if operation == "events" else 65536
    try:
        raw = bytearray()
        async for part in request.stream():
            if len(raw) + len(part) > limit:
                raise invalid("Voice request too large.", 413)
            raw.extend(part)
        try:
            body = json.loads(raw)
        except (ValueError, RecursionError):
            raise invalid("Send a JSON object.") from None
        if not isinstance(body, dict) or any(type(body.get(k, True)) is not bool for k in ("allow_local_fallback", "require_macbook_pro")):
            raise invalid("Invalid voice settings.")
        if operation == "events":
            if (binding := _routes.get(owner)):
                target, url, key = binding
                pair = network.active_pair(target)
                if not pair or (pair["url"], pair["key"]) != (url, key):
                    raise invalid("Open a new conversation after reconnecting.", 409, "route_changed")
                return await remote(network, request, tracked_send, client, target, pair, body)
            session = _sessions.get(owner)
            if not session or session.id != body.get("session_id"):
                raise invalid("No matching live session.", 404, "session_not_found")
            await session.event(body)
            return await JSONResponse({"ok": True})(scope, receive, send)
        if operation == "realtime" and (owner in _routes or owner in _sessions):
            raise invalid("Close the current conversation first.", 409, "session_active")
        if not incoming:
            target, pair = destination(network, body)
            if pair:
                if operation == "realtime":
                    _routes[owner] = (target, pair["url"], pair["key"])
                try:
                    return await remote(network, request, tracked_send, client, target, pair, body)
                finally:
                    if operation == "realtime":
                        _routes.pop(owner, None)
        machine, identifier = await asyncio.to_thread(hardware)
        pro = machine == "MacBook Pro"
        if body.get("require_macbook_pro") and not pro:
            raise invalid("This session requires a MacBook Pro.", 409, "macbook_pro_required")
        route = "peer" if incoming else "local"
        headers = {"x-amsi-route": route, "x-amsi-hardware": identifier, "cache-control": "no-store"}
        if operation == "speak":
            return await speak(network, body, request, tracked_send, headers)
        from .live_session import Conversation
        host = dict(route=route, hardware=machine, identifier=identifier, is_macbook_pro=pro,
                    name=network.me.get("name", machine), device_id=network.me.get("id"))
        session = Conversation(network, body, host)
        await session.prepare()
        if owner in _sessions or owner in _routes:
            raise invalid("Close the current conversation first.", 409, "session_active")
        _sessions[owner] = session
        try:
            response = StreamingResponse(session.stream(), media_type="application/x-ndjson", headers=headers)
            await response(scope, receive, tracked_send)
        finally:
            _sessions.pop(owner, None)
            await session.close()
    except GenerationError as error:
        if started:
            raise
        return await failure(error)(scope, receive, send)
