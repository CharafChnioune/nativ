"""Video admission uses real temporary claims and job records, never MLX or a model."""
import sys
import tempfile
import threading
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "PythonDistribution/Overlay"))
from nativ_generation import memory, runtimes
from nativ_generation.contracts import GenerationCancelled, GenerationError, ProviderContext
from nativ_generation.repository import GenerationRepository
from nativ_generation.resources import ComputeAdmission


class VideoAdmissionTests(unittest.TestCase):
    # The pinned 121-frame LTX-2.5 estimate and a near miss after the previous clip.
    size = 2 * 30_159_283_875 + 1280 * 704 * 121 * 64
    headroom = memory.system_reserve(96 * memory.GIB)

    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.now = 0.0
        self.telemetry = dict(physical_memory_bytes=96 * memory.GIB, device_limit_bytes=72 * memory.GIB,
                              available_bytes=self.headroom + 67_140_000_000, pressure="normal")
        self.budget = memory.MemoryBudget(self.root / "ledger", read=lambda: dict(self.telemetry))
        self.admission = ComputeAdmission(self.root / "compute.lock")
        self.lease = self.admission.try_acquire("generation")
        self.addCleanup(self.lease.close)
        self.repo = GenerationRepository(self.root / "jobs")
        self.addCleanup(self.repo.close)
        profile = dict(id="fixture", profile_revision="1", modality="video", deployment="local")
        job = self.repo.submit("video", dict(model="fixture", prompt="scene"), profile, "same")
        self.payload = self.repo.begin_attempt(job["job_id"])
        self.identity = (job["job_id"], self.payload["attempt_id"])
        self.context = ProviderContext(
            output_dir=self.root, cancellation=threading.Event(),
            emit=lambda stage, progress, details: self.repo.update_attempt(*self.identity, stage=stage, progress=progress),
            dispatch=lambda: self.repo.dispatch(*self.identity), operation=lambda op: self.fail("Unexpected operation"))
        self.context.compute_lease_fd = self.lease.file.fileno()
        self.context.wait = self.advance
        self.worker = self.start_patch(runtimes.WorkerSupervisor, "_execute_reserved", side_effect=self.dispatch)
        self.start_patch(runtimes, "time", new=SimpleNamespace(monotonic=lambda: self.now))
        self.start_patch(memory, "memory_budget", return_value=self.budget)
        self.start_patch(memory, "media_estimate", return_value={"estimated_bytes": self.size})

    def start_patch(self, obj, name, **kwargs):
        change = patch.object(obj, name, **kwargs)
        self.addCleanup(change.stop)
        return change.start()

    def advance(self, seconds):
        self.assertGreater(seconds, 0)
        self.assertIsNone(self.admission.try_acquire("competitor"))
        self.assertEqual(self.budget.status()["reserved_bytes"], 0)
        job = self.repo.get_job(self.identity[0])
        self.assertEqual((job["state"], job["stage"], job["dispatch_intent"]),
                         ("preparing", "waiting_for_memory", False))
        self.now += seconds

    def dispatch(self, prefix, manifest, payload, context, codecs, claim):
        self.assertEqual((payload["job_id"], payload["attempt_id"]), self.identity)
        self.assertEqual(context.compute_lease_fd, self.lease.file.fileno())
        self.assertEqual(claim.record["estimated_bytes"], self.size)
        self.assertEqual(self.budget.status()["reserved_bytes"], self.size)
        context.begin_dispatch()
        return "started"

    def execute(self):
        return runtimes.WorkerSupervisor.execute(self.root, {}, self.payload, self.context)

    def test_returning_pages_admit_the_same_attempt_exactly_once(self):
        def release(seconds):
            self.advance(seconds)
            self.telemetry["available_bytes"] = self.headroom + self.size
        self.context.wait = release
        self.assertEqual(self.execute(), "started")
        self.worker.assert_called_once()
        job = self.repo.get_job(self.identity[0])
        self.assertEqual((job["attempt_id"], job["state"], job["dispatch_intent"]), (self.identity[1], "running", True))
        self.assertEqual(self.budget.status()["reserved_bytes"], 0)

    def test_sustained_shortfall_stays_bounded_and_never_reserves_or_dispatches(self):
        with self.assertRaises(GenerationError) as failure:
            self.execute()
        self.assertEqual(failure.exception.code, "insufficient_memory")
        self.assertTrue(failure.exception.retryable)
        self.assertEqual(self.now, memory.ADMISSION_WAIT_SECONDS)
        self.worker.assert_not_called()
        self.assertFalse(self.repo.get_job(self.identity[0])["dispatch_intent"])
        self.assertEqual(self.budget.status()["reserved_bytes"], 0)

    def test_cancellation_interrupts_the_real_event_wait(self):
        def cancel(seconds):
            self.context.cancellation.set()
            ProviderContext.wait(self.context, seconds)
        self.context.wait = cancel
        with self.assertRaises(GenerationCancelled):
            self.execute()
        self.worker.assert_not_called()
        self.assertEqual(self.budget.status()["reserved_bytes"], 0)

    def test_cancellation_during_reservation_releases_claim_before_launch(self):
        def cancel_during_sample():
            self.context.cancellation.set()
            return dict(self.telemetry, available_bytes=self.headroom + self.size)
        self.budget.read = cancel_during_sample
        with self.assertRaises(GenerationCancelled):
            self.execute()
        self.worker.assert_not_called()
        self.assertEqual(self.budget.status()["reserved_bytes"], 0)

    def test_uncertain_errors_are_never_retried(self):
        error = GenerationError("insufficient_memory", "unknown", retryable=True, status=409, definitive=False)
        with patch.object(self.budget, "reserve", side_effect=error) as reserve:
            with self.assertRaises(GenerationError) as failure:
                self.execute()
        self.assertIs(failure.exception, error)
        reserve.assert_called_once()
        self.worker.assert_not_called()

    def test_new_pressure_or_lost_telemetry_ends_the_wait(self):
        for pressure, code in [("critical", "system_memory_pressure"), ("unknown", "memory_telemetry_unavailable")]:
            with self.subTest(pressure=pressure):
                self.telemetry["pressure"] = "normal"
                def change(seconds):
                    self.advance(seconds)
                    self.telemetry.update(pressure=pressure)
                self.context.wait = change
                with self.assertRaises(GenerationError) as failure:
                    self.execute()
                self.assertEqual(failure.exception.code, code)
        self.worker.assert_not_called()

    def test_hard_limits_and_music_do_not_wait(self):
        for modality, overrides in [
            ("video", {"device_limit_bytes": self.size - 1}),
            ("video", {"available_bytes": self.headroom}),
            ("video", {"pressure": "warning"}),
            ("music", {}),
        ]:
            with self.subTest(modality=modality, overrides=overrides), patch.dict(self.telemetry, overrides):
                self.payload["profile"]["modality"] = modality
                with self.assertRaises(GenerationError) as failure:
                    self.execute()
                self.assertEqual(failure.exception.code, "insufficient_memory")
                self.assertEqual(self.now, 0)
        self.worker.assert_not_called()

    def test_late_memory_error_is_never_replayed(self):
        self.telemetry["available_bytes"] = self.headroom + self.size
        def fail_after_dispatch(*args):
            self.dispatch(*args)
            raise GenerationError("insufficient_memory", "worker guard", status=409, retryable=True)
        self.worker.side_effect = fail_after_dispatch
        with self.assertRaisesRegex(GenerationError, "worker guard"):
            self.execute()
        self.worker.assert_called_once()
        self.assertEqual(self.now, 0)
        self.assertEqual(self.budget.status()["reserved_bytes"], 0)
