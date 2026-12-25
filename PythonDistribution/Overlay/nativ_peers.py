"""Private, opt-in Tailscale listener. The embedded server never has to bind a LAN address."""
from __future__ import annotations

import asyncio
import contextlib
import hashlib
import hmac
import ipaddress
import json
import os
from pathlib import Path
import re
import socket
import subprocess
import time

import httpx
from starlette.requests import HTTPConnection, Request
from starlette.responses import JSONResponse

PORT = 32490
REPO = re.compile(r"[\w.-]+/[\w.-]+")
DEVICE_ID = re.compile(r"[A-Za-z0-9_-]{1,128}")
CLUSTER = {
    "GET": {"status", "artifacts", "file"},
    "POST": {"reserve", "join", "renew", "leave", "discover-files"},
}
NETWORKS = (ipaddress.ip_network("100.64.0.0/10"), ipaddress.ip_network("fd7a:115c:a1e0::/48"))
_network = None


def gateway_port():
    return PORT


def local_url(ipv6=False):
    if not _network:
        return None
    addresses = sorted(_network.listeners, key=lambda a: (":" in a) != ipv6)
    return url(addresses[0]) if addresses else None


def accepting():
    return bool(_network and _network.enabled and _network.listeners)


def peers():
    return [(v["url"], v["key"]) for v in _network.connected.values()] if accepting() else []


def addresses_for(endpoint):
    if not accepting() or not endpoint:
        return []
    endpoint = endpoint.rstrip("/")
    for k in [None, *list(_network.connected)]:
        node = _network.me if k is None else _network.nodes.get(k, {})
        ips = node.get("ips", [])
        if endpoint in {url(ip) for ip in ips}:
            return list(ips)
    return []


def identity_for(endpoint):
    endpoints = {url(a) for a in addresses_for(endpoint)}
    if not endpoints:
        return None
    return next((identity for identity, pair in list(_network.connected.items()) if pair["url"] in endpoints), None)


def key_for(endpoint):
    identity = identity_for(endpoint)
    return _network.connected.get(identity, {}).get("key") if identity else None


def model_path(model_id):
    return _network.models.get(model_id, {}).get("path") if _network else None


def approved(repo, revision):
    return bool(_network and _network.enabled and revision and _network.grants.get(repo) == revision)


def tail_ip(value):
    try:
        addr = ipaddress.ip_address(value)
        if addr in NETWORKS[0] or addr in NETWORKS[1]:
            return str(addr)
    except ValueError:
        pass
    return None


def url(addr):
    if not tail_ip(addr):
        raise ValueError("Invalid tailnet address")
    return f"http://[{addr}]:{PORT}" if ":" in addr else f"http://{addr}:{PORT}"


def devices(data):
    me = data["Self"]
    if data["BackendState"] != "Running" or not me.get("UserID") or not me.get("ID"):
        raise ValueError("Tailscale is offline")

    def record(node):
        return dict(id=node["ID"], name=node.get("HostName") or "Mac", online=bool(node.get("Online")),
                    ips=[ip for s in node.get("TailscaleIPs") or [] if (ip := tail_ip(s))])

    return record(me), {p["ID"]: record(p) for p in (data.get("Peer") or {}).values()
                        if p.get("ID") and p["ID"] != me["ID"] and p.get("UserID") == me["UserID"]
                        and p.get("OS") == "macOS" and not p.get("Expired")}


def discover():
    # Without a terminal, the macOS app otherwise tries to open its GUI instead of returning JSON.
    for cli in ("/usr/local/bin/tailscale", "/opt/homebrew/bin/tailscale",
                "/Applications/Tailscale.app/Contents/MacOS/Tailscale"):
        if os.access(cli, os.X_OK):
            raw = subprocess.check_output([cli, "status", "--json"], stderr=subprocess.DEVNULL,
                                          timeout=4, env={"PATH": "/usr/bin:/bin", "HOME": str(Path.home()),
                                                          "TAILSCALE_BE_CLI": "1"})
            return devices(json.loads(raw))
    raise FileNotFoundError("Install Tailscale for macOS")


def pair_key(private, remote_public, me, other):
    from cryptography.hazmat.primitives.asymmetric.x25519 import X25519PublicKey
    public = X25519PublicKey.from_public_bytes(bytes.fromhex(remote_public))
    # Bind the derived credential to this pair of stable Tailscale device IDs.
    context = json.dumps(["amsi-mlx-v1", *sorted((me, other))]).encode()
    return hmac.new(private.exchange(public), context, hashlib.sha256).hexdigest()


