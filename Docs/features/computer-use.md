# Amsi: control your Mac from chat

Choose a chat model that supports tools, best one that also sees images. Type or say what you want done, such as “Open Rekenmachine and add 7 and 8” or “Search Wikipedia for the Golden Gate Bridge and tell me when it opened”. Amsi does the work and reports in the same chat. Computer Use is on by default and can be turned off in the tools list.

## Amsi's own screen

Amsi works on a screen of its own, a virtual display of 1280 × 800, so you keep your pointer, keyboard and front app. The window **Amsi's screen** opens with the first action and shows that screen live.

* **Pause** holds Amsi between two actions. **Stop** ends the task. A finished action cannot be undone by stopping.
* **Show on my screen** moves the window Amsi works in to your screen and pauses Amsi, so you can take over.
* Closing the window ends Amsi's screen. macOS moves the windows that are left there to yours, and they stay yours: Amsi's screen starts empty the next time.

An app Amsi starts opens on Amsi's screen. An app you already have open keeps its windows where they are: Amsi asks that app for a new window of its own (Finder, Safari, Chrome), and otherwise looks at your screen or moves a window to its own screen when you allow it. Amsi sees your screen only when it asks for it in a step, never continuously.

A web address opens in the browser Amsi already works in, otherwise in your default browser, in a window of Amsi's own: Amsi types the address there, because a browser that is asked to open an address comes to the front. While you are working in an app yourself, Amsi does not take the keyboard in that app; for a web address it then takes another browser. When an app comes to the front by itself after one of Amsi's steps (Finder does for "Go to Folder"), Amsi puts your app back in front.

After every step the model gets a new image of the screen and a list of its controls with their coordinates. Clicks, typing and menu choices go to the one app through Accessibility and app-directed key events, not through your pointer. A target without an Accessibility action (a canvas, some web controls, dragging) needs the real pointer: Amsi waits until you have not touched mouse or keyboard for a moment, uses the pointer for a fraction of a second and puts it and your front app back.

An app that takes the front for a step (Finder does, for its Go to Folder panel) loses it again after that step: Amsi puts your app back in front through Launch Services, because macOS ignores `activate()` from an app in the background. A question the app opens for a step ("Delete?") can appear on your main screen; Amsi moves it to its own screen, where it sees it. Only a dialog that appears during a click, a key, typing or a menu choice moves, never a system dialog; one you open yourself in the same app in that half second moves along.

## What Amsi may do

All apps are allowed. Amsi asks for your confirmation in the chat before:

* a click or menu choice that sends, deletes for good, pays, orders or publishes, judged by the real control under the click and not by what the model says,
* Return in a mail or message app, ⌘Return anywhere, and the shortcuts that delete for good,
* anything typed, pressed or chosen in Terminal or another command line app, Script Editor, Automator, Shortcuts, a code editor with a terminal (Xcode, VS Code, Cursor, Zed, JetBrains), a coding agent's app, or a screen-sharing or virtual-machine app, with the whole text on the card; text with invisible or control characters is refused there,
* any action on **your** screen and moving a window between the screens, unless the chat is set to Full access.

The approval covers the controls named on the card. When another one turns up later in the same step, Amsi stops and asks again. In Agent Studio a team's computer step never does what the brake covers: send, delete for good, pay and command lines stay in the chat.

Amsi does not type in a password field it clicked, and does not open password managers or macOS sign-in windows. A password field reached with Tab is not recognised: do not ask Amsi to sign in for you. A task gets at most 60 tool rounds. When the same actions repeat or the screen stops changing, Amsi is told to change its approach.

Give Amsi Lab Accessibility permission to operate apps and Screen Recording permission for the images. Without Screen Recording, or with a model that cannot see, Amsi works from the control list alone.

Amsi's screen and app-directed input use parts of macOS that Apple does not document (`CGVirtualDisplay`, `CGEvent.postToPid`). A macOS update can break them. Measured on macOS 27.2 with Calculator, Safari and Chrome.

## Speaking

