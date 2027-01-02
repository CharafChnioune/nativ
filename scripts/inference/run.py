#!/usr/bin/env python3
"""Measure the packaged server offline with public, deterministic requests, one model per process."""
from __future__ import annotations

import argparse
import base64
import hashlib
import importlib.metadata
import io
import json
import math
import os
from pathlib import Path
import platform
import resource
import secrets
import statistics
import subprocess
import sys
import tempfile
import time
from datetime import datetime, timezone

MODELS = {
    "chat": "~/Models/Nativ/Huihui-Qwen4-35B-A3B-abliterated-4bit",
    "embeddings": "~/Models/Nativ/Qwen3-VL-Embedding-8B-bf16",
    "image_embeddings": "nativ-community/Mistral-Multimodal-Embed-1B-bf16",
    "tts": "gradium/phonon-40m-nl",
    "speaker_embeddings": "nativ-community/SpeechBrain-ECAPA-VoxCeleb-20M",
    "diarization": "nativ-community/Nemotron-3-Diarization",
}
SPEECH = "De trein naar Utrecht vertrekt donderdag om half vier."
clock = time.perf_counter


def command(*args):
    return subprocess.check_output(args, text=True, timeout=30).strip()


def device_profile(machine, chip, ram):
    return {("MacBook Pro", "Apple M3 Max", 128): "m3_max_128gb",
            ("MacBook Air", "Apple M5", 16): "m5_air_16gb"}.get((machine, chip, ram), "other")


def hardware():
    chip = command("sysctl", "-n", "machdep.cpu.brand_string")
    ram = int(command("sysctl", "-n", "hw.memsize")) // 2**30
    machine = command("sysctl", "-n", "hw.model")
    display = json.loads(command("system_profiler", "SPDisplaysDataType", "-json"))["SPDisplaysDataType"][0]
    product = json.loads(command("system_profiler", "SPHardwareDataType", "-json"))["SPHardwareDataType"][0]["machine_name"]
    return dict(chip=chip, machine=machine, product=product, memory_gib=ram, gpu_cores=display.get("sppci_cores"),
                cpu_cores=int(command("sysctl", "-n", "hw.ncpu")), os=platform.mac_ver()[0],
                os_build=command("sw_vers", "-buildVersion"), profile=device_profile(product, chip, ram))


def summary(rows):
    warm = [r["ms"] for r in rows if r.get("phase") == "warm" and r.get("ok")]
    if not warm:
        return {"warm_n": 0}
    return dict(warm_n=len(warm), median_ms=statistics.median(warm),
                p95_ms=sorted(warm)[math.ceil(.95 * len(warm)) - 1],
                stdev_ms=round(statistics.stdev(warm), 3) if len(warm) > 1 else None)


def digest(path):
    with path.open("rb") as f:
        return hashlib.file_digest(f, "sha256").hexdigest()


def checkpoint(model, hub):
    if model.startswith(("/", "~", ".")):
        root = Path(model).expanduser().resolve(strict=True)
        return root, root.name, str(root)
    if len(model.split("/")) != 2 or any(x in ("", ".", "..") for x in model.split("/")):
        raise ValueError("Specify a local directory or a cached owner/repository")
    cache = hub / ("models--" + model.replace("/", "--"))
    revision = (cache / "refs/main").read_text().strip()
    if not revision.isalnum():
        raise ValueError("Invalid cached revision")
    return (cache / "snapshots" / revision).resolve(strict=True), model, model


def model_record(root):
    files = sorted(p for p in root.iterdir() if p.suffix in (".safetensors", ".json", ".model", ".jinja"))
    if not any(p.suffix == ".safetensors" for p in files):
        raise ValueError("No complete local safetensors checkpoint found")
    config = json.loads((root / "config.json").read_text()) if (root / "config.json").exists() else {}
    quant = config.get("quantization") or config.get("quantization_config") or {}
    return dict(revision=root.name if root.parent.name == "snapshots" else None,
                weights_bytes=sum(p.stat().st_size for p in files if p.suffix == ".safetensors"),
                dtype=config.get("dtype", config.get("torch_dtype")),
                quantization={k:quant[k] for k in ("bits", "group_size", "mode") if k in quant},
                file_sha256={p.name: digest(p) for p in files})


