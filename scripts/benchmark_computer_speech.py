#!/usr/bin/env python3
"""Compare Dutch local STT with Amsi's packaged Python. Run explicitly on macOS.

Uses the installed Xander and Ellen system voices to create identical test
prompts, and two pinned FLEURS recordings from Cohere's public examples.
No microphone, private data or computer actions. Each model runs alone in a
child process. All test audio, transcripts and measurements stay under build/.
"""

from __future__ import annotations

import argparse
import hashlib
import json
from pathlib import Path
import re
import subprocess
import sys
import time
import unicodedata
import urllib.request
import wave

ROOT = Path(__file__).resolve().parents[1]
OUT = ROOT / "build/command-benchmark"
sys.path.insert(0, str(ROOT / "PythonDistribution/Overlay"))
from nativ_generation import computer

PARAKEET = "mlx-community/parakeet-tdt-0.6b-v3"
BASELINE_REVISION = "ed2b7e8c15f9aaa0b5772e2efb986255eaef7e15"
MODELS = {
    "parakeet": PARAKEET,
    "nano": "mlx-community/cohere-transcribe-2.0-nano-8bit",
    "cohere": "mlx-community/cohere-transcribe-2.0-8bit",
    "unified": computer.UNIFIED,
}
TEST_ROOT = "https://huggingface.co/CohereLabs/cohere-transcribe-2.0/resolve/e7a14c47621a0b2f905fe22e42f601ac0e218201/tests/"
SAMPLES_SHA256 = "f02ad9be20851e401001b6888a99c61c57e8501ee2633519d53c672c80acee4b"
COMMANDS = """Open mijn agenda.
Sluit dit venster.
Ga terug naar het vorige scherm.
Open een nieuw tabblad in Safari.
Zoek naar een trein van Utrecht naar Amsterdam.
Open de map met downloads.
Laat de bestanden als lijst zien.
Sorteer deze map op datum.
Toon de meest recente documenten.
Open het bovenste bestand in Voorvertoning.
Selecteer alle tekst in dit venster.
Kopieer de geselecteerde tekst.
Plak de tekst onder de titel.
Maak de laatste wijziging ongedaan.
Zoek het woord afspraak op deze pagina.
Ga naar de volgende alinea.
Maak de eerste regel vet.
Zet deze zin tussen aanhalingstekens.
Vergroot de tekst een beetje.
Bewaar dit document op het bureaublad.
Open de systeeminstellingen.
Zet de helderheid iets lager.
Schakel de donkere modus in.
Zet het geluid uit.
Zet de muziek wat harder.
Speel het volgende nummer af.
Pauzeer de muziek.
Waar vind ik de instellingen voor mijn toetsenbord?
Verbind mijn koptelefoon via Bluetooth.
Laat de batterijstatus zien.
Open een nieuwe notitie.
Schrijf op dat ik morgen de fiets ophaal.
Maak een lijst met brood, appels en kaas.
Voeg een herinnering toe voor morgenmiddag.
Wat staat er vrijdag in mijn agenda?
Plan een overleg voor aanstaande dinsdag.
Verplaats de afspraak naar donderdag.
Laat de afspraken van volgende week zien.
Maak een concept voor een bericht.
Zoek naar de mail over de vergadering.
Open Finder en maak een nieuwe map.
Noem de map vakantiefoto's.
Verplaats het geselecteerde bestand naar documenten.
Dupliceer de foto en draai de kopie naar links.
Open het menu linksboven.
Klik op de blauwe knop.
Ga met de muis naar de rechterbovenhoek.
Scrol omhoog tot de titel zichtbaar is.
Open de link in een nieuw venster.
Wissel naar de vorige toepassing.
Stuur dit bericht nog niet.
Verwijder het bestand niet.
Sla de wijzigingen niet op.
Open de bijlage maar verstuur niets.
Annuleer de laatste opdracht.
Stop met luisteren.
Ga naar de website van de bibliotheek.
Toon mijn openstaande taken.
Zoek in de notities naar boodschappen.
Sluit alleen het huidige tabblad.""".splitlines()


def fixture(relative, digest):
    path = OUT / Path(relative).name
    data = path.read_bytes() if path.exists() else urllib.request.urlopen(TEST_ROOT + relative, timeout=30).read()
    if hashlib.sha256(data).hexdigest() != digest:
        raise ValueError(f"Incorrect fixture hash for {relative}")
    if not path.exists():
        path.write_bytes(data)
    return path


