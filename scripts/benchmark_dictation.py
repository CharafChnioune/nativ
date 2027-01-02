#!/usr/bin/env python3
"""Replay fixed Dutch utterances through the packaged dictation endpoint, offline."""

from __future__ import annotations

import argparse
import array
import asyncio
import hashlib
import io
import json
import math
import os
import random
import re
import resource
import secrets
import statistics
import subprocess
import sys
import tempfile
import time
import unicodedata
import wave
from collections import Counter
from datetime import UTC, datetime
from importlib import metadata
from pathlib import Path

MODELS = (
    "mlx-community/parakeet-tdt-0.6b-v3",
    "mlx-community/whisper-large-v3-turbo-asr-fp16",
    "mlx-community/cohere-transcribe-2.0-nano-8bit",
    "mlx-community/cohere-transcribe-2.0-8bit",
    "mlx-community/nemotron-labs-unified-asr-0.6b-8bit",
)
APPLE = "apple/DictationTranscriber-nl_NL"
SENTENCES = (
    "De afspraak is donderdag om half vier en niet op vrijdag.",
    "Stuur het verslag naar de collega die morgen in Utrecht werkt.",
    "Kun je de laatste wijziging bewaren en daarna het venster sluiten?",
)
ENDPOINT = "/v1/audio/transcriptions"
ROOT = Path(__file__).resolve().parents[1]
DEFAULT_RUNTIME = (
    ROOT
    / "build/NativDevelopmentDerivedData/Build/Products/Debug/NativServerKit.framework/Versions/A/Resources/mlx-vlm-server"
)
SWIFT = ROOT / "scripts/inference/AppleDictation.swift"


def elapsed(start):
    return round((time.perf_counter() - start) * 1000, 3)


def normalize(text):
    return " ".join(re.findall(r"[^\W_]+", unicodedata.normalize("NFC", text.casefold())))


def distance(reference, hypothesis):
    previous = list(range(len(hypothesis) + 1))
    for i, left in enumerate(reference, 1):
        row = [i]
        for j, right in enumerate(hypothesis, 1):
            row.append(min(row[-1] + 1, previous[j] + 1, previous[j - 1] + (left != right)))
        previous = row
    return previous[-1]


def errors(reference, transcript):
    ref = normalize(reference)
    hyp = normalize(transcript)
    return {
        "word_errors": distance(ref.split(), hyp.split()),
        "words": len(ref.split()),
        "char_errors": distance(ref, hyp),
        "characters": len(ref),
    }


def schedule(items, repetitions):
    yield items[0], "cold", 0
    yield items[0], "warmup", 0
    for rep in range(repetitions):
        shuffled = list(items)
        random.Random(rep).shuffle(shuffled)
        for item in shuffled:
            yield item, "warm", rep + 1


def summary(rows, items):
    warm = [r for r in rows if r["phase"] == "warm"]
    if not warm:
        return {"warm_n": 0}
    by_id = {i["id"]: i for i in items}

    def rate(subset, unit):
        total = "words" if unit == "word" else "characters"
        return round(sum(r[unit + "_errors"] for r in subset) / sum(r[total] for r in subset), 6)

    # Post-hoc diagnostic only. This changes neither the score nor any raw transcript.
    adjusted = 0
    for row in warm:
        fixture = by_id[row["fixture"]]
        hyp = re.sub(r"\b(half 4|3 30 uur)\b", "half vier", normalize(row["transcript"]))
        adjusted += distance(normalize(fixture["reference"]).split(), hyp.split())
    ms = sorted(r["final_ms"] for r in warm)
    stats = {
        "warm_n": len(warm),
        "distinct_inputs": len({r["fixture"] for r in warm}),
        "median_ms": round(statistics.median(ms), 3),
        "p95_ms": ms[math.ceil(0.95 * len(ms)) - 1],
        "stdev_ms": round(statistics.stdev(ms), 3) if len(ms) > 1 else None,
        "median_rtf": round(statistics.median(r["rtf"] for r in warm), 6),
        "wer": rate(warm, "word"),
        "cer": rate(warm, "char"),
        "wer_with_time_equivalents": round(adjusted / sum(r["words"] for r in warm), 6),
    }
    for condition in ("clean", "noise12"):
        subset = [r for r in warm if by_id[r["fixture"]]["condition"] == condition]
        if subset:
            stats[condition] = {"n": len(subset), "wer": rate(subset, "word"), "cer": rate(subset, "char")}
    return stats


