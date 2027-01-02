#!/usr/bin/env python3
"""Screen an installed image model on the isolated Images endpoint. Keep only measurements."""
from __future__ import annotations

import argparse
import base64
from datetime import datetime, timezone
import hashlib
import importlib.metadata
import io
import json
from pathlib import Path
import resource
import secrets
import sys
import tempfile
import time

sys.path.insert(0, str(Path(__file__).resolve().parent))
import run

ENDPOINT = "/v1/images/generations"
REQUEST = dict(prompt="One large bright red apple centered against a plain white background, studio photograph.",
               n=1, size="512x512", seed=1087, steps=8, guidance=1.0, response_format="b64_json")


def image_metrics(item):
    """A red-area check catches blank or wrong-color pictures. It cannot certify composition."""
    import numpy as np
    from PIL import Image
    raw = base64.b64decode(item["b64_json"], validate=True)
    with Image.open(io.BytesIO(raw)) as im:
        if im.format != "PNG" or im.size != (512, 512):
            raise ValueError("Unexpected image format or dimensions")
        pixels = np.asarray(im.convert("RGB"), dtype=np.int16)
    r, g, b = pixels.transpose(2, 0, 1)
    red = float(np.mean((r > 100) & (r - g > 40) & (r - b > 40)))
    return dict(ok=True, pixel_sha256=hashlib.sha256(pixels.astype("u1").tobytes()).hexdigest(),
                red_fraction=red, fixture_pass=.05 <= red <= .90 and item.get("seed") == REQUEST["seed"])


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--model", type=Path, required=True, help="Local pipeline directory, including sampling defaults")
    parser.add_argument("--out", type=Path, required=True)
    parser.add_argument("--repetitions", type=int, default=2)
    args = parser.parse_args()
    root = args.model.resolve(strict=True)
    hw = run.hardware()
    if args.repetitions < 1 or not (root/"model_index.json").is_file():
        parser.error("Use an installed image pipeline and a positive warm repetition count")
    files = sorted(p for p in root.rglob("*") if p.is_file() and p.suffix in
                   {".safetensors", ".json", ".txt", ".model", ".jinja"})
    size = sum(p.stat().st_size for p in files if p.suffix == ".safetensors")
    if not 0 < size <= (hw["memory_gib"]-4)*2**30:
        parser.error("Check local weights and available headroom before rendering")
    out = args.out.resolve()
    out.parent.mkdir(parents=True, exist_ok=True)
    hub = Path.home()/".cache/huggingface/hub"
    report = dict(schema_version=1, suite="image_generation", model=root.name, hardware=hw,
                  timestamp=datetime.now(timezone.utc).isoformat(), probe_sha256=run.digest(Path(__file__)),
                  versions={p: importlib.metadata.version(p) for p in ("mlx","mlx-vlm","numpy","pillow")},
                  scope="Packaged local ASGI. PNG response with fixed settings. No human evaluation.",
                  settings=REQUEST, weights_bytes=size, file_sha256={str(p.relative_to(root)):run.digest(p) for p in files},
                  runs=[])
    with tempfile.TemporaryDirectory() as home:
        key = secrets.token_hex(24)
        run.isolate(Path(home), hub, key)
        from fastapi.testclient import TestClient
        import mlx.core as mx
        import nativ_server
        from nativ_generation import host_admission, model_memory, workload_memory
        from nativ_generation.memory import snapshot
        report.update(server_sha256=run.digest(Path(nativ_server.__file__)), initial_memory=snapshot(),
                      overlay={m.__name__:run.digest(Path(m.__file__)) for m in
                               (host_admission, model_memory, workload_memory)})
        with TestClient(nativ_server.base.app, headers={"Authorization":"Bearer "+key},
                        client=("127.0.0.1",12345)) as c:
            for n in range(1+args.repetitions):
                mx.reset_peak_memory()
                before = time.process_time()
                start = run.clock()
                response = c.post(ENDPOINT, json=dict(model=str(root), **REQUEST))
                row = dict(phase="warm" if n else "first", status=response.status_code, ok=False,
                           ms=round(1000*(run.clock()-start),3), process_cpu_ms=round(1000*(time.process_time()-before),3),
                           peak_mlx_bytes=mx.get_peak_memory(), process_maxrss_bytes=resource.getrusage(resource.RUSAGE_SELF).ru_maxrss)
                if response.is_success:
                    row.update(image_metrics(response.json()["data"][0]))
                status = c.get("/v1/amsi/memory").raise_for_status().json()
                row["resident"] = [{k:m.get(k) for k in ("kind","model","provider","estimated_bytes")}
                                   for m in status["loaded_models"]]
                report["runs"].append(row)
                out.write_text(json.dumps(report,indent=2)+"\n")
                print(row["phase"], row["status"], row["ms"], row["ok"], row.get("fixture_pass"), flush=True)
                if not row["ok"]:
                    break
            report["final_memory"] = snapshot()
            status = c.post("/v1/amsi/unload-idle").raise_for_status().json()
            report["unload"] = dict(remaining=len(status["loaded_models"]), active=status["active_count"])
            report["summary"] = run.summary(report["runs"])
            out.write_text(json.dumps(report,indent=2)+"\n")
            return int(any(not row.get("fixture_pass") for row in report["runs"]) or
                       any(report["unload"].values()))


if __name__ == "__main__":
    sys.exit(main())
