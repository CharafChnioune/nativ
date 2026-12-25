"""Use two independent gateway instances. No live device, model download or Keychain required."""
import asyncio
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch, Mock

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "PythonDistribution/Overlay"))
import httpx
import nativ_cluster
import nativ_peers as net
import nativ_routing as routing
from nativ_generation import peer_media
from nativ_generation.contracts import GenerationError
from nativ_cluster_plan import ClusterError
sys.path.pop(0)


def record(name, addr):
    return dict(id=name, name=name, ips=[addr], online=True)


class PeerTests(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.path = self.temp.name
        self.calls = []
        self.network = net.Network(self.echo, "control")
        self.network.nodes = {"b": record("b", "100.64.10.2")}
        self.network.me = record("a", "100.64.10.1")
        self.network.enabled = True
        self.network.listeners = {"100.64.10.1": True}
        self.network.private = {"b": object()}
        self.network.models = {"local/test": {"id": "local/test", "capabilities": ["text"], "path": self.path}}
        self.network.connected = {"b": dict(key="pair", url="http://100.64.10.2:32490", catalog={
            "memory": {"capacity_bytes": 4 * 1024**3}, "models": [{"id": "remote/test", "bytes": 512}], "media": ["music-id"]})}
        for change in (patch.object(net, "_network", self.network),
                       patch.dict(os.environ, {"MLX_VLM_SERVER_API_KEY": "server-only"}),
                       patch.object(net, "memory", return_value={"capacity_bytes": 8 * 1024**3})):
            change.start()
            self.addCleanup(change.stop)

    async def echo(self, scope, receive, send):
        from starlette.requests import Request
        from starlette.responses import JSONResponse
        req = Request(scope, receive)
        self.calls.append(scope)
        await JSONResponse(await req.json())(scope, receive, send)

    def client(self, app, addr="100.64.10.2", token="pair"):
        return httpx.AsyncClient(transport=httpx.ASGITransport(app=app, client=(addr, 123)),
                                 base_url="http://test", headers={"authorization": "Bearer " + token})

    def test_external_catalog_forwards_only_typed_model_defaults(self):
        source = dict(id=self.path, path=self.path, capabilities=["text", "reasoning"], contextSize=131072,
                      reasoningEfforts=["off", "low", "high", "xhigh"], supportsThinkingToggle=True,
                      defaults={"topK": 20, "temperature": 1.0, "reasoningEffort": "high", "systemPrompt": self.path},
                      defaultsWithoutThinking={"topP": 0.95, "minP": self.path}, readme=self.path)
        translation = Mock()
        translation.inventory.return_value = {}
        with patch("nativ_generation.peer_translation", translation, create=True):
            exported, = net.public_models(net.inventory([source]))
        self.assertNotIn(self.path, json.dumps(exported))
        self.assertTrue(exported["id"].startswith("external/"))
        for key in ("contextSize", "reasoningEfforts", "supportsThinkingToggle"):
            self.assertEqual(exported[key], source[key])
        self.assertEqual(exported["defaults"], {"topK": 20, "temperature": 1.0, "reasoningEffort": "high"})
        self.assertEqual(exported["defaultsWithoutThinking"], {"topP": 0.95})

    def test_discovery_forces_tailscale_cli_when_only_the_gui_is_installed(self):
        executable = "/Applications/Tailscale.app/Contents/MacOS/Tailscale"
        def status(args, **options):
            self.assertEqual(args, [executable, "status", "--json"])
            self.assertEqual(options["env"].get("TAILSCALE_BE_CLI"), "1")
            return json.dumps({"BackendState": "Running", "Self": {"ID": "mac", "UserID": 1}}).encode()

        with patch.object(net.os, "access", side_effect=lambda path, mode: path == executable), \
                patch.object(net.subprocess, "check_output", side_effect=status):
            self.assertEqual(net.discover()[0]["id"], "mac")

    def test_discovery_uses_same_tailnet_owner_and_exact_tailscale_ranges(self):
        me = dict(ID="a", UserID=5, TailscaleIPs=["100.64.10.1"], OS="macOS")
        other = dict(me, ID="b", TailscaleIPs=["192.168.0.4", "100.127.0.1", "fd7a:115c:a1e0::3"])
        _, nodes = net.devices(dict(Self=me, BackendState="Running", Peer={
            1: other, 2: dict(other, ID="c", UserID=6), 3: dict(other, ID="d", OS="linux"),
            4: dict(other, ID="e", Expired=True)}))
        self.assertEqual(list(nodes), ["b"])
        self.assertEqual(nodes["b"]["ips"], ["100.127.0.1", "fd7a:115c:a1e0::3"])
        self.assertEqual(net.url(nodes["b"]["ips"][1]), "http://[fd7a:115c:a1e0::3]:32490")
        for addr in ["127.0.0.1", "0.0.0.0", "100.128.1.1", "fe80::1", "example.com"]:
            with self.assertRaises(ValueError):
                net.url(addr)

    async def test_only_local_session_can_configure(self):
        router = routing.Router(self.echo, self.network)
        checks = [("100.64.10.2", "control", 403), ("127.0.0.1", "", 403), ("::1", "control", 200)]
        with patch.object(self.network, "configure") as configure:
            config = dict(enabled=True, paired=["b"], sequence=1)
            for ip, token, status in checks:
                async with self.client(router, ip) as c:
                    result = await c.post("/v1/amsi/configure", json=config, headers={"x-amsi-control": token})
                    self.assertEqual(result.status_code, status)
            configure.assert_awaited_once_with(config)
        for ip, token, status in checks:
            async with self.client(router, ip) as c:
                result = await c.get("/v1/amsi/network", headers={"x-amsi-control": token})
                self.assertEqual(result.status_code, status)
                self.assertNotIn(self.path, result.text)
                self.assertNotIn('"key"', result.text)

    @unittest.skipUnless(importlib.util.find_spec("cryptography"), "requires bundled MLX Python")
    async def test_configure_rejects_malformed_pairs_and_private_key_input(self):
        router = routing.Router(self.echo, self.network)
        config = dict(enabled=True, paired=["b"], sequence=1)
        bad = [dict(config, paired=value) for value in (None, {}, "b", ["b", "b"], [False], [[]], [""],
               ["a/b"], ["a\nb"], ["é"], ["a" * 129])]
        bad += [dict(config, sequence=value) for value in (None, False, True, 0, -1, 1.5, "1")]
        bad += [dict(config, keys={}), dict(enabled=True, sequence=1), dict(config, target="other"),
                dict(enabled=True, paired=["b"])]
        async with self.client(router, "::1") as client:
            with patch.object(net, "inventory", return_value={}), patch.object(self.network, "refresh") as refresh:
                for payload in bad:
                    result = await client.post("/v1/amsi/configure", json=payload, headers={"x-amsi-control": "control"})
                    self.assertEqual(result.status_code, 422, payload)
                refresh.assert_not_awaited()
        self.assertEqual(self.network.sequence, 0)
        self.assertIn("b", self.network.connected)

    @unittest.skipUnless(importlib.util.find_spec("cryptography"), "requires bundled MLX Python")
    async def test_discovery_only_never_opens_a_gateway(self):
        network = net.Network(self.echo, "control")
        with patch.object(net, "discover", return_value=(self.network.me, self.network.nodes)), \
                patch.object(net, "inventory", return_value={}), patch.object(network, "bind") as bind:
            await network.configure(dict(enabled=True, paired=[], sequence=1))
            bind.assert_awaited_once_with([])
        self.assertIn("b", network.nodes)
        self.assertFalse(network.private)
        self.assertFalse(network.listeners)

    @unittest.skipUnless(importlib.util.find_spec("cryptography"), "requires bundled MLX Python")
    async def test_private_keys_live_only_for_continuously_approved_peers(self):
        network = net.Network(self.echo, "control")
        peer = "nAb-9_" + "Z" * 122
        with patch.object(net, "inventory", return_value={}), patch.object(network, "refresh"), \
                patch.object(nativ_cluster, "revoke") as revoke:
            await network.configure(dict(enabled=True, paired=["b", peer], sequence=1))
            original, retained = network.private["b"], network.private[peer]
            self.assertIsNot(original, retained)
            await network.configure(dict(enabled=True, paired=[peer, "b"], target="b", sequence=2))
            self.assertIs(network.private["b"], original)
            network.pending["b"] = network.connected["b"] = dict(key="test")
            work = Mock()
            network.calls[work] = "b"
            await network.configure(dict(enabled=True, paired=[peer], sequence=4))
            revoke.assert_called_once_with("b")
            work.cancel.assert_called_once()
            for state in (network.private, network.connected, network.pending):
                self.assertNotIn("b", state)
            for sequence in (3, 4):
                await network.configure(dict(enabled=True, paired=["b"], sequence=sequence))
                self.assertEqual(set(network.private), {peer})
            await network.configure(dict(enabled=True, paired=["b", peer], sequence=5))
            self.assertIsNot(original, network.private["b"])
            self.assertIs(retained, network.private[peer])
            await network.configure(dict(enabled=False, paired=[peer, "b"], sequence=6))
            self.assertFalse(network.private)
            self.assertFalse(network.enabled)
            await network.configure(dict(enabled=True, paired=[peer], sequence=7))
            self.assertIsNot(retained, network.private[peer])

    @unittest.skipUnless(importlib.util.find_spec("cryptography"), "requires bundled MLX Python")
    async def test_mutual_key_exchange_and_revocation(self):
        from cryptography.hazmat.primitives.asymmetric.x25519 import X25519PrivateKey
        from fastapi import FastAPI
        a, b = self.network, net.Network(FastAPI(), "second")
        a.app = FastAPI()
        b.enabled = True
        b.nodes = {"a": a.me}
        b.me = a.nodes["b"]
        b.listeners = {"100.64.10.2": True}
        a.private = {"b": X25519PrivateKey.generate()}
        b.private = {"a": X25519PrivateKey.generate()}
        a.connected = {}
        async with self.client(b.gateway, "100.64.10.1") as ca, self.client(a.gateway) as cb:
            await asyncio.gather(a.handshake(ca, "b"), b.handshake(cb, "a"))
            token = a.connected["b"]["key"]
            self.assertEqual(token, b.connected["a"]["key"])
            self.assertNotEqual(token, "server-only")
            headers = dict(authorization="Bearer " + token)
            self.assertEqual((await cb.get("/v1/amsi/catalog", headers=headers)).status_code, 200)
            async def revoke_before_catalog_arrives(response):
                if response.request.url.path == "/v1/amsi/catalog":
                    a.revoke("b")
            ca.event_hooks["response"].append(revoke_before_catalog_arrives)
            await a.handshake(ca, "b")
            self.assertNotIn("b", a.connected)
            self.assertNotIn("b", a.private)
            self.assertEqual((await cb.get("/v1/amsi/catalog", headers=headers)).status_code, 403)

    @unittest.skipUnless(importlib.util.find_spec("cryptography"), "requires bundled MLX Python")
    async def test_one_sided_restart_reconnects_without_reusing_the_old_credential(self):
        from fastapi import FastAPI

        async def server(me, other):
            network = net.Network(FastAPI(), "control")
            network.me, network.nodes = me, {other["id"]: other}
            network.listeners = {me["ips"][0]: True}
            with patch.object(net, "inventory", return_value={}), patch.object(network, "refresh"):
                await network.configure(dict(enabled=True, paired=[other["id"]], sequence=1))
            return network

        pro, air = self.network.me, self.network.nodes["b"]
        b = await server(air, pro)
        original = b.private["a"]
        a = await server(pro, air)
        async with self.client(b.gateway, "100.64.10.1") as ca, self.client(a.gateway) as cb:
            await asyncio.gather(a.handshake(ca, "b"), b.handshake(cb, "a"))
            previous = b.connected["a"]["key"]
            headers = dict(authorization="Bearer " + previous)
            self.assertEqual((await ca.get("/v1/amsi/catalog", headers=headers)).status_code, 200)

            restarted = await server(pro, air)
            self.assertIsNot(a.private["b"], restarted.private["b"])

            async def restart_before_old_catalog_arrives(response):
                if response.request.url.path == "/v1/amsi/catalog":
                    await restarted.handshake(ca, "b")
            cb.event_hooks["response"].append(restart_before_old_catalog_arrives)
            await b.handshake(cb, "a")
            self.assertIn("b", restarted.connected)
            self.assertNotIn("a", b.connected)
            async with self.client(restarted.gateway) as fresh:
                self.assertEqual((await ca.get("/v1/amsi/catalog", headers=headers)).status_code, 403)
                await b.handshake(fresh, "a")
                self.assertIs(b.private["a"], original)
                current = b.connected["a"]["key"]
                self.assertTrue(current == restarted.connected["b"]["key"])
                self.assertFalse(previous == current)
                for client in (ca, fresh):
                    self.assertEqual((await client.get("/v1/amsi/catalog", headers=headers)).status_code, 403)
                    result = await client.get("/v1/amsi/catalog", headers=dict(authorization="Bearer " + current))
                    self.assertEqual(result.status_code, 200)

    async def test_incoming_is_bound_to_source_and_installed_model(self):
        body = {"model": "local/test", "messages": [{"role": "user", "content": "hi"}]}
        for ip, token in [("100.64.10.2", "wrong"), ("100.64.10.3", "pair"), ("192.168.1.2", "pair")]:
            async with self.client(self.network.gateway, ip, token) as c:
                self.assertEqual((await c.post("/v1/chat/completions", json=body)).status_code, 403)
        async with self.client(self.network.gateway) as c:
            for path in ["/v1/cluster/start", "/v1/amsi/configure", "/v1/amsi/unload-idle", "/v1/music/configuration", "/unload"]:
                self.assertEqual((await c.post(path, json=body)).status_code, 403)
            for unsafe in [dict(body, model="/tmp/other"), dict(body, adapter_path="/tmp/adapter"),
                           dict(body, output_dir="/tmp/out"), dict(body, response_format="path"),
                           dict(body, prompt_expansion_model="/tmp/other"),
                           dict(body, image=["data:image/png;base64,AAAA", "/Users/other/a.png"]),
                           dict(body, input=[{"image_url": {"url": "file:///Users/other"}}])]:
                self.assertGreaterEqual((await c.post("/v1/chat/completions", json=unsafe)).status_code, 400)
            result = await c.post("/v1/chat/completions", json=body)
            self.assertEqual(result.json()["model"], "local/test")
            self.assertNotIn(self.path, result.text)
            self.assertEqual(len(self.calls), 1)
            self.assertEqual(self.calls[0]["amsi_peer"], "b")
            self.assertEqual(dict(self.calls[0]["headers"])[b"authorization"], b"Bearer server-only")

    async def test_binary_speech_response_is_preserved(self):
        from starlette.responses import Response
        samples = b"RIFF\x00\xff" + self.path.encode()
        self.network.app = Response(samples, media_type="audio/wav")
        async with self.client(self.network.gateway) as c:
            response = await c.post("/v1/audio/speech", json={"model": "local/test", "input": "hi"})
            self.assertEqual(response.content, samples)

    async def test_paired_audio_preserves_family_revision_and_public_ids(self):
        from starlette.requests import Request
        from starlette.responses import JSONResponse
        root = Path(self.path)
        stt = "mlx-community/parakeet-tdt-0.6b-v3"
        diarizer = "nativ-community/Nemotron-3-Diarization"
        tts = "mlx-community/chatterbox-fp16"
        speaker = "nativ-community/SpeechBrain-ECAPA-VoxCeleb-20M"
        for repo in (stt, diarizer, tts, speaker):
            snapshot = root / ("models--" + repo.replace("/", "--")) / "snapshots" / ("a" * 40)
            snapshot.mkdir(parents=True)
            self.network.models[repo] = dict(id=repo, path=str(snapshot))
        seen = []
        async def receive_audio(scope, receive, send):
            request = Request(scope, receive)
            if request.headers["content-type"].startswith("multipart"):
                async with request.form() as form:
                    selected = {k: v for k, v in form.items() if k in ("model", "diarization_model")}
                    self.assertEqual(await form["file"].read(), b"test PCM")
            else:
                selected = {"model": (await request.json())["model"]}
            seen.append(selected)
            return await JSONResponse(selected)(scope, receive, send)
        self.network.app = receive_audio
        async with self.client(self.network.gateway) as client:
            for endpoint, repo in (("transcriptions", stt), ("translations", stt), ("diarizations", diarizer),
                                  ("speaker_embeddings", speaker), ("speech", tts)):
                fields = {"model": repo}
                if endpoint == "transcriptions":
                    fields["diarization_model"] = diarizer
                data = {"data": fields, "files": {"file": ("sample.pcm", b"test PCM")}}
                if endpoint == "speech":
                    data = {"json": fields}
                response = await client.post("/v1/audio/" + endpoint, **data)
                self.assertEqual(response.status_code, 200)
                self.assertEqual(response.json(), fields)
                for key, alias in seen[-1].items():
                    expected = fields[key]
                    self.assertEqual(Path(alias).name, expected.split("/")[-1])
                    self.assertEqual(Path(alias).resolve(), Path(self.network.models[expected]["path"]).resolve())
                    self.assertFalse(Path(alias).is_relative_to(root))
        self.assertEqual(seen[0]["model"], seen[1]["model"])
        self.assertEqual(seen[0]["diarization_model"], seen[2]["model"])

    async def test_phone_image_edit_stays_on_mac_that_staged_the_file(self):
        router = routing.Router(self.echo, self.network)
        self.network.target = "b"
        payload = {"model": "local/test", "image": ["/tmp/photo.jpg"], "prompt": "Make it brighter"}
        with patch.object(routing, "choose") as choose:
            async with self.client(router, "127.0.0.1", "server-only") as client:
                answer = await client.post("/v1/images/edits", json=payload, headers={"x-amsi-image-route": "local"})
            choose.assert_not_called()
            self.assertEqual(answer.json(), payload)
            self.assertEqual(len(self.calls), 1)

    async def test_preferred_host_uses_authenticated_pair_for_every_model_and_returns_after_outage(self):
        state = self.network
        config = dict(enabled=True, target="prefer:b", paired=["b"], sequence=1,
                      models=[dict(id="local/test", path=self.path, capabilities=["text"])],
                      offlineChat=dict(selected="remote/test", path=self.path))
        with patch.object(state, "refresh"):
            with self.assertRaises(ValueError):
                await state.configure(dict(config, target="prefer:unknown"))
            await state.configure(config)
        pair = state.connected["b"]
        pair["catalog"]["memory"]["capacity_bytes"] = 0
        state.models["local/test"]["revision"] = "a" * 40
        pair["catalog"]["models"].append(dict(id="local/test", revision="b" * 40))
        routes = routing.INFERENCE | {routing.REALTIME, "/v1/amsi/translate/tts", "/v1/amsi/translate/realtime"}
        for path in routes:
            selected = routing.choose(state, "local/test", path, 8192, manual=True)
            self.assertEqual((selected["mode"], selected["device"]), ("peer", "b"), path)
        profile = dict(id="music-id", deployment="local")
        self.assertEqual(peer_media.select(profile, True), "b")
        pair["catalog"]["models"].pop()
        with self.assertRaises(ClusterError):
            routing.choose(state, "local/test", "/v1/chat/completions", 128)
        with self.assertRaises(GenerationError):
            peer_media.select(dict(profile, id="absent"), True)
        state.connected["another"] = state.connected.pop("b")
        for path in routes:
            self.assertEqual(routing.choose(state, "local/test", path, 0)["mode"], "local")
        self.assertIsNone(peer_media.select(profile, True))
        self.assertEqual(routing.choose(state, "remote/test", "/v1/chat/completions", 128)["repo"], "local/test")
        for route in ["/v1/embeddings", "/v1/audio/speech", "/v1/images/edits"]:
            with self.assertRaises(ClusterError):
                routing.choose(state, "remote/test", route, 128)
        state.connected["b"] = pair
        self.assertEqual(routing.choose(state, "remote/test", "/v1/chat/completions", 128)["device"], "b")
        self.assertEqual(peer_media.select(profile, True), "b")

    async def test_preference_blocks_local_overrides_early_launch_and_busy_fallback(self):
        state = self.network
        state.target = "prefer:b"
        state.starting = True
        router = routing.Router(self.echo, state)
        payload = {"model": "remote/test"}
        path = "/v1/chat/completions"
        headers = {"x-amsi-computer-route": "local", "x-amsi-control": "control"}
        async with self.client(router, "127.0.0.1", "server-only") as client:
            self.assertEqual((await client.post(path, json=payload)).status_code, 503)
            state.starting = False
            with patch.object(routing.Invocation, "context", return_value=128), patch.object(
                    routing, "forward", side_effect=ClusterError("busy", "busy", status=429)) as forward:
                for endpoint in [path, "/chat/completions", "/v1/audio/speech"]:
                    response = await client.post(endpoint, json=payload, headers=headers if endpoint == path else {})
                    self.assertEqual(response.status_code, 429)
                    self.assertEqual(forward.await_args.args[-1]["device"], "b")
                self.assertEqual((await client.post(path, json=payload, headers={"origin": "http://example.test"})).status_code, 403)
                self.assertEqual((await client.post(path, json=payload, headers=dict(headers, **{"x-amsi-computer-route": "draft"}))).status_code, 403)
        self.assertFalse(self.calls)

    async def test_host_inventory_is_available_only_to_authorized_local_apps(self):
        state = self.network
        state.target = "prefer:b"
        router = routing.Router(self.echo, state)
        async with self.client(router, "127.0.0.1", "server-only") as client:
            response = await client.get("/v1/models")
            self.assertEqual(response.headers["x-amsi-route"], "peer")
            self.assertEqual([item["id"] for item in response.json()["data"]], ["remote/test"])
            self.assertNotIn(self.path, response.text)
            for path in ["/v1/cluster/start", "/v1/meshes", "/internal/distributed/session"]:
                self.assertEqual((await client.post(path, json={})).status_code, 409)
        for address, token in [("127.0.0.1", "wrong"), ("100.64.10.2", "server-only")]:
            async with self.client(router, address, token) as client:
                self.assertEqual((await client.get("/v1/models")).status_code, 403)
        self.assertFalse(self.calls)

    async def test_only_a_failure_before_sending_can_use_an_installed_offline_chat_model(self):
        state = self.network
        state.target = "prefer:b"
        state.offline_chat = ("remote/test", "local/test")
        router = routing.Router(self.echo, state)
        path = "/v1/chat/completions"
        async def offline():
            state.connected.clear()
        async with self.client(router, "127.0.0.1", "server-only") as client:
            with patch.object(routing.Invocation, "context", return_value=128), patch.object(
                    state, "refresh", side_effect=offline), patch.object(httpx, "AsyncClient") as transport:
                stream = Mock()
                transport.return_value.__aenter__.return_value.stream = stream
                stream.side_effect = httpx.ReadError("already accepted")
                response = await client.post(path, json={"model": "remote/test"})
                self.assertEqual(response.status_code, 503)
                self.assertFalse(self.calls)
                stream.side_effect = httpx.ConnectError("unreachable")
                response = await client.post(path, json={"model": "remote/test", "messages": []})
                self.assertEqual(response.headers["x-amsi-route"], "local")
                self.assertEqual(response.json(), {"model": "local/test", "messages": []})
                self.assertEqual((await client.post(path, json={"model": "other/unknown"})).status_code, 409)
                self.assertEqual(len(self.calls), 1)

    def test_only_inline_pictures_are_materialized_on_the_host(self):
        import base64
        import io
        from PIL import Image
        image = io.BytesIO()
        Image.new("RGB", (4, 3)).save(image, format="PNG")
        inline = "data:image/png;base64," + base64.b64encode(image.getvalue()).decode()
        payload = routing.stage_pictures(json.dumps(dict(image=[inline])), self.path)
        file = Path(json.loads(payload)["image"][0])
        self.assertEqual(file.parent, Path(self.path))
        self.assertEqual(file.read_bytes(), image.getvalue())
        for invalid in [str(file), "https://example.test/photo", "data:image/png;base64,QQ=="]:
            with self.assertRaises(ValueError):
                routing.stage_pictures(json.dumps(dict(image=invalid)), self.path)

    def test_auto_and_explicit_routing(self):
        for path in routing.INFERENCE:
            self.assertEqual(routing.choose(self.network, "local/test", path, 128)["mode"], "local")
            self.assertEqual(routing.choose(self.network, "remote/test", path, 128)["device"], "b")
        self.network.target = "b"
        with self.assertRaises(ClusterError):
            routing.choose(self.network, "local/test", "/v1/embeddings", 512)
        self.network.target = "local"
        self.assertEqual(routing.choose(self.network, "local/test", "/v1/embeddings", 128)["mode"], "local")

    def test_auto_output_reuses_a_split_smaller_than_the_cold_probe(self):
        self.network.target = "split"
        repo = "remote/test"
        decision = dict(repo=repo, mode="split", context_tokens=2048, revision="a"*40,
                        ranks=[dict(node=None), dict(node="b")])
        session = nativ_cluster.SplitSession(decision, {}, [])
        session.ready.set()
        with patch.object(nativ_cluster, "_session", session), \
                patch.object(nativ_cluster, "plan_model", return_value={"mode": "unavailable"}) as plan:
            for path in ("/v1/responses/input_tokens", "/v1/responses", "/v1/chat/completions"):
                self.assertEqual(routing.choose(self.network, repo, path, 65536, flexible=True), decision)
            plan.assert_not_called()
            self.assertEqual(routing.choose(self.network, repo, "/v1/responses", 65536)["mode"], "unavailable")
            plan.assert_called_once()

    async def test_auto_output_routes_by_host_fit_and_preserves_chat_controls(self):
        body = dict(model="remote/test", nativ_max_output=True, max_tokens=262144, enable_thinking=True,
                    reasoning_effort="xhigh", presence_penalty=1.5, frequency_penalty=0.25)
        router = routing.Router(self.echo, self.network)
        async with self.client(router, "127.0.0.1", "server-only") as client:
            original = httpx.AsyncClient
            with patch.object(routing.Invocation, "context", return_value=262144), \
                    patch.object(routing, "estimate", side_effect=lambda _, path, tokens: tokens * 1024**2) as estimate, \
                    patch.object(httpx, "AsyncClient", side_effect=lambda **opts: original(
                        transport=httpx.ASGITransport(app=self.echo), **opts)):
                for path in ("/v1/chat/completions", "/v1/responses", "/v1/responses/input_tokens"):
                    if path == "/v1/responses":
                        body["max_output_tokens"] = body.pop("max_tokens")
                    response = await client.post(path, json=body)
                    self.assertEqual(response.headers["x-amsi-route"], "peer")
                    self.assertEqual(response.json(), body)
                    self.assertEqual(estimate.call_args.args[-1], 4096)

    def test_multipart_rewrites_only_model_field(self):
        raw = b'--b\r\nContent-Disposition: form-data; name="model"\r\n\r\nlocal/test\r\n--b\r\nfile: local/test\r\n--b--\r\n'
        request = routing.Invocation(raw, "multipart/form-data; boundary=b")
        self.assertEqual(request.model, "local/test")
        self.assertEqual(request.with_model("remote/test"), raw.replace(b"local/test", b"remote/test", 1))

    async def test_proxy_forwards_only_pair_bearer_preserving_stream(self):
        from starlette.responses import StreamingResponse
        async def stream(scope, receive, send):
            h = dict(scope["headers"])
            self.assertEqual(h[b"authorization"], b"Bearer pair")
            self.assertNotIn(b"x-amsi-control", h)
            async def parts():
                yield b"data: hello\n\n"
                yield b"data: [DONE]\n\n"
            await StreamingResponse(parts(), media_type="text/event-stream",
                                    headers={"x-mlx-continuation": "1"})(scope, receive, send)
        router = routing.Router(self.echo, self.network)
        async with self.client(router, "127.0.0.1", "server-only") as c:
            original = httpx.AsyncClient
            with patch.object(routing.Invocation, "context", return_value=4096), patch.object(httpx, "AsyncClient",
                    side_effect=lambda **opts: original(transport=httpx.ASGITransport(app=stream), **opts)):
                r = await c.post("/v1/chat/completions", json={"model": "remote/test", "stream": True},
                                 headers={"x-amsi-control": "control"})
                self.assertEqual(r.content, b"data: hello\n\ndata: [DONE]\n\n")
                self.assertEqual(r.headers["x-amsi-route"], "peer")
                self.assertEqual(r.headers["x-mlx-continuation"], "1")
        self.assertFalse(self.calls)

    async def test_command_routes_require_this_local_session_and_never_switch_macs(self):
        router = routing.Router(self.echo, self.network)
        self.network.target = "b"
        path = "/v1/chat/completions"
        headers = {"x-amsi-control": "control", "x-amsi-computer-route": "local"}
        body = {"model": "local/test"}
        async with self.client(router, "100.64.10.2", "server-only") as c:
            self.assertEqual((await c.post(path, json=body, headers=headers)).status_code, 403)
        async with self.client(router, "127.0.0.1", "server-only") as c:
            for extra in [{"x-amsi-control": ""}, {"Origin": "https://example.com"}]:
                self.assertEqual((await c.post(path, json=body, headers={**headers, **extra})).status_code, 403)
            self.assertEqual((await c.post(path, json=body, headers=headers)).json(), body)
            for target in ["missing", "http://example.com", "", "draft", "b"]:
                headers["x-amsi-computer-route"] = target
                self.assertGreaterEqual((await c.post(path, json=body, headers=headers)).status_code, 400)
            self.network.target = "local"
            headers["x-amsi-computer-route"] = "b"
            original = httpx.AsyncClient
            with patch.object(httpx, "AsyncClient", side_effect=lambda **opts: original(
                    transport=httpx.ASGITransport(app=self.echo), **opts)):
                response = await c.post(path, json={"model": "remote/test"}, headers=headers)
                self.assertEqual(response.headers["x-amsi-route"], "peer")
            self.assertEqual(len(self.calls), 2)
            remote = dict(self.calls[-1]["headers"])
            self.assertEqual(remote[b"authorization"], b"Bearer pair")
            self.assertNotIn(b"x-amsi-control", remote)
            self.assertNotIn(b"x-amsi-computer-route", remote)
            self.network.connected.clear()
            self.assertEqual((await c.post(path, json={"model": "remote/test"}, headers=headers)).status_code, 503)

    async def test_draft_pins_only_a_resident_idle_model_for_one_request(self):
        from nativ_generation import host_admission
        models = host_admission.ModelMemory(None)
        models.models["text_generation"] = {"identity": ("local/test",)}
        router = routing.Router(self.echo, self.network)
        headers = {"x-amsi-control": "control", "x-amsi-computer-route": "draft"}
        path = "/v1/chat/completions"
        with patch.object(host_admission, "_MANAGER", Mock(models=models)):
            async with self.client(router, "127.0.0.1", "server-only") as c:
                for body in [{"model": "other/test"}, {"model": "local/test", "tools": ["tool"]}, [], {}]:
                    self.assertEqual((await c.post(path, json=body, headers=headers)).status_code, 403)
                body = {"model": "local/test"}
                models.rows["busy"] = True
                self.assertEqual((await c.post(path, json=body, headers=headers)).status_code, 403)
                models.rows.clear()
                self.assertEqual((await c.post(path, json=body, headers=headers)).json(), body)
                self.assertFalse(models.work)
                self.assertEqual(len(self.calls), 1)

    async def test_disconnect_cancels_the_forwarded_task(self):
        from starlette.requests import Request
        stopped = asyncio.Event()
        async def block():
            try:
                await asyncio.Event().wait()
            finally:
                stopped.set()
        async def read():
            return {"type": "http.disconnect"}
        await routing.until_disconnect(Request({"type": "http"}, read), asyncio.create_task(block()))
        self.assertTrue(stopped.is_set())

    def test_paired_media_only_uses_qualified_local_profiles(self):
        p = {"id": "music-id", "deployment": "local"}
        self.assertIsNone(peer_media.select(p, True))
        self.assertEqual(peer_media.select(p, False), "b")
        self.assertIsNone(peer_media.select(dict(p, deployment="cloud"), False))
        self.network.target = "b"
        with self.assertRaises(GenerationError):
            peer_media.select(dict(p, id="absent"), True)

    def test_paired_media_stream_digest_and_cancel(self):
        audio = b"audio-candidate"
        context = Mock(output_dir=Path(self.path))
        def stream():
            for value in ({"stage": "generating"}, {"suffix": ".wav", "parameters": {},
                                                    "sha256": hashlib.sha256(audio).hexdigest()}):
                yield json.dumps(value).encode() + b"\n"
            yield audio
        worker = peer_media.PairedWorker("b")
        pair = self.network.connected["b"]
        result = worker.receive(stream(), context, "music", pair)
        self.assertEqual(result.path.read_bytes(), audio)
        self.network.revoke("b")
        with self.assertRaises(GenerationError):
            worker.receive(stream(), context, "music", pair)
