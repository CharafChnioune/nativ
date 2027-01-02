#!/usr/bin/env python3
"""Reject unmatched service trials and summarize comparable requests without changing any settings."""
from __future__ import annotations

import argparse
import json
import math
from pathlib import Path
import statistics

PROVIDERS = {"chat": "mlx-vlm", "embeddings": "mlx-vlm", "image_embeddings": "mlx-vlm",
             "speaker_embeddings": "mlx-audio", "diarization": "mlx-audio", "tts": "mlx-audio"}


def validate(left, right, profile):
    for record in (left, right):
        if record.get("profile") != profile or record["hardware"].get("profile") != profile:
            raise ValueError("Wrong host profile")
        if not record.get("summary") or not record.get("final_memory"):
            raise ValueError("Incomplete trial")
        if not record["model_files"].get("file_sha256"):
            raise ValueError("Missing model hashes")
        if any(row.get("route") not in (None, "local") for row in record["runs"]):
            raise ValueError("Nonlocal request")
        expected = record["model"].split("/")[-1]
        if not any(item["model"] == expected for item in record.get("resident", [])):
            raise ValueError("Requested model was not resident")
    for field in ("hardware", "model", "model_files", "probe_sha256", "suite", "scope",
                  "repetitions", "draft", "settings"):
        if left.get(field) != right.get(field):
            raise ValueError(f"Mismatched {field}")
    if not left.get("probe_sha256") or not left.get("settings"):
        raise ValueError("Missing probe identity or settings")
    for r in (left, right):
        cases = list(r["summary"])
        trace = [(row["case"], row["phase"]) for row in r["runs"]]
        expected = [(case, "warm" if i else ("warmup" if j else "first"))
                    for i in range(1+r["repetitions"]) for j,case in enumerate(cases)]
        if trace != expected or not cases:
            raise ValueError("Incomplete or reordered trial")
    if [(r["case"], r["input_sha256"]) for r in left["runs"]] != [
            (r["case"], r["input_sha256"]) for r in right["runs"]]:
        raise ValueError("Input mismatch")


def summarize(rows):
    warm = [r for r in rows if r["phase"] == "warm"]
    times = sorted(r["ms"] for r in warm if r["ok"])
    result = dict(attempts=len(warm), successful=len(times),
                  fixture_passes=sum(r["fixture_pass"] for r in warm if "fixture_pass" in r)
                  if any("fixture_pass" in r for r in warm) else None,
                  peak_mlx_bytes=max(r["peak_mlx_bytes"] for r in rows),
                  process_maxrss_bytes=max(r["process_maxrss_bytes"] for r in rows))
    if times:
        result.update(p50_ms=statistics.median(times),p95_ms=times[math.ceil(.95*len(times))-1],
                      sd_ms=statistics.stdev(times) if len(times)>1 else None)
    for key in ("first_delta_ms","first_pcm_ms","rtf","service_tpot_ms",
                "cache_n","prompt_n","prompt_per_second","predicted_per_second"):
        values = [r.get(key,r.get("engine",{}).get(key)) for r in warm if r["ok"]]
        if values and all(isinstance(v,(float,int)) and math.isfinite(v) for v in values):
            result[key] = statistics.median(values)
    return result


def compare(left, right, profile):
    validate(left, right, profile)
    suite = right["suite"]
    observed = [item["provider"] for item in right["resident"] if item["model"]==right["model"].split("/")[-1]]
    result = dict(suite=suite, model=right["model"], profile=profile, provider=observed,
                  provider_verified=observed==[PROVIDERS[suite]], status="screening_only", cases={})
    for name in left["summary"]:
        a, b = [[row for row in record["runs"] if row["case"] == name] for record in (left,right)]
        before, after = summarize(a), summarize(b)
        case = dict(reference=before, candidate=after,
                    all_checks_passed=all(r["ok"] and r.get("fixture_pass", True) for r in a+b))
        if before.get("p50_ms") and after.get("p50_ms"):
            case["median_change_percent"] = round(100*(after["p50_ms"]/before["p50_ms"]-1),2)
        if suite in ("embeddings", "image_embeddings"):
            case["identical_vectors"] = bool(a[0].get("sha256")) and len({r.get("sha256") for r in a+b})==1
        result["cases"][name]=case
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("reference", type=Path)
    parser.add_argument("candidate", type=Path)
    parser.add_argument("--out", type=Path, required=True)
    parser.add_argument("--profile", required=True, choices=["m3_max_128gb", "m5_air_16gb"])
    parser.add_argument("--suites", nargs="+", choices=PROVIDERS, default=list(PROVIDERS))
    args = parser.parse_args()
    reports = {}
    for suite in args.suites:
        pair = [json.loads((root/(suite+".json")).read_text()) for root in (args.reference, args.candidate)]
        if any(report["suite"] != suite for report in pair):
            raise ValueError("Wrong suite")
        reports[suite] = compare(*pair, args.profile)
    args.out.parent.mkdir(parents=True,exist_ok=True)
    args.out.write_text(json.dumps(reports,indent=2,allow_nan=False)+"\n")
    return int(any(not item["provider_verified"] or
                   any(not case["all_checks_passed"] or not case.get("identical_vectors",True)
                       for case in item["cases"].values()) for item in reports.values()))


if __name__ == "__main__":
    raise SystemExit(main())
