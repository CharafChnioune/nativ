"""Route one inference invocation, keeping its streaming response on the selected Mac."""
from __future__ import annotations

import asyncio
import contextlib
import hashlib
import hmac
import ipaddress
import json
import os
import re
import tempfile
import threading
from pathlib import Path
from urllib.parse import urlsplit

import httpx
from starlette.requests import Request
from starlette.responses import JSONResponse

import nativ_peers
from nativ_cluster_plan import ClusterError
from nativ_generation.contracts import GenerationError

CHAT = {"/v1/chat/completions", "/v1/responses", "/v1/messages", "/v1/responses/compact",
        "/v1/messages/count_tokens", "/v1/responses/input_tokens"}
INFERENCE = CHAT | {"/v1/embeddings", "/v1/rerank", "/v1/images/generations", "/v1/images/edits",
                    "/v1/audio/speech", "/v1/audio/transcriptions", "/v1/audio/translations",
                    "/v1/audio/diarizations", "/v1/audio/speaker_embeddings", "/v1/decisions"}
PASSTHROUGH = {b"content-type", b"accept", b"anthropic-version", b"anthropic-beta"}
MODEL_FIELD = re.compile(br'(?i)Content-Disposition: form-data; name="model"\r\n\r\n([^\r\n]+)\r\n')
MAX_BODY = 128 * 1024**2


_AUDIO_ALIAS_DIR = None
_AUDIO_ALIAS_LOCK = threading.Lock()
DIARIZATION_FIELD = re.compile(br'(?i)Content-Disposition: form-data; name="diarization_model"\r\n\r\n([^\r\n]+)\r\n')


def local_model_argument(repo, record, route):
    """mlx-audio identifies some supported families by the last path component."""
    path = Path(record["path"])
    if not route.startswith("/v1/audio/"):
        return str(path)
    if path.parent.name == "snapshots" and path.parent.parent.name.startswith("models--"):
        name = path.parent.parent.name.split("--", 2)[-1]
    elif repo.startswith("external/"):
        name = path.name
    else:
        name = repo.split("/")[-1]
    if path.name == name:
        return str(path)
    if not name or name in (".", "..") or "/" in name:
        raise ValueError("Invalid catalog model name")
    global _AUDIO_ALIAS_DIR
    with _AUDIO_ALIAS_LOCK:
        if _AUDIO_ALIAS_DIR is None:
            _AUDIO_ALIAS_DIR = tempfile.TemporaryDirectory(prefix="amsi-audio-")
        try:
            target = path.resolve(strict=True)
            identity = hashlib.sha256(os.fsencode(target)).hexdigest()
            parent = Path(_AUDIO_ALIAS_DIR.name) / identity
            parent.mkdir(exist_ok=True)
            alias = parent / name
            if not alias.is_symlink():
                alias.symlink_to(target, target_is_directory=True)
        except OSError as error:
            raise ClusterError("model_unavailable", "The installed audio checkpoint is unavailable.", status=503) from error
        return str(alias)


def local_auth(scope):
    headers = [(k, v) for k, v in scope["headers"] if k.lower() not in
               {b"authorization", b"x-api-key", b"cookie", b"x-amsi-control"}]
    key = os.getenv("MLX_VLM_SERVER_API_KEY")
    if key:
        headers.append((b"authorization", ("Bearer " + key).encode()))
    scope["headers"] = headers


async def read_body(request):
    buffer = bytearray()
    async for chunk in request.stream():
        if len(buffer) + len(chunk) > MAX_BODY:
            raise ClusterError("request_too_large", "This transfer exceeds the 128 MiB limit.", status=413)
        buffer.extend(chunk)
    return bytes(buffer)


