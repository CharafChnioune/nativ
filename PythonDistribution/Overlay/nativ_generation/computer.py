"""Private voice-command input on Amsi's single, memory-admitted audio worker.

The public realtime endpoint emits append-only deltas. Earlybird may revise any
word, so command partials always replace the complete hypothesis.
"""
from __future__ import annotations

import asyncio
import contextlib
import contextvars
import hmac
import ipaddress
import json
import queue
import time
from pathlib import Path

from .contracts import GenerationError
from .inference import file_digest

MODELS = json.loads(Path(__file__).with_name("command_models.json").read_text())
EARLYBIRD = "sahilmahendrakar/Earlybird-29M"
UNIFIED = "mlx-community/nemotron-labs-unified-asr-0.6b-8bit"
MAX_BYTES = 30 * 16000 * 2
SPEECH_PATH = "/v1/amsi/computer/speech"
PEER_HEADER = "x-amsi-computer-peer"
_loading = contextvars.ContextVar("command_checkpoint", default=None)


def authorized(network, client):
    return bool(network.session and client.client and not client.scope.get("amsi_peer")
                and ipaddress.ip_address(client.client.host).is_loopback
                and "origin" not in client.headers
                and hmac.compare_digest(client.headers.get("x-amsi-control", "").encode(), network.session.encode()))


def snapshot(repo):
    from huggingface_hub import snapshot_download
    spec = MODELS[repo]
    files = spec["sha256"]
    options = dict(repo_id=repo, revision=spec["revision"], token=False, allow_patterns=list(files))
    try:
        folder = Path(snapshot_download(local_files_only=True, **options))
        if not all((folder / f).is_file() for f in files):
            raise FileNotFoundError()
    except (OSError, ValueError):
        folder = Path(snapshot_download(**options))
    return _verified_folder(folder, files)


def _verified_folder(folder, files):
    for name, expected in files.items():
        path = folder / name
        if file_digest(path) != expected:
            raise ValueError(f"Invalid command model file: {name}")
    return str(folder)


def installed_transcriber(repo):
    """The Hub's generic audio allowlist requires a chat template that Cohere STT never reads."""
    path = Path(repo)
    if path.is_absolute():
        # A paired Mac passes a local alias. Verify the exact selected snapshot, even
        # if the Hub's current main revision points at another installed version.
        folder = path.resolve()
        if (folder.parent.name != "snapshots"
                or not folder.parent.parent.name.startswith("models--mlx-community--cohere-transcribe-")):
            return None
        name = folder.parent.parent.name.removeprefix("models--").replace("--", "/", 1)
        spec = MODELS.get(name)
        if spec and folder.name == spec["revision"]:
            return _verified_folder(folder, spec["sha256"])
        return None
    spec = MODELS.get(repo)
    if not spec or not repo.startswith("mlx-community/cohere-transcribe-"):
        return None
    from huggingface_hub import snapshot_download
    try:
        # Follow the same cached main revision as the user's selection, never an older pin.
        folder = Path(snapshot_download(repo_id=repo, local_files_only=True, token=False,
                                        allow_patterns=list(spec["sha256"])))
    except (OSError, ValueError):
        return None
    if folder.name != spec["revision"]:
        return None
    return _verified_folder(folder, spec["sha256"])


class CommandInput(queue.Queue):
    sample_count = MAX_BYTES // 2

    def __init__(self, repo):
        super().__init__(maxsize=100)
        self.repo = repo
        self.received = 0
        self.finished = False

    def account(self, chunk):
        if self.finished or (chunk is not None and (not chunk or len(chunk) % 2 or len(chunk) > 65536)):
            raise ValueError("Invalid voice frame")
        self.received += len(chunk or b"")
        if self.received > MAX_BYTES:
            raise ValueError("Command exceeds 30 seconds")
        self.finished = chunk is None

    def append(self, chunk):
        self.account(chunk)
        self.put_nowait(chunk)


class Prefix:
    """OpenDive final preset, only ever used to prepare a cancellable local draft."""

    def __init__(self):
        self.previous = []
        self.age = []

    def update(self, words):
        common = 0
        for before, (word, _) in zip(self.previous, words):
            if word != before:
                break
            common += 1
        self.previous = [word for word, _ in words]
        self.age = [age + 1 for age in self.age[:common]] + [1] * (len(words) - common)
        stable = []
        for i, (word, probability) in enumerate(words[:-1]):
            if probability < 0.9 and self.age[i] < 4:
                break
            stable.append(word)
        return " ".join(stable)