def image_url(color):
    from PIL import Image
    out = io.BytesIO()
    Image.new("RGB", (224, 224), color).save(out, "PNG")
    return "data:image/png;base64," + base64.b64encode(out.getvalue()).decode()


def chat_cases():
    tool = dict(type="function", function=dict(name="weather", description="Look up weather",
                parameters=dict(type="object", properties={"city": {"type": "string"}}, required=["city"])))
    return [
        ("chat", "What is 23 plus 19? Answer with the number alone.", {}),
        ("coding", "In Python, what does list(range(2, 9, 3)) print? Return only the JSON array.", {}),
        ("decode", "Return the integers from 1 through 25 inclusive in ascending order, as a JSON array with no other text.", {}),
        ("structured_output", 'Return a JSON object with the single key city and value Utrecht.',
         {"response_format": {"type": "json_object"}}),
        ("tools", "Use the weather function to check Utrecht.", {"tools": [tool]}),
        ("vision", [{"type": "image_url", "image_url": {"url": image_url("red")}},
                    {"type": "text", "text": "What color is this? Reply with one English word."}], {}),
        ("multi_image", [{"type": "image_url", "image_url": {"url": image_url("red")}},
                         {"type": "image_url", "image_url": {"url": image_url("blue")}},
                         {"type": "text", "text": "Name the two colors in order. Reply only with a JSON array of two lower-case English words."}], {}),
        *[(f"context_{n}", "The ticket number is 7319. " + "The train left Utrecht. " * n +
           "Which ticket number was mentioned? Reply only with its digits.", {}) for n in (128, 640)],
    ]


def valid_chat(case, text, calls):
    try:
        if case == "tools":
            return len(calls) == 1 and calls[0]["name"] == "weather" and json.loads(calls[0]["arguments"]) == {"city":"Utrecht"}
        if case == "structured_output":
            return json.loads(text) == {"city": "Utrecht"}
        if case == "coding":
            return json.loads(text) == [2, 5, 8]
        if case == "decode":
            return json.loads(text) == list(range(1, 26))
        if case == "multi_image":
            return json.loads(text) == ["red", "blue"]
        expected = {"chat": "42", "vision": "red", "context_128": "7319", "context_640": "7319"}
        return text.strip().lower().strip(".") == expected[case]
    except (ValueError, KeyError, TypeError):
        return False


class Capture:
    """Observe server-side emissions before TestClient buffers a streaming response."""
    def __init__(self, app):
        self.app = app
        self.events = []

    async def __call__(self, scope, receive, send):
        async def record(message):
            if message["type"] == "http.response.body" and message.get("body"):
                self.events.append((clock(), message["body"]))
            await send(message)
        await self.app(scope, receive, record)


def chat_metrics(row, events, start):
    text, calls, times = [], {}, []
    for stamp, raw in events:
        for line in raw.splitlines():
            if not line.startswith(b"data:") or line[5:].strip() == b"[DONE]":
                continue
            message = json.loads(line[5:])
            if message.get("error"):
                # HTTP 200 can precede a rejected request. Never archive arbitrary server messages.
                detail = str(message["error"])
                limits = {
                    "Structured response_format is not supported with speculative decoding":
                        "incompatible_speculative_schema",
                    "QSAKVCache does not support quantized continuous batching":
                        "incompatible_quantized_cache",
                }
                row["stream_error"] = next((name for message,name in limits.items() if message in detail),
                                           "rejected_stream")
                row.update(ok=False, fixture_pass=False)
                return
            if message.get("usage"):
                row["tokens"] = {k:v for k,v in message["usage"].items() if isinstance(v, int)}
            if (message.get("timings") or {}).get("prompt_n") is not None:
                row["engine"] = message["timings"]
            for choice in message.get("choices", []):
                if choice.get("finish_reason"):
                    row["finish_reason"] = choice["finish_reason"]
                delta = choice.get("delta") or {}
                if any(delta.get(k) for k in ("content", "reasoning", "reasoning_content", "tool_calls")):
                    times.append(stamp)
                text.append(delta.get("content") or "")
                for part in delta.get("tool_calls") or []:
                    fn = calls.setdefault(part.get("index", 0), {"name":"", "arguments":""})
                    for key in fn:
                        fn[key] += (part.get("function") or {}).get(key) or ""
    if times:
        row["first_delta_ms"] = round((times[0] - start)*1000, 3)
        row["delta_intervals_ms"] = [round(1000*(b-a), 3) for a,b in zip(times,times[1:])]
        generated = row.get("tokens", {}).get("completion_tokens", 0)
        if generated > 1 and times[-1] > times[0]:
            row["service_tpot_ms"] = round(1000*(times[-1]-times[0])/(generated-1),3)
    row["fixture_pass"] = valid_chat(row["case"], "".join(text), calls)
    row["output_sha256"] = hashlib.sha256(json.dumps(["".join(text),calls],sort_keys=True).encode()).hexdigest()
    if not row["fixture_pass"]:
        # All inputs are fixed public fixtures. Keep format and truncation failures inspectable.
        row["failed_fixture_response"] = "".join(text)[:1024]
    row["ok"] = bool(times)