* **Speak once** by holding the microphone in the chat composer or holding **⌥⌘R** while the chat has focus. Wait for the listening indicator, speak, then release to send. Send or clear an existing draft first.
* **Live conversation** starts with the waveform beside the microphone or **⌥⌘J** in the chat. The red waveform means the microphone is listening, including while Amsi is replying. Use the Mac’s default physical microphone. One voice-processing audio engine plays the answer and cancels its echo. Another input or an unsupported audio device can use the turn-by-turn mode below.
* Talk normally. A pause of about half a second ends the utterance. Recognition uses the selected Mac and speech model. Amsi keeps the context of this chat, uses its enabled tools and starts speaking complete sentences as they arrive. Spoken turns request short answers and switch off optional reasoning for that request. Your typed chat settings stay the same.
* Start speaking to interrupt Amsi and give the next instruction. This cuts off playback and cancels the current voice request in that chat. It cannot undo completed actions. The microphone mutes while you review a tool decision. Confirm or decline on screen. Spoken words never approve a pending action.
* Say **stop**, use **⌥⌘J** or press Escape to end the conversation. Leaving the chat, switching apps, a device change or 90 seconds of silence while waiting for you also ends live capture. Ending microphone capture with the button does not cancel a running task. Use the square Stop button for that.
* **Turn-by-turn conversation** in the microphone menu waits for each answer to finish before listening again. Each utterance has a 30-second limit in either conversation mode.
* **Speak answers** in the same menu is on by default. Push-to-talk turns are not spoken.

Amsi's voice is Phonon by Gradium on `mlx-audio`: `gradium/phonon-40m-nl` for a Dutch answer and `gradium/phonon-40m-en` for an English one. Those models are gated on Hugging Face and licensed CC BY-NC 4.0 (non-commercial use), so the app never downloads them by itself: accept the terms on each model's page with your own account, then download the model in **Models**. For any other language, and on a Mac without the model, the read-aloud voice speaks (Chatterbox by default) and the status line says so. The read-aloud button in the chat keeps its own voice.

## Building software

Amsi does not write software itself. The tool `coding_agent` hands the work to Claude Code or Codex in a project folder, under your own login for that tool, and runs a check command (build and tests) afterwards. A failing check goes back to the same agent session, at most five times, so "done" means the check passed. Choose the default agent in the tools list; a request can name the other one. In the chat every `coding_agent` call asks for your approval once. In Agent Studio the tool can be set to run by itself, and the template **Bouwteam** uses it for the build step.

Inside the project folder the coding agent edits files and runs commands without asking. Both agents run in their own sandbox: they write only in the project folder, the temporary folder and the caches of package managers. Claude Code reaches only GitHub and the npm, PyPI and crates.io registries and cannot read your keys, tokens, shell history, browser profiles, mail, messages and other apps' data. Codex has the whole network and can read every file your account can read; its sandbox has no setting for that. So read the task on the approval card, and think twice before you let a team run this tool by itself. A build that needs more than the sandbox allows fails inside the agent; run that step yourself.

The check command runs code the agent wrote, so it runs in a sandbox of Amsi Lab's own: it writes in the project folder, your temporary folder and package caches, and of your home folder it reads only the project and the tool folders (`~/.cargo`, `~/.rustup`, `~/.bun`, `~/.nvm`, `~/.pyenv`, `~/.gradle`, `~/.m2`, `~/.local/bin`). No sandbox writes a tool's settings or start-up scripts, or a folder on the PATH. The temporary folder stays shared with your other apps, because Apple's build tools write there whatever they are told. SwiftPM cannot start its own sandbox inside it: use `swift build --disable-sandbox` and `swift test --disable-sandbox` in the check.

The project folder must lie inside your home folder, by its real path. Hidden folders, `~/Library`, `~/Applications` and Desktop, Documents, Downloads, Movies, Music and Pictures themselves are refused; a folder inside them is fine.

## Tasks from other apps

For an app with its own screen preview, progress, stop button and signed confirmations, use the
[app API](app-api.md). The simpler integration below keeps its confirmation window on the Mac.

Another app on the same Mac can hand Amsi a task and get the answer back; Amsi XR does this for "let Amsi do this on the Mac".

Amsi Lab listens on `127.0.0.1` only, on a port of its own, and writes that port and a random key to `AmsiTask.json` in its Application Support folder, readable by your account only. The file goes away when the app quits.

| Request | Does |
| --- | --- |
| `GET /status` | The chat model chosen in Amsi Lab, the address of the model server, whether Amsi is busy |
| `POST /task` with `{"text", "time", "key", "signature"}` | Runs Amsi's own loop (the chosen chat model, `computer_use`, up to 60 rounds) and answers `{"ok": true, "answer": "…"}` when it is done |

