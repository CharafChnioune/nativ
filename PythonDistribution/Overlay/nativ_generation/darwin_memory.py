"""Read the same VM counters as vm_stat, memory_pressure -Q and sysctl without spawning processes."""
from __future__ import annotations

import ctypes as c
import functools
import mmap


class SwapUsage(c.Structure):
    # sys/sysctl.h, struct xsw_usage
    _fields_ = [("total", c.c_uint64), ("available", c.c_uint64), ("used", c.c_uint64),
                ("page_size", c.c_uint32), ("encrypted", c.c_uint32)]


class VMStatistics(c.Structure):
    # mach/vm_statistics.h through HOST_VM_INFO64_REV1_COUNT, independent of newer SDK additions.
    _fields_ = [("free", c.c_uint32), ("active_inactive_wired", c.c_uint32 * 3),
                ("zero_fills_through_purges", c.c_uint64 * 9), ("purgeable", c.c_uint32),
                ("speculative", c.c_uint32), ("compression_and_swap", c.c_uint64 * 4),
                ("compressor", c.c_uint32), ("throttled", c.c_uint32),
                ("external", c.c_uint32), ("internal", c.c_uint32), ("uncompressed", c.c_uint64)]


@functools.lru_cache(maxsize=1)
def _system():
    # Retain one host port for the process. All samples and output buffers are call-local.
    lib = c.CDLL(None)
    lib.sysctlbyname.argtypes = [c.c_char_p, c.c_void_p, c.POINTER(c.c_size_t), c.c_void_p, c.c_size_t]
    lib.mach_host_self.restype = c.c_uint32
    lib.host_statistics64.argtypes = [c.c_uint32, c.c_int, c.POINTER(VMStatistics), c.POINTER(c.c_uint32)]
    return lib, lib.mach_host_self()


def _read(lib, name, kind):
    value = kind()
    size = c.c_size_t(c.sizeof(value))
    if lib.sysctlbyname(name, c.byref(value), c.byref(size), None, 0) or size.value != c.sizeof(value):
        raise OSError("Unavailable VM counter")
    return value


def sample():
    lib, host = _system()
    pages = VMStatistics()
    words = c.sizeof(pages) // c.sizeof(c.c_int)
    count = c.c_uint32(words)
    if lib.host_statistics64(host, 4, c.byref(pages), c.byref(count)) or count.value != words:
        raise OSError("Unavailable HOST_VM_INFO64 counters")
    # Mach includes speculative pages in free_count. vm_stat lists them separately.
    available = (pages.free - pages.speculative + pages.external) * mmap.PAGESIZE
    physical = _read(lib, b"hw.memsize", c.c_uint64).value
    swap = _read(lib, b"vm.swapusage", SwapUsage)
    free = _read(lib, b"kern.memorystatus_level", c.c_int).value
    level = _read(lib, b"kern.memorystatus_vm_pressure_level", c.c_int).value
    pressure = {1: "normal", 2: "warning", 4: "critical"}.get(level)
    if (not pressure or not 0 <= free <= 100 or not 0 <= available <= physical
            or pages.speculative > pages.free or swap.used > swap.total or physical <= 0):
        raise OSError("Inconsistent VM counters")
    return dict(physical_memory_bytes=physical, available_bytes=available,
                system_free_percent=free, system_swap_bytes=swap.used,
                pressure="critical" if free < 5 else pressure)
