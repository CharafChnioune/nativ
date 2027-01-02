"""Private voice worker contract. In-memory requests, no downloads or model loads."""

import asyncio
import contextlib
import hashlib
import importlib.util
import ipaddress
import json
from pathlib import Path
import queue
import socket
import struct
import sys
import tempfile
import threading
from types import SimpleNamespace
import unittest
from unittest.mock import Mock, call, patch

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "PythonDistribution/Overlay"))
from nativ_generation import computer as speech

try:
    import numpy as np
except ImportError:
    np = None

COHERE = "mlx-community/cohere-transcribe-2.0-8bit"
PCM = struct.pack("<hh", -32768, 16384) * 1920  # exactly 240 ms


class InputTests(unittest.TestCase):
    def test_scoped_model_loader_leaves_regular_audio_requests_unchanged(self):
        ordinary = Mock(return_value="ordinary")
        base = SimpleNamespace(load_audio_model=ordinary)
        regular_run = Mock(return_value="regular request")
        realtime = SimpleNamespace(run_request=regular_run)
        early = Mock(return_value="earlybird")
        dutch = Mock(return_value="dutch")
        modules = {
            "mlx_vlm.server.audio_realtime": realtime,
            "mlx_vlm.server.app": SimpleNamespace(load_audio_model=ordinary),
            "nativ_earlybird": SimpleNamespace(Earlybird=SimpleNamespace(from_pretrained=early)),
            "mlx_audio.stt": SimpleNamespace(load=dutch),
        }
        with patch.dict(sys.modules, modules):
            speech.install(base)
            self.assertEqual(realtime.run_request(SimpleNamespace(payload={}), None), "regular request")
            for repo, wanted in ((speech.EARLYBIRD, "earlybird"), (COHERE, "dutch")):
                token = speech._loading.set(("/local/model", repo))
                try:
                    self.assertEqual(base.load_audio_model("/other"), "ordinary")
                    self.assertEqual(base.load_audio_model("/local/model"), wanted)
                finally:
                    speech._loading.reset(token)
            self.assertEqual(base.load_audio_model("/local/model"), "ordinary")
        early.assert_called_once_with("/local/model")
        dutch.assert_called_once_with("/local/model")

    def test_only_authenticated_local_nonbrowser_client(self):
        def allowed(host="127.0.0.1", key="test", session="test", peer=False, origin=False):
            headers = {"x-amsi-control": key}
            if origin:
                headers["origin"] = "null"
            client = SimpleNamespace(client=SimpleNamespace(host=host) if host else None,
                                     scope={"amsi_peer": peer}, headers=headers)
            return speech.authorized(SimpleNamespace(session=session), client)

        self.assertTrue(allowed())
        self.assertTrue(allowed(host="::1"))
        for options in (dict(host="192.0.2.1"), dict(host=None), dict(peer=True), dict(origin=True),
                        dict(key=""), dict(key="wrong"), dict(session="", key="")):
            with self.subTest(**options):
                self.assertFalse(allowed(**options))

    def test_stability_can_retract_and_later_words_do_not_skip_an_uncertain_prefix(self):
        prefix = speech.Prefix()
        words = [("Open", .9), ("my", .4), ("mail", .99), ("now", .99)]
        self.assertEqual([prefix.update(words) for _ in range(4)], ["Open"] * 3 + ["Open my mail"])
        self.assertEqual(prefix.update([("Open", .2), ("our", .3), *words[2:]]), "Open")
        self.assertEqual(prefix.update([("Close", .3), *words[1:]]), "")
        self.assertEqual(prefix.update([]), "")
        self.assertEqual(prefix.update([("Stop", 1.0)]), "")  # unfinished last word

    def test_input_rejects_bad_frames_and_all_writes_after_finish(self):
        frames = speech.CommandInput(speech.EARLYBIRD)
        for raw in (b"", b"x", bytes(65538)):
            with self.assertRaises(ValueError):
                frames.append(raw)
        self.assertEqual(frames.received, 0)
        frames.append(bytes(65536))
        frames.append(None)
        for raw in (PCM, None):
            with self.assertRaises(ValueError):
                frames.append(raw)
        self.assertEqual(len(frames.get_nowait()), 65536)
        self.assertIsNone(frames.get_nowait())

    def test_utterance_and_backlog_are_bounded(self):
        frames = speech.CommandInput(speech.UNIFIED)
        for _ in range(30):
            frames.append(bytes(32000))
        self.assertEqual(frames.received, speech.MAX_BYTES)
        with self.assertRaisesRegex(ValueError, "30 seconds"):
            frames.append(bytes(2))
        frames = speech.CommandInput(COHERE)
        for _ in range(frames.maxsize):
            frames.append(b"\0\0")
        with self.assertRaises(queue.Full):
            frames.append(b"\0\0")

    def test_pins_only_data_files_and_includes_earlybird_notices(self):
        for repo, spec in speech.MODELS.items():
            self.assertRegex(spec["revision"], r"^[0-9a-f]{40}$")
            for name, digest in spec["sha256"].items():
                self.assertNotIn(Path(name).suffix, {".py", ".pt", ".bin", ".pkl"})
                self.assertRegex(digest, r"^[0-9a-f]{64}$")
        self.assertTrue({"LICENSE", "NOTICE", "earlybird.safetensors", "tokenizer.json"}
                        <= speech.MODELS[speech.EARLYBIRD]["sha256"].keys())

    def test_installed_transcriber_verifies_current_snapshot_without_downloading(self):
        revision = "3" * 40
        files = {"model.safetensors": hashlib.sha256(b"weights").hexdigest()}
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp) / revision
            root.mkdir()
            weights = root / "model.safetensors"
            weights.write_bytes(b"weights")
            fetch = Mock(return_value=str(root))
            with patch.dict(sys.modules, {"huggingface_hub": SimpleNamespace(snapshot_download=fetch)}), \
                    patch.dict(speech.MODELS, {COHERE: dict(revision=revision, sha256=files)}):
                self.assertIsNone(speech.installed_transcriber("someone/other-model"))
                self.assertEqual(speech.installed_transcriber(COHERE), str(root))
                fetch.assert_called_once_with(repo_id=COHERE, local_files_only=True, token=False,
                                              allow_patterns=list(files))
                weights.write_bytes(b"wrong")
                with self.assertRaises(ValueError):
                    speech.installed_transcriber(COHERE)
                fetch.return_value = str(Path(tmp) / ("4" * 40))
                self.assertIsNone(speech.installed_transcriber(COHERE))

    def test_missing_files_retry_with_pinned_allowlist_and_changed_file_fails(self):
        files = {"model.safetensors": hashlib.sha256(b"weights").hexdigest()}
        spec = {"revision": "a" * 40, "sha256": files}
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            model = root / "model.safetensors"
            download = Mock(side_effect=[tmp, tmp, tmp])

            def fetch(**kwargs):
                if not kwargs.get("local_files_only"):
                    model.write_bytes(b"weights")
                return download(**kwargs)

            with patch.dict(sys.modules, {"huggingface_hub": SimpleNamespace(snapshot_download=fetch)}), \
                    patch.dict(speech.MODELS, {"test": spec}):
                self.assertEqual(speech.snapshot("test"), tmp)
                options = dict(repo_id="test", token=False, revision=spec["revision"], allow_patterns=list(files))
                self.assertEqual(download.call_args_list, [call(local_files_only=True, **options), call(**options)])
                model.write_bytes(b"changed weights")
                with self.assertRaisesRegex(ValueError, "Invalid command model file"):
                    speech.snapshot("test")
                self.assertEqual(download.call_count, 3)


