# Music generation

Music uses the same durable generation service for native workspaces, Chat and API clients. The server owns jobs and original audio. A submitted job continues when a window closes or changes workspace, while that server remains running. Playback is explicit; completion never autoplays.

The provider catalog distinguishes the checkpoint, runtime, execution location and qualification. Installing a runtime or listing a model does not qualify its audio quality or memory use. Local music runs on MLX only: MiniMax MLX is experimental, ACE-Step XL Turbo and Stable Small and Medium are unqualified, and upstream's PyTorch ACE-Step Turbo runtime is disabled. The MLX profiles generated real songs on an M3 Max (128 GB); without the human listening review that qualifies neither them nor smaller Macs. See [runtime qualification](../development/music-runtime-qualification.md).

| Profile | Execution | Supported controls | Original output |
| --- | --- | --- | --- |
| ACE-Step 1.5 Turbo | Disabled in this build: upstream's own runtime runs PyTorch on MPS (only the DiT on MLX). Listed with that reason; install/repair are refused | — | — |
| ACE-Step 1.5 XL Turbo | Separate owned process on mlx-audio's ACE-Step code (pinned source of the unreleased `pc/add-ace` branch) with the original XL weights, without the planner model | Description up to 512 characters, supplied lyrics or instrumental, 10–600 seconds, seed; fixed 8 steps and shift 3 | WAV, 48 kHz stereo |
| ACE Music V1 Flash | Separate owned process on mlx-audio 0.6.12 (`mlx_audio.music`, the publisher's own checkpoint, language model at 8 bits) | Description, supplied lyrics in 30 languages or instrumental, up to 600 seconds as a ceiling, seed; fixed 15 steps | WAV, 48 kHz stereo |
| MiniMax-Music3 MLX MXFP8 | Separate owned process on mlx-audio 0.6.4, in its own hashed lock | Supplied lyrics or explicit `[instrumental]`, 1–300 second ceiling, seed; fixed 30 steps | WAV, 44.1 kHz stereo |
| Stable Audio 3 Small Music | Separate owned process on mlx-audio 0.6.10 (`mlx_audio.music`) | Instrumental descriptions, 1–120 seconds, seed; fixed post-trained 8-step profile/CFG 1 | WAV, 44.1 kHz stereo |
| Stable Audio 3 Medium | The same runtime with the Medium weights | Instrumental descriptions, 1–380 seconds, seed; fixed post-trained 8-step profile/CFG 1 | WAV, 44.1 kHz stereo |
| MiniMax-Music3 Remote GPU | Explicit configured SGLang-Omni service | Lyrics/description, seed, 1–30 second acoustic-frame ceiling | WAV, 32 kHz stereo |
| MiniMax Music 3 cloud | Explicit eligible existing paid account | Description, manual lyrics or native instrumental option; no hard duration/seed controls | MP3 in the app (WAV through the API), 44.1 kHz stereo |
| Lyria 3.5 | Explicit Google hosted account | Description and supplied lyrics; duration/instrumental intent in prompt; no hard duration/seed controls | MP3, 44.1 kHz stereo |
| Stable Audio 3.0 cloud | Explicit Stability hosted account | Instrumental prompt intent, 1–380 second target, seed | MP3 in the app (WAV through the API), 44.1 kHz stereo |

Durations, musical structure and lyric adherence remain generative. A requested ceiling is not a promise of an exact length. Small Music has no verified lyric-conditioned singing contract. No profile exposes reference audio, editing, continuation or stems.

Every accepted request on a profile with seed control gets a fixed seed, even when none was entered, so a retry or recovery reproduces the same song and the seed is shown with the result. Lyrics sent without `instrumental` mean a song with vocals; `instrumental: true` together with lyrics is refused instead of silently dropping the lyrics. Working copies under `attempts/` are deleted once a generation has finished.

The Music setup sheet marks the profile recommended for songs and the one recommended for instrumentals, ranked by [Music Arena](https://github.com/gclef-cmu/music-arena) (its dated leaderboard files; votes until 2026-07-31 at the time of writing, so the data is old). Profiles are matched by id: ACE-Step 1.5 XL Turbo carries the score of ACE-Step 1.5 Turbo (1.7B), Stable Audio 3 Medium its own; Stable Audio 3 Small, MiniMax and the disabled ACE-Step Turbo runtime are not ranked. When nothing is remembered or ready, the recommendation for songs is the first choice. See [Models → Recommendations](models.md#recommendations).

ACE-Step 1.5 XL Turbo runs on MLX since 8 December 2026. Its model code is mlx-audio's ACE-Step module, which is not released yet: the worker loads it from a source archive of the `pc/add-ace` branch, pinned by commit and SHA-256. The weights are the original `ACE-Music/acestep-v15-xl-turbo` files; the decoder for audio, the text encoder and the silence latent come from `mlx-community/ACE-Step1.5-MLX`. The pinned code was written for the smaller Turbo model, so the worker adds what XL needs: encoders at their own size next to the wider decoder, and the voice-colour token before the reference frames. It also decodes in windows of 250 frames with 16 frames of context, which gives the same samples as one pass in 17.5 GB instead of 57 GB for three minutes, and sets the peak at -1 dBFS where the pinned code would clip.

The profile runs without ACE-Step's planner model. Measured on the M3 Max, XL sings supplied lyrics on its own: all 55 words of a Dutch test text in 5 of 5 seeds (word error rate 0.00–0.04 by Whisper), where the 0.6B planner lost lines in 2 to 3 of 5. The model therefore does not write lyrics itself: a song with vocals needs them in the request. Through the worker a 40-second song took 11 seconds including loading and a three-minute song 36 seconds, with an MLX peak of 17.5 GB. MiniMax-Music3 needed 1399 seconds for a 190-second song on the same Mac.

On 7 and 8 December 2026 the fork ran the same model through acestep.cpp with GGUF weights. That engine was removed at the owner's request: local models are MLX only, no GGUF.

Stable Audio 3 runs on mlx-audio's own implementation since 8 December 2026, at the owner's request to use the MLX libraries of Nativ's founder for everything (see `AGENTS.md`). Until then it ran Stability AI's MLX code (`optimized/mlx` at `790793b`). The weights are the mlx-audio conversions on the hub: Medium is a repackaging of the same optimized export as before (its model card names the revision), Small Music a conversion of the original checkpoint. Medium takes the same 19 seconds for 5 minutes; its peak rose from 4.5 to 7.4 GB because the library keeps every part loaded. A profile installed before the change needs its new weights and runtime once (Repair or Install); the earlier model files stay on disk until removed by hand.

## Preparation

The native setup flow calls managed runtime installation and model preparation. It must show licenses, download sizes, available space and qualification before enabling a profile. Models are never fetched by opening Music, importing the API or launching a worker.

Pinned inventories total approximately 13.87 GB for MiniMax MXFP8, 23.03 GB for ACE-Step XL Turbo, 3.46 GB for Stable Small Music and 5.80 GB for Stable Medium; with its runtime the MiniMax install took 15.0 GB on the M3 Max. Measured there on 2026-12-08 through the worker: Stable Medium made 5 minutes of orchestral music in 19 seconds with an MLX peak of 7.4 GB, Stable Small Music 2 minutes in 3 seconds with 4.1 GB. These are download sizes, not peak memory claims: the measured peak process footprint there was 34–46 GB for MiniMax, before workers capped MLX's buffer cache at 4 GiB (`29cbf1f4`); MiniMax has not been re-measured since. Downloads verify SHA-256 and keep resumable partial files; cancellation does not erase existing songs.

The builder integration is under `PythonDistribution/MusicRuntimes/manage.py`. Release engineers can explicitly prepare a candidate with the app's standalone Python prefix:

```sh
python3 PythonDistribution/MusicRuntimes/manage.py build \
  --runtime stable-audio-3-small-mlx-audio-0.6.10 --python-prefix /path/to/bundled/python \
  --destination /path/to/new/runtime --accept-licenses
python3 PythonDistribution/MusicRuntimes/manage.py models \
  --runtime stable-audio-3-small-mlx-audio-0.6.10 --destination /path/to/new/checkpoints \
  --accept-licenses
```

These are reproducible builder commands, not a requirement to install Homebrew, uv or a terminal server on an end user's Mac. A release builder still needs to execute isolated dependency installation, bundled imports, relocation, nested signing/notarization and real audio qualification. The installer never updates the base Nativ interpreter. Missing/gated files leave the profile unready.

Private named profile configuration supplies `model_path` for MiniMax and Stable, and `model_path` plus `source_path` for ACE-Step XL Turbo. Prepared directories carry a pinned `nativ-model.json` receipt. Workers verify every recorded component before loading. The host supplies worker interpreter paths; ordinary generation requests cannot choose paths or endpoints.

Each runtime keeps its own copy of the app's `nativ_generation` and `nativ_music` packages. After an app update that changes them, an installed profile shows as unavailable ("Repair this runtime: it holds worker code from another Nativ build."), a submit is refused with 409, and dispatch or recovery stops with `runtime_outdated`. Repair rebuilds the runtime without downloading models (13.1 s for MiniMax and 19.2 s for Stable on an M3 Max). A video-only update left the music runtimes valid.

Remote GPU configuration supplies an HTTPS `endpoint` pointing to the service root. Loopback HTTP requires explicit `allow_local_http=true`. A read-only health probe verifies `/health` and that `/v1/models` advertises `MiniMaxAI/MiniMax-Music3`. Cloud MiniMax supports the documented `https://api.minimax.io` and `https://api.minimax.cn` regions; credentials must match the selected region. New paid Music/Lyrics access closed on August 20, 2026; the adapter is for eligible existing accounts. Nativ does not enroll accounts or buy credit.

Vendor keys are private server configuration from the app's credential infrastructure, never generation fields. Hosted generation requires both an enabled configured profile and `allow_remote=true`. There is no paid fallback. Anyone holding the configured Nativ server key can use its enabled paid capabilities. Without a server key, the app starts its embedded server with a random per-launch `NATIV_GENERATION_API_KEY` that opens the music and video API to that app only, so Music and Video work without setup; the composer preselects a local model (the last one chosen, else a ready one, a fast default such as ACE-Step XL Turbo, Stable Audio 3 Medium or LTX 2.5 before a slow one such as MiniMax).

## Cancellation and recovery

Local cancellation is confirmed only after the owned worker/process group stops. Remote services in this catalog have no documented cancel operation; cancelling observation may leave generation and billing active. Uncertain POST outcomes are not retried. Known Stable Audio cloud operation IDs and stored Lyria interaction IDs can be retrieved again without creating a new generation. Lyria 3.5 explicitly requests `store=true` for this recovery path: the configured Google account stores the request and generated interaction under its provider retention terms. Nativ makes no zero-retention claim. A deliberate new request is required to try an unresolved non-queryable provider again.

Original bytes and measured media metadata are retained independently of waveform/export failures. An MP3 exported as WAV remains a conversion of the MP3 original. Exporting does not regenerate or upload a song. Reference, trash and restore operations use the canonical API.

## Attribution and coexistence

MiniMax-Music3 uses the MiniMax Community License. mlx-audio, which runs every local model family, is MIT. ACE Music V1 Flash uses the ACE Music v1 Flash Community License (commercial use up to USD 500,000 of yearly revenue; the catalog shows the required "ACE Music · acemusic.ai" label). ACE-Step's weights are MIT and its Qwen3-Embedding text encoder is Apache-2.0. Stable models use Stability Community terms and T5Gemma/Gemma terms. Pinned license texts and a distribution notice are in `PythonDistribution/MusicRuntimes/licenses`. The catalog exposes the required MiniMax-Music3 and Powered by Stability AI labels.

Local inference admission is shared with Chat, Images, STT/TTS and Live Translate. Queued songs do not load weights. Remote generation does not claim the Mac's inference lease. Music playback participates in microphone/audio coordination. Live Translate's LFM preference and manual Apple fallback remain separate from Music.

Primary contracts: [ACE-Step source](https://github.com/ace-step/ACE-Step-1.5/tree/ca1e85fe9430179831e6bc6be790c332190a3866), [ACE-Step MLX source](https://github.com/Neywa-Labs/mlx-audio/tree/1e8264a487dd74d4ea327a8250c071558a7cd8f4/mlx_audio/tts/models/ace_step), [MiniMax MLX source](https://github.com/Neywa-Labs/mlx-audio/tree/ecd43b9f5af55982f4e1bd810d7b60cbc3dfae23/mlx_audio/music), [Stable MLX source](https://github.com/Neywa-Labs/mlx-audio/tree/v0.6.10/mlx_audio/music/models/stable_audio_3), [MiniMax cloud](https://platform.minimax.io/docs/api-reference/music-generation), [MiniMax GPU](https://platform.minimax.io/docs/guides/local-deploy-music-3), [Lyria](https://ai.google.dev/gemini-api/docs/music-generation), [Stable cloud](https://docs.stability.ai/api-reference/stable-audio/text-to-audio).