Every request needs `Authorization: Bearer <key>` and the host `127.0.0.1:<port>`. One task runs at a time. The other app stops a task by closing the connection; the Stop button in **Amsi's screen** works as well. A step that needs your confirmation is asked by Amsi Lab in a window of its own, so the other app cannot confirm it for you.

Any program that runs under your account can read that key, and Amsi Lab holds rights such a program lacks (Accessibility, screen recording). So Amsi Lab asks before it runs a task from another app: **Deny**, **Only This Task** or **Allow Until Amsi Lab Quits**. To be remembered, the sender signs each task: `key` is its Ed25519 public key, `time` the moment in whole seconds, `signature` its signature over `<time>`, a line break and the text. The window shows the sender's mark (twenty characters from its key); Amsi XR shows its own on the Assistant page, so you can see that it is Amsi XR you allow. Amsi Lab takes a signed task once and only within a minute.

What you allowed lasts until Amsi Lab quits and is kept in memory only. A list on disk or in the Keychain would not do: any program of your account can write there too, and could add itself. Amsi XR keeps its own key in the Keychain, where macOS hands it to Amsi XR only.

## Amsi from your phone

Your own phone can give Amsi a task, watch the screens, answer the brake and stop Amsi. The phone never sends clicks or keys: it talks to Amsi, and Amsi works.

1. Install Tailscale on the phone and sign in with the account of the Mac. Nothing else reaches the page: Amsi Lab listens on `127.0.0.1` and Tailscale Serve forwards port 8443 of the Mac's own `ts.net` name to it, with a real certificate and inside your tailnet only. Funnel is never used. The forward lives only as long as Amsi Lab does: it ends when the app quits or crashes.
2. On the Mac, open the Amsi Lab menu in the menu bar and choose **Connect Phone…**. Scan the code with the phone's camera. The code works once and for two minutes.

| On the phone | Does |
| --- | --- |
| **Amsi's screen**, **My screen** | A still of that screen, replaced as soon as the last one is shown (at most ten a second). Pinch to zoom |
| The text box and **Send** | A task for Amsi |
| **Speak** | Records in the page and sends plain WAV; the Mac writes it out with the speech model of dictation and runs it as a task. One minute at most |
| **Photo** | One photo from the phone's camera, made small in the page, goes with the next task. The chat model must be able to see pictures |
| **Confirm**, **Deny** | Your answer to a step that needs the brake. Without an answer in five minutes Amsi takes it as Deny |
| **Stop** | Stops Amsi, as the Stop button in **Amsi's screen** does |
| **Read aloud** | The answer in Amsi's voice. After a spoken task it starts by itself |

A task runs on when the phone locks or loses its connection; the answer is there when the page comes back. The Mac stays awake while a task from the phone runs. One task runs at a time, from whichever door it came.

The phone's key is kept in memory only, on the Mac as a hash. So the phone stays connected until Amsi Lab quits, and scans a new code after that. The door is shut until you choose **Connect Phone…**, and **Disconnect**, on the Mac or on the phone, forgets the phone, stops its task and takes the forward out of Tailscale.

**What the phone door does not stop.** Tailscale lets every program of your account change its forwards, as Amsi Lab does. While the door is open, a program that already runs under your account can point port 8443 at itself, show the phone its own page, take the phone's key from the next request, and then give Amsi a task and confirm the brake with it. A web page cannot rule this out: whoever answers at the address owns the page and what the phone stores for it. The door for other apps does not have this gap, because the brake of that door is a window on the Mac. So open the phone door when you use it, and choose **Disconnect** when you are done on a Mac that runs software you do not trust.

Not built: a live camera stream, sound from the Mac on the phone, and a way in without Tailscale.

### The phone app

The Amsi Lab app for iPhone (`Sources/AmsiLabPhone`; how to build it and put it on a phone is in [phone-app.md](../development/phone-app.md)) comes in through the same door and scans the same code. It holds two credentials, for two kinds of trust:

