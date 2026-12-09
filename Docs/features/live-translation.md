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
| **Fast** (default) | The model answers in interleaved text and speech on the helper's `/v1/realtime` socket. | Named in the instructions ("…, using a male voice") with a fixed seed. On MLX a man's voice is not held when the translation is English. |
| **Fixed voice** | The model writes the translation first, then speaks it through `/tts`. | The `voice` and a fixed `seed` are sent with `/tts`. |

The text pass and captions-only sessions use the model card's prompt, `Please translate the following spoken
<source> into <target> text.` In tests on 6 December 2026 it kept "half vier" and "donderdag" where the longer
interpreter instructions changed them. Spoken output keeps the interpreter instructions with the voice named.

Measured on an M3 Max on 8 December 2026, with a synthetic sentence (macOS voice) and the 8-bit MLX model,
through the app's own backend, in three runs:

| | First audio after the sentence ends |
|---|---|
| Fast | 0.18–0.24 s |
| Fixed voice | 0.23–0.25 s |

These times exclude the 0.4 s of silence the voice activity detector waits for before a sentence counts as
finished, and playback. The helper was ready 2.4–2.7 s after it started. In 150 turns that alternated both
routes (under three minutes, bare client, three recordings) none failed, the first audio of a request came
after 0.12 s (the median of every block of twenty turns; worst 0.20 s) and the helper's memory went from 3.08
to 3.09 GB. With a bare client the fast route's first audio came after 0.17–0.18 s, against 0.23–0.28 s for the
llama.cpp helper the app had before on the same recordings, and the text translations were word for word the same.

Voices, as the median pitch of the answer on three recordings (Dutch → English twice, English → Dutch once):

| | Woman | Man |
|---|---|---|
| Fixed voice | 178–229 Hz | 128–161 Hz |
| Fast | 185–209 Hz | 147 Hz into Dutch, 180 and 186 Hz into English |

In the fast route a man's voice into English came out high in 21 of 26 answers over 13 seeds; into Dutch and
Spanish it stayed low. Five other wordings of the instruction and speech temperatures from 0 to 0.7 did not
change that, and the llama.cpp helper gave 131 and 138 Hz for the same two sentences; the cause was not found.
The fast route stays the default, as the owner chose after listening on 6 December 2026. Choose Fixed voice
when a man's voice has to speak English: it holds the voice, its text pass uses the prompt that keeps times and
days, and its first audio came at most 0.07 s later.

The observations below were made on 6 December 2026 with the earlier helper. Without a voice in the
instructions the voice changed between sentences (pitch from about 100 to 238 Hz).
Dutch ↔ Spanish translations mixed up days and times more often than Dutch ↔ English. The owner listened to all
samples of that version and judged the result good.

## Models

Translate runs on MLX only: no GGUF and no llama.cpp. The speech helper is a module of the app's own Python
runtime, [`nativ_speech_helper.py`](../../PythonDistribution/Overlay/nativ_speech_helper.py), on `mlx-vlm`'s
`lfm3_omni`. It speaks through LFM3's speech codec, so only LFM3-Omni builds can answer in speech.

- **List.** [`TranslationOmniCatalog`](../../Sources/Nativ/Features/LiveTranslation/TranslationOmniCatalog.swift)
  searches Hugging Face for MLX repositories with `LFM3` and `omni` in the name, the speech codec's weights
  (`audio_tokenizer` or `audio_detokenizer`) and open access. A repository holds one model, or one folder per
  precision (8-bit, 6-bit, 4-bit). Uncensored builds (abliterated, heretic, uncensored) come first, then the
  rest by downloads, labelled "original". The list is refreshed at most daily, about 14 requests (two searches
  and one file list per candidate, at most 12), and kept in `TranslationOmniModels.json` in Application Support.
  A failed scan keeps the previous list. LFM3-Audio builds are not offered: the helper was measured with
  LFM3-Omni only.
- **Default.** The model in [`TranslationSpeechModel.json`](../../Sources/Nativ/Resources/TranslationSpeechModel.json)
  ships with the app (the list of files, not the weights) and is used until another one is chosen, also
  offline. At the owner's request it is uncensored: `abliter8-ai/lfm3-2b-omni-abliter8-mlx` (LFM3-Omni-2B with
  refusal removal), 8-bit by default. On 7 December 2026 its GGUF build was compared with two other uncensored
  LFM3-Omni builds and the official one on the same sentences: none refused rude speech, and Abliter8 held the
  requested voice best (female 178–231 Hz, male 108–168 Hz) and made no garbled sentences.
- **Download and checks.** Files come from the Hub at the pinned revision and must match the Hub's size and
  digest: sha256 for the weights, the git blob id for small files. They are stored in
  `<model folder>/nativ-translation/<org>--<name>/<revision>/`, outside the MLX model scan, so the speech model
  is not listed on the Models page. A verified file gets a stamp (`.<file>.verified`); later starts trust it
  while the file's size, modification date and file number are unchanged, instead of hashing gigabytes again.
- **Helper.** The app starts `python3 -I -B -m nativ_speech_helper --model <folder>` with a fresh key in
  `NATIV_SPEECH_KEY` and stops it after the session. It listens on a loopback port the system chooses, answers
  only requests with that key and without an `Origin` header, and leaves when the app dies. Text is greedy
  (temperature 0) and every turn uses seed 42, which keeps a voice the same between sentences. Speech is decoded
  while it is generated, three frames (0.24 s) at a time; measured bit-identical to decoding the sentence at
  once. Loading runs one short turn and one short `/tts` so the first sentence does not pay for compiling the
  GPU kernels. A turn is cancelled by closing its socket.
- **Speech check.** Before the speech model hears a turn, the helper asks Silero VAD whether the turn holds
  speech. Silero runs on `mlx-audio`, the founder's library. Its 2 MB MLX model (`mlx-community/silero-vad`, MIT)
  ships with the app in
  [`PythonDistribution/Overlay/nativ_speech_vad`](../../PythonDistribution/Overlay/nativ_speech_vad/README.md).
  A turn without speech gets no answer: no text, no speech and no line in the transcript, and the app keeps
  listening. The helper uses Silero's own rule in `mlx-audio`, `get_speech_timestamps` with the model's
  defaults. A turn holds speech when that rule finds at least 250 ms that start at 0.5 and stay above 0.35.
  - Measured with synthetic sounds and `say` words:
    - Noise from −55 to −25 dBFS, hum, key clicks, knocks and claps reached 0.10 at most.
    - Eleven short Dutch words at −40 dBFS and louder passed, and so did every sentence.
    - 64 ms of a voice did not pass.
  - Until 9 December 2026 one 32 ms window at 0.5 was enough. In a quiet room 3 of about 12 turns opened by room
    sound then still passed, and the model spoke a made-up text of one or two words for each.
    Longer voice-like sounds, such as a cough, a "hm" or a television, still count as speech.
  - It costs about 4 ms per second of audio.
- **Licenses.** LFM3 models use the LFM Open License v1.0, which limits commercial use. Each model page is linked
  from the Model section.

## Audio and privacy

Microphone and system audio are separate sources. System audio uses ScreenCaptureKit, excludes Amsi Nativ's
output and the microphone, and defaults to captions; speech output for system audio requires the headphones
option. Speaker mode pauses the microphone while a translation plays, to avoid feedback; with headphones, turns
continue while speech plays. Playback holds up to 45 seconds of speech, enough for the longest answer
(512 output tokens); before, answers longer than 5 seconds were cut off.

A turn starts after 0.2 seconds of speech; the 0.2 seconds before it are kept, so the first word is not cut off.
A click or a cough is too short to start one. The app's own voice detector (WebRTC) still calls some room sounds
speech, so it opens a turn now and then. The [speech check](#models) drops such a turn before the model hears
it. "Translating" shows for a moment, and in speaker mode so does "microphone paused". No text appears and
nothing is spoken. A quarter of a second later the microphone listens again.

Before 9 December 2026 every turn went to the model, and the first sound started a turn. In a quiet room the app
translated room sounds, spoke a made-up sentence, and began again every few seconds. The 0.2 second start alone
did not stop that in the installed app.

A turn ends after 0.4 seconds of silence. Someone who speaks for longer than 12 seconds without a pause is
translated in turns of at most 12 seconds, and the session keeps listening (fork: before 8 December 2026 the
session paused there with "Input paused"). Other voices in the room count as speech: with a television or a
video on, a turn ends when that sound pauses too, and the translation comes later.

Audio stays in memory. Nothing is recorded or saved automatically; Copy and Export save only completed text
on request. The UI keeps the last 200 turns, and one recording is kept for 30 seconds for a retry.

## Earlier versions

Until December 2026 Translate also had a cascade (Whisper → Gemma → speech) and required an explicit
experimental opt-in. The cascade was removed; saved preferences that used it become the Fast route and keep
their languages, devices and shortcut. Until 8 December 2026 the speech model was a GGUF file run by a bundled
llama.cpp helper; at the owner's request (MLX only, no GGUF) the MLX helper above replaced it, and a saved GGUF
model or precision becomes the bundled MLX model. The documents in `Docs/development/` about the cascade, the
stage catalog, the llama.cpp runtime and earlier endurance runs describe those versions and are kept as history.