def memory(*, include_models=False):
    from nativ_generation.host_admission import memory_status
    status = memory_status()
    # Do not export owners, file names, or prompt content to the other Mac.
    if include_models:
        return {k: v for k, v in status.items() if k != "reservations"}
    return {k: v for k, v in status.items() if k in {
        "capacity_bytes", "budget_bytes", "available_bytes", "reserved_bytes", "physical_bytes", "headroom_bytes",
        "pressure", "active_count", "cache_bytes", "active_mlx_bytes", "idle_seconds", "idle_timeout_seconds"}}


def resident(record, status):
    names = {Path(record.get("path", "")).name, record["id"].split("/")[-1]}
    return any(m["model"] in names for m in status.get("loaded_models", []))


_MODEL_SETTINGS = ("contextSize", "reasoningEfforts", "supportsThinkingToggle", "defaults", "defaultsWithoutThinking")
_SAMPLING = ("temperature", "topK", "topP", "minP", "repetitionPenalty", "presencePenalty",
             "frequencyPenalty", "maxOutputTokens", "typicalP", "topNSigma",
             "repetitionContextSize", "presenceContextSize", "frequencyContextSize")


def public_models(models, status=None):
    return [dict({k: m[k] for k in ("id", "capabilities", "bytes", "revision", *_MODEL_SETTINGS) if k in m},
                 resident=resident(m, status or {})) for m in models.values()]


def inventory(records):
    models = {}
    for item in records:
        path = Path(item["path"])
        if not path.is_absolute() or not path.is_dir():
            continue
        repo = item["id"]
        if not REPO.fullmatch(repo):
            # External directories have absolute local IDs. Only publish an opaque alias.
            repo = "external/" + (re.sub(r"[^\w.-]+", "-", path.name)[:80] or "model") + "-" + hashlib.sha256(repo.encode()).hexdigest()[:8]
        models[repo] = dict(id=repo, path=str(path), capabilities=item["capabilities"], bytes=item.get("bytes", 0))
        # Forward typed settings only. Local paths and raw model cards stay on their owner.
        for key in ("contextSize", "reasoningEfforts", "supportsThinkingToggle"):
            if key in item:
                models[repo][key] = item[key]
        for key in ("defaults", "defaultsWithoutThinking"):
            settings = item.get(key)
            if isinstance(settings, dict):
                values = {k: settings[k] for k in _SAMPLING if type(settings.get(k)) in (int, float)}
                if isinstance(settings.get("pLess"), bool):
                    values["pLess"] = settings["pLess"]
                if settings.get("reasoningEffort") in ("minimal", "low", "medium", "high", "xhigh", "max"):
                    values["reasoningEffort"] = settings["reasoningEffort"]
                models[repo][key] = values
        if re.fullmatch("[0-9a-f]{40}", path.name):
            models[repo]["revision"] = path.name
    from nativ_generation import peer_translation
    for repo, item in peer_translation.inventory().items():
        if repo in models:
            record = models[repo]
            record["capabilities"] = sorted(set(record["capabilities"] + item["capabilities"]))
            record["precisions"] = item["precisions"]
        else:
            models[repo] = item
    return models


def forbidden():
    return JSONResponse({"detail": "This request is not authorized."}, 403)