def noisy(pcm, seed):
    data = array.array("h", pcm)
    rms = math.sqrt(sum(x * x for x in data) / len(data))
    rng = random.Random(seed)
    sigma = rms * 10 ** (-12 / 20)
    return array.array("h", (max(-32768, min(32767, round(x + rng.gauss(0, sigma)))) for x in data)).tobytes()


def wav(pcm):
    output = io.BytesIO()
    with wave.open(output, "wb") as out:
        out.setparams((1, 2, 16000, 0, "NONE", "not compressed"))
        out.writeframes(pcm)
    return output.getvalue()


def fixtures(root):
    items = []
    voices = subprocess.check_output(["/usr/bin/say", "-v", "?"], text=True, timeout=15)
    for voice in ("Xander", "Ellen"):
        if not any(line.startswith(voice + " ") for line in voices.splitlines()):
            raise RuntimeError(f"Missing installed voice {voice}")
        for i, text in enumerate(SENTENCES):
            audio = root / "input.wav"
            subprocess.run(
                [
                    "/usr/bin/say",
                    "-v",
                    voice,
                    "-r",
                    "165",
                    "--data-format=LEI16@16000",
                    "-o",
                    str(audio),
                    text,
                ],
                check=True,
                timeout=30,
            )
            with wave.open(str(audio), "rb") as stream:
                if stream.getparams()[:3] != (1, 2, 16000) or stream.getnframes() == 0:
                    raise ValueError("Expected a non-empty mono PCM16 recording at 16 kHz")
                pcm = stream.readframes(stream.getnframes())
            audio.unlink()
            for condition, data in [("clean", pcm), ("noise12", noisy(pcm, i))]:
                name = f"{voice}-{i + 1}-{condition}"
                encoded = wav(data)
                (root / f"{name}.wav").write_bytes(encoded)
                items.append(
                    {
                        "id": name,
                        "voice": voice,
                        "condition": condition,
                        "reference": text,
                        "duration_s": len(data) / 32000,
                        "sha256": hashlib.sha256(encoded).hexdigest(),
                    }
                )
    return items


def snapshot(resource_data):
    return {
        key: resource_data.get(key)
        for key in ("active_mlx_bytes", "peak_mlx_bytes", "pressure", "available_bytes", "active_count")
    }


async def disconnect_probe(app, client, model, data, queue):
    """Offer an ASGI disconnect after the audio worker takes an uploaded request."""
    req = client.build_request(
        "POST",
        ENDPOINT,
        data={"model": model, "task": "transcribe", "response_format": "json"},
        files={"file": ("turn.wav", data, "audio/wav")},
    )
    first = {"type": "http.request", "body": await req.aread(), "more_body": False}
    scope = {
        "type": "http",
        "asgi": {"version": "3.0"},
        "http_version": "1.1",
        "method": "POST",
        "scheme": "http",
        "server": ("127.0.0.1", 1),
        "client": ("127.0.0.1", 2),
        "path": ENDPOINT,
        "raw_path": ENDPOINT.encode(),
        "query_string": b"",
        "headers": [(k.lower(), v) for k, v in req.headers.raw],
    }
    result = {"observed": False}
    active = None

    async def receive():
        nonlocal first, active
        if first:
            body, first = first, None
            return body
        while queue._active_request is None and not result["observed"]:
            await asyncio.sleep(0.001)
        if not result["observed"]:
            active = queue._active_request
            result["observed"] = True
        return {"type": "http.disconnect"}

    async def send(message):
        if message["type"] == "http.response.start":
            result["status"] = message["status"]

    await asyncio.wait_for(app(scope, receive, send), 10)
    result["cancel_event"] = active.cancel_event.is_set() if active else None
    result["worker_drained"] = queue._active_request is None
    return result