def run_command(request, get_cached_model):
    import numpy as np
    incoming = request.payload
    repo = incoming.repo
    token = _loading.set((request.model_name, repo))
    try:
        model, _, _ = get_cached_model(request.model_name, model_kind="audio_stt")
    finally:
        _loading.reset(token)
    request.check_cancelled()
    early = model.stream(guess=0) if repo == EARLYBIRD else None
    live = model.create_streaming_session(language="nl", transcription_delay_ms=320) if repo == UNIFIED else None
    try:
        request.mark_ready()
        request.emit_data({"type": "ready"})
        prefix = Prefix()
        audio = bytearray()
        last = ""
        deadline = time.monotonic() + 60
        while not request.cancel_event.is_set():
            if time.monotonic() > deadline:
                raise ValueError("Command timed out")
            try:
                raw = incoming.get(timeout=0.1)
            except queue.Empty:
                continue
            if raw is None:
                request.check_cancelled()
                if len(audio) < 7680:
                    raise ValueError("No complete speech")
                if early:
                    text = early.finish().text
                else:
                    # Unified's full-utterance pass uses the same resident weights.
                    if live:
                        live.cancel()
                        live = None
                    import mlx.core as mx
                    samples = mx.array(np.frombuffer(audio, dtype="<i2").astype(np.float32) / 32768)
                    kwargs = {} if repo == UNIFIED else {"transcript_mode": "verbatim"}
                    text = model.generate(samples, language="nl", **kwargs).text
                request.check_cancelled()
                request.emit_data({"type": "final", "text": text.strip(), "stable": ""})
                return
            audio.extend(raw)
            samples = np.frombuffer(raw, dtype="<i2").astype(np.float32) / 32768
            if early:
                for update in early.feed(samples):
                    request.emit_data({"type": "partial", "text": update.text, "stable": prefix.update(update.words)})
            elif live:
                live.feed(samples)
                delta = "".join(live.step(max_decode_tokens=16))
                if delta:
                    last += delta
                    request.emit_data({"type": "partial", "text": last, "stable": ""})
    finally:
        if live:
            live.cancel()


def install(base):
    # Register before host_admission wraps run_request so every call keeps its
    # STT cache pin, compute lease and pressure guard until the worker returns.
    import importlib
    realtime = importlib.import_module("mlx_vlm.server.audio_realtime")
    app = importlib.import_module("mlx_vlm.server.app")
    original_run = realtime.run_request
    original_load = getattr(base, "load_audio_model", app.load_audio_model)

    def run(request, get_cached_model):
        if isinstance(request.payload, CommandInput):
            return run_command(request, get_cached_model)
        return original_run(request, get_cached_model)

    def load(path):
        loading = _loading.get()
        if loading and str(path) == loading[0]:
            if loading[1] == EARLYBIRD:
                from nativ_earlybird import Earlybird
                return Earlybird.from_pretrained(path)
            from mlx_audio.stt import load as load_stt
            return load_stt(path)
        installed = installed_transcriber(path)
        if installed:
            from mlx_audio.stt import load as load_stt
            return load_stt(installed)
        return original_load(path)

    realtime.run_request = run
    base.load_audio_model = load


@contextlib.asynccontextmanager
async def _connect(pair, repo):
    import aiohttp

    async def reject_redirect(*args):
        raise ConnectionError("The paired endpoint redirected its websocket")

    # Construct the request from the approved device and model only. The
    # loopback controller's credentials and other headers stay on this Mac.
    trace = aiohttp.TraceConfig()
    trace.on_request_redirect.append(reject_redirect)
    async with aiohttp.ClientSession(trust_env=False, trace_configs=[trace],
                                     timeout=aiohttp.ClientTimeout(total=10, connect=5)) as client:
        async with client.ws_connect(pair["url"] + SPEECH_PATH, params={"model": repo},
                                     headers={"authorization": "Bearer " + pair["key"]},
                                     max_msg_size=128 * 1024, heartbeat=20) as upstream:
            yield upstream


