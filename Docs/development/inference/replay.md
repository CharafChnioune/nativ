# Replay on the serving Mac

Use public or synthetic inputs. Keep the two app builds, model caches, timers, logs and outputs local. Run one timed process at a time, except for the explicit concurrency experiment. Do not copy a Max result into the Air profile. The [manifest](../../../scripts/inference/workloads.json) lists the routes, source paths, requirements and related tests for each task.

## Build and isolate the products

The reference was the preserved Debug product at `ea85c83433758661416581e08327fe407f050c69`, with server and overlay files checked against the original. To repeat from a fresh checkout with the same prerequisites, follow [fork maintenance](../fork-maintenance.md). The example uses a separate directory for each build. It preserves any local edits in the candidate checkout. A separate reference build can also be supplied directly. Building may need package caches. Provision them before running offline measurements.

```sh
umask 077
bench=$(mktemp -d)
repo=$PWD
rev=ea85c83433758661416581e08327fe407f050c69
git worktree add --detach "$bench/original" "$rev"
build_inference_product() {
  (cd "$1" && xcodebuild -project Nativ.xcodeproj -scheme Nativ -configuration Debug \
    -jobs 6 -derivedDataPath "$2" -packageAuthorizationProvider netrc \
    -disableAutomaticPackageResolution -skipPackageUpdates NATIV_PRODUCT_NAME=Nativ \
    NATIV_FORK_REVISION="$3" CODE_SIGNING_ALLOWED=NO build)
}
build_inference_product "$bench/original" "$bench/reference" "$rev"
derived="$repo/build/NativDevelopmentDerivedData"
build_inference_product "$repo" "$derived" "$(git rev-parse HEAD)-dirty"
resource=Build/Products/Debug/NativServerKit.framework/Versions/A/Resources/mlx-vlm-server
reference="$bench/reference/$resource"
candidate="$derived/$resource"
python="$candidate/python/bin/python3"
export HF_HUB_OFFLINE=1 TRANSFORMERS_OFFLINE=1 HF_HUB_DISABLE_TELEMETRY=1
```

The packaged Python script drivers run using `-IB`. The control scripts use system Python 3.11 or later. Each service comparison uses a fresh process, isolated home, random test credential, separate admission lock and temporary analytics and jobs. All example model IDs must already be installed. Stop when a model is missing or its license or revision is uncertain. No script requests a model migration. Run the tests on an awake, idle Mac on AC power. Record ambient conditions and OS version when comparing sustained behavior. The short pauses below separate processes. They cannot establish thermal equilibrium.

## Compare matched models

```sh
profile=m3_max_128gb
python3 -B scripts/inference/paired.py --profile "$profile" --reference "$reference" \
  --candidate "$candidate" --out "$bench/paired" --repetitions 4 --cooldown 4 \
  --suites tts speaker_embeddings diarization image_embeddings embeddings chat
python3 -B scripts/inference/compare.py "$bench/paired/reference" "$bench/paired/candidate" \
  --profile "$profile" --out "$bench/recomputed.json"
python3 -B scripts/inference/retrieval.py --reference "$rev" --repetitions 25 --out "$bench/search.json"
```

On the **M5 Air**, set `profile=m5_air_16gb`. Select small installed models using `--chat` and `--embeddings` on the paired driver. Its text embedding fixtures use the Qwen3-VL prompt convention. If only the audio checkpoints are available, use `--suites tts speaker_embeddings diarization` on both comparison commands. Missing checkpoints and weights leaving less than 4 GiB are skipped by the paired driver. That guard is only a conservative preflight. The app still decides whether the actual request fits. No automatic shift to the Max is permitted in an Air-local run.

Each pair must match hardware, model files, prompt and media hashes, settings, driver, request order and repetitions. A mismatched host, checkpoint, counterexample or failed fixture gives a nonzero exit. Inspect the JSON even when the command fails. A successfully transported but invalid JSON result remains a failed task. For screening the first request includes loading after file hashing, with OS pages potentially warm. One first pass per case is excluded from warm statistics. The service records its own prefill, decode, cache counts and draft statistics when present. Server emission intervals can combine multiple tokens. First PCM is detected before HTTP buffering. Neither measurement is physical user latency. RSS is Darwin process high water. MLX peaks overlap it.

