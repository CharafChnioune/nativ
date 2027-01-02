# Amsi Lab local inference evaluation

**1–2 January 2027 · Apple M3 Max 128 GB and M5 MacBook Air 16 GB**

The [integrated build and second comparison](integration.md) add direct macOS memory sampling, checks at model load and reuse, explicit dictation and translation contracts, and observed providers in the dashboard. The tables below describe the initial evaluation. The January 2 measurements use the installed signed build as the reference.

Keep the current inference engines, models, precision and user choices. No replacement met all the quality, performance and compatibility requirements. The candidate speeds up exact Knowledge ranking, corrects image memory estimates, restores two cached speech checkpoints, propagates audio cancellation and identifies the loaded provider. They use the existing server, resource manager and device router. No new dependency, external inference service, download, index conversion or automatic fallback was added.

Start with the [before and after measurements](trials.md), [50-workload map](workloads.md) and [machine-readable selections](../../../scripts/inference/workloads.json). The manifest contains **100 decisions**. Each record links sources and tests to the baseline, required capabilities, metrics and a recommendation for each Mac. Read the evidence scope with the recommendation. A retained provider can have source coverage alone. For a configurable slot the model and precision follow the existing selection.

| Result on the M3 Max | Implication |
| --- | --- |
| The median time to score 32,768 vectors of width 1,024 and return 50 hits fell from 2.752 to 1.644 ms. All 18 cases kept the ordered IDs and score bits. | Use the bounded shortlist for large exact searches. The 40.3% reduction applies to the measured Swift operation. |
| Qwen3-VL Embedding 8B rejected four of four image requests. The rebuilt server passed four of four. | Count the processor's maximum pixel area once. The app indexed and searched four synthetic documents with 64 passages. Existing vectors remain usable. |
| Two pinned Cohere transcribers returned HTTP 400 offline. Both now load. A dropped audio observer now signals its worker. | Keep Parakeet TDT v3 as Automatic and preserve explicit selections. Cohere 2.0 made no word errors on 12 synthetic Dutch clips. Human speakers remain untested. |
| Both Omni models and both cascades made critical date or time errors on the synthetic Dutch ↔ Spanish turns. Both app modes delivered audio in both directions. | Keep the current Fast and Fixed voice choices. No configuration qualifies for automatic adoption. |
| Overlapping four requests shortened batch time by 5% with an explicit schema. Median synthesis latency rose from 194 to 683 ms. | Retain admission and model ownership rules. Optimize for the operation the user is waiting for. |