class Network:
    def __init__(self, app, session):
        self.app, self.session = app, session
        self.enabled = False
        self.selection = "auto"
        self.starting = False
        self.offline_chat = None
        self.me, self.nodes = {}, {}
        self.models, self.grants = {}, {}
        self.private, self.connected, self.pending = {}, {}, {}
        self.listeners, self.calls = {}, {}
        self.studio_publication = None
        self.issue = None
        self.last_discovery = 0
        self.sequence = 0
        self.mutex = asyncio.Lock()

    @property
    def preferred(self):
        return self.selection.removeprefix("prefer:") if self.enabled and self.selection.startswith("prefer:") else None

    @property
    def target(self):
        # Decide per invocation from the authenticated session, independently of the UI poll.
        identity = self.preferred
        if identity:
            return identity if self.active_pair(identity) else "local"
        return self.selection

    @target.setter
    def target(self, selection):
        self.selection = selection

    def catalog(self):
        from nativ_generation.peer_media import profiles
        service = getattr(self.app.state, "nativ_generations", None)
        status = memory(include_models=True)
        # A client with a dedicated compute host must never become its worker.
        models = [] if self.preferred else public_models(self.models, status)
        status.pop("loaded_models", None)
        return dict(protocol=1, id=self.me.get("id"), models=models, memory=status,
                    media=profiles(service) if service and not self.preferred else [], version=os.getenv("NATIV_APP_VERSION", ""))

    async def configure(self, data):
        from cryptography.hazmat.primitives.asymmetric.x25519 import X25519PrivateKey
        if not isinstance(data, dict) or "keys" in data:
            raise ValueError("Invalid pairing configuration")
        paired = data.get("paired")
        if (not isinstance(paired, list)
                or any(not isinstance(k, str) or not DEVICE_ID.fullmatch(k) for k in paired)
                or len(paired) != len(set(paired))):
            raise ValueError("Invalid paired devices")
        enabled = data.get("enabled") is True
        if not enabled:
            paired = []
        target = data.get("target", "auto")
        if target not in {"auto", "local", "split", *paired, *("prefer:" + k for k in paired)}:
            raise ValueError("Unknown device")
        models = await asyncio.to_thread(inventory, data.get("models", [])) if enabled else {}
        offline = data.get("offlineChat")
        if offline is not None:
            if not isinstance(offline, dict) or not isinstance(offline.get("selected"), str):
                raise ValueError("Invalid offline chat selection")
            local = next((m for m in models.values() if offline.get("path") == m["path"]
                          and "text" in m["capabilities"]), None)
            offline = (offline["selected"], local["id"]) if local else None
        grants = {k: v for k, v in data.get("grants", {}).items()
                  if REPO.fullmatch(k) and re.fullmatch("[0-9a-f]{40}", v)}
        async with self.mutex:
            # A cancelled Swift refresh can still arrive after a later revocation.
            sequence = data.get("sequence")
            if type(sequence) != int or sequence < 1:
                raise ValueError("Invalid configuration sequence")
            if sequence <= self.sequence:
                return
            # Keep each private key inside this server for the lifetime of the approved pairing.
            keys = {k: self.private[k] if k in self.private else X25519PrivateKey.generate() for k in paired}
            revoked = self.private.keys() - keys.keys()
            for identity in revoked:
                self.revoke(identity)
            self.sequence = sequence
            self.enabled, self.selection, self.private = enabled, target, keys
            self.offline_chat = offline
            self.models, self.grants = models, grants
            if revoked:
                import nativ_cluster
                await asyncio.gather(*(asyncio.to_thread(nativ_cluster.revoke, k) for k in revoked))
            await self.refresh(discovery=True)
            self.starting = False

    def revoke(self, identity):
        self.studio_publication = None
        self.private.pop(identity, None)
        self.disconnect(identity)

    def disconnect(self, identity):
        self.connected.pop(identity, None)
        self.pending.pop(identity, None)
        for task, owner in list(self.calls.items()):
            if owner == identity:
                task.cancel()

    def source(self, addr):
        if not self.enabled or not addr:
            return None
        return next((k for k, v in self.nodes.items() if k in self.private and addr in v["ips"]), None)

    def active_pair(self, identity):
        """Only use a current Tailscale address with an active pairing."""
        pair = self.connected.get(identity)
        if (self.enabled and identity in self.private and pair and pair.get("key")
                and pair.get("url") in map(url, self.nodes.get(identity, {}).get("ips", []))):
            return pair
        return None

    speech_pair = active_pair

    async def handshake(self, client, identity):
        peer = self.nodes[identity]
        private, pending = self.private[identity], self.pending.get(identity)
        ips = [ip for ip in peer["ips"] if any((":" in ip) == (":" in a) for a in self.listeners)]
        for addr in ips:
            endpoint = url(addr)
            try:
                public = private.public_key().public_bytes_raw().hex()
                reply = await client.get(endpoint + "/v1/amsi/pair", headers={"x-amsi-public": public})
                reply.raise_for_status()
                hello = reply.json()
                if hello.get("id") != identity or hello.get("to") != self.me["id"]:
                    continue
                token = pair_key(private, hello["public"], identity, self.me["id"])
                response = await client.get(endpoint + "/v1/amsi/catalog", headers={"authorization": "Bearer " + token})
                response.raise_for_status()
                catalog = response.json()
                if catalog.get("protocol") != 1 or catalog.get("id") != identity:
                    continue
                # Either server may restart. A late catalog cannot restore the preceding session.
                current = self.pending.get(identity)
                if self.private.get(identity) is not private or (
                        current is not None and current is not pending and current["key"] != token):
                    return
                if identity in self.connected and self.connected[identity]["key"] != token:
                    self.disconnect(identity)
                self.pending.pop(identity, None)
                self.connected[identity] = dict(key=token, url=endpoint, catalog=catalog)
                return
            except (httpx.HTTPError, KeyError, TypeError, ValueError):
                continue
        if self.private.get(identity) is private and self.pending.get(identity) is pending:
            self.connected.pop(identity, None)
            self.pending.pop(identity, None)

    async def listen(self, addr):
        import uvicorn
        sock = socket.socket(socket.AF_INET6 if ":" in addr else socket.AF_INET)
        try:
            if ":" in addr:
                sock.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 1)
            sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
            sock.bind((addr, PORT))
            sock.listen(64)
            server = uvicorn.Server(uvicorn.Config(self.gateway, interface="asgi3", lifespan="off", access_log=False,
                log_config=None, proxy_headers=False, timeout_graceful_shutdown=2))
            server.capture_signals = contextlib.nullcontext
            task = asyncio.create_task(server.serve(sockets=[sock]))
            self.listeners[addr] = server, task
        except BaseException:
            sock.close()
            raise

    async def bind(self, addresses):
        for addr, (server, task) in list(self.listeners.items()):
            if addr not in addresses or task.done():
                server.should_exit = True
                self.listeners.pop(addr)
                await asyncio.gather(task, return_exceptions=True)
        for addr in addresses:
            if addr not in self.listeners:
                try:
                    await self.listen(addr)
                except OSError:
                    self.issue = "bind"

    async def refresh(self, discovery=False):
        if not self.enabled:
            self.me, self.nodes, self.connected, self.pending = {}, {}, {}, {}
            self.issue = None
            await self.bind([])
            return
        if discovery or time.monotonic() - self.last_discovery > 12:
            self.last_discovery = time.monotonic()
            self.issue = None
            try:
                self.me, self.nodes = await asyncio.to_thread(discover)
            except (KeyError, OSError, TypeError, ValueError, subprocess.SubprocessError):
                self.issue = "tailscale"
                self.me, self.nodes = {}, {}
            await self.bind(self.me.get("ips", []) if self.private else [])
            for k, v in list(self.connected.items()):
                if k not in self.nodes or v["url"] not in map(url, self.nodes[k]["ips"]):
                    self.disconnect(k)
        if not self.private or not self.listeners:
            self.connected.clear()
            return
        async with httpx.AsyncClient(trust_env=False, timeout=2.0) as client:
            await asyncio.gather(*(self.handshake(client, k) for k in self.nodes if k in self.private))

    async def watch(self):
        while True:
            await asyncio.sleep(6)
            if self.enabled:
                async with self.mutex:
                    await self.refresh()

    async def gateway(self, scope, receive, send):
        import nativ_routing as routing
        request = Request(scope, receive) if scope["type"] == "http" else HTTPConnection(scope)
        identity = self.source(tail_ip(request.client.host) if request.client else None)
        path, method = scope["path"], scope.get("method")
        if identity and not request.headers.get("origin"):
            if (method, path) == ("GET", "/v1/amsi/pair"):
                try:
                    secret = pair_key(self.private[identity], request.headers["x-amsi-public"], identity, self.me["id"])
                except (KeyError, ValueError):
                    return await forbidden()(scope, receive, send)
                if identity in self.connected and self.connected[identity]["key"] != secret:
                    self.disconnect(identity)
                self.pending[identity] = dict(key=secret)
                key = self.private[identity].public_key().public_bytes_raw().hex()
                response = JSONResponse(dict(id=self.me["id"], to=identity, public=key))
                return await response(scope, receive, send)
            # Derive the inbound credential from the mutually advertised public keys.
            pair = self.pending.get(identity) or self.connected.get(identity)
            if pair and hmac.compare_digest(request.headers.get("authorization", "").encode(),
                                             ("Bearer " + pair["key"]).encode()):
                if (method, path) == ("GET", "/v1/amsi/catalog"):
                    response = JSONResponse(await asyncio.to_thread(self.catalog))
                    return await response(scope, receive, send)
                if identity in self.connected and self.connected[identity]["key"] == pair["key"]:
                    scope["amsi_peer"] = identity
                    task = asyncio.current_task()
                    self.calls[task] = identity
                    try:
                        if method == "GET" and path == "/v1/amsi/studio-file":
                            from nativ_generation import peer_studio
                            response = await peer_studio.read_chunk(self, request)
                            return await response(scope, receive, send)
                        if method == "GET" and path == "/v1/amsi/studio":
                            from nativ_generation import peer_studio
                            response = peer_studio.read_publication(self, request)
                            return await response(scope, receive, send)
                        if self.preferred:
                            if scope["type"] == "websocket":
                                return await send({"type": "websocket.close", "code": 1008})
                            return await forbidden()(scope, receive, send)
                        if method == "POST" and path.startswith("/v1/amsi/voice/"):
                            from nativ_generation import live_voice
                            return await live_voice.dispatch(self, scope, receive, send, incoming=True)
                        if scope["type"] == "websocket" and path == routing.REALTIME:
                            return await routing.realtime(self, scope, receive, send, incoming=True)
                        if scope["type"] == "websocket" and path == "/v1/amsi/computer/speech":
                            from nativ_generation import computer
                            return await computer.speech(self, scope, receive, send, from_gateway=True)
                        if path.startswith("/v1/amsi/translate/"):
                            from nativ_generation import peer_translation
                            if peer_translation.matches(scope):
                                return await peer_translation.dispatch(self, scope, receive, send, incoming=True)
                        if method == "POST" and path == "/v1/amsi/media":
                            from nativ_generation.peer_media import serve
                            return await serve(self.app, request, send)
                        if path in {"/v1/cluster/" + p for p in CLUSTER.get(method, ())}:
                            routing.local_auth(scope)
                            return await self.app(scope, receive, send)
                        if method == "POST" and path in routing.INFERENCE:
                            return await routing.incoming(self, request, send)
                    finally:
                        self.calls.pop(task, None)
        if scope["type"] == "websocket":
            return await send({"type": "websocket.close", "code": 1008})
        return await forbidden()(scope, receive, send)

    async def control(self, request):
        if (not self.session or not request.client or not ipaddress.ip_address(request.client.host).is_loopback
                or not hmac.compare_digest(request.headers.get("x-amsi-control", "").encode(), self.session.encode())):
            return forbidden()
        if request.scope["path"] == "/v1/amsi/discover-fit":
            from nativ_discover_fit import preview
            return await preview(request, self)
        if request.scope["path"] == "/v1/amsi/studio-file":
            from nativ_generation import peer_studio
            return await peer_studio.fetch_chunk(self, request)
        if request.scope["path"] == "/v1/amsi/studio-sync":
            from nativ_generation import peer_studio
            return await peer_studio.exchange(self, request)
        if request.scope["path"] == "/v1/amsi/preview":
            import nativ_routing
            payload = await request.json()
            model = payload["model"]
            manual = payload.get("manual") is True
            context = payload.get("context", 4096)
            if not isinstance(model, str) or not model or (manual and not REPO.fullmatch(model)):
                raise ValueError()
            decision = await asyncio.to_thread(nativ_routing.choose, self, model, "/v1/chat/completions",
                                                context, manual=manual)
            return JSONResponse(decision)
        if request.method == "POST":
            try:
                await self.configure(await request.json())
            except (ValueError, KeyError, TypeError):
                return JSONResponse({"detail": "Invalid device configuration."}, 422)
        records = [dict(p, catalog=self.connected.get(k, {}).get("catalog")) for k, p in self.nodes.items()]
        return JSONResponse(dict(devices=records, issue=self.issue, memory=await asyncio.to_thread(memory),
                                 models=public_models(self.models), listening=bool(self.listeners)))


def install(app):
    global _network
    import nativ_routing
    network = _network = Network(app, os.environ.pop("NATIV_PEER_SESSION", ""))
    network.starting = bool(os.environ.pop("NATIV_PREFERRED_PEER", ""))
    original = app.router.lifespan_context

    @contextlib.asynccontextmanager
    async def lifespan(application):
        async with original(application):
            watch = asyncio.create_task(network.watch())
            try:
                yield
            finally:
                watch.cancel()
                await asyncio.gather(watch, return_exceptions=True)
                network.enabled = False
                await network.bind([])

    app.router.lifespan_context = lifespan
    app.add_middleware(nativ_routing.Router, network=network)