def prepare():
    OUT.mkdir(parents=True, exist_ok=True)
    metadata = json.loads(fixture("samples.json", SAMPLES_SHA256).read_bytes())
    rows = []
    for sample in metadata["samples"]:
        if sample["language"] == "nl":
            audio = fixture(sample["audio"], sample["audio_sha256"])
            rows.append(dict(group="FLEURS", file=audio.name, ref=sample["reference"]))
    if len(rows) != 2:
        raise ValueError("Dutch test samples missing")
    for voice in ("Xander", "Ellen"):
        for text in COMMANDS:
            digest = hashlib.sha256(text.encode()).hexdigest()[:12]
            path = OUT / f"{voice}-170-{digest}.wav"
            if not path.exists():
                subprocess.run(["/usr/bin/say", "-v", voice, "-r", "170", "-o", str(path),
                                "--file-format=WAVE", "--data-format=LEI16@16000", text], check=True)
            rows.append(dict(group=voice, file=path.name, ref=text))
    (OUT / "input.json").write_text(json.dumps(rows, ensure_ascii=False, indent=2))


def words(text):
    text = unicodedata.normalize("NFC", text.casefold())
    text = re.sub(r"(?<=\d)[.](?=\d)", "", text)
    return re.findall(r"[^\W_]+", text.replace("’", "").replace("'", ""))


def edits(reference, hypothesis):
    row = list(range(len(hypothesis) + 1))
    for i, word in enumerate(reference, 1):
        next_row = [i]
        for j, guess in enumerate(hypothesis, 1):
            next_row.append(min(row[j] + 1, next_row[-1] + 1, row[j - 1] + (word != guess)))
        row = next_row
    return row[-1]


def score(rows):
    import numpy as np
    times = [r["ms"] for r in rows]
    error = sum(r["edits"] for r in rows)
    count = sum(len(words(r["ref"])) for r in rows)
    return dict(n=len(rows), exact=sum(r["edits"] == 0 for r in rows), edits=error, words=count,
                wer=round(error / count, 4), p50_ms=round(float(np.median(times)), 1),
                p95_ms=round(float(np.percentile(times, 95)), 1))


def evaluate(key):
    import mlx.core as mx
    import numpy as np
    from mlx_audio.stt import load
    from huggingface_hub import snapshot_download
    from nativ_generation.memory import MemoryGuard, checkpoint_estimate, memory_budget
    from nativ_generation.model_memory import set_allocator_limits

    repo = MODELS[key]
    if repo == PARAKEET:
        path = snapshot_download(repo, revision=BASELINE_REVISION, local_files_only=True,
                                 allow_patterns=["config.json", "model.safetensors", "tokenizer.model", "vocab.txt"])
    else:
        path = computer.snapshot(repo)
    rows = json.loads((OUT / "input.json").read_text())
    budget = memory_budget()
    set_allocator_limits(budget)
    guard = MemoryGuard(strict=True)
    estimate = checkpoint_estimate(path, "audio_stt")
    with budget.reserve("Dutch STT benchmark", estimate["estimated_bytes"]) as claim:
        start = time.perf_counter()
        # Parakeet's NeMo config omits model_type, and a snapshot folder is named by SHA.
        model = load(path, model_type="parakeet") if repo == PARAKEET else load(path)
        mx.synchronize()
        load_ms = (time.perf_counter() - start) * 1000
        claim.mark_resident(mx.get_active_memory())
        options = {} if key == "parakeet" else {"language": "nl"}
        if key in ("nano", "cohere"):
            options["transcript_mode"] = "verbatim"
        # One unscored warm-up, then the same file order for every model.
        for i, row in enumerate([rows[2]] + rows):
            guard.check()
            with wave.open(str(OUT / row["file"])) as f:
                if (f.getframerate(), f.getnchannels(), f.getsampwidth()) != (16000, 1, 2):
                    raise ValueError(f"Unexpected audio format: {row['file']}")
                pcm = np.frombuffer(f.readframes(f.getnframes()), dtype="<i2").astype(np.float32) / 32768
            if len(pcm) < 1600 or not np.any(pcm):
                raise ValueError(f"Invalid test recording: {row['file']}")
            start = time.perf_counter()
            text = model.generate(mx.array(pcm), **options).text.strip()
            mx.synchronize()
            ms = (time.perf_counter() - start) * 1000
            if i:
                row.update(text=text, ms=round(ms, 3), duration_s=len(pcm) / 16000,
                           edits=edits(words(row["ref"]), words(text)))
        summaries = {group: score([r for r in rows if r["group"] == group])
                     for group in ("FLEURS", "Xander", "Ellen")}
        summaries["commands"] = score([r for r in rows if r["group"] != "FLEURS"])
        result = dict(repo=repo, revision=Path(path).name, load_ms=round(load_ms, 1),
                      peak_mlx_bytes=mx.get_peak_memory(), scores=summaries, rows=rows)
        (OUT / f"{key}.json").write_text(json.dumps(result, indent=2, ensure_ascii=False))
        print(key, summaries, "MLX peak MB", round(result["peak_mlx_bytes"] / 1e6), flush=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--worker", choices=MODELS, help=argparse.SUPPRESS)
    args = parser.parse_args()
    if args.worker:
        evaluate(args.worker)
    else:
        prepare()
        for key in MODELS:
            subprocess.run([sys.executable, "-B", __file__, "--worker", key], check=True)
