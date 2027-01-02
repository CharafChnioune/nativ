"""The HTTP observer may go away while an audio worker still owns its model."""

import asyncio
import sys
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "PythonDistribution/Overlay"))
from nativ_generation import host_admission as host
from nativ_generation.resources import ComputeAdmission


class AudioRequestCancelTests(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.admission = ComputeAdmission(Path(tmp.name) / "compute.lock")
        self.host = host.HostAdmission(self.admission)
        self.incoming = asyncio.Queue()
        self.incoming.put_nowait({"type": "http.request", "body": b"audio", "more_body": False})
        self.cancelled = asyncio.Event()
        self.handle = SimpleNamespace(cancel=self.cancelled.set)
        self.started = asyncio.Event()
        self.finish = asyncio.Event()
        self.receiver_stopped = asyncio.Event()

        async def collect(handle):
            self.started.set()
            await self.finish.wait()
            return [b"response"]

        self.module = SimpleNamespace(_collect_audio_handle=collect, _wait_until_ready=collect)
        host._install_audio_cancellation(self.module)

    async def invoke(self, streaming=False):
        async def receive():
            if not self.incoming.empty():
                return self.incoming.get_nowait()
            try:
                return await self.incoming.get()
            finally:
                self.receiver_stopped.set()

        async def app(scope, read, send):
            self.assertEqual((await read())["body"], b"audio")
            wait = self.module._wait_until_ready if streaming else self.module._collect_audio_handle
            return await wait(self.handle)

        path = "/audio/speech" if streaming else "/v1/audio/transcriptions"
        return await host.HostAdmissionMiddleware(app, self.host)(
            {"type": "http", "method": "POST", "path": path}, receive, None
        )

    async def test_cancelled_task_signals_audio_and_preserves_worker_lease(self):
        with self.host.acquire():  # the worker still has a separate claim
            task = asyncio.create_task(self.invoke())
            await asyncio.wait_for(self.started.wait(), 1)
            task.cancel()
            with self.assertRaises(asyncio.CancelledError):
                await task
            self.assertTrue(self.cancelled.is_set())
            self.assertTrue(self.receiver_stopped.is_set())
            self.assertIsNone(self.admission.try_acquire("generation"))
        self.assertTrue(self.host.idle())

    async def test_disconnect_before_stream_ready_marks_only_its_handle(self):
        task = asyncio.create_task(self.invoke(streaming=True))
        await asyncio.wait_for(self.started.wait(), 1)
        self.incoming.put_nowait({"type": "http.disconnect"})
        await asyncio.wait_for(self.cancelled.wait(), 1)
        self.finish.set()
        await task
        self.assertTrue(self.host.idle())

    async def test_disconnect_does_not_cancel_another_observer(self):
        other = asyncio.Event()
        other_waiting = asyncio.Event()

        async def receive():
            other_waiting.set()
            await asyncio.Event().wait()

        async def app(scope, read, send):
            return await self.module._collect_audio_handle(SimpleNamespace(cancel=other.set))

        second = asyncio.create_task(
            host.HostAdmissionMiddleware(app, self.host)(
                {"type": "http", "method": "POST", "path": "/v1/audio/transcriptions"}, receive, None
            )
        )
        first = asyncio.create_task(self.invoke())
        await asyncio.wait_for(other_waiting.wait(), 1)
        self.incoming.put_nowait({"type": "http.disconnect"})
        await asyncio.wait_for(self.cancelled.wait(), 1)
        self.finish.set()
        await asyncio.gather(first, second)
        self.assertFalse(other.is_set())
        self.assertIsNone(host._audio_receive.get())
        self.assertTrue(self.host.idle())

    async def test_transport_error_cancels_and_preserves_collector_exception(self):
        async def receive():
            raise ConnectionResetError

        async def collect(handle):
            await asyncio.wait_for(self.cancelled.wait(), 1)
            raise ValueError("model error")

        module = SimpleNamespace(_collect_audio_handle=collect, _wait_until_ready=collect)
        host._install_audio_cancellation(module)

        async def app(scope, read, send):
            return await module._collect_audio_handle(self.handle)

        with self.assertRaisesRegex(ValueError, "model error"):
            await host.HostAdmissionMiddleware(app, self.host)(
                {"type": "http", "method": "POST", "path": "/audio/transcriptions"}, receive, None
            )
        self.assertTrue(self.cancelled.is_set())
        self.assertIsNone(host._audio_receive.get())
        self.assertTrue(self.host.idle())

    async def test_success_cleans_up_disconnect_listener(self):
        task = asyncio.create_task(self.invoke())
        await asyncio.wait_for(self.started.wait(), 1)
        self.finish.set()
        self.assertEqual(await task, [b"response"])
        self.assertTrue(self.receiver_stopped.is_set())
        self.assertFalse(self.cancelled.is_set())
        self.assertTrue(self.host.idle())

    async def test_cancel_during_readiness_listener_shutdown_still_signals_worker(self):
        async def receive():
            try:
                await asyncio.Event().wait()
            finally:
                observer.cancel()

        async def app(scope, read, send):
            return await self.module._wait_until_ready(self.handle)

        observer = asyncio.create_task(
            host.HostAdmissionMiddleware(app, self.host)(
                {"type": "http", "method": "POST", "path": "/v1/audio/speech"}, receive, None
            )
        )
        await asyncio.wait_for(self.started.wait(), 1)
        self.finish.set()
        with self.assertRaises(asyncio.CancelledError):
            await observer
        self.assertTrue(self.cancelled.is_set())
        self.assertTrue(self.host.idle())

    async def test_exception_is_preserved_and_no_listener_remains(self):
        async def fail(handle):
            await asyncio.sleep(0)
            raise ValueError("model error")

        self.module = SimpleNamespace(_collect_audio_handle=fail, _wait_until_ready=fail)
        host._install_audio_cancellation(self.module)
        with self.assertRaisesRegex(ValueError, "model error"):
            await self.invoke()
        self.assertTrue(self.receiver_stopped.is_set())
        self.assertFalse(self.cancelled.is_set())
        self.assertTrue(self.host.idle())


if __name__ == "__main__":
    unittest.main()