async def streaming_probe(app, client, model, data):
    import base64

    path = ENDPOINT + "/realtime"
    scope = {
        "type": "websocket",
        "asgi": {"version": "3.0"},
        "http_version": "1.1",
        "scheme": "ws",
        "server": ("127.0.0.1", 1),
        "client": ("127.0.0.1", 2),
        "path": path,
        "raw_path": path.encode(),
        "query_string": ("model=" + model).encode(),
        "subprotocols": [],
        "headers": [(b"authorization", client.headers["authorization"].encode())],
    }
    messages = asyncio.Queue()
    messages.put_nowait({"type": "websocket.connect"})
    ready = asyncio.Event()
    result = {"status": "unavailable"}
    start = None

    async def send(message):
        if message["type"] == "websocket.send":
            event = json.loads(message["text"])
            if event["type"] == "session.created":
                result["rate"] = event["session"]["input_audio_sample_rate"]
                ready.set()
            elif event["type"].endswith(".delta") and event["delta"].strip():
                result.setdefault("first_partial_ms", elapsed(start))
            elif event["type"].endswith(".completed"):
                result.update(status="completed", final_ms=elapsed(start), transcript=event["transcript"])
            elif event["type"] == "error":
                ready.set()
        if message["type"] == "websocket.close":
            ready.set()

    task = asyncio.create_task(app(scope, messages.get, send))
    try:
        await asyncio.wait_for(ready.wait(), 10)
        if result.get("rate") == 16000:
            with wave.open(io.BytesIO(data), "rb") as source:
                pcm = source.readframes(source.getnframes())
            start = time.perf_counter()
            for offset in range(0, len(pcm), 2560):
                block = pcm[offset : offset + 2560]
                await asyncio.sleep(max(0, (offset + len(block)) / 32000 - (time.perf_counter() - start)))
                event = {"type": "input_audio_buffer.append", "audio": base64.b64encode(block).decode()}
                messages.put_nowait({"type": "websocket.receive", "text": json.dumps(event)})
            result["commit_ms"] = elapsed(start)
            messages.put_nowait({"type": "websocket.receive", "text": '{"type":"input_audio_buffer.commit"}'})
        else:
            messages.put_nowait({"type": "websocket.disconnect", "code": 1000})
        await asyncio.wait_for(task, 10)
        return result
    finally:
        task.cancel()
        await asyncio.gather(task, return_exceptions=True)


