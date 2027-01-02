#!/usr/bin/env python3
"""Offline synthetic NL ↔ ES probe of the packaged Translate helper, without capture or playback."""
from __future__ import annotations

import argparse
from collections import Counter
from datetime import datetime, timezone
import hashlib
import importlib.metadata
import json
import os
from pathlib import Path
import re
import resource
import subprocess
import sys
import tempfile
import threading
import time
import unicodedata
import wave

if __package__:
    from . import run
else:
    sys.path.insert(0, str(Path(__file__).resolve().parent))
    import run

ROOT = Path(__file__).resolve().parents[2]
PROMPT = ROOT / "Sources/NativTranslationKit/TranslationInterpreterPrompt.swift"
VOICES = {"nl": "Xander", "es": "Mónica"}
ROUTES = {"direct": "translation", "fixed": "translation_fixed_voice"}
FIXTURES = {
    "appointment": {
        "nl": "De afspraak is donderdag om half vier, niet om vier uur.",
        "es": "La cita es el jueves a las tres y media, no a las cuatro.",
    },
    "books": {
        "nl": "Op twaalf mei brengt Sofia drie boeken naar Madrid.",
        "es": "El doce de mayo Sofía lleva tres libros a Madrid.",
    },
}


def missing_markers(fixture, target, caption):
    """Conservative spot checks on the caption only. Equally valid paraphrases can fail."""
    text = "".join(c for c in unicodedata.normalize("NFD", caption.casefold()) if not unicodedata.combining(c))
    text = " ".join(text.split())
    before_negative = text
    if fixture == "appointment":
        if target == "es":
            checks = {"weekday": r"jueves", "time": r"(?:tres|3) y media|(?:0?3|15)[:.]30",
                      "negative_4": r"no (?:a las? )?(?:cuatro|0?4|16)(?! y media|[:.]30)"}
            negation = "no"
        else:
            checks = {"weekday": r"donderdag", "time": r"half ?(?:vier|4)|(?:0?3|15)[:.]30",
                      "negative_4": r"niet (?:om )?(?:vier|0?4|16)(?![:.]30)"}
            negation = "niet"
        before_negative = re.split(rf"\b{negation}\b", text, maxsplit=1)[0]
    else:
        checks = {"name": r"sofia", "place": r"madrid",
                  "date": r"(?:doce|12) de mayo" if target == "es" else r"(?:twaalf|12) mei",
                  "quantity": r"(?:tres|3) libros" if target == "es" else r"(?:drie|3) boeken"}
    return [label for label, pattern in checks.items()
            if not re.search(rf"\b(?:{pattern})\b", before_negative if label == "time" else text)]


def chrf2(hypothesis, reference):
    """Sentence chrF2 diagnostic, case-sensitive, no whitespace, character orders 1–6."""
    def counts(text, order):
        text = "".join(text.split())
        return Counter(text[i:i + order] for i in range(len(text) - order + 1))

    precision = recall = orders = 0
    for order in range(1, 7):
        output, expected = counts(hypothesis, order), counts(reference, order)
        if output and expected:
            overlap = sum((output & expected).values())
            precision += overlap / sum(output.values())
            recall += overlap / sum(expected.values())
            orders += 1
    return round(500 * precision * recall / (orders * (4 * precision + recall)), 3) if precision else 0.0


def prompts():
    # Evaluate the production source directly so changes to either instruction reach the probe.
    source = PROMPT.read_text() + """
var result = [String: [String: String]]()
for (source, target) in [("nl", "es"), ("es", "nl")] {
    result[source] = ["direct": TranslationInterpreterPrompt.instructions(
        sourceLanguage: source, targetLanguage: target, spokenOutput: true, voice: .female),
        "fixed": TranslationInterpreterPrompt.instructions(sourceLanguage: source, targetLanguage: target)]
}
FileHandle.standardOutput.write(try JSONSerialization.data(withJSONObject: result))
"""
    return json.loads(subprocess.check_output(["/usr/bin/xcrun", "swift", "-"], input=source, text=True, timeout=90))


