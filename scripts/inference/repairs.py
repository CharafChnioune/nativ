#!/usr/bin/env python3
"""Score three bounded code repairs against Amsilab's memory rules without executing model code."""
from __future__ import annotations

import argparse
import ast
from contextlib import contextmanager
from datetime import datetime, timezone
import hashlib
import importlib.metadata
import json
import operator
from pathlib import Path
import secrets
import sys
import tempfile
from types import SimpleNamespace

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import run
from apple import Worker

INSTRUCTIONS = (
    "Replace the buggy expression. Output only one Python expression, no Markdown or explanation. "
    "Use only the supplied names, integers, +, -, *, //, ==, conditional expressions and min or max. "
)
GIB = 1024**3
PROMPTS = {
    "system_reserve": "The buggy expression is physical // 4. Reserve a quarter of physical bytes rounded "
                      "up, clamped to 4 through 16 GiB inclusive. GIB is bytes per GiB.",
    "image_area": "The buggy expression is count * max(edge * edge, 1048576) * 128. "
                  "Reserve 128 bytes per pixel, at least 1048576 pixels per image, for count images. "
                  "The positive value edge is a pixel area if equal to pixel_limit, otherwise a side length. "
                  "pixel_limit can be None.",
    "audio_window": "The buggy expression is samples * 4 * 32. Estimate 32 times the larger of "
                    "pcm_bytes and the bytes required for up to 30 seconds from samples audio samples. "
                    "The sample rate is 16000 and each sample takes four bytes.",
}


def fixtures():
    # Use the packaged candidate as the oracle with every model, including the OS engine.
    from nativ_generation import memory, workload_memory
    result = {name:[] for name in PROMPTS}
    for physical in (8*GIB, 16*GIB, 24*GIB, 24*GIB+1, 64*GIB, 128*GIB):
        result["system_reserve"].append((dict(physical=physical, GIB=GIB), memory.system_reserve(physical)))
    for edge, limit in ((512,None),(1536,None),(1536,65536),(1310720,1310720),(500000,500000)):
        processor = SimpleNamespace(image_processor=SimpleNamespace(size={"longest_edge":edge}, max_pixels=limit))
        for count in (1,3):
            expected = workload_memory.embedding_workspace(None, processor, [None]*count, images=True)
            result["image_area"].append((dict(edge=edge, pixel_limit=limit, count=count), expected))
    for samples, pcm_bytes in ((0,0),(1,0),(480000,0),(480001,0),(960000,0),(1,1024),(960000,3840000)):
        payload = SimpleNamespace(audio=SimpleNamespace(nbytes=pcm_bytes), sample_count=samples)
        expected = workload_memory.audio_workspace(SimpleNamespace(payload=payload))
        result["audio_window"].append((dict(pcm_bytes=pcm_bytes, samples=samples), expected))
    return result


def compute(node, values):
    """Interpret only the specified integer operators on fixed test data. No eval or exec."""
    def value(child):
        return compute(child, values)

    if isinstance(node, ast.Name):
        return values[node.id]
    if isinstance(node, ast.Constant) and type(node.value) is int and node.value.bit_length() <= 64:
        return node.value
    if isinstance(node, ast.UnaryOp):
        return {ast.USub:operator.neg, ast.UAdd:operator.pos}[type(node.op)](value(node.operand))
    if isinstance(node, ast.BinOp):
        op = {ast.Add:operator.add, ast.Sub:operator.sub, ast.Mult:operator.mul, ast.FloorDiv:operator.floordiv}
        return op[type(node.op)](value(node.left), value(node.right))
    if isinstance(node, ast.Compare) and len(node.ops) == 1 and isinstance(node.ops[0],ast.Eq):
        return value(node.left) == value(node.comparators[0])
    if isinstance(node, ast.IfExp):
        return value(node.body if value(node.test) else node.orelse)
    if (isinstance(node, ast.Call) and isinstance(node.func, ast.Name)
            and len(node.args) >= 2 and not node.keywords):
        return {"min":min, "max":max}[node.func.id](*(value(arg) for arg in node.args))
    raise ValueError("Outside expression subset")


