"""Loopback transport to the Mac's signed app API. No model or peer credentials cross this boundary."""
import asyncio
import hmac
import ipaddress
import json
import os
import re
import stat

import httpx
from fastapi import Request
from starlette.responses import JSONResponse, StreamingResponse

PREFIX = "/v1/amsi/apps/"
REQUEST_HEADERS = (
    "x-amsi-sign", "x-amsi-time", "x-amsi-nonce", "content-type", "accept",
    "idempotency-key", "x-nativ-store-id", "x-mlx-continuation", "x-apc-tenant", "last-event-id",
)
RESPONSE_HEADERS = (
    "content-type", "content-length", "content-disposition", "x-amsi-parts",
    "x-amsi-name", "x-nativ-store-id", "x-mlx-continuation",
    "x-amsi-audio-format", "x-amsi-sample-rate", "x-amsi-channels", "x-amsi-route", "x-amsi-hardware",
)


def _descriptor(path):
    # The listener is started independently of the model server and can restart on a different port.
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    with os.fdopen(fd, "rb") as stream:
        info = os.fstat(fd)
        if not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid() or info.st_mode & 0o077:
            raise ValueError()
        data = json.loads(stream.read(4096))
    if (not isinstance(data, dict) or data.get("apps") != PREFIX
            or type(data.get("port")) is not int or not 1024 <= data["port"] <= 65535
            or not isinstance(data.get("key"), str) or not re.fullmatch(r"[a-z0-9]{32,64}", data["key"])):
        raise ValueError()
    return data["port"], data["key"]


def _error(status, message):
    return JSONResponse({"ok": False, "error": message}, status_code=status, headers={"Cache-Control": "no-store"})


async def forward(request: Request):
    """Use X-Amsi-Key for the app session and Authorization for the normal server key."""
    try:
        local = request.client and ipaddress.ip_address(request.client.host).is_loopback
    except ValueError:
        local = False
    if not local or "origin" in request.headers or request.scope.get("amsi_peer"):
        return _error(403, "Local applications only.")
    api_key = os.environ.get("MLX_VLM_SERVER_API_KEY", "")
    if api_key and not hmac.compare_digest(request.headers.get("authorization", "").encode(), ("Bearer " + api_key).encode()):
        return _error(401, "Server API key required.")
    path = request.scope["path"]
    if (not path.startswith(PREFIX) or not re.fullmatch(r"[a-zA-Z0-9_./-]+", path)
            or ".." in path or "//" in path or request.scope.get("raw_path", path.encode()) != path.encode()):
        return _error(400, "Invalid app route.")
    try:
        port, bootstrap = _descriptor(os.environ["NATIV_APP_DESCRIPTOR"])
    except (KeyError, OSError, ValueError):
        return _error(503, "Start Amsi Lab on this Mac.")
    if request.scope.get("server") and request.scope["server"][1] == port:
        return _error(503, "Application listener unavailable.")
    connect = path == PREFIX + "connect" and request.method == "POST"
    public = path == PREFIX + "capabilities" and request.method == "GET"
    key = request.headers.get("x-amsi-key", "")
    if connect and api_key:
        # The server key lets an app ASK for a session. The user must still compare the key and grant access.
        key = bootstrap
    if not public and (not re.fullmatch(r"[a-zA-Z0-9_-]{32,64}", key) or (connect and key != bootstrap)):
        return _error(401, "App key required.")
    limit = 65536 if public or connect else 32 * 1024**2
    body = bytearray()
    async for piece in request.stream():
        if len(body) + len(piece) > limit:
            return _error(413, "Request too large.")
        body.extend(piece)
    headers = {name: request.headers[name] for name in REQUEST_HEADERS if name in request.headers}
    if not public:
        headers["authorization"] = "Bearer " + key
    headers["accept-encoding"] = "identity"
    headers["connection"] = "close"
    url = httpx.URL(f"http://127.0.0.1:{port}{path}", query=request.scope.get("query_string") or None)
    client = httpx.AsyncClient(trust_env=False, follow_redirects=False, timeout=httpx.Timeout(3600, connect=3))
    try:
        outgoing = client.build_request(request.method, url, headers=headers, content=bytes(body))
        if connect:
            # The native consent panel must disappear when the requesting app leaves, even
            # before any HTTP response headers arrive. The request body is fully consumed.
            pairing = asyncio.create_task(client.send(outgoing, stream=True))
            disconnected = asyncio.create_task(request.receive())
            try:
                await asyncio.wait((pairing, disconnected), return_when=asyncio.FIRST_COMPLETED)
                if disconnected.done() and disconnected.result()["type"] == "http.disconnect":
                    await client.aclose()
                    return _error(499, "Pairing cancelled.")
                response = await pairing
            finally:
                disconnected.cancel()
                pairing.cancel()
                await asyncio.gather(disconnected, pairing, return_exceptions=True)
        else:
            response = await client.send(outgoing, stream=True)
    except httpx.HTTPError:
        await client.aclose()
        return _error(502, "Amsi Lab did not answer.")
    except BaseException:
        await client.aclose()
        raise

    async def content():
        try:
            async for chunk in response.aiter_raw():
                yield chunk
        finally:
            await response.aclose()
            await client.aclose()

    returned = {name: response.headers[name] for name in RESPONSE_HEADERS if name in response.headers}
    returned.update({"cache-control": "no-store", "x-content-type-options": "nosniff"})
    return StreamingResponse(content(), status_code=response.status_code, headers=returned)


def install(app):
    # The concrete routes make the computer controls discoverable in OpenAPI. The Mac owns authorization.
    routes = {
        "GET": ("capabilities", "app", "computer/state", "computer/frame/amsi", "computer/frame/mine",
                "computer/voice/{index}", "mac/{page:path}", "api/{resource:path}"),
        "POST": ("connect", "disconnect", "computer/task", "computer/say", "computer/photo", "computer/answer",
                 "computer/steer", "computer/pause", "computer/resume", "computer/stop", "hear", "speak",
                 "model", "chat/v1/chat/completions", "realtime", "realtime/events", "api/v1/audio/speech",
                 "mac/{page:path}", "api/{resource:path}"),
        "DELETE": ("mac/{page:path}",),
    }
    for method, paths in routes.items():
        for path in paths:
            params = [{"in": "path", "name": name, "required": True, "schema": {"type": "string"}}
                      for name in re.findall(r"\{(\w+)", path)]
            if path != "capabilities":
                headers = ["X-Amsi-Key"] if path == "connect" else ["X-Amsi-Key", "X-Amsi-Time", "X-Amsi-Nonce", "X-Amsi-Sign"]
                params.extend({"in": "header", "name": name, "required": path != "connect", "schema": {"type": "string"}}
                              for name in headers)
            app.add_api_route(PREFIX + path, forward, methods=[method], tags=["Amsi apps"],
                              openapi_extra={"parameters": params},
                              name="amsi_" + method.lower() + "_" + path.split("/{")[0].replace("/", "_"))