async def measure(model, root, items, repetitions, probe_disconnect=False, probe_streaming=False):
    start = time.perf_counter()
    import httpx
    import nativ_server

    app = nativ_server.base.app
    from mlx_vlm.server import audio
    from nativ_generation.memory import snapshot as system_memory

    report = {
        "model": model,
        "versions": {key: metadata.version(key) for key in ("mlx", "mlx-vlm", "mlx-audio")},
        "runs": [],
    }
    transport = httpx.ASGITransport(app=app, client=("127.0.0.1", 1))
    headers = {"Authorization": "Bearer " + os.environ["MLX_VLM_SERVER_API_KEY"], "X-Amsi-Workload": "dictation"}
    async with (
        app.router.lifespan_context(app),
        httpx.AsyncClient(
            transport=transport, base_url="http://127.0.0.1", headers=headers, trust_env=False
        ) as client,
    ):

        async def memory():
            result = await client.get("/v1/amsi/memory")
            value = result.raise_for_status().json()
            for entry in value.get("loaded_models", []):
                if entry.get("model") == model.split("/")[-1]:
                    report["resident"] = {
                        k: entry.get(k) for k in ("kind", "model", "provider", "estimated_bytes", "selection")
                    }
            return snapshot(value)

        async def health():
            result = await client.get("/health")
            return result.raise_for_status().json()["loaded_models"]

        if await health():
            raise RuntimeError("Unexpected preloaded model")
        report["startup_ms"] = elapsed(start)
        report["initial_memory"] = system_memory()
        report["before"] = await memory()

        async def request(item, phase, repetition):
            data = (root / f"{item['id']}.wav").read_bytes()
            form = {"model": model, "task": "transcribe", "response_format": "json"}
            usage = resource.getrusage(resource.RUSAGE_SELF)
            tick = time.perf_counter()
            result = await client.post(ENDPOINT, data=form, files={"file": ("turn.wav", data, "audio/wav")})
            ms = elapsed(tick)
            after = resource.getrusage(resource.RUSAGE_SELF)
            result.raise_for_status()
            text = result.json()["text"]
            loaded = (await health()).get("stt") or {}
            if (
                loaded.get("model") != model
                or loaded.get("model_kind") != "audio_stt"
                or result.headers.get("X-Amsi-Route", "local") != "local"
            ):
                raise RuntimeError("Unexpected model or route")
            row = dict(
                model=model,
                phase=phase,
                repetition=repetition,
                fixture=item["id"],
                transcript=text,
                final_ms=ms,
                rtf=round(ms / (1000 * item["duration_s"]), 6),
                process_peak_rss_bytes=after.ru_maxrss,
                cpu_ms=round((after.ru_utime + after.ru_stime - usage.ru_utime - usage.ru_stime) * 1000, 3),
                **errors(item["reference"], text),
                **(await memory()),
            )
            report["runs"].append(row)
            return row

        try:
            for case in schedule(items, repetitions):
                await request(*case)
        except httpx.HTTPStatusError as failure:
            report.update(
                status="failed", **http_failure(failure.response.status_code, failure.response.text)
            )
            return report
        server = (await client.get("/metrics")).raise_for_status().json()["server"]
        if "loaded_providers" in server or report.get("resident", {}).get("selection") is not None:
            resident = report.get("resident", {})
            selected = resident.get("selection") or {}
            observed = server.get("loaded_providers", {}).get("stt")
            if not observed or observed != resident.get("provider") or selected.get("workload") != "dictation":
                raise RuntimeError("Dictation provider or workload mismatch")
            report["dashboard_provider"] = observed
        task = asyncio.create_task(request(items[0], "cancel_race", 0))
        queue = audio._get_audio_queue()
        tick = time.perf_counter()
        while queue._active_request is None and not task.done() and elapsed(tick) < 2000:
            await asyncio.sleep(0.001)
        active = queue._active_request
        if active is not None and not task.done():
            started = time.perf_counter()
            task.cancel()
            try:
                await task
            except asyncio.CancelledError:
                report["cancel_observed_ms"] = elapsed(started)
            while queue._active_request is active and elapsed(started) < 10000:
                await asyncio.sleep(0.001)
            report["cancel_event"] = active.cancel_event.is_set()
            report["worker_drained"] = queue._active_request is None
            report["drain_ms"] = elapsed(started)
        else:
            await task
        data = (root / (items[0]["id"] + ".wav")).read_bytes()
        if probe_disconnect:
            report["disconnect"] = await disconnect_probe(app, client, model, data, queue)
        await request(items[0], "recovery", 0)
        if probe_streaming:
            report["streaming"] = await streaming_probe(app, client, model, data)
        report["after"] = await memory()
        result = await client.post("/v1/amsi/unload-idle", json={})
        report["unloaded"] = result.raise_for_status().json().get("unloaded")
        report["after_unload"] = await memory()
        if "dashboard_provider" in report:
            metrics = (await client.get("/v1/metrics")).raise_for_status().json()
            if "stt" in metrics["server"]["loaded_providers"]:
                raise RuntimeError("Unloaded provider remains on dashboard")
        report["final_memory"] = system_memory()
    return report


def env_for(folder, model_dir):
    (folder / "hub").mkdir()
    (folder / "hub" / model_dir.name).symlink_to(model_dir.resolve(), target_is_directory=True)
    return {
        "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
        "HOME": str(folder),
        "TMPDIR": str(folder),
        "HF_HUB_OFFLINE": "1",
        "TRANSFORMERS_OFFLINE": "1",
        "HF_HUB_DISABLE_TELEMETRY": "1",
        "HF_HOME": str(folder),
        "HF_HUB_CACHE": str(folder / "hub"),
        "MLX_PLATFORM_ANALYTICS_DB_PATH": str(folder / "analytics"),
        "NATIV_COMPUTE_LEASE_PATH": str(folder / "compute.lock"),
        "NATIV_GENERATION_ROOT": str(folder / "generation"),
        "NATIV_GENERATION_API_KEY": secrets.token_hex(24),
        "MLX_VLM_SERVER_API_KEY": secrets.token_hex(24),
    }


def child():
    opts = json.load(sys.stdin)
    result = asyncio.run(
        measure(
            opts["model"],
            Path(opts["fixtures"]),
            opts["items"],
            opts["repetitions"],
            opts["probe_disconnect"],
            opts["probe_streaming"],
        )
    )
    Path("results.json").write_text(json.dumps(result))


def http_failure(status, detail):
    # Raw tracebacks and HTTP bodies may include filesystem paths or other private state.
    if "chat_template.jinja" in detail and "incomplete" in detail.lower():
        return {"http_status": status, "error": "incomplete_snapshot", "missing_file": "chat_template.jinja"}
    return {"http_status": status, "error": "http_error"}