The archived six-pair experiment used an earlier error handler. For exact driver reconstruction in a temporary directory, copy the driver first. Its digest after applying the [recorded difference](results/m3_max_128gb/paired-driver.diff) must equal the paired digest in the [verification record](results/m3_max_128gb/verification.json). That older code interrupts on a stream error. Use the current driver for new measurements.

```sh
mkdir -p "$bench/old-driver"
cp scripts/inference/{run,paired,compare}.py "$bench/old-driver/"
patch -s "$bench/old-driver/run.py" < Docs/development/inference/results/m3_max_128gb/paired-driver.diff
shasum -a 256 "$bench/old-driver/run.py"
```

## Other cached configurations

```sh
xcrun swift scripts/inference/AppleAvailability.swift > "$bench/availability.json"
xcrun swiftc -O scripts/inference/AppleEngines.swift -o "$bench/apple"
"$python" -IB scripts/inference/apple.py --worker "$bench/apple" --out "$bench/apple.json"
for model in default LiquidAI/LFM3-Omni-2B; do
  "$reference/python/bin/python3" -IB scripts/inference/translation.py --model "$model" \
    --repetitions 3 --out "$bench/translate-${model##*/}.json"
done
for model in mlx-community/chatterbox-fp16 mlx-community/chatterbox-multilingual-v3; do
  "$python" -IB scripts/inference/run.py tts --model "$model" --repetitions 3 --out "$bench/${model##*/}.json"
done
python3 -B scripts/benchmark_dictation.py --runtime "$candidate" --probe-disconnect \
  --model mlx-community/parakeet-tdt-0.6b-v3 --model mlx-community/cohere-transcribe-2.0-nano-8bit \
  --model mlx-community/cohere-transcribe-2.0-8bit --out "$bench/dictation.json"
"$reference/python/bin/python3" -IB scripts/inference/disconnect.py --out "$bench/reference-socket.json"
"$python" -IB scripts/inference/disconnect.py --out "$bench/candidate-socket.json"
"$python" -IB scripts/inference/pipeline.py cascade --apple-mt "$bench/apple" --repetitions 3 --out "$bench/apple-cascade.json"
"$python" -IB scripts/inference/pipeline.py cascade --repetitions 3 --out "$bench/cascade.json"
"$python" -IB scripts/inference/pipeline.py mixed --repetitions 8 --out "$bench/mixed.json"
xcrun swiftc -O scripts/inference/Thermal.swift -o "$bench/thermal"
"$bench/thermal" "$python" -IB scripts/inference/pipeline.py mixed --strict-schema \
  --repetitions 16 --out "$bench/mixed-schema.json" > "$bench/thermal.json"
```

The socket check closes an active HTTP request on a test-owned listener. It returns nonzero on the reference because the worker never receives the cancellation signal.

The staged cascade uses Cohere 2.0, installed Apple Translation or the selected chat checkpoint, and a complete synthetic voice file from macOS. It does not use a microphone or speaker. The direct and Fixed voice tests call the packaged resident helper with Silero and the Swift prompts. See the [synthetic probe](workloads.md), [speech comparison](dictation.md) and [acoustic protocol](translation.md). The synthetic probes cannot supply human scores. For the Air, override the chat and speech checkpoints with `--chat` and `--stt` where necessary. Measure a new configuration separately.

