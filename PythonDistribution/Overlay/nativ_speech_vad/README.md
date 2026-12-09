# Silero VAD for the Translate speech helper

The speech helper (`nativ_speech_helper.py`) asks this model whether a turn holds speech before the speech
model translates it. The app's own detector (WebRTC, in Swift) opens turns on room sounds too, and the speech
model made up a sentence for each of them.

- Source: [`mlx-community/silero-vad`](https://huggingface.co/mlx-community/silero-vad) at revision
  `7bc17f22d3c0451bd3a6cd71e759b009271ff49a`, converted from `onnx-community/silero-vad`.
- `model.safetensors`: 2,179,454 bytes, sha256 `185e0bc3ee2c48ce425a37209fe917a1aca22ab6b85799430dd1b4894087a8b8`.
- `config.json`: git blob `af83a8c743562a75af3edad522a6c94d1f885115`.
- Runs on mlx-audio (`mlx_audio.vad.load`), the founder's library.
- License: MIT, Silero Team (see `LICENSE`).

To update it, download a newer revision of the same repository, check its digests against the Hub, and change
this file.
