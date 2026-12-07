# Live Translate

Translate interprets a conversation between two people on this Mac. It uses an omni model: one
model that hears speech and answers in speech, with captions. Source lives in
[`Sources/Nativ/Features/LiveTranslation/`](../../Sources/Nativ/Features/LiveTranslation/) and
[`Sources/NativTranslationKit/`](../../Sources/NativTranslationKit/).

## Start a session

1. Enable **Translate** in Extensions, then open its page. Enabling does not start capture or download anything.
2. Under **Speakers**, choose a language and a voice (woman or man) for each person. The translation is spoken
   in the listener's language, in the voice of whoever is speaking. **Swap speakers** before the other person
   talks; **Swap speakers and retranslate** redoes the last recording the other way round. A change of language
   or voice during a running session keeps listening in a fresh context; any other changed setting pauses it.
3. Under **Model**, choose a model and precision and press **Download**. Start stays off until the files are on disk.
   Only choosing another model or precision stops a running download.
4. Press **Start**. Pause/Resume, Stop, Mute and Interrupt speech are separate actions. The global toggle is
   Control+Option+T and can be changed on the page.

## Routes

| Route | How it speaks | Voice |
|---|---|---|
| **Fast** (default) | The model answers in interleaved text and speech on the helper's `/v1/realtime` socket. | Named in the instructions ("…, using a male voice") with a fixed seed. |
| **Fixed voice** | The model writes the translation first, then speaks it through `/tts`. | The `voice` and a fixed `seed` are sent with `/tts`. |

The text pass and captions-only sessions use the model card's prompt, `Please translate the following spoken
<source> into <target> text.` In tests on 6 December 2026 it kept "half vier" and "donderdag" where the longer
interpreter instructions changed them. Spoken output keeps the interpreter instructions with the voice named.

Measured on an M3 Max on 6 December 2026, with synthetic sentences (macOS voices) and LFM3-Omni-2B Q8_0:

| | First audio after the sentence ends |
|---|---|
| Fast | 0.24 s |
| Fixed voice | 0.28 s (1.37 s before; `/tts` waited about a second for the only server slot) |

These times exclude the 0.4 s of silence the voice activity detector waits for before a sentence counts as
finished, and playback. Without a voice in the instructions the voice changed between sentences (pitch from
about 100 to 238 Hz); with it, Dutch ↔ Spanish held the chosen voice in every sentence, and a male voice in
English held less reliably than a female one. Dutch ↔ Spanish translations mixed up days and times more often
than Dutch ↔ English. The owner listened to all samples and judged the result good.

## Models

The bundled helper is a pinned llama.cpp ([`ThirdParty/LFMRealtime`](../../ThirdParty/LFMRealtime/)). It
speaks only through LFM3's audio projector (`lfm3a`), so only LFM3-based omni and audio models can answer in
speech. Qwen-Omni, MiniCPM-o and similar models only listen there.

- **List.** [`TranslationOmniCatalog`](../../Sources/Nativ/Features/LiveTranslation/TranslationOmniCatalog.swift)
  searches Hugging Face for GGUF repositories with architecture `lfm3`, an omni or audio name, an `mmproj`
  file, a task that can speak (not `image-text-to-text` or `audio-text-to-text`) and open access.
  Uncensored builds (abliterated, heretic, uncensored) come first, then the rest by downloads, labelled
  "original". The list is refreshed at most daily, about 15 requests (three searches and one file list per
  candidate, at most 12), and kept in `TranslationOmniModels.json` in Application Support. A failed scan keeps
  the previous list.
- **Default.** The model in `ThirdParty/LFMRealtime/runtime-manifest.json` ships with the app and is used until
  another one is chosen, also offline. At the owner's request it is uncensored: `abliter8-ai/lfm3-2b-omni-abliter8-gguf`
  (LFM3-Omni-2B with refusal removal, Q8_0 plus a BF16 projector). On 7 December 2026 it was compared with two other
  uncensored LFM3-Omni builds and the official one on the same sentences: none refused rude speech, and Abliter8 held
  the requested voice best (female 178–231 Hz, male 108–168 Hz) and made no garbled sentences.
- **Download and checks.** Files come from the Hub at the listed revision and must match the Hub's sha256 and
  size. They are stored in `<model folder>/nativ-translation/<org>--<name>/<revision>/`, outside the MLX model
  scan. A verified file gets a stamp (`.<file>.verified`); later starts trust it while the file's size,
  modification date and file number are unchanged, instead of hashing 2–3 GB again.
- **Helper settings.** `--parallel 2` (speech starts while the previous socket is released), `--temp 0` (greedy
  text, as the model card recommends) and `--seed 42`. After loading, a short `/tts` request warms the GPU
  kernels so the first sentence is not slower.
- **Licenses.** LFM3 models use the LFM Open License v1.0, which limits commercial use. Each model page is linked
  from the Model section.

## Audio and privacy

Microphone and system audio are separate sources. System audio uses ScreenCaptureKit, excludes Amsi Nativ's
output and the microphone, and defaults to captions; speech output for system audio requires the headphones
option. Speaker mode pauses the microphone while a translation plays, to avoid feedback; with headphones, turns
continue while speech plays. Playback holds up to 45 seconds of speech, enough for the longest answer
(512 output tokens); before, answers longer than 5 seconds were cut off.

Audio stays in memory. Nothing is recorded or saved automatically; Copy and Export save only completed text
on request. The UI keeps the last 200 turns, and one recording is kept for 30 seconds for a retry.

## Earlier versions

Until December 2026 Translate also had a cascade (Whisper → Gemma → speech) and required an explicit
experimental opt-in. The cascade was removed; saved preferences that used it become the Fast route and keep
their languages, devices and shortcut. The documents in `Docs/development/` about the cascade, the stage catalog
and earlier endurance runs describe those versions and are kept as history.