class Invocation:
    def __init__(self, raw, content_type):
        self.raw, self.field, self.data = raw, None, {}
        if content_type.lower().startswith("multipart/form-data"):
            fields = list(MODEL_FIELD.finditer(raw))
            if len(fields) == 1:
                self.field = fields[0]
                self.data = {"model": self.field[1].decode()}
        else:
            self.data = json.loads(raw)
        if not isinstance(self.data, dict) or not isinstance(self.data.get("model"), str):
            raise ValueError("A model is required for routing")
        self.model = self.data["model"]

    def with_model(self, model):
        if model == self.model:
            return self.raw
        if self.field:
            return self.raw[:self.field.start(1)] + model.encode() + self.raw[self.field.end(1):]
        return json.dumps(dict(self.data, model=model)).encode()

    def context(self):
        # The child enforces this context ceiling for the entire prefill and decode.
        from mlx_vlm.server.generation import get_configured_context_limit
        configured = get_configured_context_limit()
        if self.data.get("nativ_max_output") is True:
            from nativ_generation.automatic_output import caller_limit
            caller = caller_limit(self.data.get("nativ_context_limit"))
            if caller:
                return min(configured, caller) if configured else caller
        if configured and configured > 0:
            return configured
        output = self.data.get("max_completion_tokens") or self.data.get("max_output_tokens") or self.data.get("max_tokens")
        return max(4096, (output if type(output) is int else 2048) + len(self.raw) // 2)


async def replay(app, request, send, raw):
    delivered = False
    async def receive():
        nonlocal delivered
        if delivered:
            return await request.receive()
        delivered = True
        return {"type": "http.request", "body": raw, "more_body": False}
    scope = request.scope
    scope["headers"] = [(k, v) for k, v in scope["headers"] if k.lower() != b"content-length"]
    scope["headers"].append((b"content-length", str(len(raw)).encode()))
    return await app(scope, receive, send)


def allowed_media(value):
    """Only inline media may cross devices. Paths and network fetches belong to the origin."""
    if isinstance(value, list):
        return all(allowed_media(item) for item in value)
    if not isinstance(value, dict):
        return True
    for name, item in value.items():
        if name in {"adapter_path", "adapter", "trust_remote_code", "file_id", "file_path", "model_path",
                    "draft_model", "ref_audio_path", "output_path", "output_dir", "prompt_expansion_model",
                    "prompt_cache_file", "tools_server"}:
            return False
        # A picture comes back in the answer: "path" would write it on this Mac and tell where.
        if name == "response_format" and item == "path":
            return False
        if name in {"url", "image_url", "audio_url", "video_url", "file_url", "image", "ref_audio", "audio", "video"}:
            # One of them or a list of them: each must come inside the request.
            if any(isinstance(text, str) and not text.startswith("data:") for text in (item if isinstance(item, list) else [item])):
                return False
        if not allowed_media(item):
            return False
    return True


async def incoming(network, request, send):
    try:
        call = Invocation(await read_body(request), request.headers.get("content-type", ""))
        model = network.models.get(call.model)
        if not model or not Path(model["path"]).is_dir():
            raise ClusterError("model_unavailable", "This model is no longer available on the selected Mac.")
        if request.scope["query_string"] or not allowed_media(call.data):
            raise ValueError()
        local_name = local_model_argument(call.model, model, request.scope["path"])
        private_names = {local_name: call.model, model["path"]: call.model}
        body = call.with_model(local_name)
        if call.field:
            async with Request(request.scope, receive=single_body(call.raw)).form() as form:
                if form.getlist("model") != [call.model]:
                    raise ValueError()
                if any(k.endswith(("_model", "_path")) and v not in network.models for k, v in form.multi_items()):
                    raise ValueError()
                if "diarization_model" in form:
                    secondary = form.get("diarization_model")
                    if not isinstance(secondary, str) or form.getlist("diarization_model") != [secondary]:
                        raise ValueError()
                    record = network.models.get(secondary)
                    if not record or not Path(record["path"]).is_dir():
                        raise ClusterError("model_unavailable", "The requested diarization model is unavailable on this Mac.")
                    spans = list(DIARIZATION_FIELD.finditer(body))
                    if len(spans) != 1 or spans[0][1].decode() != secondary:
                        raise ValueError()
                    argument = local_model_argument(secondary, record, request.scope["path"])
                    private_names.update({argument: secondary, record["path"]: secondary})
                    start, end = spans[0].span(1)
                    body = body[:start] + argument.encode() + body[end:]
        local_auth(request.scope)
        textual = False
        async def public_response(message):
            nonlocal textual
            if message["type"] == "http.response.start":
                mime = next((v.split(b";", 1)[0].strip().lower() for k, v in message["headers"]
                             if k.lower() == b"content-type"), b"")
                textual = mime.startswith(b"text/") or mime == b"application/json" or mime.endswith(b"+json")
                message["headers"] = [(k, v) for k, v in message["headers"] if k.lower() not in
                                      {b"content-length", b"set-cookie", b"server", b"location"}]
            elif textual and message["type"] == "http.response.body" and message.get("body"):
                for private, public in private_names.items():
                    message["body"] = message["body"].replace(private.encode(), public.encode())
            await send(message)
        return await replay(network.app, request, public_response, body)
    except (ValueError, ClusterError) as error:
        return await failure(request.scope, request.receive, send, error)


def single_body(body):
    async def read():
        return {"type": "http.request", "body": body, "more_body": False}
    return read


def repo_id(network, model):
    return next((k for k, m in network.models.items() if m["path"] == model), model)


def estimate(record, path, context):
    size = record.get("bytes") or 0
    if not size:
        return 0
    if path in CHAT and record.get("path"):
        from nativ_generation.memory import checkpoint_estimate
        try:
            return checkpoint_estimate(record["path"], "text_generation", context_tokens=context)["estimated_bytes"]
        except GenerationError:
            pass
    return int(size * (3 if "/images/" in path else 2 if "/audio/" in path else 1.25))


def choose(network, model, path, context, *, manual=False, flexible=False):
    """No client body or URL is ever used as a peer address."""
    import nativ_cluster
    repo = repo_id(network, model)
    local = network.models.get(repo)
    revision = network.grants.get(repo) or (local or {}).get("revision")
    target = network.target
    split = path in CHAT and (target == "split" or manual)
    result = dict(mode="local", repo=repo, ranks=[])
    if not network.enabled or (target == "local" and not manual):
        return result
    if path in CHAT and (split or target == "auto"):
        # A token-count request may already own a smaller split. Its child enforces the reserved window.
        warm = nativ_cluster.active_plan(repo, 1 if flexible else context, revision=revision)
        if warm:
            return warm
    # For automatic output the target host sizes the row after tokenization.
    # Routing by the entire model window would reject a perfectly usable host.
    probe = min(context, 4096) if flexible else context
    need = estimate(local, path, probe) if local else 0
    if not split:
        if local and target in ("auto", "split"):
            status = nativ_peers.memory(include_models=True)
            if not need or nativ_peers.resident(local, status) or need <= (status.get("capacity_bytes") or 0):
                return result
        candidates = []
        for identity, pair in list(network.connected.items()):
            if target not in ("auto", "split", identity):
                continue
            catalog = pair["catalog"]
            remote = next((r for r in catalog["models"] if r["id"] == repo), None)
            if not remote or (revision and revision != remote.get("revision")):
                continue
            room = catalog["memory"].get("capacity_bytes") or 0
            if target == identity or remote.get("resident") or room >= (need or estimate(remote, path, probe)):
                candidates.append((room, identity, pair["url"]))
        if candidates:
            _, identity, endpoint = max(candidates)
            return dict(result, mode="peer", device=identity, endpoint=endpoint)
        if target not in ("auto", "split"):
            raise ClusterError("peer_unavailable", "The chosen Mac or model is unavailable.")
        if path not in CHAT or not network.connected:
            return result
        if not local and repo not in network.grants and not nativ_peers.REPO.fullmatch(repo):
            return result
    if not network.connected:
        raise ClusterError("peer_unavailable", "Pair and connect at least one other Mac to split a model.")
    if not nativ_peers.REPO.fullmatch(repo) or repo.startswith("external/"):
        if split:
            raise ClusterError("cluster_model_not_on_hub", "Splitting requires a pinned Hugging Face model.")
        return result
    options = dict(context_tokens=context, revision=revision, allow_hub=manual or repo in network.grants,
                   flexible=flexible)
    decision = nativ_cluster.plan_model(repo, force_split=split or (not local and repo in network.grants), **options)
    # Never fetch a full checkpoint implicitly. Only split files can be approved here.
    if decision["mode"] in ("local", "peer") and not decision.get("cached", False):
        decision = nativ_cluster.plan_model(repo, force_split=True, **options)
    if decision["mode"] == "peer":
        identity = nativ_peers.identity_for(decision["endpoint"])
        if not identity:
            raise ClusterError("peer_unavailable", "The chosen Mac is no longer connected.")
        decision["device"] = identity
    if decision["mode"] == "unavailable" and not split and local:
        # Admission can evict an idle model or reuse a resident one before refusing.
        return result
    return decision


@contextlib.asynccontextmanager
async def backend(decision):
    if decision["mode"] == "peer":
        endpoint = decision["endpoint"]
        key = nativ_peers.key_for(endpoint)
        if not key:
            raise ClusterError("peer_unavailable", "The selected Mac disconnected.")
        yield endpoint, key
        return
    import nativ_cluster
    cm = nativ_cluster.use_split_backend(decision)
    start = asyncio.create_task(asyncio.to_thread(cm.__enter__))
    try:
        endpoint = await asyncio.shield(start)
    except asyncio.CancelledError:
        # A thread starting MLX cannot be cancelled. Return its lease once it finishes.
        async def cleanup():
            try:
                await start
            except Exception:
                return
            await asyncio.to_thread(cm.__exit__, None, None, None)
        asyncio.create_task(cleanup())
        raise
    try:
        if not ipaddress.ip_address(urlsplit(endpoint).hostname).is_loopback:
            raise ClusterError("cluster_invalid_endpoint", "The model coordinator is not local.")
        yield endpoint, nativ_cluster.split_api_key(decision)
    finally:
        await asyncio.shield(asyncio.to_thread(cm.__exit__, None, None, None))


async def forward(request, send, call, decision):
    headers = {k: v for k, v in request.scope["headers"] if k.lower() in PASSTHROUGH}
    if request.scope["path"] in ("/v1/images/generations", "/v1/images/edits") and request.headers.get("x-amsi-chat-image") == "1":
        headers[b"x-amsi-chat-image"] = b"1"
    started = False
    try:
        async with backend(decision) as (endpoint, key):
            if key:
                headers[b"authorization"] = ("Bearer " + key).encode()
            timeout = httpx.Timeout(7200, connect=5)
            async with httpx.AsyncClient(trust_env=False, timeout=timeout) as client:
                async with client.stream("POST", endpoint + request.scope["path"], headers=headers,
                                         content=call.with_model(decision["repo"])) as response:
                    output = [(k.lower(), v) for k, v in response.headers.raw if k.lower() in
                              {b"content-type", b"cache-control", b"retry-after", b"x-request-id",
                               b"x-mlx-continuation"}]
                    output.append((b"x-amsi-route", decision["mode"].encode()))
                    await send({"type": "http.response.start", "status": response.status_code, "headers": output})
                    started = True
                    async for chunk in response.aiter_bytes():
                        await send({"type": "http.response.body", "body": chunk, "more_body": True})
                    await send({"type": "http.response.body", "body": b"", "more_body": False})
    except httpx.HTTPError:
        if started:
            raise  # An interrupted stream must never appear to be a completed answer.
        raise ClusterError("peer_unavailable", "The selected Mac disconnected.", status=503) from None


async def until_disconnect(request, task):
    async def monitor():
        while (await request.receive())["type"] != "http.disconnect":
            pass
    watcher = asyncio.create_task(monitor())
    try:
        await asyncio.wait((task, watcher), return_when=asyncio.FIRST_COMPLETED)
        if task.done():
            return task.result()
    finally:
        for t in (task, watcher):
            if not t.done():
                t.cancel()
        await asyncio.gather(task, watcher, return_exceptions=True)


async def failure(scope, receive, send, error):
    if isinstance(error, GenerationError):
        response = JSONResponse({"error": error.public()}, error.status)
    elif isinstance(error, ClusterError):
        response = JSONResponse({"error": error.as_dict()}, error.status)
    else:
        response = JSONResponse({"detail": "Invalid inference request."}, 422)
    return await response(scope, receive, send)


class Router:
    def __init__(self, app, network):
        self.app, self.network = app, network

    async def __call__(self, scope, receive, send):
        if scope["type"] == "websocket" and scope["path"] == "/v1/amsi/computer/speech":
            from nativ_generation.computer import speech
            return await speech(self.network, scope, receive, send)
        if scope.get("path", "").startswith("/v1/amsi/translate/"):
            from nativ_generation import peer_translation
            if peer_translation.matches(scope):
                return await peer_translation.dispatch(self.network, scope, receive, send)
        if scope["type"] != "http" or scope.get("amsi_peer"):
            return await self.app(scope, receive, send)
        path, method = scope["path"], scope["method"]
        request = Request(scope, receive)
        network = self.network
        if (path, method) in {("/v1/amsi/network", "GET"), ("/v1/amsi/configure", "POST"),
                              ("/v1/amsi/studio-sync", "POST"), ("/v1/amsi/studio-file", "POST"),
                              ("/v1/amsi/preview", "POST"), ("/v1/amsi/discover-fit", "POST")}:
            try:
                response = await network.control(request)
            except (ClusterError, GenerationError, ValueError) as error:
                return await failure(scope, receive, send, error)
            return await response(scope, receive, send)
        # A command is bound to one machine, independent of global chat routing.
        command = request.headers.get("x-amsi-computer-route")
        if command is not None:
            from nativ_generation.computer import authorized
            if not authorized(network, request) or path != "/v1/chat/completions" or method != "POST":
                return await nativ_peers.forbidden()(scope, receive, send)
            if command == "local":
                return await self.app(scope, receive, send)
            if command == "draft":
                # Only a resident model may prepare partial speech. Pin it until
                # the request returns, even if ordinary chat switches models.
                from nativ_generation import host_admission
                try:
                    raw = await read_body(request)
                    data = json.loads(raw)
                except (ValueError, ClusterError) as error:
                    return await failure(scope, receive, send, error)
                if isinstance(data, dict) and isinstance(data.get("model"), str) and not data.get("tools"):
                    with host_admission.command_draft(data["model"]) as eligible:
                        if eligible:
                            return await replay(self.app, request, send, raw)
                return await nativ_peers.forbidden()(scope, receive, send)
            if not network.enabled or not command or command not in network.connected:
                return await JSONResponse({"detail": "Selected Mac disconnected."}, 503)(scope, receive, send)
        # A phone edit uses a file staged by the Mac app. The path only has meaning on this machine.
        if path == "/v1/images/edits" and request.headers.get("x-amsi-image-route") == "local":
            return await self.app(scope, receive, send)
        if not (network.enabled and method == "POST" and path in INFERENCE):
            return await self.app(scope, receive, send)
        # Other network clients cannot use this server as a relay into the tailnet.
        if not request.client or not ipaddress.ip_address(request.client.host).is_loopback or request.headers.get("origin"):
            return await self.app(scope, receive, send)
        key = os.environ.get("MLX_VLM_SERVER_API_KEY")
        if key and not hmac.compare_digest(request.headers.get("authorization", "").encode(), ("Bearer " + key).encode()):
            return await nativ_peers.forbidden()(scope, receive, send)
        try:
            raw = await read_body(request)
            try:
                call = Invocation(raw, request.headers.get("content-type", ""))
            except ValueError:
                if command is not None or network.target != "auto":
                    raise
                return await replay(self.app, request, send, raw)
            if command is not None:
                pair = network.connected.get(command)
                if not pair or not any(m["id"] == call.model for m in pair["catalog"]["models"]):
                    raise ClusterError("peer_unavailable", "The chosen Mac or model is unavailable.")
                decision = dict(mode="peer", device=command, endpoint=pair["url"], repo=call.model)
            else:
                flexible = (path in {"/v1/chat/completions", "/v1/responses", "/v1/responses/input_tokens"}
                            and call.data.get("nativ_max_output") is True)
                decision = await asyncio.to_thread(choose, network, call.model, path, call.context(), flexible=flexible)
            if decision["mode"] == "unavailable":
                raise ClusterError(decision.get("code", "unavailable"), decision["reason"])
            if decision["mode"] == "local":
                return await replay(self.app, request, send, raw)
            if (decision["mode"] == "split" and decision.get("download_bytes") and
                    not nativ_peers.approved(decision["repo"], decision["revision"])):
                raise ClusterError("cluster_approval_required", "Approve missing files for this revision in MLX over Tailscale.")
            task = asyncio.create_task(forward(request, send, call, decision))
            network.calls[task] = decision.get("device")
            try:
                return await until_disconnect(request, task)
            finally:
                network.calls.pop(task, None)
        except (ClusterError, GenerationError, ValueError) as error:
            return await failure(scope, receive, send, error)
