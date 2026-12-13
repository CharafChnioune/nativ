"""Translation uses the existing wire protocol without loading a model at handshake."""
import base64
import os
from pathlib import Path
import sys
import tempfile
import threading
import socket
import time
import unittest
from concurrent.futures import ThreadPoolExecutor
from types import SimpleNamespace
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "PythonDistribution/Overlay"))
try:
    import nativ_speech_helper as speech
    from nativ_generation import peer_translation as routes
    from starlette.testclient import TestClient
    from starlette.websockets import WebSocketDisconnect
    import numpy as np
except ImportError:
    routes = None


@unittest.skipIf(routes is None, "requires the bundled server runtime")
class PeerTranslationTests(unittest.TestCase):
    def setUp(self):
        cache = tempfile.TemporaryDirectory()
        self.addCleanup(cache.cleanup)
        self.root = Path(cache.name)
        self.repo = "test/omni"
        self.folder = self.root / "nativ-translation/test--omni" / ("a" * 40) / "4bit"
        for name in ("config.json", "audio_tokenizer/config.json", "tokenizer.json",
                     "model.safetensors", "audio_tokenizer/model.safetensors"):
            path = self.folder / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(b"{}")
        self.network = SimpleNamespace(enabled=False, target="auto", connected={}, grants={}, models=routes.inventory(self.root))
        self.headers = {"authorization": "Bearer app-test", "x-amsi-model": self.repo, "x-amsi-precision": "4bit"}
        env = patch.dict(os.environ, {"NATIV_GENERATION_API_KEY": "app-test", "HF_HUB_CACHE": str(self.root)})
        env.start()
        self.addCleanup(env.stop)

    def app(self, incoming=False):
        async def handler(scope, receive, send):
            return await routes.dispatch(self.network, scope, receive, send, incoming=incoming)
        return handler

    def test_inventory_preserves_precision_without_reading_weights(self):
        record = self.network.models[self.repo]
        self.assertEqual(record["revision"], "a" * 40)
        self.assertEqual(record["precisions"], {"4bit": str(self.folder)})
        self.assertEqual(record["capabilities"], ["translation", "translation:4bit"])
        (self.folder / "audio_tokenizer/model.safetensors").unlink()
        self.assertEqual(routes.inventory(self.root), {})

    def test_loopback_auth_origin_and_precision_are_checked_before_loading(self):
        app = TestClient(self.app(), client=("127.0.0.1", 5000))
        for headers, status in [({}, 403), (dict(self.headers, origin="https://example.test"), 403),
                                (dict(self.headers, **{"x-amsi-precision": "8bit"}), 404)]:
            response = app.post(routes.PREFIX + "tts", headers=headers, json={})
            self.assertEqual(response.status_code, status)
        remote = TestClient(self.app(), client=("100.64.0.1", 5000))
        self.assertEqual(remote.post(routes.PREFIX + "tts", headers=self.headers).status_code, 403)

    def test_handshake_does_no_inference_and_explicit_turn_uses_selected_model(self):
        app = TestClient(self.app(), client=("127.0.0.1", 5000))
        calls = []
        class Engine:
            def hears(self, clip):
                calls.append("hears")
                return False
            def speak(self, *args):
                calls.append("speak")
                yield np.zeros(2, np.float32)

        with ThreadPoolExecutor(1) as pool:
            def service(folder):
                self.assertEqual(folder, self.folder)
                return speech.create_app(Engine(), pool, routes._SECRET)
            with patch.object(routes, "_local_service", service):
                with app.websocket_connect(routes.PREFIX + "realtime", headers=self.headers) as ws:
                    self.assertEqual(ws.receive_json()["type"], "session.created")
                    self.assertEqual(calls, [])
                    ws.send_json({"type": "input_audio_buffer.append", "audio": base64.b64encode(b"\x00\x00").decode()})
                    ws.send_json({"type": "input_audio_buffer.commit"})
                    self.assertEqual(ws.receive_json()["type"], "input_audio_buffer.committed")
                    self.assertEqual(calls, [])
                    ws.send_json({"type": "response.create"})
                    self.assertEqual(ws.receive_json()["type"], "response.created")
                    self.assertEqual(ws.receive_json()["response"]["status_details"]["reason"], "no_speech")
                response = app.post(routes.PREFIX + "tts", headers=self.headers,
                                    json={"input": "Hallo", "lang": "nl", "response_format": "pcm"})
                self.assertEqual(response.status_code, 200)
                self.assertEqual(len(response.content), 8)
                self.assertEqual(calls, ["hears", "speak"])

    def test_auto_precision_uses_translate_installation_when_chat_has_the_same_id(self):
        self.network.models[self.repo]["path"] = str(self.root / "different-chat-installation")
        app = TestClient(self.app(incoming=True), client=("100.64.0.2", 5001))
        from starlette.responses import Response
        with patch.object(routes, "_local_service", return_value=Response(b"ok")) as service:
            response = app.post(routes.PREFIX + "tts", headers=dict(self.headers, **{"x-amsi-precision": "auto"}))
        self.assertEqual(response.status_code, 200)
        service.assert_called_once_with(self.folder)

    def test_selected_peer_receives_both_transports_with_only_its_pair_credential(self):
        import uvicorn
        from starlette.datastructures import Headers
        from starlette.responses import Response
        from starlette.websockets import WebSocket
        seen = []
        async def peer(scope, receive, send):
            header = Headers(scope=scope)
            seen.append((scope["path"], header.get("authorization"), header.get("x-amsi-model"), header.get("x-amsi-precision")))
            if scope["type"] == "http":
                return await Response(b"pcm", media_type="audio/pcm")(scope, receive, send)
            ws = WebSocket(scope, receive, send)
            await ws.accept()
            await ws.send_text("ready")
            await ws.send_text(await ws.receive_text())
            await ws.close()

        with socket.socket() as listener:
            listener.bind(("127.0.0.1", 0))
            stop = uvicorn.Server(uvicorn.Config(peer, log_level="critical", access_log=False, lifespan="off"))
            thread = threading.Thread(target=stop.run, kwargs={"sockets": [listener]}, daemon=True)
            thread.start()
            try:
                for _ in range(200):
                    if stop.started:
                        break
                    time.sleep(.01)
                self.assertTrue(stop.started)
                self.network.connected = {"second": {"url": f"http://127.0.0.1:{listener.getsockname()[1]}", "key": "paired-only"}}
                client = TestClient(self.app(), client=("127.0.0.1", 5001))
                with patch("nativ_routing.choose", return_value={"mode": "peer", "device": "second"}):
                    with client.websocket_connect(routes.PREFIX + "realtime", headers=self.headers) as ws:
                        self.assertEqual(ws.receive_text(), "ready")
                        ws.send_text("audio")
                        self.assertEqual(ws.receive_text(), "audio")
                    response = client.post(routes.PREFIX + "tts", headers=self.headers, json={"input": "text"})
                    self.assertEqual(response.content, b"pcm")
                self.assertEqual(seen, [(routes.PREFIX + p, "Bearer paired-only", self.repo, "4bit") for p in ("realtime", "tts")])
            finally:
                stop.should_exit = True
                thread.join(3)

    def test_paired_incoming_request_cannot_relay_or_request_an_unadvertised_path(self):
        self.network.models = {}
        app = TestClient(self.app(incoming=True), client=("100.64.0.1", 5000))
        with patch("nativ_routing.choose", side_effect=AssertionError("A peer request must never relay")):
            self.assertEqual(app.post(routes.PREFIX + "tts", headers=self.headers).status_code, 404)
            invalid = dict(self.headers, **{"x-amsi-model": str(self.folder)})
            with self.assertRaises(WebSocketDisconnect):
                with app.websocket_connect(routes.PREFIX + "realtime", headers=invalid):
                    pass
