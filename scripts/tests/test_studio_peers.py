"""Two independent peer gateways with their real ASGI routers, no live tailnet."""
import asyncio
import base64
import hashlib
import json
import tempfile
from pathlib import Path
import sys
import unittest
from unittest.mock import patch
import uuid

import httpx

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "PythonDistribution/Overlay"))
import nativ_peers
import nativ_routing
from nativ_generation import peer_studio
sys.path.pop(0)


class StudioPeerTests(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        def mac(owner, ip, peer, other_ip, memory):
            async def no_inference(*args):
                self.fail("Studio sync must not enter the model server")

            service = nativ_peers.Network(no_inference, "control")
            service.enabled = True
            service.me = dict(id=owner, ips=[ip])
            service.nodes = {peer: dict(id=peer, ips=[other_ip])}
            service.private = {peer: object()}
            service.connected = {peer: dict(url=nativ_peers.url(other_ip), key="approved",
                                            catalog={"memory": {"physical_bytes": memory << 30}})}
            return service

        self.pro = mac("pro", "100.64.1.1", "air", "100.64.1.2", 16)
        self.air = mac("air", "100.64.1.2", "pro", "100.64.1.1", 128)
        self.nodes = {peer: str(uuid.uuid4()) for peer in (self.pro, self.air)}
        self.client = httpx.AsyncClient

    def control(self, host, ip="127.0.0.1", token="control"):
        router = nativ_routing.Router(host.app, host)
        return self.client(transport=httpx.ASGITransport(app=router, client=(ip, 123)),
                           base_url="http://localhost", headers={"x-amsi-control": token})

    def remote(self, host, ip="100.64.1.2", token="approved"):
        return self.client(transport=httpx.ASGITransport(app=host.gateway, client=(ip, 123)),
                           base_url="http://tail", headers={"Authorization": "Bearer " + token})

    def envelope(self, host, snapshot=b'{"content":"A"}', seen=None):
        return dict(node=self.nodes[host], paired=sorted(host.private),
                    snapshot=base64.b64encode(snapshot).decode("ascii"), seen=seen or {})

    async def exchange(self, host, envelope=None, hook=None):
        peer = self.air if host == self.pro else self.pro

        def client(**kw):
            self.assertFalse(kw["trust_env"])
            self.assertFalse(kw["follow_redirects"])
            hooks = {"response": [hook]} if hook else {}
            transport = httpx.ASGITransport(app=peer.gateway, client=(host.me["ips"][0], 123))
            return self.client(**kw, transport=transport, event_hooks=hooks)

        async with self.control(host) as local:
            with patch.object(httpx, "AsyncClient", side_effect=client):
                return await local.post("/v1/amsi/studio-sync", json=envelope or self.envelope(host))

    async def test_publish_pull_both_ways_and_revalidate_unchanged(self):
        source = b'{"slots":[1,2],"archive":"Pro"}'
        first = await self.exchange(self.pro, self.envelope(self.pro, source))
        self.assertEqual(first.json(), {"peers": []})
        second = await self.exchange(self.air)
        peer, = second.json()["peers"]
        self.assertEqual(peer["id"], "pro")
        self.assertEqual(peer["node"], self.nodes[self.pro])
        self.assertEqual(peer["memory"], 128 << 30)
        self.assertEqual(base64.b64decode(peer["snapshot"]), source)
        self.assertNotIn("approved", second.text)
        self.assertNotIn("100.64", second.text)
        self.assertNotIn("control", second.text)

        seen = {"pro": peer["tag"]}
        cached, = (await self.exchange(self.air, self.envelope(self.air, seen=seen))).json()["peers"]
        self.assertEqual(cached["tag"], peer["tag"])
        self.assertNotIn("snapshot", cached)
        reverse, = (await self.exchange(self.pro)).json()["peers"]
        self.assertEqual(reverse["id"], "air")
        self.assertEqual(reverse["memory"], 16 << 30)
        changed, = (await self.exchange(self.air, self.envelope(self.air, seen=seen))).json()["peers"]
        self.assertNotEqual(changed["tag"], peer["tag"])
        self.assertIn("snapshot", changed)

    async def test_only_local_session_can_publish_and_connected_pair_can_read(self):
        for addr, token in [("100.64.1.2", "control"), ("::1", ""), ("127.0.0.1", "wrong")]:
            async with self.control(self.pro, addr, token) as client:
                self.assertEqual((await client.post("/v1/amsi/studio-sync", json=self.envelope(self.pro))).status_code, 403)
        self.assertIsNone(self.pro.studio_publication)
        await self.exchange(self.pro)
        for addr, token in [("100.64.1.2", ""), ("100.64.1.3", "approved"), ("127.0.0.1", "approved")]:
            async with self.remote(self.pro, addr, token) as client:
                self.assertEqual((await client.get("/v1/amsi/studio")).status_code, 403)
        async with self.remote(self.pro) as client:
            for path in ("/v1/amsi/studio-sync", "/v1/amsi/studio"):
                self.assertEqual((await client.post(path, json=self.envelope(self.air))).status_code, 403)
            self.assertEqual((await client.get("/v1/amsi/studio", headers={"origin": "http://example.org"})).status_code, 403)
            read = await client.get("/v1/amsi/studio")
            self.assertEqual(read.status_code, 200)
            self.assertEqual(read.headers["Cache-Control"], "no-store")
            self.assertEqual(read.json(), {"content": "A"})
            self.pro.studio_publication["expires"] = 0
            self.assertEqual((await client.get("/v1/amsi/studio")).status_code, 204)
            self.pro.revoke("air")
            self.assertIsNone(self.pro.studio_publication)
            self.assertEqual((await client.get("/v1/amsi/studio")).status_code, 403)

    async def test_unpair_during_fetch_discards_reply(self):
        await self.exchange(self.pro)

        async def unpair(reply):
            self.assertEqual(reply.status_code, 200)
            self.air.revoke("pro")

        result = await self.exchange(self.air, hook=unpair)
        self.assertEqual(result.status_code, 409)
        self.assertIsNone(self.air.studio_publication)
        self.assertNotIn("snapshot", result.text)

    async def test_reject_stale_malformed_or_oversize_publications(self):
        data = self.envelope(self.pro)
        async with self.control(self.pro) as client:
            for bad in ([], dict(data, node=None), dict(data, snapshot=["bad"]),
                        dict(data, snapshot="@*"), dict(data, seen=False)):
                response = await client.post("/v1/amsi/studio-sync", json=bad)
                self.assertEqual(response.status_code, 422)
            stale = await client.post("/v1/amsi/studio-sync", json=dict(data, paired=["removed"]))
            self.assertEqual(stale.status_code, 409)
            with patch.object(peer_studio, "MAX_SNAPSHOT", 2):
                response = await client.post("/v1/amsi/studio-sync", json=data)
                self.assertEqual(response.status_code, 413)
            with patch.object(peer_studio, "MAX_REQUEST", 2):
                response = await client.post("/v1/amsi/studio-sync", json=data)
                self.assertEqual(response.status_code, 413)
            self.assertIsNone(self.pro.studio_publication)

    async def test_simultaneous_start_eventually_sees_both_active_studios(self):
        def client(**kw):
            def transport(host, ip):
                return httpx.ASGITransport(app=host.gateway, client=(ip, 123))
            return self.client(**kw, mounts={
                nativ_peers.url("100.64.1.1"): transport(self.pro, "100.64.1.2"),
                nativ_peers.url("100.64.1.2"): transport(self.air, "100.64.1.1"),
            })

        async with self.control(self.pro) as pro, self.control(self.air) as air:
            with patch.object(httpx, "AsyncClient", side_effect=client):
                replies = await asyncio.gather(
                    pro.post("/v1/amsi/studio-sync", json=self.envelope(self.pro)),
                    air.post("/v1/amsi/studio-sync", json=self.envelope(self.air)),
                )
                self.assertEqual([r.status_code for r in replies], [200, 200])
        for host in (self.air, self.pro):
            result = await self.exchange(host)
            self.assertEqual(len(result.json()["peers"]), 1)

    async def transfer(self, file, offset, hook=None):
        def client(**kw):
            self.assertFalse(kw["trust_env"])
            self.assertFalse(kw["follow_redirects"])
            hooks = {"response": [hook]} if hook else {}
            transport = httpx.ASGITransport(app=self.pro.gateway, client=("100.64.1.2", 123))
            return self.client(**kw, transport=transport, event_hooks=hooks)

        async with self.control(self.air) as local:
            with patch.object(httpx, "AsyncClient", side_effect=client):
                return await local.post("/v1/amsi/studio-file", json=dict(id="pro", file=file, offset=offset))

    async def publish_file(self, contents):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        file = dict(id=str(uuid.uuid4()), project=str(uuid.uuid4()), version=str(uuid.uuid4()), run=str(uuid.uuid4()),
                    name="Oefenfilm.mp4", source=self.nodes[self.pro], destination=self.nodes[self.air], final=True,
                    digest=hashlib.sha256(contents).hexdigest(), bytes=len(contents))
        path = Path(directory.name, "AgentStudio", "Bestanden", file["project"], file["id"], file["name"])
        path.parent.mkdir(parents=True)
        path.write_bytes(contents)
        payload = self.envelope(self.pro, json.dumps({"files": [file]}).encode())
        payload["files"] = [dict(file=file, path=str(path))]
        self.assertEqual((await self.exchange(self.pro, payload)).status_code, 200)
        return path, file

    async def test_resumable_artifact_outside_snapshot(self):
        contents = b"a" * peer_studio.CHUNK + b"b" * peer_studio.MAX_SNAPSHOT + b"end"
        path, file = await self.publish_file(contents)
        peer, = (await self.exchange(self.air)).json()["peers"]
        snapshot = base64.b64decode(peer["snapshot"])
        self.assertLess(len(snapshot), 1024)
        self.assertNotIn(str(path).encode(), snapshot)
        downloaded = hashlib.sha256()
        for offset in range(0, len(contents), peer_studio.CHUNK):
            if offset == peer_studio.CHUNK:
                active = self.air.connected.pop("pro")
                self.assertEqual((await self.transfer(file, offset)).status_code, 403)
                self.air.connected["pro"] = active
            result = await self.transfer(file, offset)
            self.assertEqual(result.status_code, 200)
            self.assertEqual(result.json()["offset"], offset)
            downloaded.update(base64.b64decode(result.json()["chunk"]))
        self.assertEqual(downloaded.hexdigest(), file["digest"])

    async def test_file_bound_to_offer_current_pair_and_exact_version(self):
        path, file = await self.publish_file(b"Hello")
        for key in ["project", "version", "id", "run", "source"]:
            changed = dict(file, **{key: str(uuid.uuid4())})
            self.assertEqual((await self.transfer(changed, 0)).status_code, 409)
        for offset in (True, -1, 5, "1"):
            self.assertEqual((await self.transfer(file, offset)).status_code, 422)
        async with self.remote(self.pro, token="") as peer:
            self.assertEqual((await peer.get("/v1/amsi/studio-file")).status_code, 403)
        async with self.control(self.air, token="invalid") as local:
            self.assertEqual((await local.post("/v1/amsi/studio-file", json={})).status_code, 403)
        async with self.remote(self.pro) as peer:
            self.assertEqual((await peer.get("/v1/amsi/studio-file")).status_code, 404)
            self.assertEqual((await peer.post("/v1/amsi/studio-file", json={})).status_code, 403)
        outside = path.parent / "outside"
        path.rename(outside)
        path.symlink_to(outside)
        self.assertEqual((await self.transfer(file, 0)).status_code, 409)
        path.unlink()
        outside.rename(path)

        async def unpair(reply):
            self.assertEqual(reply.status_code, 200)
            self.air.revoke("pro")

        result = await self.transfer(file, 0, hook=unpair)
        self.assertEqual(result.status_code, 409)
        self.assertNotIn("chunk", result.text)
