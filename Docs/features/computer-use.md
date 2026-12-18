# Control your Mac from Amsi chat

Choose a chat model that supports tools. Type a request such as “Hey, open Rekenmachine” or “Open TextEdit and type Goedemorgen in an empty document.” Ask for a website to work with it in Amsi’s shared browser. The same chat shows the steps, requests for confirmation and final reply. Computer Use is enabled by default and can be turned off in the tools directory.

* **Speak once** by holding the microphone in the chat composer or holding **⌥⌘R** while the chat has focus. Wait for the listening indicator, speak, then release to send. Send or clear an existing draft first.
* **Start conversation** in the microphone menu to send each completed utterance after a pause. The microphone pauses while the model responds and while you review actions. Pause in the same menu or press Escape while listening. Leaving the chat or switching apps ends voice capture. A single utterance has a 30-second limit.
* **Standard** and **Medium** show each proposed Mac action and its target in the transcript. Choose Confirm or Deny. **Full access** allows direct Mac actions. Commands and scripts still require confirmation through their own tools. Stop generation to interrupt a running task. A completed step cannot be undone by stopping.

Give Amsi Microphone permission to speak and Accessibility permission to inspect and operate native controls. The microphone menu links to Accessibility settings. Apps can be opened by name without Accessibility. Some apps, sensitive fields and execution hosts require manual interaction. Available controls depend on what each Mac app exposes through Accessibility. Text entry needs an empty field or an insertion point and leaves selected text intact. Review proposals carefully, especially before submitting or sending anything.

## Which Mac processes a command

[Pair both Macs](cluster.md) and choose the Pro as the processing target on the Air in **MLX over Tailscale**. Chat and microphone audio then use the paired Pro automatically. The microphone menu can override speech recognition independently. With automatic, local or split routing, speech recognition starts on the speaking Mac. Revoke a peer in pairing settings to stop sharing.

The usual chat history, attachments, final transcript and action receipts follow the chat model’s route. Control labels are added as temporary context within a turn. A new turn must select or inspect the app again. Audio streams to the selected speech host only during recording. Avoid dictating sensitive information. Action execution, review and the target window stay on the Mac running the chat, even when the Pro runs all inference.

For a vision-capable model, **Include an image of the active window** in the microphone menu allows an optional window image. This requires Screen Recording permission and an explicit destination or local-only processing. The preference starts off and is saved separately per destination. Images can include more information than control labels.

The chat model calls `computer_use` for macOS and `chat_work` for the shared browser. A visible browser tab can also be inspected through `computer_use`. Each Mac step uses the current target, validates its identity again after review and refreshes available controls. Computer Use is unavailable to scheduled routines. The ordinary chat limit of 32 tool rounds applies.

## MLX and models

| Recognizer | Use |
| --- | --- |
| Cohere Transcribe 2, 8-bit | Dutch, final utterance. Default above 24 GiB on the recognition host |
| Cohere Transcribe 2 Nano, 8-bit | Dutch, final utterance. Default up to 24 GiB |
| Nemotron Unified ASR, 8-bit | Dutch partial transcript followed by a full pass |
| Earlybird 29M | English, revised live transcript every 80 ms and a final pass |

Manual speech selections are remembered per processing destination on this Mac. Dictation, recording, meeting and Translate model preferences are independent. The existing mlx-audio worker shares the audio STT cache, admission checks and 900-second idle eviction. A different recognition model replaces the idle STT model. Shared model selection estimates available room before choosing a default. The server checks actual memory requirements again and may refuse a request.

The owner's Earlybird exception adds a dedicated MLX implementation for the checkpoint's Moonshine Streaming variant, including its packed projections, causal audio encoder and streaming decoder. See the [model card](https://huggingface.co/sahilmahendrakar/Earlybird-29M), [reference code](https://github.com/sahilmahendrakar/earlybird), [paper](https://arxiv.org/abs/2611.14421) and [demo](https://huggingface.co/spaces/sahilmahendrakar/earlybird). The runtime loads only the allowlisted files pinned in [command_models.json](../../PythonDistribution/Overlay/nativ_generation/command_models.json). The port's MIT license and Moonshine notice ship with it.

Live partials replace previous hypotheses in the composer. Only the final transcript enters chat and can start tool calls.

## Validation

Use the packaged Python with bytecode writes disabled. The fixture command downloads public demo data. The Dutch comparison uses macOS voices, two public samples and a previously cached Parakeet v3 checkpoint.

```sh
"$PYTHON" -B scripts/tests/test_earlybird_port.py --fetch-fixtures
"$PYTHON" -B -m unittest discover -s scripts/tests
"$PYTHON" -B scripts/benchmark_computer_speech.py
```

With the pinned weights, all 632 transcript updates matched the six reference demo clips on an M3 Max. For 60 short Dutch commands spoken by each of two synthetic voices, the normalized word error rates were 1.98% for Cohere 2, 3.51% for Nano, 4.27% for Parakeet v3 and 5.64% for Unified. This measures those commands and voices only. Parakeet made the fewest errors on the two human recordings. That sample is too small to rank general dictation performance.
