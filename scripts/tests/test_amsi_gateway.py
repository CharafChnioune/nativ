"""Offline integration of two complete embedded apps, replacing only Tailscale identity and addresses."""
import ipaddress
import json
import os
from pathlib import Path
import secrets
import socket
import sys
import tempfile
import time
import unittest

OVERLAY = Path(__file__).resolve().parents[2] / "PythonDistribution/Overlay"


def run_fixture():
    import nativ_peers as net
    import nativ_server
    name, other = os.environ["QA_DEVICE"], os.environ["QA_PEER"]
    gateway, destination = int(os.environ["QA_GATEWAY"]), int(os.environ["QA_DESTINATION"])
    # All listeners stay on loopback. Independent ephemeral ports stand in for two IPs.
    net.NETWORKS = (ipaddress.ip_network("127.0.0.0/8"), net.NETWORKS[1])
    net.PORT = gateway
    net.url = lambda ip: f"http://127.0.0.1:{destination}"
    net.local_url = lambda ipv6=False: f"http://127.0.0.1:{gateway}"
    def record(identity):
        return dict(id=identity, name=identity, ips=["127.0.0.1"], online=True)
    net.discover = lambda: (record(name), {other: record(other)})
    nativ_server.main()


@unittest.skipUnless(os.getenv("NATIV_CLUSTER_MLX_TEST") == "1", "requires the bundled macOS runtime")
class GatewayInferenceTests(unittest.TestCase):
    def test_on_demand_peer_and_split_with_only_one_cached_snapshot(self):
        import httpx
        from contextlib import ExitStack
        from unittest.mock import patch
        sys.path.insert(0, str(Path(__file__).parent))
        from test_cluster_runtime import fixture, REPO, wait_ready, chat, process
        sys.path.pop(0)
        with ExitStack() as stack:
            folder = Path(stack.enter_context(tempfile.TemporaryDirectory(prefix="amsi-gateway-test-")))
            env = dict(os.environ, HF_HUB_OFFLINE="1", TRANSFORMERS_OFFLINE="1", HF_HUB_DISABLE_TELEMETRY="1",
                       APC_ENABLED="0", PYTHONPATH=str(OVERLAY), PYTHONDONTWRITEBYTECODE="1")
            with patch.dict(os.environ, env):
                revision = fixture(folder/"a"/"hub")
            path = folder/"a"/"hub"/"models--nativ-qa--tiny-ministral"/"snapshots"/revision
            with ExitStack() as sockets:
                ports = []
                for _ in range(4):
                    listener = sockets.enter_context(socket.socket())
                    listener.bind(("127.0.0.1", 0))
                    ports.append(listener.getsockname()[1])
            clients, configs, keys = {}, {}, {}
            for i, (name, other) in enumerate([("a", "b"), ("b", "a")]):
                root = folder/name
                (root/"hub").mkdir(exist_ok=True, parents=True)
                control, token = secrets.token_hex(32), secrets.token_hex(32)
                keys[name] = token
                opts = dict(env, QA_DEVICE=name, QA_PEER=other, QA_GATEWAY=str(ports[2+i]),
                            QA_DESTINATION=str(ports[3-i]), NATIV_PEER_SESSION=control,
                            HF_HUB_CACHE=str(root/"hub"), MLX_PLATFORM_ANALYTICS_DB_PATH=str(root/"analytics"),
                            NATIV_GENERATION_ROOT=str(root/"generation"), NATIV_COMPUTE_LEASE_PATH=str(root/"compute.lock"),
                            MLX_VLM_SERVER_API_KEY=token, NATIV_GENERATION_API_KEY=secrets.token_hex(16))
                args = [__file__, "--host", "127.0.0.1", "--port", str(ports[i]), "--max-kv-size", "128"]
                child = stack.enter_context(process(args, opts, root/"server.log"))
                origin = f"http://127.0.0.1:{ports[i]}"
                wait_ready(origin, token, "/v1/models", child)
                clients[name] = stack.enter_context(httpx.Client(base_url=origin, trust_env=False, timeout=60, headers={
                    "authorization": "Bearer " + token, "x-amsi-control": control}))
                configs[name] = dict(enabled=True, target="auto", sequence=0, paired=[other],
                    models=[dict(id=REPO, path=str(path), capabilities=["text"], bytes=path.stat().st_size)] if not i else [])

            def configure(name, **changes):
                configs[name].update(changes)
                configs[name]["sequence"] += 1
                response = clients[name].post("/v1/amsi/configure", json=configs[name])
                response.raise_for_status()
                return response.json()
            a, b = clients["a"], clients["b"]
            configure("a")
            configure("b")
            self.assertTrue(configure("a")["devices"][0]["catalog"])
            for c in (a, b):
                self.assertFalse(c.get("/health").json()["loaded_models"])
                self.assertEqual(c.get("/v1/amsi/memory").json()["reserved_bytes"], 0)
            baseline = chat(str(a.base_url).rstrip("/"), keys["a"])
            self.assertEqual(chat(str(b.base_url).rstrip("/"), keys["b"], stream=True), baseline)
            def automatic_output(client, route):
                # The sender's ceiling is larger than both the model and the host's 128-token KV.
                body = dict(model=REPO, nativ_max_output=True, nativ_context_limit=100,
                            temperature=0, enable_thinking=False,
                            presence_penalty=0.1, frequency_penalty=0.1, reasoning_effort="off")
                for endpoint, options in (
                    ("chat/completions", dict(max_tokens=262144, messages=[dict(role="user", content="hello")],
                                              context_management=[])),
                    ("responses", dict(max_output_tokens=262144, input="hello",
                                       context_management=[dict(type="compaction", compact_threshold=96)])),
                ):
                    response = client.post("/v1/" + endpoint, json={**body, **options})
                    self.assertEqual(response.status_code, 200, response.text)
                    self.assertEqual(response.headers["x-amsi-route"], route)
                    usage = response.json()["usage"]
                    self.assertGreater(usage["total_tokens"], 0)
                    self.assertLessEqual(usage["total_tokens"], 100)
            automatic_output(b, "peer")
            self.assertFalse(b.get("/health").json()["loaded_models"])
            self.assertTrue(a.post("/v1/amsi/unload-idle", json={}).json()["unloaded"])
            configure("a", target="split")
            plan = a.post("/v1/amsi/preview", json={"model": REPO, "context": 128}).json()
            self.assertEqual(plan.get("mode"), "split", plan)
            self.assertGreater(plan["peer_transfer_bytes"], 0)
            self.assertEqual(plan["download_bytes"], 0)
            self.assertEqual(chat(str(a.base_url).rstrip("/"), keys["a"], stream=True), baseline)
            self.assertEqual(chat(str(a.base_url).rstrip("/"), keys["a"]), baseline)
            automatic_output(a, "split")
            self.assertTrue(a.post("/v1/amsi/unload-idle", json={}).json()["unloaded"])
            for c in (a, b):
                self.assertEqual(c.get("/v1/amsi/memory").json()["reserved_bytes"], 0)
            self.assertFalse(configure("a", enabled=False, target="auto", paired=[])["listening"])


if __name__ == "__main__":
    if os.environ.get("QA_DEVICE"):
        run_fixture()
    else:
        unittest.main()
