"""Portable checks of the macOS telemetry contract and command fallback."""
import ctypes
import mmap
from pathlib import Path
import sys
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "PythonDistribution/Overlay"))
from nativ_generation import darwin_memory, memory


class Counters:
    pressure = 1
    free = 70
    partial = False
    speculative = 3

    def host_statistics64(self, host, flavor, pages, count):
        assert host == 9 and flavor == 4 and count._obj.value == 38
        pages._obj.free = 20
        pages._obj.speculative = self.speculative
        pages._obj.external = 12
        if self.partial:
            count._obj.value -= 1
        return 0

    def sysctlbyname(self, name, result, size, *_):
        if name == b"vm.swapusage":
            result._obj.total = 1024
            result._obj.used = 512
        else:
            result._obj.value = {b"hw.memsize": 2**34, b"kern.memorystatus_level": self.free,
                                 b"kern.memorystatus_vm_pressure_level": self.pressure}[name]
        return 0


class DarwinMemoryTests(unittest.TestCase):
    def setUp(self):
        self.lib = Counters()
        system = patch.object(darwin_memory, "_system", return_value=(self.lib, 9))
        system.start()
        self.addCleanup(system.stop)

    def test_accounting_matches_vm_stat_and_retains_pressure_thresholds(self):
        self.assertEqual(ctypes.sizeof(darwin_memory.SwapUsage), 32)
        self.assertEqual(darwin_memory.sample(), dict(
            physical_memory_bytes=2**34, available_bytes=29*mmap.PAGESIZE, system_free_percent=70,
            system_swap_bytes=512, pressure="normal"))
        for level, free, expected in ((2, 20, "warning"), (4, 8, "critical"), (1, 4, "critical")):
            self.lib.pressure, self.lib.free = level, free
            self.assertEqual(darwin_memory.sample()["pressure"], expected)

    def test_incomplete_or_impossible_counters_use_existing_reader(self):
        for key, value in (("partial", True), ("speculative", 21), ("free", 101), ("pressure", 16)):
            with self.subTest(key=key), patch.object(self.lib, key, value), patch.object(memory.sys, "platform", "darwin"), \
                    patch.object(memory, "_command_snapshot", return_value=None) as fallback:
                self.assertIsNone(memory.snapshot())
                fallback.assert_called_once_with()

    def test_other_platforms_do_not_call_mach(self):
        with patch.object(memory.sys, "platform", "linux"), patch.object(darwin_memory, "sample") as read:
            self.assertIsNone(memory.snapshot())
            read.assert_not_called()