def request_for(repo, *chunks):
    payload = speech.CommandInput(repo)
    for chunk in chunks:
        payload.append(chunk)
    events = []
    cancelled = threading.Event()

    def check_cancelled():
        if cancelled.is_set():
            raise InterruptedError()

    return SimpleNamespace(payload=payload, model_name="/local/model", events=events,
                           mark_ready=Mock(), emit_data=events.append, cancel_event=cancelled,
                           check_cancelled=check_cancelled)


@unittest.skipIf(np is None, "Run with the app's Python for worker PCM tests")
class WorkerTests(unittest.TestCase):
    def run_worker(self, request, model):
        def load(path, *, model_kind):
            self.assertEqual(model_kind, "audio_stt")
            self.assertEqual(speech._loading.get(), (path, request.payload.repo))
            return model, None, None
        # The model is a stub. A passthrough array lets us inspect exact PCM.
        core = SimpleNamespace(array=lambda x: x)
        with patch.dict(sys.modules, {"mlx": SimpleNamespace(core=core), "mlx.core": core}):
            speech.run_command(request, load)
        self.assertIsNone(speech._loading.get())
        request.mark_ready.assert_called_once_with()

    def test_earlybird_replaces_hypothesis_excludes_guesses_and_finishes_once(self):
        request = request_for(speech.EARLYBIRD, PCM, None)
        model = Mock()
        stream = model.stream.return_value
        stream.feed.return_value = [
            SimpleNamespace(text="Open me", words=[("Open", .96), ("me", .1)], guess=[("now", .99)]),
            SimpleNamespace(text="Open mail", words=[("Open", .95), ("mail", .92)], guess=[]),
        ]
        stream.finish.return_value.text = "  Open Mail. "
        self.run_worker(request, model)
        model.stream.assert_called_once_with(guess=0)
        stream.finish.assert_called_once_with()
        np.testing.assert_array_equal(stream.feed.call_args.args[0][:2], [-1, .5])
        self.assertEqual(request.events, [
            dict(type="ready"),
            dict(type="partial", text="Open me", stable="Open"),
            dict(type="partial", text="Open mail", stable="Open"),
            dict(type="final", text="Open Mail.", stable=""),
        ])
        model.generate.assert_not_called()

    def test_unified_live_deltas_and_final_use_one_model(self):
        request = request_for(speech.UNIFIED, PCM, PCM, None)
        model = Mock()
        live = model.create_streaming_session.return_value
        live.step.side_effect = [["Open"], [" mijn", " map"]]
        model.generate.return_value.text = " Open mijn mail "
        self.run_worker(request, model)
        model.create_streaming_session.assert_called_once_with(language="nl", transcription_delay_ms=320)
        self.assertEqual(live.feed.call_count, 2)
        live.cancel.assert_called_once_with()
        self.assertEqual([e.get("text") for e in request.events], [None, "Open", "Open mijn map", "Open mijn mail"])
        self.assertEqual(model.generate.call_args.kwargs, {"language": "nl"})
        self.assertEqual(len(model.generate.call_args.args[0]), len(PCM))

    def test_cohere_is_final_only(self):
        request = request_for(COHERE, PCM, None)
        model = Mock()
        model.generate.return_value.text = "Annuleer."
        self.run_worker(request, model)
        self.assertEqual(model.generate.call_args.kwargs, {"language": "nl", "transcript_mode": "verbatim"})
        self.assertEqual(request.events, [dict(type="ready"), dict(type="final", text="Annuleer.", stable="")])
        model.create_streaming_session.assert_not_called()

    def test_cancel_during_stream_does_not_finalize(self):
        request = request_for(speech.UNIFIED, PCM, None)
        model = Mock()
        live = model.create_streaming_session.return_value
        live.step.side_effect = lambda **_: request.cancel_event.set() or []
        self.run_worker(request, model)
        live.cancel.assert_called_once_with()
        model.generate.assert_not_called()
        self.assertEqual(request.events, [dict(type="ready")])

    def test_disconnect_before_ready_still_releases_stream(self):
        request = request_for(speech.UNIFIED, PCM, None)
        request.emit_data = Mock(side_effect=InterruptedError())
        model = Mock()
        with self.assertRaises(InterruptedError):
            self.run_worker(request, model)
        model.create_streaming_session.return_value.cancel.assert_called_once_with()
        model.generate.assert_not_called()

    def test_cancel_during_final_suppresses_result(self):
        request = request_for(COHERE, PCM, None)
        model = Mock()
        model.generate.side_effect = lambda *a, **k: request.cancel_event.set() or SimpleNamespace(text="stale")
        with self.assertRaises(InterruptedError):
            self.run_worker(request, model)
        self.assertEqual(request.events, [dict(type="ready")])

    def test_short_audio_timeout_and_inference_error_release_stream(self):
        for reason in ("short", "timeout", "error"):
            with self.subTest(reason=reason):
                request = request_for(speech.UNIFIED, PCM[:-2], None)
                model = Mock()
                live = model.create_streaming_session.return_value
                live.step.return_value = []
                if reason == "error":
                    live.step.side_effect = ValueError("decode failed")
                clock = SimpleNamespace(monotonic=Mock(side_effect=[0, 61 if reason == "timeout" else 1, 2]))
                with patch.object(speech, "time", clock), self.assertRaises(ValueError):
                    self.run_worker(request, model)
                live.cancel.assert_called_once_with()
                model.generate.assert_not_called()

    def test_load_error_clears_checkpoint_context(self):
        request = request_for(speech.EARLYBIRD)
        with self.assertRaisesRegex(RuntimeError, "unavailable"):
            speech.run_command(request, Mock(side_effect=RuntimeError("unavailable")))
        self.assertIsNone(speech._loading.get())
        request.mark_ready.assert_not_called()


