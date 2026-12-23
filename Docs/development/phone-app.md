# Amsi Lab for iPhone and iPad

Amsi Lab runs on iPhone and iPad. Choose **Use without a Mac** to get started with just the device.
Open **Models** in the sidebar to download the local models. The downloads need internet access.
Afterwards you can chat, dictate and transcribe recordings offline.

To use the models, tools and libraries on a Mac, sign in to the same Tailscale network on both devices.
Choose **Connect Phone…** in the Mac menu and scan the code. You can add another Mac in **Settings**.
Each device keeps a separate key for each Mac in Keychain. The Mac can remember several devices.
See [the pairing and authorization rules](../features/computer-use.md#the-phone-app).

## The workspace

The sidebar uses the app icon, lettering and layout of Amsi Lab on the Mac. Use the top left button
to open it on a phone or in a narrow window. In a wide iPad window it stays visible until you collapse it.
Search sessions by title or project. Press and hold a session for its actions.

Choose **New chat** and pick the Mac or the device when both are ready. The Mac creates a session on the
first send. The strip above the message shows the project. Tap the model in the composer to switch Mac models.
The four modes in the composer open Chat, Images, Music and Video. Returning to Chat from the mode selector
keeps the unfinished message. Only supported modes appear when the device is unpaired.

| Page | What it does | Route on the Mac |
| --- | --- | --- |
| Chat | The Mac's own chats and projects. A turn runs on the Mac, with the Mac's tools; the phone reads along, shows each tool's step and answers what a tool asks. Photos and files go along, what a tool made comes back. | `/mac/chats…` (a turn with tools, a yes to a tool, rename and delete are signed), `/model`, `/hear`, `/speak` |
| Amsi | A task by text or voice, a photo with it, Amsi's screen or your own, the brake, Stop, the answer in Amsi's voice. | `/task`, `/say`, `/photo`, `/frame/…`, `/answer`, `/stop`, `/voice/…`, each signed by the phone |
| Create | An experimental picture generator on iPad. On a Mac choose the shape, size and steps, or edit a photo with a compatible model. Music, with lyrics and a length. A film from a description, and with a model that takes one, from a photo as its first frame. | `/api/v1/images/generations`, `/api/v1/images/edits`, `/api/v1/music/…`, `/api/v1/video/…`. Signed: `POST /mac/video/input`, which puts the photo for a film in the Mac's video library |
| Audio | Records a meeting or a note even with the screen off. Process it locally or send it to the Mac. Lists the Mac's recordings and shows what the Mac made of one: the transcript, the summary, the changes to the action list with **Accept** and **Reject**, the draft mails, the next meeting and the report. More in [A recording, from the phone to the Mac](#a-recording-from-the-phone-to-the-mac). | `GET /mac/recordings`, `GET /mac/recordings/<id>`, `GET /mac/documents/<id>/file` for the report. Signed: the upload, `POST …/<id>/changes/<change>`, `POST …/<id>/rename`, `DELETE …/<id>` |
| Translate | Speak one turn at a time. Choose **On this device** for local dictation, translation and optional speech. In automatic mode the Mac translates when available and the local model can take over. | `/chat/v1/chat/completions`, `/hear`, `/speak` |
| Scheduled | The Mac's scheduled tasks: which are on, when each one ran and what it answered. **Run now**, on or off, a new task (a name, what to do, a time and the days), and **Delete**: the run history goes, the answers stay as chats on the Mac. | `GET /mac/routines`, `GET /mac/routines/<id>`. Signed: `POST /mac/routines`, `POST …/<id>/run`, `POST …/<id>/enabled`, `DELETE …/<id>` |
| Documents | Choose a template, type or say what must be in the document, and the agents on the Mac fill it in. The page follows the work, shows the Writer's answer and its open questions, takes more words, and opens the file. A document can be deleted. | `GET /mac/documents`, `GET /mac/documents/<id>`, `GET …/<id>/file`. Signed: `POST /mac/documents`, `POST …/<id>`, `DELETE …/<id>` |
| Agent Studio (Teams) | Give one of the Mac's agent teams a task, follow its steps, answer the step that asks first (**Allow**, **Refuse**), stop the run, read the result. | `GET /mac/teams`, `GET /mac/teams/runs/<id>`. Signed: `POST /mac/teams/<id>/start`, `POST /mac/teams/runs/<id>/answer`, `POST /mac/teams/runs/<id>/stop` |
| Artifacts (Files) | Everything Amsi Lab made or was given on the Mac: pictures, music, video and documents, by kind, the 300 newest. A file opens in the system's viewer, where it can be shared. Reading only. | `GET /mac/files`, `GET /mac/files/<id>` |
| Knowledge | The Mac's libraries and the files in them. A new library, a file or a photo from the phone (20 MB at most), and which libraries the chat that the phone opened last searches. A library of your own can be deleted: the files the phone put in it go with it, files that were linked on the Mac stay where they are. | `GET /mac/knowledge`, `GET /mac/knowledge/<id>`. Signed: `POST /mac/knowledge`, `POST …/<id>/add`, `POST /mac/knowledge/choose`, `DELETE …/<id>` |
| System (Mac) | The model server and the chat model, the memory figures of the Developer page, what the Mac is busy with, the version, and the music and video runtimes, each with **Repair** when it needs one. | `GET /mac/status`. Signed: `POST /mac/status/repair` |
| Models | Choose or download models on this device or on the Mac. | `/mac/models…` (a Mac download is signed) |
| Settings | Check the connection, add a Mac, switch Macs or disconnect. | `/app`, `/unpair` |

Mac chats, projects, tasks and libraries stay on their Mac. The app downloads selected files for preview and
sharing. A route without a signature still requires the device key. After Amsi Lab restarts on a Mac, you can
read its pages and use chat without tools. Scan a new code to enable signed actions again. Each device does
this separately. A trusted device that explicitly disconnects stops the shared Amsi task and phone chat.
Leaving the app or closing the sidebar keeps the device paired.

## A recording, from the phone to the Mac

The phone records AAC (one channel, 64 kbit/s) into its own Application Support folder, outside the backup. The
recording goes on with the screen off (`UIBackgroundModes: audio`) and picks up again after a phone call. When you
stop, the app can send the file to the Mac selected at the start. Choose **Keep on this device** to process
it locally. If no Mac can accept a signed upload, the file stays on the device. **Send** lets you transfer
it later. Only after the Mac confirms the import does the device remove the audio and its local transcript
and notes. A cancelled transfer can be retried.

| Step | Route | Limit |
| --- | --- | --- |
| A part | `POST /mac/recordings/upload/<uuid>/<n>`, the bytes as they are | 8 MB a part, parts 0 to 127: 1 GB, more than a day of speech |
| The end | `POST /mac/recordings/upload/<uuid>/done` with `parts`, `kind`, `title` and optional `recordedAt` (Unix seconds) | A title of 200 characters at most. The Mac joins the parts and answers with the recording's id as soon as it is in the library |

The Mac accepts one signed upload per device at a time. Part 0 replaces any incomplete upload from that device.
Later parts must match the same upload ID. The phone saves the upload ID with the file. During one run of the
Mac app, retrying `done` for the same device and upload returns the original recording ID while it still exists. What
an upload leaves behind in the Mac's temporary folder is removed when the recording is in the library, when the
parts do not fit together, when the Mac cannot read the file, when the device is disconnected and when Amsi Lab
starts.

The Mac transcribes the recording and identifies speakers. When automatic summaries are enabled, it also
summarizes the recording and looks for actions in meetings. The list and the detail page follow the work.

* Proposals from phone meetings wait for your review. **Accept** applies a change to the meeting's action list.
  **Reject** leaves it off. Both choices require a signature.
* A draft mail opens in the phone's own Mail, where you read it and send it yourself. Amsi Lab sends nothing. A
  draft whose address the Mac does not know opens without one.
* If a report exists, open it in the system viewer. Otherwise the app can assemble a text report from the
  transcript, summary and accepted changes.
* **Rename** and **Delete on the Mac** are signed. The Mac does not delete a recording it still works on. A deleted
  meeting takes its open proposals and its drafts with it. Its action list stays on the Mac, with what was accepted
  on it, and so does the report.

The upload stops when the app leaves the screen; the recording then waits for **Send**. The list holds the 300
newest recordings. Dictations are not in it.

## On the device itself

`Local.swift` uses `mlx-audio-swift` 0.2.2 and `nativ-sdk-swift` at commit
`5fe52afa21f5c12d3fcd5bcb7c930ebdf0a53a1f`. Models live in Application Support outside device backups.
The app serializes work across pages and releases the previous large model when switching. The last column
gives the free memory required before loading, based on `os_proc_available_memory()`. These limits can differ from
measured peak usage.

| Feature | Model | Approximate download | Free memory required |
| --- | --- | --- | --- |
| Dictation including Dutch | `FermionResearch/Phonon-2.5` | 500 MB | 800 MB |
| End of speech | Silero VAD bundled with the app | 2 MB included | — |
| Speaker labels | `mlx-community/diar_streaming_sortformer_4spk-v2.1-fp16` | 236 MB | 600 MB to load separately |
| Dutch voice | `gradium/phonon-40m-nl` from your own Mac | 120 MB | 450 MB |
| English voice | `mlx-community/Kokoro-82M-bf16` | 350 MB | 1,100 MB |
| Chat with photos, translation and summaries | `hletrd/Qwen3.5-2B-Uncensored-MLX-4bit` | 1.7 GB | 2.8 GB |
| Pictures on iPad, experimental | `prism-ml/bonsai-image-ternary-4B-mlx-2bit` | 3.9 GB | 4.2 GB |

* Chats under **On this device** stay local, including photos and audio. They have no Mac tools. Choose
  a Mac chat when you want its tools or larger models. Check facts returned by the small model.
* Dictation and reading aloud use available local models first. In a Mac chat the Mac can take over.
  Pause for about a second after speaking, or tap again. Amsi tasks require a manual stop.
* The Dutch voice comes from a Mac where you already accepted the licence. The app copies its files over
  `GET /mac/voice/phonon-40m-nl`. No voice weights are distributed with Amsi Lab.
* In Translate, **On this device** requires the dictation and chat models. With that switch on, audio and
  text stay on the device. A missing voice leaves a readable translation. Both paths use the Mac's translation
  prompt and output checks. Dutch half hours are written as digits in the prompt. Both forms of a Dutch half hour are compared
  with the translation before playback. The checks can miss errors.
* Processing a recording needs 1.3 GB free, or 1.6 GB with speaker labels. The app saves the transcript
  before summarizing in sections of up to 3,000 characters. For a note up to 200 characters it shows just
  the transcript. Check the summaries against the transcript before relying on them.
* Bonsai uses seven files pinned in `LocalPicture.swift`. The app releases the text encoder before loading
  the transformer and decoder. On a 13-inch M4 iPad Pro with 8 GB, build 6 made a 512 × 512 PNG in
  14.0 seconds with at least 1,377 MB still available to the process during the sampled steps. If memory is
  low, close other apps or select a Mac. A local prompt stays local until you choose otherwise.

MLX inference needs physical hardware. The following self-test downloads missing public models, runs the
models and prints timings and memory figures. It uses synthetic speech and a solid red test image. It also checks the Dutch voice when
paired to a Mac with the voice installed, or when the owner has copied its files directly into the app's
`Library/Application Support/Models/phonon-40m-nl` directory with `devicectl`. A directly copied voice is
registered only after successful speech generation. The app exits when the test ends.

```sh
xcrun devicectl device process launch --console --device <id> io.github.charafchnioune.amsilab -- -standalone YES -AmsiSelfTest
```

On an iPhone 16 Pro and a 13-inch M4 iPad Pro, build 6 read the Dutch test sentence back correctly,
recognized the red image and translated “half vier in de middag” to 3:30 PM. The same small model on both devices
gave incorrect explanations of why the sky is blue. A completed inference does not establish accuracy.

## Where the code is

| Part | Place |
| --- | --- |
| The app | `Sources/AmsiLabPhone` |
| The clients it shares with the Mac app | `Sources/NativServerKit`, without `MCPClient.swift` (it starts programs) |
| The bytes both sides must agree on | `Sources/NativServerKit/AmsiPhoneWire.swift`, tested in `AmsiPhoneTests` |
| The door on the Mac | `Sources/Nativ/Features/ComputerUse/AmsiPhone*.swift`: the routes under `/mac/…` and which of them are signed in `AmsiPhoneMac.swift`, the recordings in `AmsiPhoneRecordings.swift` |
| The door's pages that need the whole Mac app (Scheduled, Documents, Teams, Files, Knowledge, Mac) | `Sources/Nativ/Features/PhoneDoor/`, handed to the door through `pages` (`AmsiPhonePages.swift`). They cannot stand in `Features/ComputerUse`: the test target compiles all of that folder, and only a chosen list of the app's other files |
| The project | `AmsiLabPhone.yml`. Run `xcodegen generate --spec AmsiLabPhone.yml` after you add a file |
| The Dutch texts | `Sources/AmsiLabPhone/Localizable.xcstrings`, with `python3 scripts/localize.py --phone sync` after a build, then `missing` and `apply` |

## Build and test

```sh
xcodegen generate --spec AmsiLabPhone.yml   # also writes the scheme, which is not in the repository
xcodebuild -project AmsiLabPhone.xcodeproj -scheme AmsiLabPhone -destination 'platform=iOS Simulator,name=iPhone 17e' \
  -derivedDataPath build/PhoneDerivedData CODE_SIGNING_ALLOWED=NO build
```

The simulator tests cover first launch without a Mac and the Dutch clock translation checks. A separate
screen test pairs with a real Mac, creates, finds and deletes its own chat, asks Amsi a question, opens the three media modes,
Audio, Translate, each Mac page and Models, then disconnects. It leaves the microphone off.
The Dutch workspace test takes its own link in TEST_RUNNER_AMSI_WORKSPACE_LINK_FILE. Run it on both
iPhone and iPad. It checks the sidebar and keeps an unsent draft while switching media modes.
Tests that need a pairing link are skipped unless you supply one. Run paired tests one at a time across
all simulators using the same Mac. Each signs out at the end and can interrupt another client’s task.

1. On the Mac, choose **Connect Phone…** in the Amsi Lab menu.
2. Put the link of that window in a file that only you can read. The link holds a code that works once, for two minutes.
3. Start the test with the file and a private folder for screenshots.

   ```sh
   TEST_RUNNER_AMSI_LINK_FILE=/path/to/link TEST_RUNNER_AMSI_SHOTS=/path/to/folder \
     xcodebuild -project AmsiLabPhone.xcodeproj -scheme AmsiLabPhone \
     -destination 'platform=iOS Simulator,name=iPhone 17e' -derivedDataPath build/PhoneDerivedData test
   ```

A second test gives Amsi a task with a risky step on its own screen (a document in TextEdit that is closed without
saving), waits for the question on the phone and confirms it. It takes its own link, in
`TEST_RUNNER_AMSI_BRAKE_LINK_FILE`, and about two and a half minutes.

A third test asks for a command in the Mac's terminal tool, waits for the tool's question on the phone and allows
it (`TEST_RUNNER_AMSI_TOOL_LINK_FILE`). The chosen model must take tools and the terminal tool must be on.

A simulator reaches the door through the Mac's own Tailscale. It has no camera, so the app shows a field for the link
in place of the scanner.

Create lists the models that are ready on the Mac. After an update of Amsi Lab a music or video runtime can ask for
**Repair** before it shows there: on the Mac (Providers and runtimes), or on the phone under **System**.

## Install on your iPhone or iPad

1. In Xcode, open **Settings → Accounts** and sign in with your Apple account. Type the password yourself.
2. Open `AmsiLabPhone.xcodeproj`, choose the target **AmsiLabPhone → Signing & Capabilities**, and choose your team.
3. On the iPhone: **Settings → Privacy & Security → Developer Mode**, on. The phone restarts.
4. Connect the iPhone with a cable, choose it as the destination and press **Run**.
5. Install Tailscale on the iPhone and sign in with the account your Mac uses.
6. On the Mac choose **Connect Phone…** and scan the code with the app.

The development profile determines when the app needs signing again.

### When another Mac holds the certificate

The Mac you build on needs no Apple account when another Mac of yours has one, with the iPhone or iPad paired in its
Xcode (Developer Mode on, connected once by cable).

1. `scripts/package_phone_app.sh user@that-mac` builds the app for a real device without a signature and puts it in
   `~/Library/Caches/amsi-lab-phone` on that Mac, with `sign.sh` (`scripts/phone_sign_install.sh`).
2. On the signing Mac open `~/Library/Caches/amsi-lab-phone/Install.command` in Terminal and approve any
   Keychain prompt there. Alternatively run `ssh -t user@that-mac '~/Library/Caches/amsi-lab-phone/sign.sh'`
   and unlock the login keychain at the prompt. The script signs and verifies the app and tries each paired
   device in the development profile. Keep the devices unlocked and on the same Wi-Fi or connect by cable.
3. To list eligible devices without installing, use `sign.sh --check`. To retry a signed build without
   unlocking Keychain again, use `ssh user@that-mac '~/Library/Caches/amsi-lab-phone/sign.sh --install-only'`.
   The script reports a failure if any eligible device was unreachable.

## Not in this version

* Local image generation on iPhone and tool execution by the small local chat model.
* Setting up extensions and MCP servers, and the Mac's own settings: those stay on the Mac. The Mac page restarts
  nothing and unloads nothing.
* Live translation that keeps listening: Translate goes a turn at a time.
* Work that goes on while the app is closed. A picture needs the app open, and so does the upload of a recording
  (the recording itself goes on with the screen off). Music, a film, a document, a team and a scheduled task go on
  at the Mac.
* Sending mail. A draft opens in your own Mail.
* Playing a recording that is on the Mac: the phone shows what the Mac wrote down, not the sound.
* Changing a scheduled task: its text, its schedule and its tools are set on the Mac. A task made on the phone has
  no tools.
* Making or changing a team, a team's plan and its result files, and pausing a run or trying a step again: the phone
  starts a run, follows it, answers it and stops it.
* For a document: adding a template, **Listen along** and **Finish document**.
* For a library: a web page, a linked folder, a new name, and taking one file out.
* Deleting or renaming on the Files page.
* Choosing a chat's tools, its access mode and its project from the phone: those are set on the Mac.
* In Create: a seed, guidance, more than one picture at a time, and a film's length and format. Those keep the
  model's own values.
* Tables over 20 columns or 200 rows and replies of 150 kB or more use inline formatting.
