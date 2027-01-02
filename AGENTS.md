# Agent instructions

Owner rules for this fork (Amsi Lab). They hold for every change, by a person or by a coding agent.
How to build, test, sign and release is in [Docs/development/fork-maintenance.md](Docs/development/fork-maintenance.md).

## Local models: MLX only, on the libraries of Nativ's founder

For the owner's approved [inference comparison](Docs/development/inference/README.md), other
local engines may compete and ship for a workload and Mac that pass the documented quality,
performance and compatibility checks. Keep explicit choices, require approval for downloads
or migrations and retain the current provider when evidence is missing. The usual rules below
continue to apply outside this project.

1. **MLX only.** No GGUF and no llama.cpp, PyTorch or other engine for a local model, whatever it
   does: chat, vision, speech, translation, music, video, images or embeddings.
2. **Use the MLX libraries of Nativ's founder (Prince Canuma, GitHub `Blaizzy` and `Neywa-Labs`)
   for everything they cover.** Look there first when you add or replace a model.

   | Work | Library | Source |
   | --- | --- | --- |
   | Chat, vision, tool calling, omni models, images, embeddings, reranking | `mlx-vlm` | <https://github.com/Neywa-Labs/mlx-vlm> |
   | Speech to text, text to speech, speech to speech, music | `mlx-audio` | <https://github.com/Neywa-Labs/mlx-audio> |
   | Video | `mlx-video` | <https://github.com/Blaizzy/mlx-video> |
   | Embeddings that mlx-vlm does not load | `mlx-embeddings` | <https://github.com/Blaizzy/mlx-embeddings> |
   | Swift | `mlx-audio-swift`, `nativ-sdk-swift` | <https://github.com/Neywa-Labs> |

3. **Where to look, in this order:** the released package, then `main`, then the founder's own
   branches. Code that is not released yet is used from a pinned source archive, with the full
   commit and the sha256 in the runtime manifest. ACE-Step does this: see
   `PythonDistribution/MusicRuntimes/acestep-xl-turbo-mlx-1e8264a.json`.
4. **A model these libraries do not have:** do not bring other model code on your own. Tell the
   owner what is missing and what the choices are.
5. **Keep your own code on top small.** What a model needs beyond the library goes in the worker
   (`PythonDistribution/Overlay/nativ_music/workers.py`, `nativ_video/workers.py`), with one line
   that says why and with a test.

### Where the app stands

| Part | Runs on |
| --- | --- |
| Chat, vision, tools, images, embeddings, Translate | `mlx-vlm` 0.8.6 (the app's own Python), which holds native Mistral 5 (NemoChonk). DeepSeek V4.1 runs from an `mlx_vlm.moe_offload` folder, with the additions in `Docs/development/fork-maintenance.md` |
| Speech to text: dictation, recordings, meetings | `mlx-audio` 0.6.13, Parakeet TDT v3 by default, through the app's server |
| Text to speech: read aloud | `mlx-audio` 0.6.13, Chatterbox by default |
| Text to speech: Amsi's spoken answers | `mlx-audio` 0.6.13, Phonon (`gradium/phonon-40m-nl`, `-en`) when the owner has installed it, else the read-aloud voice |
| Signed live app conversations | `mlx-vlm` 0.8.6, `abliter8-ai/lfm3-2b-omni-abliter8-mlx` by default, optional `LiquidAI/LFM3-Omni-2B`. Native Omni speech or Phonon through `mlx-audio` |
| Translate: does a turn hold speech? | `mlx-audio` 0.6.13, Silero VAD, shipped with the app (2 MB) |
| Music: MiniMax-Music3 | `mlx-audio` 0.6.4, its own runtime |
| Music: Stable Audio 3 Small and Medium | `mlx-audio` 0.6.10, its own runtime |
| Music: ACE-Step 1.5 XL Turbo | `mlx-audio`, branch `pc/add-ace`, pinned source |
| Music: ACE Music V1 Flash | `mlx-audio` 0.6.12, its own runtime |
| Video: LTX-2.3, Wan 2.2 | `mlx-video`, pinned source |
| Video: MiniMax H3 | `mlx-vlm` |
| iPhone and iPad app, on the device itself: dictation, voices | `mlx-audio-swift` 0.2.2: Phonon-2.5, Kokoro, and Phonon 40M (Dutch) copied from the owner's Mac |
| iPhone and iPad app, on the device itself: chat | `nativ-sdk-swift`, pinned commit (it has no release yet), Qwen3.5 2B uncensored |

Exceptions:

| Model | Runs on | Why |
| --- | --- | --- |
| LTX 2.5 Distilled | `xocialize/ltx-2-mlx` | `mlx-video` has LTX-2 and LTX-2.3 only; LTX 2.5 is an open pull request there by someone else |
| "Hey Nativ" wake word | Core ML, the bundled `HeyNativ.mlpackage` | The founder's libraries have no wake-word model; the owner chose to keep it (2026-12-09) |
| Text in images, language detection | Apple Vision and NaturalLanguage, parts of macOS | No model to run; the owner chose to keep them (2026-12-09) |

Move an exception to the founder's library when that library can run the model, and take its row out of this table.

## Amsi's own screen

Computer use (`Sources/Nativ/Features/ComputerUse/Amsi*.swift`) runs on parts of macOS that Apple does not
document: `CGVirtualDisplay` for the screen and `CGEvent.postToPid` for input to one app. Check both after
every macOS update, with the steps in [Docs/features/computer-use.md](Docs/features/computer-use.md).