def make_cases(suite, model, tmp, max_tokens=192):
    if suite == "chat":
        for name, prompt, options in chat_cases():
            body = dict(model=model, messages=[dict(role="user",content=prompt)],
                        temperature=0, max_tokens=max_tokens, stream=True, stream_options={"include_usage":True},
                        enable_thinking=False, **options)
            yield name, "/v1/chat/completions", {"json":body}
    elif suite in ("embeddings", "image_embeddings"):
        if suite == "embeddings":
            def chat(instruction, text):
                return f"<|im_start|>system\n{instruction}<|im_end|>\n<|im_start|>user\n{text}<|im_end|>\n<|im_start|>assistant\n"
            inputs = [chat("Retrieve images or text relevant to the user's query.", "Waar stopt de trein?"),
                      chat("Represent the user's input.", "De trein stopt bij station Utrecht."),
                      chat("Represent the user's input.", "De bakker verkoopt brood.")]
        else:
            inputs = ["a red square", image_url("red"), image_url("blue")]
        yield suite, "/v1/embeddings", {"json":dict(input=inputs, model=model, encoding_format="base64")}
    elif suite == "tts":
        yield suite, "/v1/audio/speech", {"json":dict(model=model,input=SPEECH, lang_code="nl", response_format="wav",
                                                      stream=True, streaming_interval=.4, max_tokens=256)}
    else:
        wav = tmp / "fixture.wav"
        command("/usr/bin/say", "-v", "Xander", "--file-format=WAVE", "--data-format=LEI16@16000", "-o", str(wav), SPEECH + " Instappen kan op spoor vier.")
        path = "diarizations" if suite == "diarization" else "speaker_embeddings"
        data = {"model":model}
        if suite == "speaker_embeddings":
            data["windows"] = json.dumps([{"start":0, "end":3}])
        yield suite, "/v1/audio/" + path, {"data":data,"files":{"file":("test.wav",wav.read_bytes(),"audio/wav")}}


def input_digest(path, request):
    # Keep local paths out of the report. Compare model identity separately by file hashes.
    body = dict(request.get("json", request.get("data", {})))
    body.pop("model", None)
    h = hashlib.sha256(json.dumps([path,body],sort_keys=True).encode())
    if "files" in request:
        import wave
        with wave.open(io.BytesIO(request["files"]["file"][1])) as clip:
            h.update(str(clip.getparams()).encode())
            h.update(clip.readframes(clip.getnframes()))
    return h.hexdigest()


