# Local Dutch dictation

**Decision for 1 January 2027.** Preserve the explicit model choice and the Parakeet TDT v3 automatic default. The M3 Max screen found a cancellation bug and two unusable offline checkpoints. Both have fixes. Cohere Transcribe 2.0 had the fewest transcription errors here, while Nano used the least MLX memory. Three synthetic sentences give too little evidence for automatic migration. The M5 Air still needs its own measurements.

## What ran

[VoiceCaptureCoordinator](../../../Sources/Nativ/Features/VoiceCapture/VoiceCaptureCoordinator.swift) resolves [the speech model](../../../Sources/Nativ/Features/Models/LocalModelDiscovery.swift) and sends a completed clip through [NativAudioClient](../../../Sources/NativServerKit/NativAudioClient.swift). The [replay driver](../../../scripts/benchmark_dictation.py) posts the same multipart fields, including `task=transcribe` and `response_format=json`, to `/v1/audio/transcriptions` with no language hint. It runs the packaged FastAPI app in a fresh process for each checkpoint, using in-process ASGI transport, offline Hub settings, an isolated home, a separate compute lease and a single cached repository. It checks the loaded speech model in `/health`, samples `/v1/amsi/memory` and requests idle unload after recovery. No microphone, user recordings, cloud requests or connection to a running app are required.

The [reference](results/dictation/m3-reference.json) used the unmodified Debug runtime at `ea85c83433758661416581e08327fe407f050c69` with MLX 0.32.5, mlx-vlm 0.8.6 and mlx-audio 0.6.13. The MacBook Pro has an M3 Max, 16 CPU cores, 40 GPU cores, 128 GiB and macOS 27.2.1 (26B131). Checkpoint revisions, file SHA-256 values, key runtime source hashes, synthetic clip hashes, raw hypotheses, per-call samples and failures are in the linked JSON. Candidate processes ran separate copies of that runtime with the indicated overlays. Archived timestamps use the last per-process output file in each experiment.

Each of three Dutch sentences was synthesized by macOS `say` with Xander (nl-NL) and Ellen (nl-BE) at 165 words per minute. Each mono 16 kHz PCM16 clip has a clean and a seeded Gaussian noise variant targeting 12 dB signal-to-noise ratio. The WAV hashes repeated across local regenerations. Check hashes again after voice or OS changes. The first request uses Xander's clean appointment sentence in a fresh process, with OS file caches uncontrolled. One warmup repeats it. Three seeded permutations then replay all twelve files, yielding 36 warm calls and **12 distinct inputs**. A two-second pause between model processes does not establish thermal equilibrium.

## M3 Max results

The first three rows used [the reference](results/dictation/m3-reference.json). Both Cohere models first returned HTTP 400 because the generic loader required a missing `chat_template.jinja`. [The corrected trial](results/dictation/m3-cohere.json) used the cancellation overlay plus [the checked local snapshot loader](../../../PythonDistribution/Overlay/nativ_generation/computer.py) for the same cached revisions. This path verifies the pinned files before using them. All five are different checkpoints on the same inference stack. Their differences include architecture and weight format.

| Model | First ms | Warm p50 / p95 ms | SD ms | Median RTF | WER / CER | Clean / noisy WER | Peak MLX / RSS GB |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Parakeet TDT v3 | 262 | 72.9 / 87.4 | 5.6 | 0.0207 | 6.06% / 3.30% | 0% / 12.12% | 2.67 / 2.69 |
| Whisper large-v3 turbo FP16 | 1,257 | 515.6 / 536.7 | 8.9 | 0.1492 | 3.79% / 2.34% | 3.03% / 4.55% | 2.46 / 1.84 |
| Nemotron Labs Unified ASR 0.6B 8-bit | 470 | 79.9 / 93.2 | 5.2 | 0.0225 | 3.03% / 1.37% | 0% / 6.06% | 0.94 / 0.93 |
| Cohere Transcribe 2.0 Nano 8-bit | 633 | 110.0 / 128.0 | 8.7 | 0.0313 | 0.76% / 0.41% | 0% / 1.52% | 0.60 / 0.78 |
| Cohere Transcribe 2.0 8-bit | 1,571 | 154.3 / 202.7 | 23.6 | 0.0441 | 0% / 0% | 0% / 0% | 2.61 / 2.80 |

The local Parakeet checkpoint stores 697 FP32 tensors. Whisper stores 586 FP16 tensors. Nemotron and both Cohere configurations specify affine 8-bit groups of 64, with packed integers alongside floating-point tensors. These are storage details. The trial did not trace operator precision or isolate quantization as a causal variable.

Times cover the ASGI request from submitting a completed file through receiving the response. Runtime import and lifespan startup are measured separately. No capture, endpointing, network or Swift UI time is included. RTF is request duration divided by recording duration. P95 uses nearest rank and SD uses sample standard deviation. Peak MLX allocation and Darwin process high-water RSS are separate, overlapping measures in decimal GB. Avoid adding them. Sampled memory pressure remained normal. Per-call CPU time covers the process. Energy, GPU utilization, swap changes, temperature and sustained performance remain unmeasured.

