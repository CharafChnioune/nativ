#!/usr/bin/env python3
"""Exercise cached models together on the real server. Never play speech or contact a peer."""
from __future__ import annotations

import argparse
from concurrent.futures import ThreadPoolExecutor
from contextlib import nullcontext
from datetime import datetime, timezone
import importlib.metadata
import json
from pathlib import Path
import plistlib
import resource
import secrets
import subprocess
import sys
import tempfile
import threading
import time
import wave

sys.path.insert(0, str(Path(__file__).resolve().parent))
import run
import translation
from apple import Worker

ASR = "mlx-community/cohere-transcribe-2.0-8bit"
TRANSLATE = ("Translate from {source} to {target}. Preserve names, numbers, dates, times and negation. "
             "Return only the translation. No explanations.")
LANG = {"nl": "Dutch", "es": "Spanish"}


def elapsed(start):
    return round(1000 * (run.clock() - start), 3)


def gpu_samples(stop, samples):
    start = run.clock()
    while not stop.is_set():
        try:
            raw = subprocess.check_output(["/usr/sbin/ioreg", "-r", "-d", "1", "-c", "IOAccelerator", "-a"], timeout=3)
            for device in plistlib.loads(raw):
                percent = device.get("PerformanceStatistics", {}).get("Device Utilization %")
                if percent is not None:
                    samples.append([elapsed(start), percent])
        except (OSError, ValueError, subprocess.SubprocessError, plistlib.InvalidFileException):
            return
        stop.wait(1)


def transcribe(client, model, data, source):
    response = client.post("/v1/audio/transcriptions",
                           data=dict(model=model, task="transcribe", response_format="json", language=source),
                           files={"file": ("turn.wav", data, "audio/wav")})
    return response.raise_for_status().json()["text"].strip()


def cascade(client, models, case, data, tmp, apple):
    """Measure ASR → text translation → complete synthetic voice file after source commit."""
    start = run.clock()
    text = transcribe(client, models["stt"], data, case["source"])
    asr_ms = elapsed(start)
    if apple:
        translated = apple.call(source=case["source"], target=case["target"],text=text)
        if "error" in translated:
            raise RuntimeError("The installed Apple language pair could not translate this input")
        caption = translated["text"].strip()
    else:
        prompt = TRANSLATE.format(source=LANG[case["source"]], target=LANG[case["target"]])
        messages = [dict(role="system", content=prompt), dict(role="user", content=text)]
        response = client.post("/v1/chat/completions", json=dict(model=models["chat"], messages=messages,
                               temperature=0, stream=False, max_tokens=96, enable_thinking=False))
        caption = response.raise_for_status().json()["choices"][0]["message"]["content"].strip()
    text_ms = elapsed(start)
    target = case["target"]
    # Supply generated text as data. Never run model output as arguments or executable code.
    path = tmp / "translated.wav"
    path.unlink(missing_ok=True)
    subprocess.run(["/usr/bin/say", "-v", translation.VOICES[target], "--file-format=WAVE",
                    "--data-format=LEI16@16000", "-o", str(path)], input=caption, text=True,
                   check=True, timeout=30)
    total = elapsed(start)
    with wave.open(str(path)) as clip:
        frames = clip.getnframes()
        audible_signal = bool(frames and any(clip.readframes(frames)))
    markers = translation.missing_markers(case["fixture"], target, caption)
    return dict(**case, ms=total, asr_ms=asr_ms, translation_ms=round(text_ms-asr_ms, 3),
                file_synthesis_ms=round(total-text_ms, 3), first_pcm_ms=None, audible_ms=None,
                transcript=text, caption=caption, missing_markers=markers, output_samples=frames,
                chrf2=translation.chrf2(caption, translation.FIXTURES[case["fixture"]][target]),
                ok=bool(text and caption and audible_signal), fixture_pass=bool(caption and not markers))


