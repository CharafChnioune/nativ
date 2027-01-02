# Local measurements on the 128 GiB MacBook Pro

The test host was an Apple M3 Max, Mac15,9, with 16 CPU cores, 40 GPU cores, macOS 27.2.1 (26B131), Xcode 27.3 and Swift 6.4.4. The two Debug products used MLX 0.32.5, mlx-vlm 0.8.6, mlx-audio 0.6.13 and NumPy 2.4.4. The owner’s installed app was left alone. All prompts, audio and image inputs were synthetic. No external inference service or physical peer participated. The [commands](replay.md) and [workload map](workloads.md) distinguish test coverage from measurements.

## Paired service results

The [reference](results/m3_max_128gb/reference/) ran in the preserved packaged Python. The [candidate](results/m3_max_128gb/candidate/) ran from the rebuilt product. The [pair report](results/m3_max_128gb/summary.json) compares file digests, the device, request hashes and options. [Process exits](results/m3_max_128gb/trials.json) include a strict output failure in **both** chat processes. Every suite released its resident models on explicit idle unload. All six candidate groups reported the expected library through authenticated memory diagnostics. The original host had no such field.

Each number below is a median of four warm calls in milliseconds. One first pass is excluded. The candidate ran the suites in reverse order. A four-second pause separated processes. Samples share process state. The nearest-rank p95 is simply the maximum of four. See the JSON for individual times, standard deviations, peaks, pressure, swap, token rates and stream intervals. These screens do not establish significant speed changes. Other local processes, including short diagnostic probes, can affect them.

| Request | Original | Rebuilt | Rebuilt p95 | What was checked |
| --- | ---: | ---: | ---: | --- |
| Arithmetic | 298 | 288 | 292 | 42 |
| Python range | 438 | 423 | 429 | Correct array for a three-element range |
| Generate integers 1–25 | 2,107 | 2,083 | 2,098 | Both failed strict JSON on all four attempts |
| JSON object | 429 | 424 | 430 | Exact single key and value |
| Tool | 867 | 850 | 870 | One weather call with the correct city |
| Single image | 383 | 369 | 388 | Correct color |
| Two images | 550 | 502 | 556 | Correct color order |
| 685-token prompt | 870 | 907 | 910 | Retrieved early ticket number |
| 3,245-token prompt | 3,247 | 3,227 | 3,358 | Retrieved early ticket number |
| Qwen3-VL text embeddings | 211 | 209 | 211 | Three 4,096-dimensional vectors |
| Mistral image embeddings | 243 | 250 | 252 | Three 1,024-dimensional vectors |
| ECAPA | 54 | 49 | 50 | Unit-normalized 192-dimensional speaker vector |
| Nemotron diarization | 54 | 54 | 57 | Nonempty, ordered intervals within each segment |
| Dutch Phonon | 149 | 148 | 148 | Decodable non-silent audio |

The chat model was Huihui Qwen4 35B A3B, 4-bit affine groups of 64. The rebuilt service emitted a first arithmetic delta in 247 ms. For the longer prompts the median prefill rates were 1,043 and 1,084 tokens/s and first emissions took 806 and 3,142 ms. The sequence test decoded at 52.7 tokens/s. The [original](results/m3_max_128gb/screening/reference-chat-96.json) and [modified](results/m3_max_128gb/screening/candidate-chat-96.json) 96-token screens hit their cap. At 192, both [reference](results/m3_max_128gb/reference/chat.json) and [candidate](results/m3_max_128gb/candidate/chat.json) finished with a Markdown fence around the requested array. This fails a raw JSON client. It is separate from the successful explicit JSON-object mode. The Python range probe tests a small example. It cannot stand in for coding-agent task completion, EvalPlus, or a full tool benchmark.