**Native screening.** The [Swift helper](../../../scripts/inference/AppleDictation.swift) used [SpeechAnalyzer](https://developer.apple.com/documentation/speech/speechanalyzer) and [DictationTranscriber](https://developer.apple.com/documentation/speech/dictationtranscriber) with the [installed](https://developer.apple.com/documentation/speech/dictationtranscriber/installedlocales) nl-NL locale and progressive short dictation preset. It reads the same files directly, creating an analyzer per file. [Native results](results/dictation/m3-apple.json) show 266.2 ms first, 136.1 / 182.4 ms warm p50 / p95, 15.9 ms SD, 0.0416 median RTF and 9.85% WER / 4.12% CER. The median first partial was 70.1 ms with the entire file available. The explicit locale, different service boundary, opaque Apple weights and helper-only RSS preclude a matched engine comparison. This optional helper requires macOS 26+ with the locale already present. It never requests asset installation.

**Accuracy caveats.** Scoring case-folds, normalizes NFC and replaces punctuation and whitespace runs with single spaces. WER and CER divide total edit distances by total reference words or characters, retaining inter-word spaces for CER. All repetitions of a clip share the same speech. A confidence interval over the 36 calls would overstate linguistic coverage. For noisy Ellen, both Parakeet and Nemotron lost the negation in “niet op vrijdag”. Whisper and Nano produced “half uur” for “half vier”. A post-hoc diagnostic accepts “half 4” and “3:30 uur” as renderings of “half vier” while preserving errors such as “half uur”. This reduces Apple's WER to 0.76%, Whisper's to 1.52% and Parakeet's to 5.30%. Other scores stay unchanged. Natural speech, varied accents, multilingual turns, realistic environmental noise and protected details need broader evaluation.

## Cancellation and streaming

[The cancellation trial](results/dictation/m3-cancellation.json) changed only [host admission](../../../PythonDistribution/Overlay/nativ_generation/host_admission.py). Cancelling an active ASGI task on the reference released its observer but left all three worker cancellation events clear. The fix signals the audio handle on task cancellation and rethrows cancellation. A single request-scoped listener watches for disconnects after the upload, while the pinned queue collector or stream readiness helper is waiting. The listener is retired before streaming takes ownership. The worker keeps its own compute claim until it exits. In-flight Metal operations may still finish.

The timed overlay predates the provider telemetry field and a later fix extending cancellation handling through listener teardown. [An isolated test](../../../scripts/tests/test_audio_request_cancel.py) reproduced that race and passed with the updated code under the packaged interpreter.

| Model | Cancellation event before / after | Worker drain before / after ms | Updated warm p50 / p95 ms |
| --- | --- | ---: | ---: |
| Parakeet | clear / set | 63.9 / 66.7 | 74.6 / 91.6 |
| Whisper | clear / set | 507.7 / 546.1 | 517.3 / 551.8 |
| Nemotron | clear / set | 70.5 / 70.4 | 79.5 / 91.5 |

Every corrected process transcribed a follow-up and unloaded. WER and CER were unchanged for these three checkpoints. Each drain time represents one probe. The evidence supports cancellation propagation, with no established speedup. Parakeet's single first request rose to 1,425 ms on the clone and needs repeated controlled cold trials before drawing a latency conclusion.

[Separate disconnect probes](results/dictation/m3-disconnect.json) injected `http.disconnect` after upload and worker activation. Both Parakeet and Nemotron signalled cancellation, drained, returned the upstream cancellation status 503 to the synthetic observer and handled a fresh request. This validates the ASGI boundary. The [TCP replay](../../../scripts/inference/disconnect.py) then closed a real loopback client connection while a Parakeet request owned the worker. On identical PCM and model files the [original](results/m3_max_128gb/reference/disconnect.json) left its cancellation event clear. The [rebuilt host](results/m3_max_128gb/candidate/disconnect.json) set it. Both drained the worker, returned the original transcript on the next request and unloaded all models. Anonymous memory access returned 401 on both. This single repeat checks behavior. It cannot estimate cancellation tail latency. UI interruption remains unmeasured.

A separate Nemotron WebSocket smoke test replayed the 2.957 s clean appointment clip in paced 80 ms PCM blocks. The first nonempty partial arrived at 830.4 ms. The caller committed at 2,958.0 ms and received a correct final transcript at 3,015.0 ms, 56.9 ms later. Manual commit leaves VAD and automatic endpoint latency unmeasured. Normal dictation submits the whole file.

## Replay on either Mac

Run from the repository root with Python 3.11+, both existing system voices, a built Debug server and the chosen cached models. Use `--runtime` for another packaged `mlx-vlm-server` directory and `--hub` for a different Hub cache. The Apple-only command needs a Swift 6 compiler with the Speech SDK and runs without the Python server. Keep each revision and machine's output separate. A missing checkpoint or unsupported locale yields a nonzero exit and a structured failure.

```sh
python3 -B scripts/benchmark_dictation.py --out /tmp/amsi-dictation.json \
  --model mlx-community/parakeet-tdt-0.6b-v3 \
  --model mlx-community/whisper-large-v3-turbo-asr-fp16 \
  --model mlx-community/cohere-transcribe-2.0-nano-8bit \
  --model mlx-community/cohere-transcribe-2.0-8bit \
  --model mlx-community/nemotron-labs-unified-asr-0.6b-8bit
python3 -B scripts/benchmark_dictation.py --out /tmp/amsi-native.json \
  --model apple/DictationTranscriber-nl_NL
python3 -B scripts/benchmark_dictation.py --out /tmp/amsi-disconnect.json \
  --repetitions 0 --probe-disconnect
python3 -B scripts/benchmark_dictation.py --out /tmp/amsi-stream.json \
  --model mlx-community/nemotron-labs-unified-asr-0.6b-8bit \
  --repetitions 0 --probe-disconnect --probe-streaming
python3 -B -m unittest scripts.tests.test_audio_request_cancel scripts.tests.test_benchmark_dictation
```