def runtime_files(runtime):
    from inference.run import digest

    site = next((runtime / "python/lib").glob("python*/site-packages"), None)
    if site is None:
        raise FileNotFoundError("Missing packaged runtime")
    return {
        name: digest(site / name)
        for name in (
            "nativ_server.py",
            "mlx_vlm/server/audio.py",
            "nativ_generation/host_admission.py",
            "nativ_generation/computer.py",
            "nativ_generation/model_memory.py",
            "nativ_generation/memory.py",
            "nativ_generation/darwin_memory.py",
            "nativ_generation/inference.py",
        )
        if name not in ("nativ_generation/darwin_memory.py", "nativ_generation/inference.py")
        or (site / name).is_file()
    }


def speech_files(root):
    """Include auxiliary tokenizers and actual tensor storage types, independent of the model name."""
    from inference.run import digest, model_record

    record = model_record(root)
    for name in (
        "merges.txt",
        "vocab.txt",
        "tokenizer.vocab",
        "alignment_tokenizer/tokenizer.json",
        "alignment_tokenizer/tokenizer_config.json",
    ):
        if (root / name).is_file():
            record["file_sha256"][name] = digest(root / name)
    counts = Counter()
    for weights in sorted(root.glob("*.safetensors")):
        with weights.open("rb") as stream:
            length = int.from_bytes(stream.read(8), "little")
            if not 0 < length <= 100_000_000:
                raise ValueError("Invalid safetensors header length")
            header = json.loads(stream.read(length))
            counts.update(v["dtype"] for k, v in header.items() if k != "__metadata__")
    record["stored_tensor_counts"] = dict(counts)
    return record


def packaged(model, tmp, root, items, args):
    from inference.run import checkpoint

    hub = args.hub.expanduser().resolve()
    snapshot, _, _ = checkpoint(model, hub)
    opts = {
        "model": model,
        "fixtures": str(root),
        "items": items,
        "repetitions": args.repetitions,
        "probe_disconnect": args.probe_disconnect,
        "probe_streaming": args.probe_streaming,
    }
    runtime = args.runtime.expanduser().resolve()
    server = runtime_files(runtime)
    process = subprocess.run(
        [runtime / "python/bin/python3", "-I", "-B", Path(__file__).resolve(), "--child"],
        input=json.dumps(opts),
        check=False,
        capture_output=True,
        text=True,
        timeout=args.timeout,
        env=env_for(tmp, hub / ("models--" + model.replace("/", "--"))),
        cwd=tmp,
    )
    if process.returncode:
        return {
            "model": model,
            "status": "failed",
            "error": "server_process",
            "exit_code": process.returncode,
        }
    data = json.loads((tmp / "results.json").read_text())
    # Hash after the cold sample, since reading checkpoint files primes the file cache.
    data.update(runtime_sha256=server, model_files=speech_files(snapshot))
    return data


def apple_report(lines, cases):
    if len(lines) != len(cases):
        raise ValueError("Missing or unexpected Apple output")
    runs = []
    for line, (item, phase, rep) in zip(lines, cases):
        response = json.loads(line)
        ms = response["final_ms"]
        runs.append(
            dict(
                model=APPLE,
                phase=phase,
                repetition=rep,
                fixture=item["id"],
                rtf=round(ms / (1000 * item["duration_s"]), 6),
                **response,
                **errors(item["reference"], response["transcript"]),
            )
        )
    return {"model": APPLE, "runs": runs, "swift_sha256": hashlib.sha256(SWIFT.read_bytes()).hexdigest()}


def apple(tmp, root, items, args):
    binary = tmp / "AppleDictation"
    subprocess.run(
        ["/usr/bin/xcrun", "swiftc", "-O", "-swift-version", "6", "-parse-as-library", SWIFT, "-o", binary],
        check=True,
        capture_output=True,
        timeout=args.timeout,
    )
    cases = list(schedule(items, args.repetitions))
    files = [(root / (item["id"] + ".wav")).as_uri() for item, _, _ in cases]
    process = subprocess.run(
        [binary], check=False, input=json.dumps(files), text=True, capture_output=True, timeout=args.timeout
    )
    if process.returncode == 77:
        return {"model": APPLE, "status": "unavailable", "error": "requires_macos_26_and_installed_nl_NL"}
    if process.returncode:
        return {
            "model": APPLE,
            "status": "failed",
            "error": "speech_analyzer",
            "exit_code": process.returncode,
        }
    return apple_report(process.stdout.splitlines(), cases)


