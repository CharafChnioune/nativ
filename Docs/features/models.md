# Models

The Models page discovers installed MLX models, downloads compatible models from Hugging
Face, inspects capabilities, and selects which model the bundled server loads. Source lives in
[`Sources/Nativ/Features/Models/`](../../Sources/Nativ/Features/Models/).

## Discovery

Installed models are found by scanning the Hugging Face cache plus any additional folders.

- The primary search path resolves from the environment (`HF_HUB_CACHE`, then `HF_HOME`),
  exposed as the `modelSearchPath` setting; extra folders live in `additionalModelSearchPaths`.
- Capabilities are derived per model from its `config.json` (or `model_index.json` for
  diffusion pipelines) — see [`LocalModelDiscovery`](../../Sources/Nativ/Features/Models/LocalModelDiscovery.swift).

Discover shows the total size of the files selected for download, including tokenizers and
additional weight formats in the repository. Optional GGUF files are excluded. Sizes load in
the background for visible rows; “Checking size…” changes to a verified total or “Size unavailable.”
Size sorting uses these totals across the buffered search results. Memory-fit warnings remain
separate estimates of runtime memory needs.

## Recommendations

Onboarding and Discover recommend, per use, the best small and large model for this Mac, ranked by
public leaderboards. Source: [`ModelRecommendations.swift`](../../Sources/Nativ/Features/Models/ModelRecommendations.swift).