def mixed(client, workers, models, data, concurrent, strict_schema):
    """Use one ASGI event loop with competing callers, just as on the local server."""
    prompt = next(text for name,text,_ in run.chat_cases() if name=="decode")
    evidence = {}

    def chat():
        options = {}
        if strict_schema:
            options["response_format"] = {"type":"json_schema","json_schema":{
                "name":"integer_sequence","strict":True,"schema":{"type":"array","items":{"type":"integer"}}}}
        response = client.post("/v1/chat/completions", json=dict(model=models["chat"],
                               messages=[dict(role="user", content=prompt)],
                               temperature=0, max_tokens=192, stream=False, enable_thinking=False, **options))
        reply = response.raise_for_status().json()["choices"][0]["message"]["content"]
        evidence["reply"] = reply
        return run.valid_chat("decode", reply, {})

    def stt():
        text = transcribe(client, models["stt"], data, "nl")
        evidence["transcript"] = text
        return text.casefold() == translation.FIXTURES["appointment"]["nl"].casefold()

    def tts():
        response = client.post("/v1/audio/speech", json=dict(model=models["tts"], input=run.SPEECH,
                               lang_code="nl", response_format="wav", stream=False, max_tokens=256))
        return response.raise_for_status().content.startswith(b"RIFF")

    def search():
        response = client.post("/v1/embeddings", json=dict(model=models["search"],
                               input=["The next train leaves Utrecht."], encoding_format="base64"))
        return bool(response.raise_for_status().json()["data"][0]["embedding"])

    work = dict(chat=chat, stt=stt, tts=tts, search=search)
    barrier = threading.Barrier(len(work), timeout=15)

    def invoke(func):
        if concurrent:
            barrier.wait()
        start = run.clock()
        try:
            return dict(ok=func(), ms=elapsed(start))
        except Exception as error:
            status = getattr(getattr(error, "response", None), "status_code", None)
            return dict(ok=False, ms=elapsed(start), status=status, error=type(error).__name__)

    start = run.clock()
    if concurrent:
        tasks = {name:workers.submit(invoke, func) for name, func in work.items()}
        results = {name:t.result() for name, t in tasks.items()}
    else:
        results = {name:invoke(func) for name, func in work.items()}
    return dict(case="concurrent" if concurrent else "serial", ms=elapsed(start),
                operations=results, evidence=evidence, ok=all(r["ok"] for r in results.values()))