```sh
target=ailexleon/Huihui-Qwen3.8-27B-abliterated-mlx-8Bit
for trial in qwen-base qwen-dflash prefix-control prefix; do
  case "$trial" in
    qwen-base) opts=(--model "$target" --cases chat coding decode structured_output tools) ;;
    qwen-dflash) opts=(--model "$target" --draft z-lab/Qwen3.8-27B-DFlash2 --cases chat coding decode structured_output tools) ;;
    prefix) opts=(--prefix-cache --cases chat decode context_128 context_640) ;;
    prefix-control) opts=(--cases chat decode context_128 context_640) ;;
  esac
  sleep 5
  "$python" -IB scripts/inference/run.py chat "${opts[@]}" --repetitions 3 --out "$bench/$trial.json"
done
"$python" -IB scripts/inference/run.py chat --kv-bits 8 --cases chat --repetitions 1 --out "$bench/kv8.json"
"$python" -IB scripts/inference/repairs.py --apple "$bench/apple" --out "$bench/repairs-apple.json"
"$python" -IB scripts/inference/repairs.py --out "$bench/repairs-qwen4.json"
"$python" -IB scripts/inference/repairs.py --model "$target" --out "$bench/repairs-27b.json"
```

Use the 27B and 35B checkpoints on the Max only. Compare the same 27B target with and without its draft. The prefix and KV trials use the 35B default of the driver, irrespective of the user's saved model. The draft plus structured response and the 8-bit KV request returned stream errors on this build. Record failures even with HTTP 200. The 96-token trial is reproducible with `--max-tokens 96`. The final comparison allows 192 tokens. The harness never executes generated source code or model-issued tool calls.

The coding fixtures each request a single corrected expression. The scorer compares a restricted set of integer operations against the packaged memory rules. Use the same candidate Python as the oracle with all three models. Incorrect expressions or violations of the response contract cause a nonzero exit.

## Indexing and image rendering

Use the Max with locally installed checkpoints. The two requests use different models and endpoints. The rendering probe uses one fixed seed, eight steps, guidance 1.0 and 512 × 512 pixels. It keeps only hashes and measurements. Check the installed model terms for the intended use before running any generation test.

```sh
for version in reference candidate; do
  runner="$python"
  if [ "$version" = reference ]; then runner="$reference/python/bin/python3"; fi
  "$runner" -IB scripts/inference/run.py image_embeddings \
    --model "$HOME/Models/Nativ/Qwen3-VL-Embedding-8B-bf16" --repetitions 3 \
    --out "$bench/$version-qwen-image-search.json"
  sleep 6
  "$runner" -IB scripts/inference/render.py --model "$HOME/Models/Nativ/Qwen-Image-2.1-Uncensored-Omni" \
    --out "$bench/$version-render.json" --repetitions 2
  sleep 6
done
```

The original Qwen3-VL image request is expected to fail. The rendering probe checks image dimensions, PNG decoding, seed and red pixel coverage. Repeatability of a single prompt does not establish image quality.

## Actual application tests

```sh
"$python" -B -m unittest discover -s scripts/tests
swift test --parallel
NATIV_CLUSTER_MLX_TEST=1 "$python" -B scripts/tests/test_cluster_runtime.py
NATIV_CLUSTER_MLX_TEST=1 "$python" -B scripts/tests/test_amsi_gateway.py
extra=$(mktemp -d "$bench/verified.XXXXXXXX")
sourceModel=$(python3 -B -c 'from scripts.inference.translation import checkpoint; from pathlib import Path; print(checkpoint("default",Path.home()/".cache/huggingface/hub")[0])')
/bin/cp -cR "$sourceModel" "$extra/model"
/usr/bin/say -v Xander --file-format=WAVE --data-format=LEI16@16000 -o "$extra/probe.wav" \
  'De afspraak is donderdag om half vier, niet om vier uur.'
/usr/bin/say -v Mónica --file-format=WAVE --data-format=LEI16@16000 -o "$extra/probe-es.wav" \
  'La cita es el jueves a las tres y media, no a las cuatro.'
TEST_RUNNER_NATIV_LFM_TEST_ROOT="$extra" xcodebuild -project Nativ.xcodeproj -scheme Nativ -configuration Debug -jobs 6 \
  -derivedDataPath "$derived" -packageAuthorizationProvider netrc \
  -disableAutomaticPackageResolution -skipPackageUpdates NATIV_PRODUCT_NAME=Nativ \
  NATIV_FORK_REVISION="$(git rev-parse HEAD)-dirty" CODE_SIGNING_ALLOWED=NO \
  NATIV_SKIP_PYTHON_RESOURCE_BUILD=YES -resultBundlePath "$bench/Nativ.xcresult" test
python3 -B scripts/verify_translation_test_results.py "$bench/Nativ.xcresult"
python3 -B scripts/inference/app.py --derived "$derived" --out "$bench/live"
```