def measure(client, capture, case, phase):
    import mlx.core as mx
    import numpy as np
    name, path, request = case
    capture.events.clear()
    mx.reset_peak_memory()
    row = dict(case=name, phase=phase, ok=False, input_sha256=input_digest(path, request))
    before = time.process_time()
    start = clock()
    response = client.post(path, **request)
    row.update(ms=round(1000*(clock()-start),3), process_cpu_ms=round(1000*(time.process_time()-before),3),
               status=response.status_code, peak_mlx_bytes=mx.get_peak_memory(),
               process_maxrss_bytes=resource.getrusage(resource.RUSAGE_SELF).ru_maxrss,
               route=response.headers.get("x-amsi-route"), provider=response.headers.get("x-amsi-provider"))
    if response.status_code != 200:
        print(name, response.status_code, response.text[:360], file=sys.stderr)
        return row
    if path == "/v1/chat/completions":
        chat_metrics(row, capture.events, start)
    elif path == "/v1/embeddings":
        vectors = np.stack([np.frombuffer(base64.b64decode(item["embedding"],validate=True), dtype="<f4")
                            for item in response.json()["data"]])
        row["sha256"] = hashlib.sha256(vectors.tobytes()).hexdigest()
        row["shape"] = list(vectors.shape)
        norms = np.linalg.norm(vectors,axis=1)
        row["ok"] = bool(len(vectors)==3 and np.isfinite(vectors).all() and (norms>0).all())
        if row["ok"]:
            x = vectors / norms[:,None]
            row["fixture_pass"] = bool(x[0]@x[1] > x[0]@x[2])
    elif name == "tts":
        from mlx_audio import audio_io
        samples = []
        for stamp, raw in capture.events:
            signal, rate = audio_io.read(io.BytesIO(raw))
            if len(signal) and np.isfinite(signal).all() and np.max(np.abs(signal)) > 1e-5:
                row.setdefault("first_pcm_ms", round((stamp-start)*1000,3))
            samples.append(len(signal)/rate)
        row.update(ok="first_pcm_ms" in row, seconds=sum(samples), chunks=len(samples))
        if sum(samples):
            row["rtf"] = row["ms"] / (1000*sum(samples))
    else:
        result = response.json()
        row["fields"] = sorted(result)
        if name == "speaker_embeddings":
            vector = np.array(result["embedding"])
            row["dimensions"] = len(vector)
            row["ok"] = bool(vector.shape == (192,) and abs(np.linalg.norm(vector)-1) < .001)
        else:
            row["segments"] = len(result["segments"])
            row["ok"] = bool(result["segments"]) and all(0 <= s["start"] < s["end"] for s in result["segments"])
    return row