def memory(client):
    status = client.get("/v1/amsi/memory").raise_for_status().json()
    result = {k:status.get(k) for k in ("active_count", "waiting_count", "pressure", "available_bytes",
              "active_mlx_bytes", "system_swap_bytes", "prefix_cache_bytes")}
    result["resident"] = [{k:m.get(k) for k in ("kind","model","provider","estimated_bytes")}
                          for m in status["loaded_models"]]
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("suite", choices=["mixed","cascade"])
    parser.add_argument("--chat", default=run.MODELS["chat"])
    parser.add_argument("--stt", default=ASR)
    parser.add_argument("--apple-mt", type=Path, help="Local AppleEngines executable for installed Translation pairs")
    parser.add_argument("--strict-schema",action="store_true",help="Require an array of integers during mixed requests")
    parser.add_argument("--hub", type=Path, default=Path.home()/".cache/huggingface/hub")
    parser.add_argument("--out", type=Path, required=True)
    parser.add_argument("--repetitions", type=int, default=4)
    args = parser.parse_args()
    if args.repetitions < 1:
        parser.error("Use a positive number of repetitions")
    if args.apple_mt and args.suite != "cascade":
        parser.error("--apple-mt requires cascade")
    if args.strict_schema and args.suite != "mixed":
        parser.error("--strict-schema requires mixed")
    out = args.out.resolve()
    out.parent.mkdir(parents=True, exist_ok=True)
    hw = run.hardware()
    report = dict(schema_version=1, suite=args.suite, hardware=hw, profile=hw["profile"],
                  timestamp=datetime.now(timezone.utc).isoformat(), probe_sha256=run.digest(Path(__file__)),
                  versions={p: importlib.metadata.version(p) for p in ("mlx","mlx-vlm","mlx-audio","numpy")},
                  scope="In-process offline ASGI, synthetic turns only, no endpoints, UI or playback",
                  models={}, runs=[], system_gpu_percent_by_ms=[], energy_j=None, temperature_c=None)
    models = dict(stt=args.stt, chat=args.chat)
    if args.suite == "mixed":
        report["strict_schema"] = args.strict_schema
        models.update(tts=run.MODELS["tts"], search=run.MODELS["image_embeddings"])
    else:
        if args.apple_mt:
            del models["chat"]
            report["swift_sha256"] = run.digest(Path(__file__).with_name("AppleEngines.swift"))
        report.update(status="unqualified", system_prompt=None if args.apple_mt else TRANSLATE,
                      translation_engine="Translation" if args.apple_mt else "mlx-vlm", system_voices=translation.VOICES,
                      human_turns=0, human_accuracy=None, audible_delay_ms=None,
                      average_lagging_ms=None, vad_included=False)
    for name, spec in models.items():
        root, label, models[name] = run.checkpoint(spec, args.hub.resolve())
        report["models"][name] = dict(id=label, **run.model_record(root))
    if sum(m["weights_bytes"] for m in report["models"].values()) > (hw["memory_gib"]-4)*2**30:
        parser.error("Select smaller installed checkpoints to leave at least 4 GiB for workspaces and macOS.")
    with tempfile.TemporaryDirectory() as home, (Worker(args.apple_mt.resolve()) if args.apple_mt else nullcontext()) as apple:
        tmp = Path(home)
        cases = [(case, (tmp / (case["fixture"]+"-"+case["source"]+".wav")).read_bytes())
                 for case, _ in translation.synthetic_inputs(tmp)]
        key = secrets.token_hex(24)
        run.isolate(tmp, args.hub.resolve(), key)
        from fastapi.testclient import TestClient
        import mlx.core as mx
        import nativ_server
        from nativ_generation import computer, host_admission, model_memory
        from nativ_generation.memory import snapshot
        report.update(server_sha256=run.digest(Path(nativ_server.__file__)), initial_memory=snapshot(),
                      overlay={m.__name__:run.digest(Path(m.__file__)) for m in (computer,host_admission,model_memory)},
                      thermal_before=run.command("/usr/bin/pmset", "-g", "therm"))
        with TestClient(nativ_server.base.app, headers={"Authorization":"Bearer "+key},
                        client=("127.0.0.1",12345)) as c, ThreadPoolExecutor(max_workers=4) as workers:
            stop = threading.Event()
            sampler = threading.Thread(target=gpu_samples, args=(stop,report["system_gpu_percent_by_ms"]),daemon=True)
            sampler.start()
            try:
                for n in range(1+args.repetitions):
                    order = (True, False) if n%2 else (False, True)
                    for item in (cases if args.suite=="cascade" else order):
                        mx.reset_peak_memory()
                        cpu = time.process_time()
                        if args.suite == "cascade":
                            case, data = item
                            row = cascade(c, models, case, data, tmp, apple)
                            row["case"] = case["source"]+"_"+case["target"]
                        else:
                            row = mixed(c, workers, models, cases[0][1], item, args.strict_schema)
                        row.update(phase="warm" if n else ("warmup" if report["runs"] else "first"),
                                   process_cpu_ms=round(1000*(time.process_time()-cpu), 3),
                                   process_maxrss_bytes=resource.getrusage(resource.RUSAGE_SELF).ru_maxrss,
                                   peak_mlx_bytes=mx.get_peak_memory(), memory=memory(c))
                        report["runs"].append(row)
                        out.write_text(json.dumps(report,indent=2)+"\n")
                        print(row["case"], row["phase"], row["ms"], row["ok"], row.get("missing_markers",""), flush=True)
            finally:
                stop.set()
                sampler.join(timeout=4)
            report["final_memory"] = snapshot()
            c.post("/v1/amsi/unload-idle").raise_for_status()
            report["after_unload"] = memory(c)
            report["thermal_after"] = run.command("/usr/bin/pmset", "-g", "therm")
            report["summary"] = {name:run.summary([r for r in report["runs"] if r["case"]==name])
                                 for name in sorted({r["case"] for r in report["runs"]})}
            out.write_text(json.dumps(report,indent=2)+"\n")
    return int(any(not row["ok"] for row in report["runs"]))


if __name__ == "__main__":
    sys.exit(main())