async def speech(network, scope, receive, send, *, from_gateway=False):
    from starlette.websockets import WebSocket, WebSocketDisconnect
    ws = WebSocket(scope, receive, send)
    repo = ws.query_params.get("model")
    targets = ws.headers.getlist(PEER_HEADER)
    if ("origin" in ws.headers or repo not in MODELS or ws.query_params.multi_items() != [("model", repo)]
            or len(targets) > 1):
        return await ws.close(code=1008)
    if from_gateway:
        # Network.gateway verified the Tailscale source and the pair credential.
        # A gateway invocation can only run here, never relay to a third Mac.
        identity = scope.get("amsi_peer")
        if not identity or targets or "x-amsi-control" in ws.headers:
            return await ws.close(code=1008)
    elif not authorized(network, ws):
        return await ws.close(code=1008)
    else:
        if getattr(network, "preferred", None):
            target = network.target
            targets = [] if target == "local" else [target]
        identity = targets[0] if targets else None
    pair = network.speech_pair(identity) if identity is not None else None
    if identity is not None and not pair:
        return await ws.close(code=1008)
    if pair:
        pair = {"key": pair["key"], "url": pair["url"]}

    def check_pair():
        if not from_gateway and getattr(network, "preferred", None) and network.target != (identity or "local"):
            raise ConnectionError("Speech destination changed")
        # Periodic catalog refresh replaces the dict even for a healthy pair.
        if pair:
            current = network.speech_pair(identity)
            if not current or current["key"] != pair["key"] or current["url"] != pair["url"]:
                raise ConnectionError("Speech peer disconnected")

    await ws.accept()
    handle = None
    incoming = CommandInput(repo)
    ready = False
    upstream = None

    async def read():
        while True:
            message = await ws.receive()
            if message["type"] == "websocket.disconnect" or message.get("text") == "cancel":
                return
            check_pair()
            if not ready:
                raise ValueError("Audio before readiness")
            chunk = None if message.get("text") == "finish" else message.get("bytes") or b""
            if upstream is not None:
                incoming.account(chunk)
                if chunk is None:
                    await upstream.send_str("finish")
                else:
                    await upstream.send_bytes(chunk)
                continue
            # Cold kernel compilation can briefly stall the worker. Backpressure
            # must never drop the beginning or end of an utterance.
            deadline = time.monotonic() + 2
            while incoming.full():
                if time.monotonic() > deadline:
                    raise queue.Full()
                await asyncio.sleep(.01)
            incoming.append(chunk)

    async def relay():
        nonlocal upstream, ready
        import aiohttp

        check_pair()
        async with _connect(pair, repo) as upstream:
            async for message in upstream:
                check_pair()
                if message.type != aiohttp.WSMsgType.TEXT:
                    raise ValueError("Invalid peer response")
                event = json.loads(message.data)
                kind = event["type"]
                if kind == "error" and event.get("code") == "memory":
                    # Never display arbitrary peer text in a trusted app message.
                    await asyncio.wait_for(ws.send_json({"type": "error", "code": "memory"}), 5)
                    return
                if kind == "ready" and not ready:
                    ready = True
                    payload = {"type": "ready"}
                elif ready and (kind == "partial" or (kind == "final" and incoming.finished)):
                    if not isinstance(event["text"], str) or not isinstance(event.get("stable", ""), str):
                        raise ValueError("Invalid peer transcript")
                    payload = {"type": kind, "text": event["text"],
                               "stable": event.get("stable", "") if kind == "partial" else ""}
                else:
                    raise ConnectionError("Speech peer unavailable")
                await asyncio.wait_for(ws.send_json(payload), 5)
                if kind == "final":
                    return
            raise ConnectionError("Speech peer disconnected")

    async def write():
        nonlocal ready, handle
        from mlx_vlm.server.audio import _get_audio_queue

        path = await asyncio.to_thread(snapshot, repo)
        check_pair()
        handle = _get_audio_queue().submit(kind="stt_realtime", model_name=path, payload=incoming)
        while not handle.cancel_event.is_set():
            check_pair()
            try:
                item = handle.result_queue.get_nowait()
            except queue.Empty:
                await asyncio.sleep(.01)
                continue
            if item.kind == "done":
                return
            if item.kind == "error":
                raise item.error
            if item.payload["type"] == "ready":
                ready = True
            await asyncio.wait_for(ws.send_json(item.payload), 5)

    writer = asyncio.create_task(relay() if targets else write())
    tasks = [asyncio.create_task(read()), writer]
    if targets:
        network.calls[writer] = identity
    try:
        async with asyncio.timeout(1800):
            while True:
                done, _ = await asyncio.wait(tasks, timeout=.5 if pair else None, return_when=asyncio.FIRST_COMPLETED)
                if done:
                    break
                check_pair()
        for task in done:
            if task.cancelled():
                raise ConnectionError("Speech peer disconnected")
            task.result()
    except WebSocketDisconnect:
        pass
    except Exception as error:
        import logging
        logging.getLogger(__name__).warning("Computer speech request failed (%s)", type(error).__name__)
        message = ("The selected Mac could not process speech. Reconnect and retry." if targets
                   else "Speech buffer exceeded. Please repeat the command." if isinstance(error, queue.Full)
                   else "Unable to process speech. Check the download, free memory and microphone, then retry.")
        try:
            payload = {"type": "error", "message": message}
            if isinstance(error, GenerationError) and error.code in {
                    "insufficient_memory", "system_memory_pressure", "system_swap_growth"}:
                payload = {"type": "error", "code": "memory"}
            await asyncio.wait_for(ws.send_json(payload), 5)
        except (RuntimeError, WebSocketDisconnect, OSError):
            pass
    finally:
        if targets:
            network.calls.pop(writer, None)
        for task in tasks:
            task.cancel()
        await asyncio.gather(*tasks, return_exceptions=True)
        if handle:
            handle.cancel()
        try:
            await ws.close()
        except (RuntimeError, WebSocketDisconnect, OSError):
            pass