The last driver passes private fixtures and a one-use credential to selected XCTest cases. It uses a loopback listener bound before launching the server. It clones the installed Translate directory on APFS because the production controller rejects symlink roots. It can run a subset such as `--tests translation meeting`. The Knowledge test creates a PDF, scan, voice memo and, with ffmpeg available, a short video. Test results are stored privately. Do not publish full logs, result bundles, traces, device identities, local paths, speech recordings or any credentials. Register only sanitized summaries in this directory.

The full suite can run without the optional translation fixture. Omit the fixture setup and environment override if that checkpoint is absent, count the skip and run only available app tests. For isolated startup and shutdown checks after rebuilding, use a temporary home and unused loopback port.

```sh
app="$derived/Build/Products/Debug/Nativ.app/Contents/MacOS/Nativ"
homeDir=$(mktemp -d "$bench/smoke.XXXXXXXX")
port=$(python3 -B -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])')
for action in smoke-test lifecycle-smoke-test; do
  HOME="$homeDir" CFFIXED_USER_HOME="$homeDir" HF_HOME="$homeDir/cache" \
    NATIV_GENERATION_ROOT="$homeDir/jobs" NATIV_SMOKE_PORT="$port" \
    NATIV_COMPUTE_LEASE_PATH="$homeDir/lease" MLX_PLATFORM_ANALYTICS_DB_PATH="$homeDir/analytics" \
    "$app" "--$action"
done
```

## Profile ranking

```sh
sourceFile=Sources/Nativ/Features/Knowledge/Engine/KnowledgeSearchMath.swift
cp scripts/inference/retrieval.swift "$bench/main.swift"
for binary in referenceRanking ranking; do
  if [ "$binary" = referenceRanking ]; then
    git show "$rev:$sourceFile" > "$bench/KnowledgeSearchMath.swift"
  else
    cp "$sourceFile" "$bench/KnowledgeSearchMath.swift"
  fi
  swiftc -g -O "$bench/KnowledgeSearchMath.swift" "$bench/main.swift" -o "$bench/$binary"
  xcrun xctrace record --template "Time Profiler" --time-limit 30s \
    --output "$bench/$binary.trace" --launch -- "$bench/$binary" 600
  xcrun xctrace export --input "$bench/$binary.trace" \
    --xpath '/trace-toc/run[@number="1"]/data/table[@schema="time-profile"]' --output "$bench/$binary.xml"
done
python3 -B scripts/inference/profile_search.py "$bench/referenceRanking.xml" "$bench/ranking.xml"
```

Samples include only stacks containing `KnowledgeMatrix.top`. They diagnose where time went. Use the separate alternating, uninstrumented runs for latency, especially when Xcode is busy.

## Profile image embeddings

Run the instrumented job separately from uninstrumented comparisons. The Xcode 27.3 export may contain system activity even when launching one target. Keep the trace and XML private. The [summary script](../../../scripts/inference/profile_metal.py) uses the launched process and its own submission IDs. It refuses missing or ambiguous target data.

```sh
xcrun xctrace record --template "Metal System Trace" --output "$bench/Embeddings.trace" \
  --time-limit 35s --launch -- "$python" -IB "$repo/scripts/inference/run.py" image_embeddings \
  --repetitions 3 --out "$bench/observed-images.json"
for schema in metal-gpu-intervals metal-current-allocated-size metal-application-command-buffer-submissions; do
  xcrun xctrace export --input "$bench/Embeddings.trace" \
    --xpath "/trace-toc/run[@number=\"1\"]/data/table[@schema=\"$schema\"]" --output "$bench/$schema.xml"
done
python3 -B scripts/inference/profile_metal.py "$bench" > "$bench/metal-summary.json"
```
