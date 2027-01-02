# Architecture decisions for local inference

Accepted for this evaluation on 2027-01-01. The [inventory](workloads.md) identifies the affected features. All recommendations are per serving Mac. The [review](landscape.md) separates numerical runtimes, model implementations, serving layers and distributions.

## 1. Keep the existing route and model contracts

The owner opened this evaluation to all local engines. Existing [owner rules](../../../AGENTS.md) still govern other changes. A candidate has to accept the chosen model, revision, tokenizer, precision, template, tools, context, language, voice, stream format, cancellation and saved state for that feature. It must run offline with appropriate distribution rights. Preserve explicit cloud selections, local-only requests, remote hosts and split-model choices.

[Device routing](../../../PythonDistribution/Overlay/nativ_routing.py) and [host admission](../../../PythonDistribution/Overlay/nativ_generation/host_admission.py) stay in charge. Resolve the host first. Its [model manager](../../../PythonDistribution/Overlay/nativ_generation/model_memory.py) checks checkpoint and workspace estimates, leases, active users, context and cache headroom. It can evict idle groups and reject work that will not fit. Retain the single host audio queue, dedicated Translate lease and isolated media workers. Adding a second independent GPU server would bypass those controls. No new background service, plug-in registry, inference dependency, permanent worker or model download was added.

The authenticated local memory endpoint now includes the loaded implementation in each resident record. It derives the value from the actual model class and returns null for unrecognized classes. A client-supplied name cannot establish this. Physical compute placement and arithmetic precision require separate measurements. The benchmark separately records the local checkpoint, available quantization metadata and hardware. Recheck a provider after restart and on each serving host. A paired or distributed run cannot establish Air-local performance.

## 2. Require evidence before switching

Preserve the current compatible configuration until a tested alternative meets the quality floor for that exact workload and hardware. No additional confirmation is needed to choose a fully compatible, already installed winner automatically. No provider replacement has qualified in this evaluation. The release-owned list of qualified replacements is empty. The [integrated build](integration.md) retains the current provider and reads existing preferences.

- For deterministic transformations, require equality of output identity, order and score bits across compared inputs, along with regression tests of ties, filters, empty and boundary cases.
- For model changes, treat any new critical mistake, tool contract failure or capability loss as disqualifying. Use paired task success, error rates or blinded listener and reviewer scores. Require the paired uncertainty interval to exclude a quality regression before promotion. These small screens use zero tolerated observed regressions as a rejection test. Passing a small screen alone cannot prove equivalence.
- For live speech, apply the [human and acoustic protocol](translation.md) separately to each direction, voice mode, model and host. Slower or less accurate options cannot compensate for a failed threshold with a better score elsewhere.
- Among quality-qualified candidates discard those worse on every measured objective. Prefer latency through the full feature for interaction, sustained throughput for background work, and headroom on both devices. Account for energy, thermal stability, reliability, license and maintenance. Missing objectives remain unknown. No weighted aggregate or cross-device extrapolation is used.

A new download, conversion, index rebuild, incompatible storage change or publication needs owner approval. Reject unsupported settings explicitly. Keep the prior selection usable and never replay a partially delivered request on another provider. See the [routing code](../../../PythonDistribution/Overlay/nativ_routing.py) and [loopback exercise](../../../scripts/tests/test_amsi_gateway.py).

## 3. Repair the existing speech boundary

Two locally installed Cohere Transcribe snapshots failed the generic loader's chat-template requirement. [The adapter](../../../PythonDistribution/Overlay/nativ_generation/computer.py) accepts just those known repository IDs at the currently cached, pinned revision and verifies required files against SHA-256 before calling the packaged speech loader with a local directory. Missing or different revisions keep the original selection path. A changed pinned file fails verification. The existing private speech-command path keeps its own loader. No weights or templates are modified.

For HTTP audio requests the disconnect observer starts after the upload, watches only its own request handle and stops before response streaming owns the receive channel. A cancelled wait also signals the worker, including during observer shutdown. The worker keeps its lease until its current computation drains. A client can stop listening before the GPU finishes. This adapter depends on the pinned mlx-vlm audio wait functions. Re-run the [cancellation tests](../../../scripts/tests/test_audio_request_cancel.py), [snapshot tests](../../../scripts/tests/test_computer_speech.py) and [real replay](dictation.md) on any upgrade.

## 4. Keep exact Knowledge scoring and limit the sort

The [Swift search implementation](../../../Sources/Nativ/Features/Knowledge/Engine/KnowledgeSearchMath.swift) retains Accelerate dot products. At 1,024 or more rows and limits through 100 it scans scores in storage order, rejects weaker candidates and inserts qualifying rows after equal scores in a bounded list. The full-sort branch covers other sizes. Filtering and score floors still apply. The extra list holds at most the requested number of row indices. Dense scores still require one float per row. Worst-case insertion work is linear in that small limit for each accepted candidate.

The change applies to the shared exact algorithm. The [18-case replay](results/m3_max_128gb/retrieval.json) and [regressions](../../../Tests/NativTests/KnowledgeSearchMathTests.swift) check semantics. The speed evidence belongs to the Max. There is no claim of an Air speedup. Changing embedding models or replacing the exact search with an approximate index would require new recall and storage evidence.

## 5. Rollback and upgrade checks

The reference is commit `ea85c83433758661416581e08327fe407f050c69`. Use a separate product built from that revision as the rollback target. The experiment leaves the installed app, preferences, stored vectors, existing model files and provider configuration intact. Stop the test-owned server before starting another run. Returning to the original build needs no data conversion. The old loader and disconnect limitations return with it. No signed release or installation was attempted. Before distributing a build, follow [fork maintenance](../fork-maintenance.md), repeat the test matrix and verify signing and updater identity.

## 6. Interpret Qwen visual processor limits as pixel areas

The [memory estimator](../../../PythonDistribution/Overlay/nativ_generation/workload_memory.py) used a generic edge-length calculation. The bundled Qwen3-VL image processor sets `size["longest_edge"]` to `max_pixels`. For the installed 8B checkpoint, squaring 1,310,720 again multiplied the image workspace by 1,310,720. The resulting 200 TiB single-image request caused unnecessary idle eviction and then a server error during real document indexing.

Treat the field as a pixel area only when the processor explicitly exposes the same positive pixel limit. Keep the existing minimum, batch multiplier, bytes-per-pixel factor, pressure checks and ordinary edge calculation. The per-image estimate is now 160 MiB in this configuration. This is a workspace estimate, separate from weights and model-level reserves. [Tests](../../../scripts/tests/test_memory_policy.py) cover both conventions, the minimum and scaling. The same [two-image request failed before](results/m3_max_128gb/reference/qwen-image-search.json) and [completed after](results/m3_max_128gb/candidate/qwen-image-search.json).
