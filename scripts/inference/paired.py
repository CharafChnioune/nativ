#!/usr/bin/env python3
"""Compare two existing packaged runtimes offline, with a fresh process for every trial."""
import argparse
import json
from pathlib import Path
import subprocess
import sys
import time

sys.path.insert(0,str(Path(__file__).resolve().parent))
import compare
import run


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--profile", required=True, choices=["m3_max_128gb", "m5_air_16gb"])
    parser.add_argument("--reference", type=Path, required=True, help="Original mlx-vlm-server directory")
    parser.add_argument("--candidate", type=Path, required=True, help="Candidate mlx-vlm-server directory")
    parser.add_argument("--out", type=Path, required=True, help="New results directory")
    parser.add_argument("--hub", type=Path, default=Path.home()/".cache/huggingface/hub")
    parser.add_argument("--suites", nargs="+", choices=run.MODELS, default=list(run.MODELS))
    parser.add_argument("--repetitions", type=int, default=4)
    parser.add_argument("--cooldown", type=int, default=5, help="Seconds between processes")
    parser.add_argument("--chat", help="Override with a smaller, locally installed chat checkpoint")
    parser.add_argument("--embeddings", help="Compatible installed Qwen3-VL embedding checkpoint")
    args = parser.parse_args()
    hardware = run.hardware()
    if args.profile != hardware["profile"]:
        parser.error("This Mac does not match the requested profile")
    if args.cooldown < 0 or args.repetitions < 1:
        parser.error("Specify a nonnegative cooldown and at least one repetition")
    runners = {name:(getattr(args,name)/"python/bin/python3").resolve(strict=True)
               for name in ("reference","candidate")}
    if runners["reference"].samefile(runners["candidate"]):
        parser.error("Use separate copies of the reference and candidate runtime")
    if len(set(args.suites)) != len(args.suites):
        parser.error("Choose each suite once")
    args.out.mkdir(parents=True,exist_ok=False)
    results = dict(hardware=hardware,cooldown_seconds=args.cooldown,trials={},skipped={})
    models = dict(run.MODELS)
    for name in ("chat", "embeddings"):
        if getattr(args,name):
            models[name]=getattr(args,name)
    available = []
    for suite in args.suites:
        try:
            root, _, _ = run.checkpoint(models[suite],args.hub.resolve())
            weights = sum(f.stat().st_size for f in root.glob("*.safetensors"))
            if not weights:
                raise FileNotFoundError()
            if weights > (hardware["memory_gib"]-4)*2**30:
                results["skipped"][suite] = "weight files leave less than 4 GiB"
            else:
                available.append(suite)
        except (OSError,ValueError):
            results["skipped"][suite] = "missing or incomplete local checkpoint"
    status = args.out / "trials.json"
    status.write_text(json.dumps(results,indent=2)+"\n")
    for version, runner in runners.items():
        for suite in (available if version=="reference" else reversed(available)):
            if results["trials"]:
                time.sleep(args.cooldown)
            out = args.out / version / (suite+".json")
            command = [runner,"-IB",Path(__file__).with_name("run.py"),suite,"--out",out,
                       "--repetitions",str(args.repetitions),"--hub",args.hub,"--model",models[suite]]
            print(version, suite, flush=True)
            try:
                code = subprocess.run(command, timeout=1800).returncode
            except subprocess.TimeoutExpired:
                code = "timeout"
            results["trials"][version+"/"+suite] = code
            status.write_text(json.dumps(results,indent=2)+"\n")
    summary = {}
    failed = bool(results["skipped"] or any(results["trials"].values()))
    for suite in available:
        try:
            records = [json.loads((args.out/version/(suite+".json")).read_text()) for version in runners]
            result = compare.compare(*records, args.profile)
            if not result["provider_verified"] or any(not item.get("identical_vectors",True)
                                                     for item in result["cases"].values()):
                failed = True
            summary[suite] = result
        except (ValueError, KeyError, OSError) as exc:
            summary[suite] = dict(status="incomparable", reason=type(exc).__name__)
            failed = True
    (args.out/"summary.json").write_text(json.dumps(summary,indent=2,allow_nan=False)+"\n")
    return int(failed)


if __name__ == "__main__":
    sys.exit(main())
