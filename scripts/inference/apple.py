#!/usr/bin/env python3
"""Compare installed Apple text engines on fixed prompts. No request goes to Private Cloud Compute."""
import argparse
from datetime import datetime, timezone
import json
from pathlib import Path
import selectors
import subprocess
import sys

sys.path.insert(0,str(Path(__file__).resolve().parent))
import run
import translation


class Worker:
    """Bound the lifetime of the local synthetic fixture helper, including when a request fails."""
    def __init__(self, path):
        self.path = path

    def __enter__(self):
        self.process = subprocess.Popen([self.path], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                        text=True, encoding="utf-8")
        return self

    def __exit__(self, *exc):
        self.process.stdin.close()
        try:
            self.process.wait(timeout=5)
        except subprocess.TimeoutExpired:
            self.process.kill()
            self.process.wait()
        self.process.stdout.close()

    def call(self, **body):
        self.process.stdin.write(json.dumps(body)+"\n")
        self.process.stdin.flush()
        with selectors.DefaultSelector() as selector:
            selector.register(self.process.stdout,selectors.EVENT_READ)
            if not selector.select(90):
                raise TimeoutError("Apple helper did not finish in 90 seconds")
        response = json.loads(self.process.stdout.readline())
        expected = "Translation" if "source" in body else "SystemLanguageModel"
        if "error" not in response and response.get("provider")!=expected:
            raise ValueError("Unexpected local provider")
        return response


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--worker", type=Path, required=True)
    parser.add_argument("--out",type=Path,required=True)
    parser.add_argument("--repetitions",type=int,default=3)
    args = parser.parse_args()
    if args.repetitions < 1:
        parser.error("Use a positive number of repetitions")
    args.out.parent.mkdir(parents=True, exist_ok=True)
    hw = run.hardware()
    report = dict(schema_version=1, suite="apple", profile=hw["profile"], hardware=hw,
                  timestamp=datetime.now(timezone.utc).isoformat(), probe_sha256=run.digest(Path(__file__)),
                  swift_sha256=run.digest(Path(__file__).with_name("AppleEngines.swift")),
                  scope="OS-controlled local checkpoints. Text-only fixtures, no audio or tool use.",
                  settings=dict(sampling="greedy", max_tokens=192, new_session_per_chat=True),
                  model_files=None, status="screening_only", runs=[])
    cases = [(name, dict(text=prompt)) for name,prompt,_ in run.chat_cases()
             if name in {"chat","coding","structured_output","decode","context_128","context_640"}]
    for name,pair in translation.FIXTURES.items():
        for source,target in [("nl","es"),("es","nl")]:
            cases.append((name,dict(source=source,target=target,text=pair[source])))
    with Worker(args.worker.resolve()) as worker:
        for i in range(1+args.repetitions):
            for name, body in cases:
                row = worker.call(**body)
                row["phase"] = "warm" if i else "warmup"
                row["case"] = name
                row["ok"] = bool(row.get("text"))
                if "source" in body:
                    target = body["target"]
                    row.update(source=body["source"], target=target, case=name+"_"+body["source"]+"_"+target)
                    if row["ok"]:
                        row["missing_markers"] = translation.missing_markers(name,target,row["text"])
                        row["fixture_pass"] = not row["missing_markers"]
                        row["chrf2"] = translation.chrf2(row["text"],translation.FIXTURES[name][target])
                elif row["ok"]:
                    row["fixture_pass"] = run.valid_chat(name,row["text"],{})
                report["runs"].append(row)
                args.out.write_text(json.dumps(report,indent=2)+"\n")
                print(row["case"], row["phase"], row.get("ms"), row.get("fixture_pass"), flush=True)
    report["summary"] = {name:run.summary([r for r in report["runs"] if r["case"]==name])
                         for name in sorted({r["case"] for r in report["runs"]})}
    args.out.write_text(json.dumps(report,indent=2)+"\n")
    return int(any(not row["ok"] for row in report["runs"]))


if __name__=="__main__":
    sys.exit(main())