def isolate(tmp, hub, key):
    os.environ.clear()
    os.environ.update(PATH="/usr/bin:/bin:/usr/sbin:/sbin",HOME=str(tmp),TMPDIR=str(tmp),
                      HF_HUB_OFFLINE="1",TRANSFORMERS_OFFLINE="1",HF_HUB_DISABLE_TELEMETRY="1",
                      HF_HOME=str(tmp), HF_HUB_CACHE=str(hub), MLX_VLM_SERVER_API_KEY=key,
                      NATIV_GENERATION_API_KEY=key, NATIV_GENERATION_ROOT=str(tmp/"generation"),
                      NATIV_COMPUTE_LEASE_PATH=str(tmp/"lock"),MLX_PLATFORM_ANALYTICS_DB_PATH=str(tmp/"analytics"))
    os.chdir(tmp)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("suite", choices=MODELS)
    parser.add_argument("--model", help="Local path or owner/repository already cached")
    parser.add_argument("--draft", help="Existing DFlash checkpoint to compare against the same target without drafting")
    parser.add_argument("--prefix-cache", action="store_true", help="Enable the host's bounded memory prefix cache")
    parser.add_argument("--kv-bits", type=int, choices=[4,8], help="Request uniform KV quantization")
    parser.add_argument("--max-tokens",type=int,default=192,help="Chat output token limit")
    parser.add_argument("--cases", nargs="+", help="Subset of chat case names, e.g. chat decode tools")
    parser.add_argument("--out", type=Path, required=True)
    parser.add_argument("--repetitions", type=int, default=5)
    parser.add_argument("--hub", type=Path, default=Path.home()/".cache/huggingface/hub")
    args = parser.parse_args()
    if args.repetitions < 1 or args.max_tokens < 1:
        parser.error("Use positive repetitions and token limits.")
    if (args.draft or args.cases or args.prefix_cache or args.kv_bits) and args.suite != "chat":
        parser.error("Draft, cache and case options require chat")
    out = args.out.resolve()
    out.parent.mkdir(parents=True, exist_ok=True)
    hw = hardware()
    root, label, model = checkpoint(args.model or MODELS[args.suite],args.hub.resolve())
    report = dict(schema_version=1, suite=args.suite, hardware=hw, profile=hw["profile"], model=label,
                  probe_sha256=digest(Path(__file__)), repetitions=args.repetitions,
                  timestamp=datetime.now(timezone.utc).isoformat(), model_files=model_record(root),
                  versions={p: importlib.metadata.version(p) for p in ("mlx","mlx-vlm","mlx-audio","numpy")},
                  scope="packaged ASGI service in process, no network, UI or playback", runs=[])
    if args.draft:
        draft, draft_id, draft_model = checkpoint(args.draft, args.hub.resolve())
        report["draft"] = dict(id=draft_id, kind="dflash", **model_record(draft))
    weight_size = report["model_files"]["weights_bytes"] + report.get("draft", {}).get("weights_bytes", 0)
    if weight_size > (hw["memory_gib"] - 4) * 2**30:
        parser.error("Choose a smaller installed model. This checkpoint leaves less than 4 GiB for the OS and workspaces.")
    with tempfile.TemporaryDirectory() as home:
        tmp = Path(home)
        key = secrets.token_hex(24)
        isolate(tmp, args.hub.resolve(), key)
        if args.draft:
            os.environ.update(MLX_VLM_DRAFT_KIND="dflash", MLX_VLM_DRAFT_MODEL=draft_model)
        if args.prefix_cache:
            os.environ.update(APC_ENABLED="1", APC_DISK_ENABLED="0")
        if args.kv_bits:
            os.environ.update(KV_BITS=str(args.kv_bits))
        import nativ_server
        from fastapi.testclient import TestClient
        from nativ_generation.memory import snapshot
        from nativ_generation import computer, host_admission, memory, model_memory, workload_memory
        modules = (computer, host_admission, memory, model_memory, workload_memory)
        if hasattr(memory, "inference"):
            from nativ_generation import darwin_memory, inference
            modules += (darwin_memory, inference)
        report.update(server_sha256=digest(Path(nativ_server.__file__)), initial_memory=snapshot(),
                      overlay={m.__name__:digest(Path(m.__file__)) for m in modules})
        capture = Capture(nativ_server.base.app)
        cases = list(make_cases(args.suite,model,tmp,args.max_tokens))
        if args.cases:
            if set(args.cases) - {case[0] for case in cases}:
                parser.error("Unknown chat case")
            cases = [case for case in cases if case[0] in args.cases]
        report["settings"] = dict(cases=[c[0] for c in cases], cache="fresh process, files read for hashing")
        if args.suite=="chat":
            report["settings"].update(temperature=0, max_tokens=args.max_tokens, enable_thinking=False, stream=True,
                                      apc_enabled=args.prefix_cache, kv_bits=args.kv_bits)
        with TestClient(capture, headers={"Authorization": "Bearer "+key},client=("127.0.0.1",12345)) as c:
            for n in range(1+args.repetitions):
                for i, case in enumerate(cases):
                    phase = "warm" if n else ("first" if i==0 else "warmup")
                    row = measure(c,capture,case,phase)
                    if n == 0:
                        memory = c.get("/v1/amsi/memory").raise_for_status().json()
                        report["resident"] = [{k:entry.get(k) for k in ("kind","model","provider","estimated_bytes","selection")}
                                              for entry in memory["loaded_models"]]
                    report["runs"].append(row)
                    out.write_text(json.dumps(report,indent=2)+"\n")
                    print(row["case"],phase,row["ms"],row["ok"],row.get("fixture_pass"),flush=True)
            report["final_memory"] = snapshot()
            unload = c.post("/v1/amsi/unload-idle")
            report["unload"] = dict(status=unload.status_code)
            if unload.is_success:
                status = unload.json()
                report["unload"].update(remaining=len(status["loaded_models"]), active=status["active_count"])
        report["summary"]={case[0]:summary([r for r in report["runs"] if r["case"]==case[0]]) for case in cases}
        out.write_text(json.dumps(report,indent=2)+"\n")
        return int(not all(r["ok"] and r.get("fixture_pass", True) for r in report["runs"]))


if __name__ == "__main__":
    sys.exit(main())
