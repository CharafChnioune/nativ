# Computer Use in Amsi Nativ

Open **Computer Use** in the View menu (⌃⇧⌘R) or choose the pointer button beside the chat composer. To work on a page inside Amsi, open it in the current chat, keep its tab visible, then use that chat's pointer button and select **Amsi browser**.

1. Choose **Compute on**, a speech recognizer and an installed language model. Start the Amsi server on each participating Mac. Speech models download on first use to the Mac doing recognition.
2. Bring the intended window to the front. Hold **⌥⌘R** while the panel is open or hold the microphone button. Wait for **Listening** before speaking. Release to finish. Alternatively, **Start conversation** listens for pauses and starts a new turn after completion. A single utterance has a 30-second limit.
3. Check each proposed action and target. Scroll to the end of long proposals. **Approve once** runs that step locally, then checks the window again. **Stop**, Escape, closing the panel or putting the Mac to sleep ends the session. Stopping cannot undo a step already performed.

Grant macOS Microphone access on the speaking Mac. Accessibility is needed for native controls. Opening an app by name and controlling Amsi's own visible page do not depend on Accessibility. Screen Recording is optional for sending a picture of a native window to a vision model. The microphone stays closed during model setup, planning and review.

## Which Mac processes a command

[Pair both Macs](cluster.md) and choose the Pro as the processing target on the Air in **MLX over Tailscale**. Computer Use starts with that explicit target. Automatic, local and split settings start Computer Use locally. A panel selection changes only this panel. The paired model route does not require another sharing prompt on each turn.

| Selection | Speech recognition | What goes to the paired Mac |
| --- | --- | --- |
| This Mac | Here | Nothing |
| Paired Mac | There | Microphone audio from this turn, the final command, relevant window controls and step history |
| Paired Mac with **Keep speech recognition on this Mac** | Here | Final command, relevant window controls and step history |

**Share an image of the active window** is a separate setting, off initially and saved per destination. It can include visible content beyond the listed controls. Browser mode uses the visible document controls. Revoke a device in the pairing settings to stop sharing. A disconnected destination stops the command. No next available computer is substituted. The listening Mac retains the microphone, target binding, review and execution in every mode.

Only an explicit start streams audio. Avoid dictating sensitive information. Live audio can reach the selected device before words can be screened. The app restricts sensitive controls, password entry, shells, command execution and unsafe navigation. These checks cannot identify all sensitive text or effects of a click. Check every proposal. Text entry requires an empty field and does not submit. Uncertain actions, common spoken negations and target changes can require a new command. Each turn allows at most eight approved steps. The language model has no direct access to macOS, the browser, shell, or the chat tool dispatcher.

## MLX and models

| Recognizer | Use |
| --- | --- |
| Cohere Transcribe 2, 8-bit | Dutch, final utterance. Default above 24 GiB on the recognition host |
| Cohere Transcribe 2 Nano, 8-bit | Dutch, final utterance. Default up to 24 GiB |
| Nemotron Unified ASR, 8-bit | Dutch partial transcript followed by a full pass |
| Earlybird 29M | English, revised live transcript every 80 ms and a final pass |

Manual speech selections are remembered per processing destination on this Mac. Dictation, recording, meeting and Translate model preferences are independent. The existing mlx-audio worker shares the audio STT cache, admission checks and 900-second idle eviction. A different recognition model replaces the idle STT model. Shared model selection estimates available room before choosing a default. The server checks actual memory requirements again and may refuse a request.

The owner's Earlybird exception adds a dedicated MLX implementation for the checkpoint's Moonshine Streaming variant, including its packed projections, causal audio encoder and streaming decoder. See the [model card](https://huggingface.co/sahilmahendrakar/Earlybird-29M), [reference code](https://github.com/sahilmahendrakar/earlybird), [paper](https://arxiv.org/abs/2611.14421) and [demo](https://huggingface.co/spaces/sahilmahendrakar/earlybird). The runtime loads only the allowlisted files pinned in [command_models.json](../../PythonDistribution/Overlay/nativ_generation/command_models.json). The port's MIT license and Moonshine notice ship with it.

New partials replace previous hypotheses. The app disables predictive word guesses for commands. A stable English prefix can prepare a cancellable hint on an already resident, idle local language model. This hint excludes the screen and tools and is discarded on revision. Only a final transcript starts a plan. The paired route never forwards speculative text to the planner.

## Validation

Use the packaged Python with bytecode writes disabled. The fixture command downloads public demo data. The Dutch comparison uses macOS voices, two public samples and a previously cached Parakeet v3 checkpoint.

```sh
"$PYTHON" -B scripts/tests/test_earlybird_port.py --fetch-fixtures
"$PYTHON" -B -m unittest discover -s scripts/tests
"$PYTHON" -B scripts/benchmark_computer_speech.py
```

With the pinned weights, all 632 transcript updates matched the six reference demo clips on an M3 Max. For 60 short Dutch commands spoken by each of two synthetic voices, the normalized word error rates were 1.98% for Cohere 2, 3.51% for Nano, 4.27% for Parakeet v3 and 5.64% for Unified. This measures those commands and voices only. Parakeet made the fewest errors on the two human recordings. That sample is too small to rank general dictation performance.