def score(text, checks):
    try:
        if not text or len(text) > 512 or "#" in text:
            return 0
        expr = ast.parse(text.strip(), mode="eval").body
        return sum(compute(expr, values) == expected for values, expected in checks)
    except (SyntaxError, ValueError, TypeError, RecursionError, ArithmeticError, KeyError):
        return 0


@contextmanager
def local_chat(args, report):
    hub = Path.home()/".cache/huggingface/hub"
    root, label, model = run.checkpoint(args.model, hub)
    report.update(model=label, model_files=run.model_record(root),
                  versions={p:importlib.metadata.version(p) for p in ("mlx","mlx-vlm")})
    if report["model_files"]["weights_bytes"] > (report["hardware"]["memory_gib"]-4)*2**30:
        raise ValueError("Choose a smaller installed model")
    with tempfile.TemporaryDirectory() as home:
        key = secrets.token_hex(24)
        run.isolate(Path(home), hub, key)
        from fastapi.testclient import TestClient
        import nativ_server
        with TestClient(nativ_server.base.app, headers={"Authorization":"Bearer "+key},
                        client=("127.0.0.1",12345)) as c:
            def submit(text):
                response = c.post("/v1/chat/completions", json=dict(model=model, temperature=0,
                                  enable_thinking=False, max_tokens=192, stream=False,
                                  messages=[dict(role="user",content=text)]))
                return {"text":response.raise_for_status().json()["choices"][0]["message"]["content"]}
            yield submit
            status = c.get("/v1/amsi/memory").raise_for_status().json()
            report["resident"] = [{k:m.get(k) for k in ("kind","model","provider")} for m in status["loaded_models"]]
            report["remaining"] = len(c.post("/v1/amsi/unload-idle").raise_for_status().json()["loaded_models"])


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    engine = parser.add_mutually_exclusive_group()
    engine.add_argument("--model", default=run.MODELS["chat"])
    engine.add_argument("--apple", type=Path, help="Local AppleEngines executable")
    parser.add_argument("--out", type=Path, required=True)
    args = parser.parse_args()
    out = args.out.resolve()
    out.parent.mkdir(parents=True,exist_ok=True)
    report = dict(suite="coding", hardware=run.hardware(), probe_sha256=run.digest(Path(__file__)),
                  timestamp=datetime.now(timezone.utc).isoformat(), max_tokens=192, sampling="greedy",
                  scope="Bounded single-expression repairs. Three problems, warm repeats share weights.", runs=[])
    checks = fixtures()
    if args.apple:
        report.update(model="SystemLanguageModel", swift_sha256=run.digest(HERE/"AppleEngines.swift"))
    with (Worker(args.apple.resolve()) if args.apple else local_chat(args, report)) as engine:
        for n in range(3):
            for name, description in PROMPTS.items():
                prompt = INSTRUCTIONS + description
                start = run.clock()
                response = engine.call(text=prompt) if args.apple else engine(prompt)
                ms = round(1000*(run.clock()-start),3)
                text = response.get("text") or ""
                passes = score(text,checks[name])
                row = dict(case=name, phase="warm" if n else "warmup", ms=ms,
                           input_sha256=hashlib.sha256(prompt.encode()).hexdigest(),
                           output_sha256=hashlib.sha256(text.encode()).hexdigest(), ok=bool(text),
                           expression=text,
                           checks_passed=passes, checks=len(checks[name]), fixture_pass=passes==len(checks[name]))
                report["runs"].append(row)
                print(name, row["phase"], row["ms"], passes, row["checks"], flush=True)
    out.write_text(json.dumps(report,indent=2)+"\n")
    return int(any(not row["fixture_pass"] for row in report["runs"]))


if __name__ == "__main__":
    sys.exit(main())