| Credential | Opens | Where the Mac keeps it | How long |
| --- | --- | --- | --- |
| A key for the models | Chat with the chosen model, the model lists and switches, speech to text and back, pictures (also a photo to change), music, video. Reading what Amsi Lab keeps on this Mac: the chats and their files, the recordings, the documents, the scheduled tasks, the teams and their runs, the files, the libraries and the Mac's status. A turn in a chat **without tools** | The hash, in `AmsiPhoneApp.key` in Amsi Lab's Application Support folder | Until you choose **Disconnect**, on the Mac or in the app |
| The phone's own signing key (P-256, made on the phone) | Amsi: tasks, the screens, the brake, Stop. And everything else that acts on the Mac: a turn that may use the Mac's tools, a yes to a tool's question, a new name for a chat, deleting one, a model download, a recording brought in, a change to an action list, a scheduled task, a task for a team, a document, a file for a library, **Repair** of a runtime, a photo for a film | The public half, in memory | Until Amsi Lab quits. After that the app scans a new code |

Several devices can be paired at once, an iPhone and an iPad for example: each has its own key and its own signing key, and the window of **Connect Phone…** lists them with a **Disconnect** for each. A device is named by its signing key, so one that scans a new code takes the place of itself.

So with a paired app the door opens when Amsi Lab starts, and opens again when Tailscale restarts.

The app never sends the code it scanned. It sends its signing key with a seal made from the code, and the Mac answers with a seal of its own, so each side knows the other read the image on the Mac's screen. Whoever carries the request cannot pair a key of their own. Under the Mac's seal are also a name for this pairing and the Mac's clock. A page that was paired before stops working when the app pairs: one phone at a time.

The kept key opens only what every program on this Mac reaches already: the model server. The door passes on a fixed list of routes, each with its method (`routes` in `AmsiPhoneApp.swift`), and puts the server's own key in place of the phone's. Not on the list: the server's controls and settings (`/v1/amsi/…`, `/v1/settings`), the routines, loading a model, and the media runtimes. A body must be JSON that brings its media along as `data:`; an address or a file path in it is refused, because the server would open it on the Mac (the rule a paired Mac follows, `allowed_media`). A chat turn is asked the way the Mac asks its own, with the chosen model's settings; the app sends the messages. A picture is asked the same way: the Mac writes the request, for an image model that is installed here, with the prompt and the measures from the phone. Both routes of the server would take a model by its path, and the image route a folder to write in; neither comes from the phone. A photo to change is asked the same way (`/api/v1/images/edits`), for an image model that can edit. The server opens such a picture by its path, so the pictures come inside the request as `data:`, JPEG or PNG, four at most; the door writes them to a folder of its own, names those files to the server, and removes the folder when the answer has ended. What the phone does with scheduled tasks and with the media runtimes does not go to the server through this list: it comes through `/mac/…`, signed.

What Amsi Lab keeps and does on this Mac comes through `/mac/…` (`AmsiPhoneMac.swift`), under one rule, in one list (`macOpen`):

| Request under `/mac/` | Needs |
| --- | --- |
| `GET` under `chats`, `models`, `voice`, `recordings`, `documents`, `routines`, `teams`, `files`, `knowledge`, `status` | The kept key |
| `POST` for a new chat, a turn in a chat, Stop, and the choice of a model | The kept key. A turn that is not signed gets no tools |
| Every other request, whatever its method and its name | The phone's signature |

