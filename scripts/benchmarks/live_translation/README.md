# Live translation probe

`probe.py` talks to a running Translate speech helper over the loopback protocol the app uses.
It never activates a microphone and never plays generated speech.
`fixture-manifest.json` contains 60 original source texts, 30 Dutch and 30
English, with draft reference translations and empty recording/reviewer fields.
A competent bilingual reviewer must approve references and meaning, protected
numbers/negations and generated speech separately. Noise tags require an actual
noise recording variant. Synthetic `say` output is excluded from human fidelity
and acoustic qualification.

## Start the helper

The helper is a module of the app's Python runtime and runs the speech model on MLX
(see [Live Translate](../../../Docs/features/live-translation.md#models)). Start it the way the app
does, with the model folder Translate downloaded and a fresh key in a private file:

```sh
python="/Applications/Amsi Nativ.app/Contents/Frameworks/NativServerKit.framework/Resources/mlx-vlm-server/python/bin/python3"
model="$HOME/.cache/huggingface/hub/nativ-translation/ORG--NAME/REVISION/8bit"
(umask 077; head -c 24 /dev/urandom | base64 > PRIVATE_KEY_FILE)
NATIV_SPEECH_KEY="$(cat PRIVATE_KEY_FILE)" "$python" -I -B -m nativ_speech_helper --model "$model"
```

It loads one model, listens on a loopback port the system chooses and prints
`listening on http://127.0.0.1:PORT` on stderr when it is ready. It answers only requests with
the key and without a browser `Origin`, logs nothing, and stops with Control-C. No model
inference uses remote services.

## Probe

Run the probe with the same Python (it has `websockets`; any Python with `requirements.txt`
installed works too). Supply a user-created recording as PCM16 mono WAV at 16000 Hz; turns over
12 seconds are rejected. Leave `--retain-content` absent to retain only event types, counts,
rates, errors and timings: completion diagnostics drop generated content unless retention is explicit.

```sh
"$python" -I -B scripts/benchmarks/live_translation/probe.py \
  --url http://127.0.0.1:PORT --key-file PRIVATE_KEY_FILE \
  --wav USER_CREATED_WAV --source-language nl --mode direct \
  --output build/translation-probes/manual.json
```

Modes: `direct` (interleaved text/PCM16, the app's Fast route), `text`, `two-pass` (close the
socket, then stream `/tts`: the app's Fixed voice route), `tts` (float32 PCM) and `reset` (a fresh
session without audio). The two-pass command needs explicit `--retain-content` to carry generated
text between passes; the app keeps that text in memory. A new WebSocket is used for each utterance.
A turn is cancelled by closing its socket; the helper has no cancel event. The probe sends completed
fixture PCM chunks without pacing; timings are commit-to-network events and exclude endpoint
detection, capture resampling, jitter buffering and audible output. They are not end-to-end
conversation latency. A small sample never yields p95; aggregate p50/p95 only after at least 100
warm observations.

Failures are evidence. Tool-shaped generated text is never executed. A helper accepting `lang:nl`
is not proof of understandable Dutch speech.

## Production prompt and guard contract

Measurements call the actual Swift implementation, rather than copying its
instructions into Python. Build this small driver against the kit under test:

```sh
translation_products=/absolute/path/to/Build/Products/Debug
swiftc -F "$translation_products" -framework NativTranslationKit -framework NaturalLanguage \
  -Xlinker -rpath -Xlinker "$translation_products" \
  scripts/benchmarks/live_translation/translation_contract.swift \
  -o build/translation-contract
```

Pass `--contract build/translation-contract` with a fixed `--source-language` to probe with the
production instructions. The report records the driver hash and the actual prompt. For two-pass
turns the socket closes and the output guard runs before `/tts`; rejected output never starts
speech and is a failed turn, never a corrected or qualified translation. Direct mode has no guard
in the probe: its audio is already out when the text is complete.

## Stored evidence

`technical-evidence.json`, `endurance-evidence.json` and `endurance-retry-preflight.json` were
measured in November 2026 on the llama.cpp helper with GGUF weights that the app had until
8 December 2026; `cascade-evidence.json` and `managed-cascade-evidence.json` date from the cascade
route. Both routes and their harness scripts (`run_matrix.py`, `endurance.py`, `observe_baseline.py`)
were removed. The files are kept as dated records and say nothing about the MLX helper; its
measurements are in [Live Translate](../../../Docs/features/live-translation.md#routes).