Both embedding requests returned byte-identical float arrays across all attempts on both builds. A matching text or image ranked above a distractor. Speaker identity, speaker counting and overlap require labeled multi-speaker material. The [Chatterbox FP16](results/m3_max_128gb/screening/chatterbox-fp16.json) voice returned non-silent PCM after a median 1,665 ms across three warm calls. The [other multilingual snapshot](results/m3_max_128gb/screening/chatterbox-multilingual-v3.json) returned HTTP 500 on this no-reference request. The loader reported missing voice conditionals. No user voice was substituted. The selected [Dutch Phonon](results/m3_max_128gb/candidate/tts.json) probe took 98 ms to first PCM with 0.046 median real-time factor. The model, language range, voice and chunking differ. There was no listening panel or physical playback. Keep Chatterbox for the existing read-aloud default and the installed Phonon choice where configured.

### Operating system alternatives

[Asset discovery](results/m3_max_128gb/screening/apple-availability.json) found the on-device language model and installed Dutch ↔ Spanish language pairs. The [native text helper](../../../scripts/inference/AppleEngines.swift) uses the system language model explicitly and [installed translation sessions](https://developer.apple.com/documentation/translation/translationsession/init%28installedsource%3Atarget%3A%29). It asks for no language downloads. In the [Apple text screen](results/m3_max_128gb/screening/apple.json), the model passed arithmetic, the short Python case, integer sequence and shorter ticket retrieval. The larger context threw a language model error. The requested city object was wrapped in Markdown. This was free-form output without a constrained schema. The tests used other checkpoints, tokenizers and interfaces and coincided with native regression tests. They cannot establish an engine-only win. Native schema, tool, vision and full session compatibility remain open.

## Dictation and audio cancellation

[Earlier comparisons](dictation.md) cover six alternatives including Apple Dictation. The [final packaged trial](results/m3_max_128gb/candidate/dictation.json) repeated 36 warm calls per checkpoint over the same 12 synthetic inputs. Each row represents three original sentences, two voices and two noise conditions, repeated three times. Recognition results are correlated. No confidence interval over independent human speakers is justified.

| Installed checkpoint | Original | Rebuilt warm p50 / p95 | Rebuilt WER | Rebuilt CER |
| --- | --- | ---: | ---: | ---: |
| Parakeet TDT v3 | 72.9 ms median | 72.5 / 83.0 ms | 6.06% | 3.30% |
| Cohere Transcribe 2.0 Nano 8-bit | HTTP 400 | 93.5 / 112.6 ms | 0.76% | 0.41% |
| Cohere Transcribe 2.0 8-bit | HTTP 400 | 142.2 / 163.3 ms | 0% | 0% |

All three reported mlx-audio and signaled cancellation on both task cancellation and injected HTTP disconnect. Workers drained and idle unload returned active count zero. The [original observer](results/dictation/m3-reference.json) could leave a worker running without signaling cancellation. A separate [TCP connection test](results/m3_max_128gb/candidate/disconnect.json) reproduced the fix with the real HTTP listener. The final replay covers the packaged service boundary. It does not measure microphone capture, the insertion UI, end-of-speech latency, or background accents in human speech. Cohere Nano changed a time. The larger model is the accuracy finalist for more testing. The original Parakeet selection remains intact.

## Bidirectional speech translation

Two invented turns per source language use Xander and Mónica. Each was repeated three times after startup. Numbers in each cell are **NL → ES / ES → NL**. Counted marker passes are out of six per direction. Mean sentence chrF2 is on a 0–100 scale against a single draft reference. It is descriptive and cannot establish spoken meaning. No human trials contributed.

| Configuration | Marker passes | Mean chrF2 | Median first PCM ms | Median complete ms |
| --- | ---: | ---: | ---: | ---: |
| [Default 8-bit, Fast](results/m3_max_128gb/reference/translate-default.json) | 3 / 3 | 52.8 / 55.4 | 267 / 266 | 1,051 / 944 |
| Default 8-bit, Fixed voice | 3 / 3 | 41.9 / 60.8 | 373 / 363 | 1,014 / 966 |
| [LiquidAI, Fast](results/m3_max_128gb/reference/translate-LFM3-Omni-2B.json) | 3 / 3 | 52.8 / 56.8 | 298 / 306 | 1,271 / 1,182 |
| LiquidAI, Fixed voice | 3 / 3 | 52.4 / 62.3 | 434 / 441 | 1,253 / 1,265 |
| [Cohere → Qwen4 → system voice](results/m3_max_128gb/candidate/cascade.json) | 6 / 3 | 85.3 / 65.3 | unavailable | 1,611 / 1,696 |
| [Cohere → Apple Translation → system voice](results/m3_max_128gb/screening/apple-cascade.json) | 3 / 3 | 70.4 / 77.5 | unavailable | 1,478 / 1,578 |

The Omni helper starts at committed input, includes Silero, and stops when the engine returns. A cascade starts with a complete WAV, has no endpoint detection, and ends with a complete synthesized WAV on disk. Those intervals cannot rank audible latency. Neither captured playback or measured average lagging. The Apple cascade overlapped unrelated native regression tests. The Qwen cascade had medians of 178 ms for ASR, 580 ms for translation and 887 ms for file synthesis across directions. Adding medians will not reconstruct the median of the totals.

The default sometimes substituted Sunday for Thursday. Both Omni variants failed the appointment check in each direction. Apple Translation changed Dutch 3:30 to Spanish 4:30 despite correct recognition. The Qwen cascade rendered Spanish 3:30 as Dutch “half drie”, or 2:30. All configurations therefore remain unqualified. See [the acoustic evaluation protocol](translation.md). No simulated human verdicts, simultaneous alignment, endpoint-to-playback p95 or default change can be derived from these timings.

## Combined use

The [mixed request trial](results/m3_max_128gb/candidate/mixed.json) uses one host event loop, fresh home and shared admission manager. Each round includes four synchronous callers, first serially and then together, with order alternating. The running set was Cohere 2.0, Qwen4 35B, Phonon NL and Mistral embedding. The strict sequence check failed in both modes. Raw request duration still quantifies contention. Use none of these durations as time to a correct JSON answer.

| Warm median across eight rounds | Serial ms | Concurrent ms |
| --- | ---: | ---: |
| Batch wall time | 2,538 | 2,399 |
| Chat response | 2,121 | 2,399 |
| Whole-file ASR | 171 | 601 |
| TTS | 179 | 448 |
| One embedding request | 71 | 203 |

The process reached 42.6 GB of MLX allocations. Each resident kind appeared once. Post-round pressure was normal, swap change was zero and explicit unload left no models. The median of 48 system-wide GPU utilization samples was 95%. This includes other processes. The absence of recorded thermal warnings cannot establish temperature or sustained thermal headroom. Latency for speech deteriorated even while batch wall time fell. Keep the existing resource controls. Do not select a concurrency policy from batch time alone.

### Repeat with an explicit array schema

The [second trial](results/m3_max_128gb/candidate/mixed-schema.json) specified an integer array schema. All 32 warm rounds and both startup rounds returned the correct array and the exact Dutch transcript, ignoring case. The voice and embedding checks here only verify a WAV header and a returned vector. This is a separate request configuration. It does not repair the free-form result or change how the app prompts.

| Median across 16 warm rounds per mode | Serial ms | Concurrent ms |
| --- | ---: | ---: |
| Batch wall time | 2,585 | 2,454 |
| Chat response | 2,114 | 2,454 |
| Whole-file ASR | 191 | 514 |
| TTS | 194 | 683 |
| One embedding request | 90 | 261 |

Concurrent requests saved about 5% on the batch while recognition took 2.7 times as long and synthesis took 3.5 times as long. Batch p95 was 2,660 ms serial and 2,492 ms concurrent. The first and last four warm rounds had respective medians of 2,619 and 2,585 ms serial, 2,467 and 2,449 ms concurrent. These repeated calls share all four resident models. Every post-round sample showed normal memory pressure and four groups. MLX peaked at 42.59 GB and process RSS at 41.97 GB. Swap was unchanged at the endpoints. After explicit unload there were no residents, active calls or waiters.

The 89 system GPU samples had a median utilization of 93%. [ProcessInfo thermal state](results/m3_max_128gb/candidate/thermal.json) was fair for the first 13 samples and nominal for the remaining 103 over roughly 116 seconds. This does not measure chip temperature or establish performance at thermal equilibrium. No comparable Air data exists.

## Exact search and indexing

The [alternating comparison](results/m3_max_128gb/retrieval.json) compiled the original and updated implementations with Swift optimization. Blocks ran original, updated, updated, original. Each used four untimed calls and 25 measured calls per case. The generator repeats rows to expose ties. All 18 cases returned the same ordered IDs and float score bits. The [unit tests](../../../Tests/NativTests/KnowledgeSearchMathTests.swift) also exercise source filters and thresholds. Timings cover matrix scoring and selection alone. They exclude parsing, storage, embedding, reranking and rendering.

| Rows × dimensions, top 50 | Original median ms | Updated median ms |
| --- | ---: | ---: |
| 128 × 1,024 | 0.0064 | 0.0066 |
| 1,024 × 1,024 | 0.048 | 0.028 |
| 4,096 × 1,024 | 0.247 | 0.120 |
| 16,384 × 1,024 | 1.316 | 0.795 |
| 4,096 × 4,096 | 0.774 | 0.629 |
| 32,768 × 1,024 | 2.752 | 1.644 |

At 32,768 rows the latency decrease was 40.3% for 50 hits. The 128-row path did not change. The two measurements use the same physical machine and generated data. The [Time Profiler sample summary](results/m3_max_128gb/profile.json) helps locate the gain. At 600 repeats per case, samples ending in benchmark code under `KnowledgeMatrix.top` fell from 3,663 to 167. BLAS samples were 6,196 and 6,048. Native regression tests were also running during profiling. The diagnostic supports reduced sorting work and says little about GPU inference.

**The first real indexing attempt uncovered an independent memory bug.** Text-only Qwen and multimodal Mistral probes had succeeded. An image through Qwen3-VL Embedding 8B instead requested 200 TiB per image because the processor's maximum pixel count was treated as a length. The host evicted idle groups and returned HTTP 500. The first app test was stopped once indexing stopped progressing. See [the decision and fix](decisions.md) and [the interrupted run](results/m3_max_128gb/screening/app-first.json).

On the same checkpoint and inputs all four [reference](results/m3_max_128gb/reference/qwen-image-search.json) requests for one text and two pictures failed. All four [rebuilt requests](results/m3_max_128gb/candidate/qwen-image-search.json) succeeded, including the first after load. The three warm calls took 500 ms median. The vectors were stable across calls, shape 3 × 4,096. The matching color outranked the distractor and all models unloaded. Both probes overlapped compilation, so the important comparison is failure versus success.

The six original service pairs above preceded this final memory fix. Only the image workspace calculation changed after that comparison. The extra Qwen pair exercises the changed path. Earlier screens also used an earlier error recorder. The current driver retains server stream errors as failed observations and continues through remaining prompts. Source hashes are included in each report.

## Swift feature tests with real local models

All seven [opt-in app tests](results/m3_max_128gb/candidate/application.json) passed on the rebuilt Debug product. The server accepted a private test key over loopback. The app controller launched its own bundled speech helper. The figures below describe test fixtures, including setup and assertions. Use the paired service results for model timing.

| Feature | What passed |
| --- | --- |
| Knowledge | Indexed four files and 64 passages in 29.67 s. The expected files ranked first for the report, scan, audio and video queries. |
| Meeting transcription | Cohere 2.0 and Nemotron returned speech with matching streamed and completed timestamps, speaker assignments and bounds within the recording. |
| Meeting summary | The generated note contained the agreed Thursday launch, 900 euros and source references. |
| Meeting actions | Two Dutch meeting fixtures passed the action checks. |
| Chat compaction | The compacted conversation could be replayed with corrections and tool context. |
| Image planning | The local chat model produced a usable image brief. |
| Translate | Fast and Fixed voice each returned audio through Swift for Dutch → English, Dutch → Spanish and Spanish → Dutch. |

The first aligned ASR run used a test meant for text-only segmentation. A word ended at 2.95 s, beyond the speaker detector's last boundary at 2.94 s. The [aligned test](../../../Tests/NativTests/AudioDiarizationTests.swift) checks the recording duration. The existing text-only test still checks the detector boundary. Neither proves speaker identity or overlap accuracy. The controller also correctly refused a symlink used in an early test setup. The repeat used an APFS clone of the installed folder.

On one Dutch → Spanish turn the Swift controller received the first audio after 295 ms in Fast and 468 ms in Fixed voice. Spanish → Dutch took 279 ms and 432 ms. The timer starts at input commit. It excludes waiting for the speaker to stop and actual playback. These four observations qualify delivery only.

## Image generation

The [original](results/m3_max_128gb/reference/render.json) and [rebuilt](results/m3_max_128gb/candidate/render.json) packaged Images endpoints each rendered one startup and two warm images of a red apple on white. Checkpoint hashes, inference options, code for the fixture and host matched. The installed Qwen Image 2.1 variant occupies 33.12 GB of weights. The test used 512 × 512 pixels, seed 1087, eight steps and guidance 1.0. All six responses decoded to the same RGB pixel hash. The specified red-area heuristic detected 30.54% red pixels. Both builds unloaded the model. The candidate reported mlx-vlm.

The originals took 12.38 s at first request and 11.62 and 12.65 s warm. The rebuilt product took 12.17 s at first request and 11.57 and 12.04 s warm. MLX peaked at 35.85 GB on both builds. With a single prompt, one seed and two warm runs, the evidence supports reproducibility only. Quality, editing, high resolutions, comparison with other renderers and human preference remain open. The local checkpoint includes the Qwen Research License. No weights or pictures are redistributed.

## Draft decoding and caches

The [regular decoder](results/m3_max_128gb/screening/qwen-control.json) and [DFlash 2](results/m3_max_128gb/screening/dflash-repeat.json) used the same Huihui Qwen3.8 27B target, 8-bit affine groups of 64, temperature zero, 192-token ceiling, service build, probe version, file hashes, cases and order. The latter additionally loaded the z-lab draft. Three warm requests followed one initial pass per case in each process. The two processes ran separately, with the control repeated later. This is a compatibility and timing screen. It does not isolate drift between processes.

| Case | Regular median ms | Draft median ms | Quality check |
| --- | ---: | ---: | --- |
| Arithmetic | 636 | 473 | Same output digest |
| Python range | 1,297 | 834 | Same output digest |
| Integer array | 7,868 | 2,738 | Same 92-token answer |
| Explicit JSON object | 1,041 | Unavailable | Draft rejected every request |
| Weather function | 3,639 | 2,200 | Same output digest and tool arguments |

The array is particularly predictable. The verifier accepted 73 of 74 proposals on each pass. Median decode rose from 12.47 to 41.21 tokens/s. First delta fell from 571 to 527 ms. Peak MLX memory for that case rose from 29.79 to 34.41 GB. Drafts delivered short bursts. Across 270 warm inter-delta intervals per configuration the median fell from 79.66 to 0.36 ms while the nearest-rank p95 rose from 86.72 to 118.19 ms. These are service emission intervals. The UI can coalesce them.

The draft configuration returned a structured-output error after HTTP 200. This supports the existing [mutually exclusive settings](../../../Sources/Nativ/Features/Chat/ChatConfigurationView.swift). Keep drafting opt-in. The [first draft run](results/m3_max_128gb/screening/qwen-dflash.json) ended at the first rejection. Its [earlier control](results/m3_max_128gb/screening/qwen-base.json) is retained for audit. The repeat recorded the error and continued through the tool request.

The [8-bit KV trial](results/m3_max_128gb/screening/kv8-repeat.json) used the Qwen4 35B service. The model's `QSAKVCache` rejected quantized continuous batching with model-specific state on both the initial and repeated request. This is a compatibility failure for this combination. It supplies no quantized throughput or quality result.

For Qwen4 35B, the [cache control](results/m3_max_128gb/screening/prefix-control.json) and [cache repeat](results/m3_max_128gb/screening/prefix-repeat.json) varied only in-memory prefix caching. Disk caching was disabled. The prompt sequence and settings matched. The 3,245-token request reported 16 cached tokens with prefix reuse enabled and zero without. Median completion took 3,393 ms with the cache and 3,132 ms without. All three ticket checks passed in each condition. The raw integer array passed three times with the cache and zero times without it. The model's output digest changed. This experiment provides no evidence for a generally faster or output-equivalent cache configuration. It does not characterize sustained sessions with large shared prefixes.

## Bounded coding repairs

The [repair probe](../../../scripts/inference/repairs.py) asked each model for a corrected Python expression on three problems from the app. A small interpreter allowed integer operations, names from the prompt, equality, conditional expressions, min and max. It evaluated the answers against the packaged memory functions on the same boundary cases. Any unsupported syntax or evaluation error scored zero on that problem. Only a perfect result on all cases counts as a solved repair.

| Model | System reserve | Image area | Audio window | Problems solved |
| --- | ---: | ---: | ---: | ---: |
| [Qwen4 35B 4-bit](results/m3_max_128gb/screening/repairs-qwen4.json) | 6/6 | 2/10 | 1/7 | 1/3 |
| [Qwen3.8 27B 8-bit](results/m3_max_128gb/screening/repairs-27b.json) | 2/6 | 6/10 | 5/7 | 0/3 |
| [Apple SystemLanguageModel](results/m3_max_128gb/screening/repairs-apple.json) | 2/6 | 0/10 | 0/7 | 0/3 |

Each configuration produced identical answer hashes across two independent launches, each with a first pass and two warm repetitions. There are only three distinct problems. The reported calls include process-local service overhead for MLX and helper communication for Apple. Model, weights and interface differ.

Reviewing the captured expressions caught a scoring error. Qwen4 correctly rounded up using `-(-physical // 4)`. The first scorer treated subtraction as binary only. A [regression test](../../../scripts/tests/test_inference_harness.py) now checks that unary form. All captured expressions were rescored without changing a prompt, output or expected value. The reports retain initial counts and the corrected scorer hash. The same model inverted the image area test. The 27B model squared both branches and missed the 30-second audio cap. These results disqualify an automatic coding change. They cannot establish general coding or agent quality.

## Metal activity during image embedding

A [separate instrumented run](results/m3_max_128gb/screening/observed-images.json) launched the packaged Mistral image embedding service. All four calls passed the vector and ordering checks. The [Metal System Trace summary](results/m3_max_128gb/screening/metal-summary.json) includes only active top-level intervals tied to command buffer IDs and the launched process. Of 281 submissions, 180 had one encoder each and 101 had none. The 180 matched buffers accounted for 187 compute intervals. Their union was 666 ms over 1,203 ms between first and last activity.

Median active interval duration was 4.27 ms and p95 was 6.17 ms. Instruments reported median CPU-to-GPU latency of 47.28 ms. Queued work can overlap. Adding those latencies would overcount waiting. Peak Metal current allocated size was 3.29 GB and peak MLX allocation was 3.25 GB. They share storage. These observations confirm GPU work and show queueing. They do not quantify CPU or Neural Engine contributions, dispatch cost alone, bandwidth saturation or an optimization gain.