The door checks this before it looks at the route, so a page gets a request only after the check, and a name that comes later is signed until the list names it. A page never acts on a `GET`; at most the Mac looks again at its own files (the Files list rescans, as the Mac's page does when it opens). The signature covers the path up to the `?`, so no signed route reads what comes after it. An id from the phone is looked up in the Mac's own store (a chat, a recording, a document, a task, a team, a run, a file, a library) and is never made into a path. Of a file's name only the last part is kept, in a folder the Mac names itself. The pages whose code needs the whole app stand in `Features/PhoneDoor` and reach the door through `pages` (`AmsiPhonePages.swift`); the door hands them a request after the same check.

So the kept key reads the titles and the texts of what is on this Mac: the chats, the recordings with their transcript, summary, proposed changes and draft mails (with the addresses the Mac found for them), the documents and their files, the scheduled tasks and their answers, the teams' runs with their steps, the files Amsi Lab made, the names of the files in a library, and the Mac's status. That is the same class as the chats. With the kept key alone none of it changes, beyond what the second row of the table names. A program that takes over Tailscale's forward sees that key in the next request and can then read all of this; it can start nothing of what the phone signs.

The door holds a chat engine of its own, as a window does, so a chat that is busy in a window stays that window's and open windows see what the phone did. A turn that is not signed is run with `languageModelSupportsTools: false`, so the model is offered no tool at all, and the command that searches public sources is refused; a turn whose signature does not hold is refused too, not run in silence without tools. The door prepares one turn at a time. What the kept key can do is write a message into a chat, as any program of your account can write the chat's file: a later signed turn reads that history, so in a chat set to full access, read what is there before you ask with tools. A tool that asks first (the terminal, a coding agent, a protected write, Amsi's screen) shows its question on the phone; the yes is signed and names the words the phone showed, and no answer within five minutes is a no. Files reach the phone only by the chat, the message and the attachment they belong to, never by a path.

What a signed phone can start on this Mac, beyond a chat turn with tools:

| From the phone, signed | What it starts on the Mac |
| --- | --- |
| A recording, in parts of 8 MB | Up to 1 GB in a temporary folder of the door, then a recording in the library and the Mac's own work on it: transcript, summary, and for a meeting the changes to its action list, the draft mails and the report. Nothing is sent to anyone |
| **Accept** or **Reject** of a proposed change | The meeting's action list changes, or does not |
| A new scheduled task | A task that macOS starts at its time, also when Amsi Lab is closed. Made on the phone it has no tools: the chat model that is chosen on the Mac answers, and the answer is kept as a chat. **Run now** on a task that was made on the Mac runs it with the tools it was given there |
| A task for a team | A run of that team, with the tools the team was given on the Mac. A step that asks first waits, on the Mac's page and on the phone. The yes is signed and carries the digest of the words the phone showed (the tool, its arguments, the step's text); the Mac takes it only for the question as it stands. A no stops the run |
| A document | A new document from a template of yours, which the Mac's agents fill in with the chat model. More words for a document that is there |
| A library, a file or a photo for one | A file of 20 MB at most in the library's own folder on the Mac, which the Mac reads and makes searchable. Which libraries the chat that the phone opened last searches |
| **Repair** | The Repair of the Mac's own Create pages, for a music or video runtime that this Mac's own list holds. For a runtime that is not on the Mac it downloads the model: the phone asks first, with the size |
| A photo for a film | One picture, JPEG or PNG of 20 MB at most, in the Mac's video library |
| Delete, and a new name | A chat, a recording that the Mac is done with, a scheduled task (its run stops), a document or a library of your own goes. A chat or a recording gets another name |

Amsi is different, which is why its key is not kept: every place Amsi Lab can write, another program of your account can write too. The app signs each request to Amsi with the pairing's name, the request's body, a time by the Mac's clock and a number used once, and an answer to the brake names the words the phone showed. A request signed for an earlier pairing is worth nothing in a new one. A device that leaves stops what runs only when Amsi knows it in this run; **Disconnect** on the Mac stops Amsi's task and the phone's chat turn, whichever device began them. Leaving (**Disconnect** in the app) is signed too while Amsi knows the phone, because it stops a running task. A program that takes over Tailscale's forward can therefore read what passes, but cannot give Amsi a task, change one, or turn a yes for one question into a yes for another. This closes, for the app, the gap described above for the page.

## Known limits

* Finder carries out file actions (open, duplicate, move to the Trash, delete) only while it is the front app. On Amsi's own screen Finder stays in the background, so those keys do nothing there; browsing and Go to Folder work.

## Which Mac processes a command

[Pair both Macs](cluster.md) and choose the Pro as the processing target on the Air in **MLX over Tailscale**. Chat and microphone audio then use the paired Pro automatically. The microphone menu can override speech recognition independently. With automatic, local or split routing, speech recognition starts on the speaking Mac. Revoke a peer in pairing settings to stop sharing.

The usual chat history, attachments, final transcript and action receipts follow the chat model’s route. The image and the control list are temporary context within a turn and are not stored in the chat. Audio streams to the selected speech host only during recording. Avoid dictating sensitive information. Action execution, review and the target window stay on the Mac running the chat, even when the Pro runs all inference.

The images of the screen go to the Mac that runs the chat model. They can show more than the control labels do.

The chat model calls `computer_use` for macOS and `chat_work` for the browser beside the chat. Computer Use is unavailable to scheduled routines.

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
