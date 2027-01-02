#!/usr/bin/env python3
"""Summarize only the launched Python process and its own command buffers in a Metal trace."""
import argparse
from collections import Counter
import json
import math
from pathlib import Path
import statistics
import xml.etree.ElementTree as ET


def rows(folder, name):
    tree = ET.parse(folder / ("metal-" + name + ".xml"))
    ids = {e.get("id"):e for e in tree.iter() if e.get("id")}
    columns = [e.findtext("mnemonic") for e in tree.iter("col")]
    for item in tree.iter("row"):
        yield dict(zip(columns, (ids[e.get("ref")] if "ref" in e.attrib else e for e in item), strict=True))


def stats(ns):
    ms = sorted(x / 1e6 for x in ns)
    return dict(median_ms=statistics.median(ms), p95_ms=ms[math.ceil(len(ms)*.95)-1], maximum_ms=ms[-1])


def summarize(folder):
    submissions = list(rows(folder, "application-command-buffer-submissions"))
    owners = {r["process"].get("fmt") for r in submissions}
    if len(owners) != 1 or not (next(iter(owners)) or "").startswith("python3 ("):
        raise ValueError("Expected submissions from one launched Python process")
    commands = {r["cmdbuffer-id"].text for r in submissions}
    def target(row):
        return row["process"].get("fmt") in owners
    # Some exported GPU tables also contain other processes, even for a single launch.
    active = [r for r in rows(folder, "gpu-intervals")
              if target(r) and r["cmdbuffer-id"].text in commands
              and r["state"].text == "Active" and r["event-depth"].text == "0"]
    if not active:
        raise ValueError("No matching active GPU intervals")
    intervals = sorted((int(r["start"].text),int(r["duration"].text)) for r in active)
    end = total = 0
    for start, duration in intervals:
        total += max(0, start+duration-max(start,end))
        end = max(end, start+duration)
    allocated = [int(r["current-allocated-size"].text) for r in rows(folder, "current-allocated-size") if target(r)]
    return dict(tool="Instruments Metal System Trace",
                scope="Launched packaged Python process. Model load, four image embedding requests and unload.",
                devices=sorted({r["gpu"].text for r in active}),
                command_buffers=len(commands), encoders_per_submission=dict(Counter(r["num-encoders"].text for r in submissions)),
                matched_buffers=len({r["cmdbuffer-id"].text for r in active}),
                active_intervals_by_channel=dict(Counter(r["channel-name"].text for r in active)),
                active_gpu_union_ms=total/1e6, first_to_last_active_ms=(end-intervals[0][0])/1e6,
                duration=stats(duration for _,duration in intervals),
                cpu_to_gpu_latency=stats(int(r["start-latency"].text) for r in active),
                peak_current_allocated_size_bytes=max(allocated))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("folder", type=Path)
    print(json.dumps(summarize(parser.parse_args().folder),indent=2))
