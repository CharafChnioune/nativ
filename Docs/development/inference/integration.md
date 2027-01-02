# Integrated inference in Amsi Lab

On 2 January 2027 we compared the server in the locally signed app at `ea85c83433758661416581e08327fe407f050c69` with the rebuilt server on the 128 GiB M3 Max. The server now reads macOS memory counters directly, keeps the same model admission limits and reports the library that loaded each resident model. The same models produced matching outputs on all 36 chat requests, all 39 comparable Parakeet requests and both vector suites. This evidence covers the tested inputs. The [workload map](workloads.md) distinguishes the other checks from measured results.

## What runs automatically

- The [model cache](../../../PythonDistribution/Overlay/nativ_generation/model_memory.py) checks for an eligible implementation after admission, including on reuse. The [selector](../../../PythonDistribution/Overlay/nativ_generation/inference.py) matches the serving Mac, workload, capabilities, configuration, local model revision, file digests, precision and memory reservation. It requires a positive speed improvement, no critical regression and a nonnegative lower bound on quality change. Only release code may supply reviewed implementations. No competing provider has qualified yet.
- Ordinary chat, tools, images and embeddings continue on the configured MLX paths. Explicit settings, adapters, drafts, saved conversations, existing vector spaces, media workers and split execution keep their existing contracts. A busy model stays loaded. A failed implementation cannot silently retry on another provider. Existing device preferences and cloud configurations remain in effect.
- Dictation marks plain transcription through the local gateway. Recordings, meetings, custom transcription settings and wake-word requests remain distinct. A missing dictation model requires authorization to download. The default stays Parakeet TDT v3. Both previously failing cached Cohere models work offline. Voice and model preferences are preserved.
- Live translation includes mode, voice, input and direction. In addition to the interpreter settings and route, each Dutch ↔ Spanish mode needs independent [human and acoustic evidence](translation.md) in both directions. The helper uses the selected Omni model while those requirements remain open.
- In the running app, open **Dashboard** after using a model. The header shows the observed providers on that server until the models unload. Both authenticated metrics paths report the same values. Unknown providers are omitted. Older servers can omit the field. The [memory endpoint](../../../PythonDistribution/Overlay/nativ_generation/host_admission.py) also includes the last workload, decision reason and known precision per resident entry. These diagnostics exclude prompts and snapshot paths.

## Measured effects on the Max

The command reader launched four processes for one sample. The [direct reader](../../../PythonDistribution/Overlay/nativ_generation/darwin_memory.py) uses the Mach VM counters and sysctls. It subtracts speculative pages before adding file-backed pages. A missing or inconsistent counter invokes the original commands. The existing MLX counters, swap checks, reserves and pressure cutoffs still apply. In [101 alternating pairs](results/m3_max_128gb/integrated/memory.json) the medians were 8.095 ms for the commands and 0.027 ms for the direct reader. Swap and free percentage agreed throughout. The largest difference in available RAM between successive reads was 12.64 MiB.

For the [paired services](results/m3_max_128gb/integrated/summary.json) we used three warm requests per case following one initial pass. The candidate ran the suites in reverse order. A background render briefly paused the original diarization process. Its three warm calls all completed within 63 ms. Avoid using startup time from this run. The table gives warm medians in milliseconds. These are service calls on a shared machine, with background work and a small sample. They cannot establish a universal speed ranking. The generator's reported arithmetic decode rate remained about 48.55 tokens/s on both builds.

| Operation | Original | Integrated | Evidence |
| --- | ---: | ---: | --- |
| Arithmetic chat | 298.4 | 187.1 | Matching output hashes |
| Coding | 451.0 | 328.3 | Correct three-element array |
| Integers 1–25, no schema | 2190.3 | 2041.7 | Both failed strict JSON on every attempt |
| Explicit JSON object mode | 393.8 | 287.5 | Both passed every attempt |
| Tool call | 884.2 | 778.1 | Same declared function and arguments |
| Vision, one image | 380.7 | 255.9 | Correct color |
| Vision, two images | 560.7 | 402.3 | Correct ordered pair |
| Long prompt, 640 repeated phrases | 3334.8 | 3196.6 | Correct ticket number |
| Qwen embeddings | 216.1 | 180.6 | Identical vector hashes |
| Mistral image embeddings | 252.6 | 185.7 | Identical vector hashes |
| Dutch Phonon speech | 154.6 | 121.9 | Completed synthesis, no listening score |
| Speaker features | 52.8 | 15.9 | Completed requests, no speaker accuracy claim |
| Diarization | 59.9 | 15.9 | Completed requests, no diarization error score |

The [trial exit codes](results/m3_max_128gb/integrated/trials.json) retain both chat failures. The same generated response failed the integer-list check on each build. We left the strict check in place. The other ten service processes passed. No output repair, implicit schema or change to generation settings was applied.

[Parakeet on the installed build](results/m3_max_128gb/integrated/reference/dictation.json) took 77.670 ms and [the integrated build](results/m3_max_128gb/integrated/candidate/dictation.json) took 45.439 ms across 36 warm calls on 12 synthetic Dutch clips. The p95 fell from 83.302 to 47.487 ms. Both had 6.06% word error. The repeat used the same probe and fixtures, with the control run last. The earlier control-first medians were 74.804 and 45.043 ms. Cohere Nano reached 59.681 ms and 0.76% word error. Full Cohere took 109.700 ms and had zero errors on this small set. These are different checkpoints. They cannot establish equivalence for human speakers. The probe checked the dashboard against each loaded provider and checked removal after unload. A separate [TCP disconnect](results/m3_max_128gb/integrated/candidate/disconnect.json) cancelled the worker, recovered the exact transcript and released all weights.

[Exact search](results/m3_max_128gb/integrated/retrieval.json) preserved the ordered identifiers and float bits in all 18 cases. At 32,768 rows, 1,024 dimensions and 50 hits, the median fell from 2.767 to 1.725 ms. [Synthetic translation](results/m3_max_128gb/integrated/candidate/translation.json) passed only three of six warm fixture checks in each direction and mode. Day and time mistakes remain disqualifying. No human recordings or playback timing were collected.

## Reproduction and limits

Use the [replay guide](replay.md) with the reference and candidate roots. For this repeat pass `--repetitions 3 --cooldown 1` to the paired runner, `--repetitions 25` to retrieval and `--repetitions 3` to translation and dictation. Use the candidate's bundled interpreter for the counters.

```sh
"$python" -IB scripts/inference/memory_probe.py --out "$bench/memory.json"
```

All measured inference used cached checkpoints on the Max. An authenticated preflight on the 16 GiB M5 Air twice found memory pressure, roughly 3 GiB of swap use and less than 5 GiB of disk space free. Its [selections](../../../scripts/inference/workloads.json) are provisional. No inference ran on the Air. This comparison supplies no new human speech scores, energy measurements, physical multi-Mac timings or media quality results. No new model format, dependency for the shipped runtime, automatic migration or cloud fallback was added.
