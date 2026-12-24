"""Exercise the actual HTTP bridge against an isolated native-listener double."""
import json
import os
from pathlib import Path
import sys
import tempfile
import threading
import unittest
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "PythonDistribution/Overlay"))
try:
    from fastapi import FastAPI
    from fastapi.testclient import TestClient
    from nativ_generation import apps
except ImportError:
    apps = None


@unittest.skipUnless(apps, "Requires the app's FastAPI runtime")
class AppTransportTests(unittest.TestCase):
    def setUp(self):
        requests = self.requests = []

        class Native(BaseHTTPRequestHandler):
            def log_message(self, *args):
                pass

            def do_GET(self):
                data = self.rfile.read(int(self.headers.get("content-length", 0)))
                requests.append((self.command, self.path, self.headers, data))
                self.send_response(409 if self.path.endswith("/answer") else 200)
                self.send_header("Content-Type", "application/octet-stream")
                self.send_header("X-Amsi-Name", "file.mov")
                self.send_header("X-Amsi-Control", "private")
                self.send_header("Content-Length", str(len(data)))
                self.end_headers()
                self.wfile.write(data)

            do_POST = do_DELETE = do_GET

        server = ThreadingHTTPServer(("127.0.0.1", 0), Native)
        threading.Thread(target=server.serve_forever, kwargs={"poll_interval": 0.02}, daemon=True).start()
        self.addCleanup(server.server_close)
        self.addCleanup(server.shutdown)
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.file = Path(temp.name) / "app.json"
        self.file.write_text(json.dumps({"port": server.server_port, "key": "a" * 48, "apps": apps.PREFIX}))
        self.file.chmod(0o600)
        env = patch.dict(os.environ, NATIV_APP_DESCRIPTOR=str(self.file), MLX_VLM_SERVER_API_KEY="")
        env.start()
        self.addCleanup(env.stop)
        self.app = FastAPI()
        apps.install(self.app)
        self.client = TestClient(self.app, client=("127.0.0.1", 4100))
        self.addCleanup(self.client.close)

    def test_only_local_non_browser_apps_and_no_open_connect(self):
        path = apps.PREFIX + "capabilities"
        self.assertIn(apps.PREFIX + "computer/task", self.app.openapi()["paths"])
        with TestClient(self.app, client=("192.0.2.1", 4100)) as remote:
            self.assertEqual(remote.get(path).status_code, 403)
        self.assertEqual(self.client.get(path, headers={"Origin": "null"}).status_code, 403)
        self.assertEqual(self.client.post(apps.PREFIX + "connect").status_code, 401)
        self.assertEqual(self.client.post(apps.PREFIX + "computer/task").status_code, 401)
        self.assertEqual(self.client.post(apps.PREFIX + "api/%2Ftask", headers={"X-Amsi-Key": "x"*43}).status_code, 400)
        self.assertEqual(self.requests, [])
        self.assertEqual(self.client.get(path).status_code, 200)
        self.assertIsNone(self.requests[0][2].get("authorization"))
        self.file.chmod(0o644)
        self.assertEqual(self.client.get(path).status_code, 503)

    def test_server_credential_only_gets_a_consent_request(self):
        os.environ["MLX_VLM_SERVER_API_KEY"] = "server"
        path = apps.PREFIX + "connect"
        headers = {"Authorization": "Bearer server"}
        self.assertEqual(self.client.post(path).status_code, 401)
        self.assertEqual(self.client.post(path, headers=headers, content=bytes(65537)).status_code, 413)
        self.assertEqual(self.client.post(path, headers=headers, content=b"offer").content, b"offer")
        self.assertEqual(self.requests[0][2]["authorization"], "Bearer " + "a"*48)
        self.assertEqual(self.client.post(apps.PREFIX + "computer/task", headers=headers).status_code, 401)
        self.assertEqual(len(self.requests), 1)

    def test_stream_keeps_signed_target_media_and_status_without_control_or_cookie(self):
        path = apps.PREFIX + "mac/recordings/upload/uuid/0?name=a%20b&last=1"
        content = bytes(range(256)) * 3000
        headers = {"X-Amsi-Key": "k"*43, "X-Amsi-Sign": "signature", "X-Amsi-Time": "time", "X-Amsi-Nonce": "nonce",
                   "X-Amsi-Control": "private", "Cookie": "private", "X-Nativ-Store-ID": "one", "Idempotency-Key": "two"}
        response = self.client.post(path, headers=headers, content=content)
        self.assertEqual(response.status_code, 200)
        self.assertEqual(response.content, content)
        self.assertEqual(response.headers["x-amsi-name"], "file.mov")
        self.assertNotIn("x-amsi-control", response.headers)
        method, target, sent, body = self.requests[0]
        self.assertEqual((method, target, body), ("POST", path, content))
        self.assertEqual(sent["Authorization"], "Bearer " + "k"*43)
        self.assertFalse(any(sent.get(h) for h in ["cookie", "x-amsi-control", "x-amsi-key"]))
        for name in ("X-Amsi-Sign", "X-Amsi-Time", "X-Amsi-Nonce", "X-Nativ-Store-ID", "Idempotency-Key"):
            self.assertEqual(sent[name], headers[name])
        self.assertEqual(self.client.post(apps.PREFIX + "computer/answer", headers=headers).status_code, 409)
        self.assertEqual(self.client.delete(apps.PREFIX + "mac/documents/uuid", headers=headers).status_code, 200)