def synthetic_inputs(tmp):
    for fixture, sentences in FIXTURES.items():
        for source, target in (("nl", "es"), ("es", "nl")):
            path = tmp / f"{fixture}-{source}.wav"
            run.command("/usr/bin/say", "-v", VOICES[source], "--file-format=WAVE", "--data-format=LEI16@16000",
                        "-o", str(path), sentences[source])
            with wave.open(str(path)) as clip:
                if (clip.getnchannels(), clip.getsampwidth(), clip.getframerate()) != (1, 2, 16000):
                    raise ValueError("Expected 16 kHz mono PCM16")
                pcm = clip.readframes(clip.getnframes())
            if not pcm or len(pcm) > 12 * 32000:
                raise ValueError("The synthesized clip must fit in one nonempty app turn")
            yield dict(fixture=fixture, source=source, target=target, input_seconds=len(pcm) / 32000,
                       input_sha256=hashlib.sha256(pcm).hexdigest()), pcm


def turn(engine, clip, case, route, prompt):
    """Time one completed input through Silero and the engine. Wall time excludes scoring."""
    row = dict(case=ROUTES[route], route=route, **case, first_pcm_ms=None, first_text_ms=None,
               audible_ms=None, completed=False, caption="", output_samples=0)
    start = run.clock()

    def elapsed():
        return round((run.clock() - start) * 1000, 3)

    def audio(samples):
        if row["first_pcm_ms"] is None and any(abs(v) > 1 / 32767 for v in samples):
            row["first_pcm_ms"] = elapsed()
        row["output_samples"] += len(samples)

    row["vad_speech"] = engine.hears(clip)
    row["vad_ms"] = elapsed()
    if row["vad_speech"]:
        stop = threading.Event()
        for event, value in engine.respond(prompt, clip, route == "direct", 512, stop):
            if event == "text":
                if row["first_text_ms"] is None and value.strip():
                    row["first_text_ms"] = elapsed()
                row["caption"] += value
            elif event == "audio":
                audio(value)
            elif event == "done":
                row["completed"] = bool(value)
        row["response_ms"] = elapsed()
        if route == "fixed" and row["completed"] and row["caption"].strip():
            for samples in engine.speak(row["caption"], case["target"], "female", 512, 42, stop):
                audio(samples)
    row["ms"] = elapsed()
    row["ok"] = row["completed"] and row["first_pcm_ms"] is not None and row["first_text_ms"] is not None
    row["missing_markers"] = missing_markers(case["fixture"], case["target"], row["caption"])
    row["fixture_pass"] = row["ok"] and not row["missing_markers"]
    row["chrf2"] = chrf2(row["caption"], FIXTURES[case["fixture"]][case["target"]])
    return row


def summarize(rows):
    summaries = {}
    for route in ROUTES:
        for source, target in (("nl", "es"), ("es", "nl")):
            selected = [r for r in rows if r["route"] == route and r["source"] == source and r["phase"] == "warm"]
            summaries[f"{route}_{source}_{target}"] = dict(
                attempts=len(selected), fixture_passes=sum(r["fixture_pass"] for r in selected),
                complete=run.summary(selected),
                first_pcm=run.summary([r | {"ms": r["first_pcm_ms"]} for r in selected]),
            )
    return summaries