@unittest.skipUnless(all(importlib.util.find_spec(m) for m in ("aiohttp", "uvicorn", "httpx", "starlette")),
                     "Requires the app's networking dependencies")
class PairedSpeechTests(unittest.IsolatedAsyncioTestCase):
    """Two private routers, one real loopback websocket, no actual inference."""

    def setUp(self):
        import nativ_peers as net

        self.net = net
        self.air = net.Network(None, "local-control")
        self.pro = net.Network(None, "other-control")
        self.to_app = asyncio.Queue()
        self.from_app = asyncio.Queue()
        self.from_app.put_nowait({"type": "websocket.connect"})
        self.scope = dict(type="websocket", path=speech.SPEECH_PATH, client=("127.0.0.1", 42),
                          query_string=("model=" + COHERE).encode(), headers=[
                              (b"x-amsi-control", b"local-control"), (b"x-amsi-computer-peer", b"pro"),
                              (b"authorization", b"Bearer local-api"), (b"cookie", b"private"),
                              (b"x-user-info", b"local")])
        self.cancelled = asyncio.Event()
        self.handle = SimpleNamespace(result_queue=queue.Queue(), cancel_event=threading.Event(),
                                      cancel=self.cancelled.set)
        self.queue = Mock()
        self.queue.submit.return_value = self.handle
        self.emit(type="ready")
        self.snapshot = Mock(return_value="/verified/model")
        for change in (
            patch.object(speech, "snapshot", self.snapshot),
            patch.dict(sys.modules, {"mlx_vlm.server.audio": SimpleNamespace(_get_audio_queue=lambda: self.queue)}),
            patch.object(net, "NETWORKS", (ipaddress.ip_network("127.0.0.0/8"), net.NETWORKS[1])),
        ):
            change.start()
            self.addCleanup(change.stop)

    def emit(self, **payload):
        self.handle.result_queue.put_nowait(SimpleNamespace(kind="data", payload=payload))

    def pair(self, port):
        change = patch.object(self.net, "PORT", port)
        change.start()
        self.addCleanup(change.stop)
        for network, peer in [(self.air, "pro"), (self.pro, "air")]:
            network.enabled = True
            network.private[peer] = object()
            network.nodes[peer] = dict(ips=["127.0.0.1"])
            network.connected[peer] = dict(url=self.net.url("127.0.0.1"), key="pair-key", catalog={})

    async def open_stream(self):
        import uvicorn

        async def gateway(scope, receive, send):
            self.received_headers = dict(scope["headers"])
            await self.pro.gateway(scope, receive, send)

        sock = socket.socket()
        self.addCleanup(sock.close)
        sock.bind(("127.0.0.1", 0))
        self.pair(sock.getsockname()[1])
        server = uvicorn.Server(uvicorn.Config(gateway, interface="asgi3", lifespan="off", access_log=False,
                                                log_config=None, proxy_headers=False, timeout_graceful_shutdown=1))
        server.capture_signals = contextlib.nullcontext
        serving = asyncio.create_task(server.serve(sockets=[sock]))

        async def stop():
            server.should_exit = True
            await asyncio.wait_for(serving, 4)

        self.addAsyncCleanup(stop)
        async with asyncio.timeout(3):
            while not server.started:
                await asyncio.sleep(.01)
        self.client = asyncio.create_task(speech.speech(self.air, self.scope, self.from_app.get, self.to_app.put))
        self.addCleanup(self.client.cancel)
        self.assertEqual((await self.next_message())["type"], "websocket.accept")
        self.assertEqual(await self.event(), {"type": "ready"})

    async def next_message(self):
        return await asyncio.wait_for(self.to_app.get(), 3)

    async def event(self):
        return json.loads((await self.next_message())["text"])

    async def test_real_gateway_forwards_only_framed_audio_and_the_pair_header(self):
        await self.open_stream()
        self.assertEqual(self.received_headers[b"authorization"], b"Bearer pair-key")
        for name in (b"x-amsi-control", b"x-amsi-computer-peer", b"x-user-info", b"cookie", b"origin"):
            self.assertNotIn(name, self.received_headers)
        self.snapshot.assert_called_once_with(COHERE)
        self.queue.submit.assert_called_once()
        payload = self.queue.submit.call_args.kwargs["payload"]
        self.assertEqual(payload.repo, COHERE)
        # A normal catalog refresh replaces this dictionary without changing credentials.
        self.air.connected["pro"] = dict(self.air.connected["pro"], catalog={"version": "new"})
        await self.from_app.put(dict(type="websocket.receive", bytes=PCM))
        self.assertEqual(await asyncio.to_thread(payload.get, timeout=2), PCM)
        self.emit(type="partial", text="Open", stable="")
        self.assertEqual((await self.event())["text"], "Open")
        await self.from_app.put(dict(type="websocket.receive", text="finish"))
        self.assertIsNone(await asyncio.to_thread(payload.get, timeout=2))
        self.emit(type="final", text="Open mail.", stable="")
        self.assertEqual(await self.event(), dict(type="final", text="Open mail.", stable=""))
        await asyncio.wait_for(self.client, 3)
        await asyncio.wait_for(self.cancelled.wait(), 3)
        self.assertFalse(self.air.calls)

    async def test_preferred_host_receives_speech_even_without_a_manual_peer_header(self):
        self.air.target = "prefer:pro"
        self.scope["headers"] = [h for h in self.scope["headers"] if h[0] != b"x-amsi-computer-peer"]
        await self.open_stream()
        self.assertEqual(self.received_headers[b"authorization"], b"Bearer pair-key")
        await self.from_app.put(dict(type="websocket.disconnect"))
        await asyncio.wait_for(self.client, 3)
        await asyncio.wait_for(self.cancelled.wait(), 3)

    async def test_remote_memory_refusal_is_actionable_without_private_error_details(self):
        await self.open_stream()
        failure = speech.GenerationError("insufficient_memory", "internal details")
        self.handle.result_queue.put_nowait(SimpleNamespace(kind="error", error=failure))
        self.assertEqual(await self.event(), {"type": "error", "code": "memory"})
        await asyncio.wait_for(self.client, 3)
        await asyncio.wait_for(self.cancelled.wait(), 3)
        self.queue.submit.assert_called_once()

    async def test_unpair_stops_remote_worker_without_local_retry(self):
        await self.open_stream()
        self.air.revoke("pro")
        self.assertEqual((await self.event())["type"], "error")
        await asyncio.wait_for(self.client, 3)
        await asyncio.wait_for(self.cancelled.wait(), 3)
        self.queue.submit.assert_called_once()
        self.assertFalse(self.air.calls)

    async def test_peer_key_rotation_aborts_before_late_transcript(self):
        await self.open_stream()
        self.pro.connected["air"] = dict(self.pro.connected["air"], key="rotated")
        self.emit(type="final", text="stale", stable="")
        self.assertEqual((await self.event())["type"], "error")
        await asyncio.wait_for(self.cancelled.wait(), 3)

    async def test_client_disconnect_cancels_worker(self):
        await self.open_stream()
        await self.from_app.put(dict(type="websocket.disconnect", code=1000))
        await asyncio.wait_for(self.client, 3)
        await asyncio.wait_for(self.cancelled.wait(), 3)
        self.assertFalse(self.air.calls)

    async def test_gateway_requires_pair_and_refuses_relay_origin_or_unknown_model(self):
        self.pair(32490)
        good = [(b"authorization", b"Bearer pair-key")]
        for headers, query in [
                ([], self.scope["query_string"]),
                ([(b"authorization", b"Bearer wrong")], self.scope["query_string"]),
                (good + [(b"origin", b"")], self.scope["query_string"]),
                (good + [(b"x-amsi-computer-peer", b"pro")], self.scope["query_string"]),
                (good, b"model=unlisted/model"),
                (good, self.scope["query_string"] + b"&model=unknown")]:
            await self.pro.gateway(dict(self.scope, headers=headers, query_string=query),
                                   self.from_app.get, self.to_app.put)
            self.assertEqual((await self.next_message())["code"], 1008)
        self.snapshot.assert_not_called()

    async def test_explicit_peer_never_falls_back_to_local(self):
        await speech.speech(self.air, self.scope, self.from_app.get, self.to_app.put)
        self.assertEqual((await self.next_message())["code"], 1008)
        self.snapshot.assert_not_called()
        self.queue.submit.assert_not_called()

    async def test_no_websocket_redirect(self):
        from aiohttp import web
        from aiohttp.test_utils import TestServer
        paths = []

        async def redirect(request):
            paths.append(request.path)
            raise web.HTTPFound("/elsewhere")

        app = web.Application()
        app.router.add_get("/{path:.*}", redirect)
        async with TestServer(app) as server:
            pair = dict(key="pair-key", url=str(server.make_url("/")).rstrip("/"))
            with self.assertRaises(ConnectionError):
                async with speech._connect(pair, COHERE):
                    self.fail("A redirect cannot carry paired speech")
        self.assertEqual(paths, [speech.SPEECH_PATH])


if __name__ == "__main__":
    unittest.main()