def report(items, repetitions):
    from inference.run import hardware

    hw = hardware()
    return {
        "schema_version": 1,
        "workload": "dictation",
        "profile": hw["profile"],
        "hardware": hw,
        "timestamp": datetime.now(UTC).isoformat(),
        "probe_sha256": hashlib.sha256(Path(__file__).read_bytes()).hexdigest(),
        "fixtures": items,
        "repetitions": repetitions,
        "models": {},
        "runs": [],
    }


def add_result(record, data):
    model = data["model"]
    rows = data.get("runs", [])
    detail = {k: v for k, v in data.items() if k != "runs"}
    detail.setdefault("status", "completed")
    if "disconnect" in data and not all(
        data["disconnect"].get(k) for k in ("observed", "cancel_event", "worker_drained")
    ):
        detail.update(status="failed", error="disconnect_probe")
    elif "streaming" in data and data["streaming"].get("status") != "completed":
        detail.update(status="failed", error="streaming_probe")
    elif detail["status"] == "completed" and any(not r["transcript"].strip() for r in rows):
        detail.update(status="failed", error="empty_transcript")
    detail["scope"] = "native_file" if model == APPLE else "packaged_asgi"
    detail["summary"] = summary(rows, record["fixtures"])
    record["models"][model] = detail
    record["runs"].extend(rows)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--out", type=Path, required=True)
    parser.add_argument(
        "--model",
        choices=(*MODELS, APPLE),
        action="append",
        help="Repeat to compare cached local models. Defaults to Parakeet.",
    )
    parser.add_argument(
        "--runtime", type=Path, default=DEFAULT_RUNTIME, help="Packaged mlx-vlm-server directory"
    )
    parser.add_argument("--hub", type=Path, default=Path.home() / ".cache/huggingface/hub")
    parser.add_argument(
        "--repetitions", type=int, default=3, help="Warm passes over 12 clips. Zero runs a smoke test."
    )
    parser.add_argument("--timeout", type=int, default=240, help="Maximum seconds per process")
    parser.add_argument(
        "--probe-disconnect", action="store_true", help="Inject ASGI http.disconnect on an active request"
    )
    parser.add_argument(
        "--probe-streaming", action="store_true", help="Run paced WebSocket replay on a streaming model"
    )
    args = parser.parse_args()
    models = args.model or MODELS[:1]
    if len(set(models)) != len(models) or args.repetitions < 0 or args.timeout < 1:
        parser.error("Use distinct models, non-negative repetitions and a positive timeout")
    if APPLE in models and (args.probe_disconnect or args.probe_streaming):
        parser.error("ASGI probes require a server model")
    out = args.out.expanduser().resolve()
    out.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory() as work:
        root = Path(work).resolve()
        items = fixtures(root)
        record = report(items, args.repetitions)
        for index, model in enumerate(models):
            if index:
                time.sleep(2)
            with tempfile.TemporaryDirectory() as folder:
                try:
                    if model == APPLE:
                        data = apple(Path(folder), root, items, args)
                    else:
                        data = packaged(model, Path(folder), root, items, args)
                except subprocess.TimeoutExpired:
                    data = {"model": model, "status": "failed", "error": "timeout"}
                except subprocess.CalledProcessError:
                    data = {"model": model, "status": "failed", "error": "swift_compilation"}
                except (OSError, ValueError) as failure:
                    data = {"model": model, "status": "unavailable", "error": type(failure).__name__}
            add_result(record, data)
            out.write_text(json.dumps(record, ensure_ascii=False, indent=2) + "\n")
            detail = record["models"][model]
            print(model, detail["status"], detail.get("error", detail["summary"]), flush=True)
        return int(any(d["status"] != "completed" for d in record["models"].values()))


if __name__ == "__main__":
    if sys.argv[1:] == ["--child"]:
        child()
    else:
        sys.path.insert(0, str(ROOT / "scripts"))  # Permit the packaged interpreter's isolated mode.
        sys.exit(main())