def checkpoint(model, hub):
    if model == "default":
        spec = json.loads((ROOT / "Sources/Nativ/Resources/TranslationSpeechModel.json").read_text())["model"]
        repo, revision = spec["repository"], spec["revision"]
        folder = hub / "nativ-translation" / repo.replace("/", "--") / revision / "8bit"
        return folder.resolve(strict=True), repo, revision
    folder, repo, _ = run.checkpoint(model, hub)
    return folder, repo, folder.name if folder.parent.name == "snapshots" else None


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--out", type=Path, required=True)
    parser.add_argument("--model", default="default", help="default, LiquidAI/LFM3-Omni-2B or local path")
    parser.add_argument("--hub", type=Path, default=Path.home() / ".cache/huggingface/hub")
    parser.add_argument("--repetitions", type=int, default=3, help="Warm rounds after one startup round")
    args = parser.parse_args()
    if args.repetitions < 1:
        parser.error("Use a positive number of repetitions.")
    out = args.out.resolve()
    out.parent.mkdir(parents=True, exist_ok=True)
    report = dict(schema_version=1, suite="translation", status="unqualified", human_turns=0,
                  human_accuracy=None, audible_delay_ms=None, average_lagging_ms=None,
                  timestamp=datetime.now(timezone.utc).isoformat(), model=args.model,
                  fixtures=FIXTURES, input_voices=VOICES, output_voice="female", seed=42, max_slots=512,
                  repetitions=args.repetitions, probe_sha256=run.digest(Path(__file__)),
                  scope="Synthetic turns after input commit, packaged SpeechResident and Engine including Silero.",
                  limitations=["No WebRTC endpoint wait, Swift validation, wire pacing, playback or audible delay.",
                               "No human or spoken-content review. Markers and chrF2 compare captions to unreviewed text.",
                               "Direct and two-pass Omni only. No simultaneous alignment or average lagging.",
                               "Load follows file hashing. Small samples cannot establish tail latency or promotion."],
                  runs=[])
    try:
        report["hardware"] = run.hardware()
        report["profile"] = report["hardware"].get("profile")
        root, repo, revision = checkpoint(args.model, args.hub.expanduser().resolve())
        report.update(model=repo, model_files=run.model_record(root),
                      codec_files=run.model_record(root / "audio_tokenizer"), prompts=prompts(),
                      prompt_sha256=run.digest(PROMPT),
                      versions={p: importlib.metadata.version(p) for p in ("mlx", "mlx-vlm", "mlx-audio", "numpy")})
        report["model_files"]["revision"] = revision
        with tempfile.TemporaryDirectory() as home:
            tmp = Path(home)
            inputs = list(synthetic_inputs(tmp))
            os.environ.clear()
            os.environ.update(PATH="/usr/bin:/bin:/usr/sbin:/sbin", HOME=home, TMPDIR=home,
                              HF_HUB_OFFLINE="1", TRANSFORMERS_OFFLINE="1", HF_HUB_DISABLE_TELEMETRY="1",
                              HF_HOME=home, NATIV_COMPUTE_LEASE_PATH=str(tmp / "lock"))
            os.chdir(tmp)
            import mlx.core as mx
            import numpy as np
            import nativ_speech_helper as helper
            from nativ_generation.memory import snapshot

            report.update(helper_sha256=run.digest(Path(helper.__file__)), vad_files=run.model_record(helper.VAD),
                          initial_memory=snapshot(), output_sample_rate=helper.OUTPUT_RATE)
            engine = helper.SpeechResident(str(root))
            helper.set_allocator_limits(engine.budget)
            start = run.clock()
            engine.ready()
            report["load_ms"] = round((run.clock() - start) * 1000, 3)
            try:
                for n in range(1 + args.repetitions):
                    for case, pcm in inputs:
                        clip = np.frombuffer(pcm, "<i2").astype(np.float32) / 32768
                        for route in (reversed(ROUTES) if n % 2 else ROUTES):
                            mx.reset_peak_memory()
                            before = time.process_time()
                            row = turn(engine, clip, case, route, report["prompts"][case["source"]][route])
                            row.update(phase="warm" if n else ("warmup" if report["runs"] else "first"),
                                       process_cpu_ms=round(1000 * (time.process_time() - before), 3),
                                       peak_mlx_bytes=mx.get_peak_memory(),
                                       process_maxrss_bytes=resource.getrusage(resource.RUSAGE_SELF).ru_maxrss)
                            report["runs"].append(row)
                            out.write_text(json.dumps(report, indent=2, ensure_ascii=False) + "\n")
                            print(route, case["source"], case["fixture"], row["phase"], row["first_pcm_ms"],
                                  row["ms"], row["missing_markers"], flush=True)
            finally:
                engine.reservation.close()
            report["final_memory"] = snapshot()
        report["summary"] = summarize(report["runs"])
        return int(not all(r["ok"] for r in report["runs"]))
    except Exception as error:
        report["unavailable"] = type(error).__name__
        raise
    finally:
        out.write_text(json.dumps(report, indent=2, ensure_ascii=False) + "\n")


if __name__ == "__main__":
    sys.exit(main())
