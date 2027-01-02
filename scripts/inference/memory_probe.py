#!/usr/bin/env python3
"""Compare the packaged Mach reader with the original macOS commands. No models are loaded."""
import argparse
import json
import math
from pathlib import Path
import statistics
import time


def measure(readers, repetitions):
    timings = {name: [] for name in readers}
    delta = {key: 0 for key in ("available_bytes", "system_swap_bytes", "system_free_percent")}
    for reader in readers.values():
        reader()
    for i in range(repetitions):
        pair = []
        for name in list(readers)[::1 if i % 2 else -1]:
            start = time.perf_counter_ns()
            sample = readers[name]()
            timings[name].append((time.perf_counter_ns() - start) / 1e6)
            if not sample or sample.get("pressure") != "normal":
                raise RuntimeError("Memory pressure or missing telemetry")
            pair.append(sample)
        if pair[0]["physical_memory_bytes"] != pair[1]["physical_memory_bytes"]:
            raise RuntimeError("Memory size mismatch")
        for key in delta:
            delta[key] = max(delta[key], abs(pair[0][key] - pair[1][key]))
    return dict(pairs=repetitions, max_absolute_difference=delta, pressure="normal",
                milliseconds={name: dict(median=statistics.median(values),
                                         p95=sorted(values)[math.ceil(.95 * repetitions)-1])
                              for name, values in timings.items()})


if __name__ == "__main__":
    from nativ_generation import darwin_memory, memory
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--out", type=Path, required=True)
    parser.add_argument("--repetitions", type=int, default=101)
    args = parser.parse_args()
    if args.repetitions < 1:
        parser.error("Choose at least one pair")
    result = measure(dict(commands=memory._command_snapshot, mach=darwin_memory.sample), args.repetitions)
    args.out.write_text(json.dumps(result, indent=2, allow_nan=False) + "\n")