[Additional measurements](trials.md#draft-decoding-and-caches) show a predictable 27B sequence accelerated from 12.47 to 41.21 tokens/s with DFlash. The configuration used 4.62 GB more MLX memory on that case and rejected structured output. It stays opt-in. The [coding repairs](trials.md#bounded-coding-repairs) exposed mistakes on memory bounds. The [fixed-seed image render](trials.md#image-generation) preserved all six pixel hashes.

**The M5 Air has no local inference measurements.** The first run lacked a connection. The January 2 preflight reached the Air and found memory pressure, about 3 GiB of swap in use and less than 5 GiB free on disk. We deferred inference. The Air entries are provisional. The [replay guide](replay.md) includes device detection, preflight checks, smaller model overrides and isolated builds. Keep Air-local, Air-to-Max and multi-Mac split runs separate. An Air result requires execution on that Air. The shared code fixes apply to both builds. Their measured timings apply only to the Max.

## Milestone tracker

| Milestone | Evidence delivered | Remaining qualification |
| --- | --- | --- |
| 1. Inventory | Preserved the initially clean reference at `ea85c83433758661416581e08327fe407f050c69`. The [inventory](workloads.md) covers 50 workload IDs and 377 source and test references. | The Air preflight found local speech, translation and chat files. Verify completeness before loading. |
| 2. Baseline | Original packaged Python, source hashes, [dictation](dictation.md), [matched service trials](results/m3_max_128gb/summary.json), Swift ranking and negative controls. | Repeat on the Air. Broaden public tasks, natural speech and true cold starts. |
| 3. Ecosystem review | [Evidence matrix](landscape.md) with 73 pinned project repositories, Apple APIs, vendor experiments, the eight supplied papers, model terms and exclusions. | Recheck any selected revision and its distribution terms before shipping. Unverified claims have no selection weight. |
| 4. Screening | Ran cached MLX and Apple alternatives. Recorded missing model assets, loader errors, rejected schema and KV configurations, and service versus feature coverage. | Other implementations need compatible installed weights, dependencies or licenses. No same-checkpoint GGUF pair was available. |
| 5. Trials | [Measurements](trials.md) include recognition, speech, translation, chat, coding, tools, images, speaker features, cache behavior, embeddings and exact retrieval. [Time Profiler](results/m3_max_128gb/profile.json) localized the ranking improvement. | Small repeated samples cannot prove quality equivalence. Human and acoustic checks remain open. |
| 6. Integration | [Decisions and rollback](decisions.md) describe five production source changes. [Seven opt-in Swift tests](results/m3_max_128gb/candidate/application.json) passed with local models. | No alternative provider qualified for an automatic switch. No UI, preference or route migration was required. |
| 7. Combined use | Tested [contention](results/m3_max_128gb/candidate/mixed-schema.json), [thermal state](results/m3_max_128gb/candidate/thermal.json), unload, recovery, local routing and real MLX split inference over loopback. | Physical peer loss, link costs, sustained pressure, UI frame times and thermal endurance on both Macs remain open. |
| 8. Qualification | [Verification record](results/m3_max_128gb/verification.json) includes rebuilt Debug resources, native, Python and Swift package results, coverage verification, startup and shutdown. | Missing fixtures are listed below. No signed distribution, installation over the owner's app or live data migration was attempted. |
| 9. Adoption and handoff | [Manifest](../../../scripts/inference/workloads.json), [decisions](decisions.md), [replay](replay.md), [reports](results/m3_max_128gb/) and [listening protocol](translation.md) preserve the evidence for each decision. | All engine selections stay unchanged until a fully compatible option clears the requirements on its serving Mac. |

## What passed

The [verification record](results/m3_max_128gb/verification.json) gives source digests for the baseline and rebuilt product, exact skip names and selected regression cases. Each modified Python file matched the packaged copy byte for byte. The fork source check, isolated app smoke test and server lifecycle test passed. The owner’s installed app and its data were left in place.

| Suite | Passed | Skipped | Failed |
| --- | ---: | ---: | ---: |
| Xcode, Debug product | 2,534 | 11 | 0 |
| Bundled Python, discovery | 574 | 5 | 0 |
| Swift package | 34 | 0 | 0 |
| Opt-in application tests with real models | 7 | 0 | 0 |
| Opt-in MLX loopback and gateway | 3 | 0 | 0 |

Counts overlap. Xcode includes the Swift package. The required native coverage verifier passed. Six Xcode skips passed in the separate app job. The seventh app case, real Translate, passed in both. The five remaining native cases require a text-only speech fixture, a specific eight-voice recording for two cases, a workbook or a configured Planon source. Three Python skips passed in the separate loopback job. Two require Earlybird reference audio and logs.

Routing checks cover automatic and explicit hosts, rejection of busy fallback, cancellation of a forwarded task and limiting offline retry to failures before dispatch. The loopback tests cover the MLX ring, token equality for solo and split chat, and gateway startup with one cached snapshot. They provide no physical network throughput, RDMA, tensor-sharding or expert-sharding measurements. Regression tests also cover explicit speech selections, offline chat, interrupted or corrupt artifacts, low-storage messaging, index reopening and refusal of a newer index. No new upgrade flow was introduced.

## Limits on adoption

For live Dutch ↔ Spanish, require at least 30 distinct human samples per direction and at least 90% meaning preserved, with zero critical errors in numbers, dates, times or negation. Include endpoint detection and playback in the measured delay. Require median ≤800 ms and p95 ≤1,500 ms independently for both directions on each Mac. The [private evaluation sheet](translation.md) separates 100 warm observations and 10 cold starts per direction for each configuration. There are zero human scores and zero acoustic measurements here. Listener quality, real conversation and simultaneous lag remain unknown.

For other workloads, preserve quality and the full capability contract before optimizing latency, throughput, memory, energy and maintenance. No public coding leaderboard, natural multi-speaker evaluation, general video understanding comparison, blind voice or image panel, real image edit, mesh, music or video generation comparison was completed. Media worker tests exercise the adapters. They do not measure render quality. No new assets were downloaded. Model-specific kernel work, device placement and effective precision need direct measurement. Unprivileged power sampling was unavailable. Absolute temperatures and joules are unknown. System GPU utilization and thermal state do not supply those values.

## Research log, UTC

- **22:25–22:31** Recorded the owner's open competition exception, quality criteria and nine milestones. Preserved the reference and inventoried available devices, runtime pins, models and tests before production edits. Started public evidence review and isolated fixture development in parallel.
- **22:31–22:40** Replayed Dutch speech against the original. Separated the loader failure from an unobserved cancellation. Compared one change at a time, added regression tests and checked recovery with fresh requests.
- **22:41–22:56** Screened the two Omni models, local Apple services, chat, voices and embeddings. Increased the chat output cap on both sides after the first capped sequence. Profiled exact ranking and checked ties and filters.
- **22:57–23:07** Ran the translation cascade, mixed workloads and six paired service suites. Recorded strict JSON failures. Exercised draft decoding and caching. Compared candidates against the review and kept them provisional.
- **23:08–23:14** The first full feature run exposed the image reservation error and an incorrect assumption about word boundaries. Reproduced the reservation failure on the reference, rebuilt the product, repeated the image comparison and passed all seven app cases.
- **23:14–23:25** Retested schema-constrained contention, stream errors and thermal state. Rebuilt and verified the packaged test suites, real local gateway and split-model loopback. Checked the required XCTest classes and cases in the result bundle.
- **23:25–23:35** Repeated the draft and cache controls, rendered a fixed image, exercised [TCP disconnect recovery](dictation.md#cancellation-and-streaming) and traced [Metal activity](trials.md#metal-activity-during-image-embedding). Reviewed coding answers, corrected the unary-minus scorer and repeated the Python suite. Archived sanitized results, source hashes, reproductions and outstanding evidence in this directory. Raw result bundles, diagnostics containing private local paths and credentials remain outside version control.
