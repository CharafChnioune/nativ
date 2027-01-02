#!/usr/bin/env python3
"""Drop an authenticated loopback client during real ASR. Observe the worker and test recovery."""
import argparse
import asyncio
from contextlib import suppress
from datetime import datetime, timezone
import hashlib
import importlib.metadata
import json
from pathlib import Path
import secrets
import socket
import sys
import tempfile
import wave

sys.path.insert(0, str(Path(__file__).resolve().parent))
import run
import translation


async def exercise(listener, report, key, model, data):
    import httpx
    import nativ_server
    import uvicorn
    from mlx_vlm.server import audio

    report["server_sha256"] = run.digest(Path(nativ_server.__file__))
    config = uvicorn.Config(nativ_server.base.app, access_log=False, log_level="warning", lifespan="on")
    server = uvicorn.Server(config)
    serving = asyncio.create_task(server.serve(sockets=[listener]))
    try:
        async with asyncio.timeout(30):
            while not server.started:
                if serving.done():
                    await serving
                    raise RuntimeError("Server stopped before startup")
                await asyncio.sleep(.01)
        address = "http://127.0.0.1:" + str(listener.getsockname()[1])
        async with httpx.AsyncClient(base_url=address, trust_env=False, timeout=60) as client:
            memory = "/v1/amsi/memory"
            report["anonymous_status"] = (await client.get(memory)).status_code
            client.headers["Authorization"] = "Bearer " + key

            async def submit():
                response = await client.post("/v1/audio/transcriptions",
                    files={"file":("turn.wav",data,"audio/wav")},
                    data={"model":model, "task":"transcribe", "response_format":"json", "language":"nl"})
                return response.raise_for_status().json()["text"].strip()

            first = await submit()
            status = (await client.get(memory)).raise_for_status().json()
            report["resident"] = [{k:m.get(k) for k in ("kind","model","provider")}
                                  for m in status["loaded_models"]]
            queue = audio._get_audio_queue()
            async with asyncio.timeout(15):
                task = asyncio.create_task(submit())
                try:
                    while queue._active_request is None and not task.done():
                        await asyncio.sleep(.001)
                    active = queue._active_request
                    if active is None or task.done():
                        raise RuntimeError("Missed the active request")
                    start = run.clock()
                finally:
                    task.cancel()
                    with suppress(asyncio.CancelledError):
                        await task
                while queue._active_request is active:
                    await asyncio.sleep(.001)
                report.update(drain_ms=round(1000*(run.clock()-start),3),
                              worker_drained=queue._active_request is None, cancel_event=active.cancel_event.is_set())
            second = await submit()
            report.update(transcript=first, recovery=second,
                          exact_recovery=bool(first and first == second),
                          correct=second.casefold()==translation.FIXTURES["appointment"]["nl"].casefold())
            status = (await client.post("/v1/amsi/unload-idle",json={})).raise_for_status().json()
            report["unload"] = dict(remaining=len(status["loaded_models"]), active=status["active_count"])
    finally:
        server.should_exit = True
        await asyncio.wait_for(serving, 30)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--out",type=Path,required=True)
    args = parser.parse_args()
    out = args.out.resolve()
    out.parent.mkdir(parents=True,exist_ok=True)
    hub = Path.home()/".cache/huggingface/hub"
    root, label, model = run.checkpoint("mlx-community/parakeet-tdt-0.6b-v3",hub)
    report = dict(suite="dictation", hardware=run.hardware(), probe_sha256=run.digest(Path(__file__)),
                  model=label, model_files=run.model_record(root), timestamp=datetime.now(timezone.utc).isoformat(),
                  scope="Loopback TCP, one active client cancellation after warmup, synthetic Dutch",
                  versions={p:importlib.metadata.version(p) for p in ("mlx","mlx-vlm","mlx-audio","httpx","uvicorn")})
    with tempfile.TemporaryDirectory() as home, socket.socket() as listener:
        tmp = Path(home)
        list(translation.synthetic_inputs(tmp))
        data = (tmp/"appointment-nl.wav").read_bytes()
        with wave.open(str(tmp/"appointment-nl.wav")) as audio:
            report["pcm_sha256"] = hashlib.sha256(audio.readframes(audio.getnframes())).hexdigest()
        listener.bind(("127.0.0.1",0))
        key = secrets.token_hex(24)
        run.isolate(tmp,hub,key)
        asyncio.run(exercise(listener,report,key,model,data))
    out.write_text(json.dumps(report,indent=2)+"\n")
    print("cancelled",report["cancel_event"],"drained",report["worker_drained"],"recovered",report["exact_recovery"])
    return int(not all(report[k] for k in ("cancel_event","worker_drained","exact_recovery","correct"))
               or any(report["unload"].values()) or report["anonymous_status"] != 401)


if __name__ == "__main__":
    sys.exit(main())