| Category | Leaderboard | Data terms |
|---|---|---|
| Coding, General chat, Reasoning & math, Vision & documents, Image generation, Image editing, video profiles | Arena dataset [`lmarena-ai/leaderboard-dataset`](https://huggingface.co/datasets/lmarena-ai/leaderboard-dataset), through Hugging Face's dataset viewer API (the Arena website has no API and forbids automated access) | CC BY 4.0, attributed in the UI |
| Speech to text | [Open ASR Leaderboard](https://huggingface.co/spaces/hf-audio/open_asr_leaderboard), read from the Space's Gradio configuration (its result files are private; no documented API) | no data licence stated; cite arXiv 2510.06961 |
| Read aloud | [TTS Arena V2](https://huggingface.co/spaces/TTS-AGI/TTS-Arena-V2), the `/api/models` route its page uses | no data terms published |
| Knowledge & Smart Search | [MTEB](https://huggingface.co/spaces/mteb/leaderboard) backend, benchmark MTEB (Multilingual, v2) | CC0 |
| Music profiles | [Music Arena](https://github.com/gclef-cmu/music-arena) dated leaderboard files on GitHub (the website forbids automated access; the files do not) | MIT |

- Arena categories combine boards: Coding (text coding and WebDev), General chat (overall and
  instruction following), Reasoning & math (math and hard prompts), Vision & documents (vision and
  document), Image generation (text-to-image), Image editing (image edit). Each board is scaled to 0–1
  before boards are averaged, because their ratings use different scales.
- Language models are recommended only as uncensored MLX builds (abliterated, heretic or uncensored in
  the name, 4 bits or more) that also see images and call tools: the Hub lists them as `image-text-to-text`
  and their chat template (`config.chat_template_jinja` in the Hub's model data) emits tool calls. A ranked
  model without such a build is skipped. Image models prefer such a build
  and otherwise show the original, labelled Original; only Diffusers releases count, not ComfyUI, GGUF
  or bitsandbytes copies. Speech, read-aloud and Knowledge models have no such rule.
- A leaderboard names the original repository; its MLX builds are found by name and only build words
  (it, instruct, abliterated, mlx, 4bit, int4, bf16, …) may follow it, so "GLM-5.3-Flash" or a distill
  into another base model never counts as the ranked model.
- Large is the most precise build of the best model that fits; small is the leanest build of the best
  other, smaller model. Chat and image models may use 60% and 25% of memory. Speech, read-aloud and
  Knowledge models run beside the chat model, so they get 15% and 5%. Everything stays inside the 80%
  budget of the "Likely fits" estimate.
- Every pick must load in this build: a supported architecture, not gated, and filed under the right
  task the way the app files installed models (so an embedding build without sentence-transformers
  files, which the app would treat as a chat model, is skipped). Speech models that need processor
  files, Whisper included, must ship `preprocessor_config.json`; vision picks need vision.
- Speech follows the Mac's language: the Open ASR column for that language (Dutch has one), the main
  table for English, otherwise the multilingual average. TTS Arena has no Dutch votes, so read aloud is
  ranked by the overall Elo among builds tagged with the Mac's language; when none exists the English
  ones are shown with the language named, e.g. "Large · English".
- Knowledge only lists embedding families it can search with (`KnowledgeModelCatalog.readsText`).
  Rerankers are not recommended: there is no live reranker leaderboard, no reranker setting, and
  Knowledge picks its reranker itself.
- After a recommended speech-to-text or read-aloud model downloads from Discover it becomes the
  active model when nothing is chosen for that slot yet (the server restarts once, after the usual
  memory check). A recommended embedding model gets the configuration Knowledge reads; nothing is
  selected.
- Speech models preloaded in a slot load on the server's audio thread, where speech runs
  (`install_speech_preload_on_audio_thread` in
  [`nativ_server.py`](../../PythonDistribution/Overlay/nativ_server.py)). mlx-vlm 0.8.3 loaded them on
  another thread, and a preloaded Chatterbox then failed every request with "There is no Stream(gpu, 2)
  in current thread", while it read fine on demand. Read aloud passes the response's language to
  Chatterbox, detected once per response among its own languages (Norwegian is `no`, Chinese `zh`):
  it needs an ISO code, and the server's default "a" is Kokoro's.
- A picture model folder may name its own steps and guidance in `nativ_sampling.json`
  (`{"steps": 8, "guidance": 1.0}`). mlx-vlm has one default per model family, so a merged few-step
  model would otherwise run the family's 30 steps. The file is the folder's "Auto" on the picture page
  and for requests that send no steps (`folder_defaults` in
  [`image_execution.py`](../../PythonDistribution/Patches/image_execution.py)); what the person sets wins.
- A picture model is admitted at one and a half times its weights (`model_estimate` in
  [`memory.py`](../../PythonDistribution/Overlay/nativ_generation/memory.py)). Measured on 2026-12-20
  with Qwen-Image-2.1 bf16 (33.1 GB) at 1024×1024: a picture peaks at 46.4 GB, an edit at 47.9 GB. The
  earlier three times refused that model on a 128 GB Mac.
- Video profiles are ranked by their family's Arena video score (text-to-video and image-to-video);
  music profiles by Music Arena, separately for songs (the vocal board, profiles that sing) and for
  instrumentals. Sizes are pinned checkpoint sizes, not measured peak memory. The ranking only chooses
  the first model when nothing is remembered or ready.
- Each source is read on its own. A source that fails keeps its categories' previous picks and the
  refresh is tried again after an hour; otherwise the result, saved in Application Support, is
  refreshed at most daily, and only when onboarding, Discover, the Music or Video workspace or the
  chat's image tool needs it. A refresh takes about 110 Hub requests (searches asked twice are made
  once) plus about 3 MB of leaderboard data, and about 15 seconds.

## External model storage

The primary Hugging Face cache can live on a locally attached APFS external drive. Open
**Models → Sources → Choose External Location** and select a folder on that drive. Nativ records
the drive identity as well as the folder, so reconnecting the same drive restores the location
even if the volume is renamed.

Changing locations stops and restarts the model server and clears its preloaded model selections.
Active downloads must finish or be cancelled first. Existing model files are not moved or deleted;
they remain in their original cache. Use **Restore System Default** to return to the cache selected
by `HF_HUB_CACHE`, `HF_HOME`, or Nativ's per-user default.

If the drive is disconnected, Nativ stops downloads using it, stops the model server, and marks the
cache unavailable. Reconnect the original drive before downloading, deleting, or loading models.
A different drive mounted at the same path is rejected.

## Capabilities

Each model carries a set of capabilities (`LocalModelCapability`):

| Capability | Meaning |
|---|---|
| `text` | Text generation (chat). |
| `vision` | Image understanding. |
| `audio`, `video` | Audio / video understanding. |
| `imageGeneration`, `imageEditing` | Produce / edit images. |
| `speechToText`, `textToSpeech` | Transcription / synthesis. |
| `embeddings` | Vector embeddings. |
| `reasoning` | Emits reasoning output. |
| `tools` | Supports tool calling. |
| `drafter` | Usable as a speculative-decoding draft model. |

Capability determines where a model is offered: only `text` (and non-image `vision`) models
appear in the conversation model picker; image, speech, and embedding models are selected in
their own slots.

## Downloading

Compatible models download from Hugging Face
([`HuggingFaceHub`](../../Sources/Nativ/Features/Models/HuggingFaceHub.swift)), with a memory-fit
warning when a model is unlikely to fit in available unified memory. Gated repositories require a
Hugging Face token, set in the Developer page or via `HF_TOKEN`. Sharded downloads verify that
every shard is present before a model counts as installed.

Downloads from Discover use the repository revision displayed in the model list. Before any
transfer, Nativ verifies the file list and checks the additional space needed after accounting for
cached files and reservations for other downloads. If that verification fails, the download
reports an error instead of proceeding with an unknown total.

After resolving its exact uncached size, each downloader waits for the app to approve a disk
reservation. A shared lock makes the fresh capacity check and reservation atomic across
downloads on the same filesystem. Reservations remain held while paused and until the
subprocess exits, including on cancellation or failure. Retries resolve and reserve again.
The full reservation is retained during each attempt because displayed progress can be
interpolated; this conservatively leaves less space available for additional downloads.

## Roles and preloading

Separate models can be assigned per role and loaded concurrently, memory permitting:

| Setting | Role |
|---|---|
| `languageModelID` | Active chat / generation model. |
| `imageGenerationModelID` | Image generate/edit model. |
| `speechToTextModelID` | Dictation and transcription. |
| `embeddingModelID` | Smart search and embeddings. |

Smart Search in Artifacts and Knowledge share one embedding model, picked by
[`KnowledgeModelCatalog`](../../Sources/Nativ/Features/Knowledge/Engine/KnowledgeModelCatalog.swift):
a model that embeds both text and pictures goes before one that embeds only one of them, the
model selected for Embeddings goes first among equals, and the measured families follow in
order of quality per second. The built-in `mlx-community/Qwen3-VL-Embedding-2B-bf16` is the
default. Prompts per model family live in
[`KnowledgeEmbeddingProfile`](../../Sources/Nativ/Features/Knowledge/Engine/KnowledgeEmbeddingProfile.swift).
See [Knowledge](knowledge.md).

The server preloads the selected language model at startup. A selection whose architecture is
non-generative (for example a text encoder) is not preloaded — the server starts and loads a
model on demand instead ([`NativModel.startServer`](../../Sources/Nativ/NativModel.swift)).
Switching the active model restarts the server against the new selection.

## Per-model configuration

Inference settings are remembered per model, so switching models restores that model's profile.
Tunable settings (in [`NativSettings`](../../Sources/Nativ/NativSettings.swift)):

- Sampling: `temperature`, `topK`, `topP`, `maxTokens`.
- Reasoning: `thinkingBudgetEnabled` / `thinkingBudget`.
- Structured output: `structuredOutputEnabled` with a named JSON schema.
- KV-cache quantization: `kvQuantizationEnabled`, `kvBits`, `quantizedKVStart`.
- Prefix caching (enabled by default): `prefixCachingEnabled` and block sizing.

Auto compact is also enabled by default. Request settings apply to the next message.
Prefix caching, context size, KV quantization, and draft-model selection are sent to
the running engine through `/v1/settings`. Cache and drafter changes may reload the
model on its next request, without restarting the server. Failed live updates are
shown in Model Configuration with a Retry action. Endpoint, model preload, and
draft block-size changes still require a server restart.

## Speculative decoding

A draft model can accelerate a larger target model. Enable `speculativeDecodingEnabled` and set
`draftModelID`; the draft must be capability-compatible with the target. Draft kind and block
size are configurable (`draftKind`, `draftBlockSize`). Only `drafter`-eligible models are offered
as drafts, and a mismatched hidden size is flagged as an incompatible target. Drafters pair by
model name without conversion and uncensoring labels ("abliterated", "heretic", "uncensored",
"Huihui"), so `z-lab/Qwen3.8-27B-DFlash2` pairs with `Huihui-Qwen3.8-27B-abliterated`.

Measured on an M3 Max with that pair at temperature 0, in tokens per second without and with
DFlash2: Dutch prose 12.2 and 12.7, English 12.1 and 22.2, code 12.2 and 32.2, a tool call 10.9
and 22.0, a question about an image 12.2 and 18.5. The drafter adds 3.85 GB.
