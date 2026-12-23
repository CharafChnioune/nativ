# The iPhone app

Amsi Lab for iPhone and iPad is a remote for your own Macs: it talks to Amsi Lab on a Mac through the phone door,
over your Tailscale network. A few small models run on the device itself, for when that is faster or no Mac is near. The door and its security rules are in
[computer-use.md](../features/computer-use.md#the-phone-app).

| Page | What it does | Route on the Mac |
| --- | --- | --- |
| Chat | The Mac's own chats and projects. A turn runs on the Mac, with the Mac's tools; the phone reads along, shows each tool's step and answers what a tool asks. Photos and files go along, what a tool made comes back. | `/mac/chats…` (a turn with tools, a yes to a tool, rename and delete are signed), `/model`, `/hear`, `/speak` |
| Amsi | A task by text or voice, a photo with it, Amsi's screen or your own, the brake, Stop, the answer in Amsi's voice. | `/task`, `/say`, `/photo`, `/frame/…`, `/answer`, `/stop`, `/voice/…`, each signed by the phone |
| Create | A picture, music or a film from the models on the Mac. | `/api/v1/images/generations`, `/api/v1/music/…`, `/api/v1/video/…` |
| Settings | The Macs this device is paired with and the one in use, the Mac's models by kind (choose, or download another on the Mac), Disconnect. | `/app`, `/mac/models…` (a download is signed), `/unpair` |

The chats are the Mac's: the phone keeps none of them. After Amsi Lab restarts the phone still reads them and can
ask without tools; tools come back with a fresh code. On an iPad the pages stand in a sidebar.

## On the device itself

`Local.swift` runs four models on the iPhone or iPad with the Swift packages of Nativ's maker, `mlx-audio-swift`
(0.2.2) and `nativ-sdk-swift` (pinned to a commit: it has no release yet). You fetch each one in **Settings → Models**;
it is loaded once there, which proves it runs on that device.

| What | Model | On disk | In memory |
| --- | --- | --- | --- |
| Dictation, also Dutch | `FermionResearch/Phonon-2.5` | 0.5 GB | 0.8 GB |
| Dutch voice | `gradium/phonon-40m-nl`, copied from your own Mac | 0.1 GB | 0.5 GB |
| English voice | `mlx-community/Kokoro-82M-bf16` | 0.4 GB | 1.1 GB |
| Chat without the Mac, with photos | `hletrd/Qwen3.5-2B-Uncensored-MLX-4bit` | 1.7 GB | 2.3 GB |

The memory figures are from a Mac with the same packages. Before a model loads, the app asks iOS how much it may
still take (`os_proc_available_memory`): with too little, the other models make room first, and when that is not
enough the Mac does the work. A model that fails once is left to the Mac until the app starts again. Dictation and
read aloud use the device when the model is there and fall back to the Mac; read aloud picks the voice by the
text's language. A chat **on this device** is kept on the device and never reaches a Mac.

The Dutch voice is behind a licence on Hugging Face. The app does not fetch it there: it copies the files from the
Mac where you accepted the licence (`GET /mac/voice/phonon-40m-nl`), for your own use on your own device.

The models do not run in the simulator. `-AmsiSelfTest` as a launch argument runs every model once on a real
device and prints times and free memory:

```sh
xcrun devicectl device process launch --console --device <id> io.github.charafchnioune.amsilab -AmsiSelfTest
```

## Where the code is

| Part | Place |
| --- | --- |
| The app | `Sources/AmsiLabPhone` |
| The clients it shares with the Mac app | `Sources/NativServerKit`, without `MCPClient.swift` (it starts programs) |
| The bytes both sides must agree on | `Sources/NativServerKit/AmsiPhoneWire.swift`, tested in `AmsiPhoneTests` |
| The project | `AmsiLabPhone.yml`. Run `xcodegen generate --spec AmsiLabPhone.yml` after you add a file |
| The Dutch texts | `Sources/AmsiLabPhone/Localizable.xcstrings`, with `python3 scripts/localize.py --phone sync` after a build, then `missing` and `apply` |

## Build and test

```sh
xcodegen generate --spec AmsiLabPhone.yml   # also writes the scheme, which is not in the repository
xcodebuild -project AmsiLabPhone.xcodeproj -scheme AmsiLabPhone -destination 'platform=iOS Simulator,name=iPhone 17e' \
  -derivedDataPath build/PhoneDerivedData CODE_SIGNING_ALLOWED=NO build
```

The screen test walks through the whole app against a real Mac: pair, one turn in a new chat of the Mac (which it
deletes again, by a mark in its name), one task for Amsi, the Create page, the models, Disconnect. It needs a fresh
link, so it is skipped without one.

1. On the Mac, choose **Connect Phone…** in the Amsi Lab menu.
2. Put the link of that window in a file that only you can read. The link holds a code that works once, for two minutes.
3. Run:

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
**Repair** on the Mac (Providers and runtimes) before it shows on the phone.

## Put it on your iPhone

1. In Xcode, open **Settings → Accounts** and sign in with your Apple account. Type the password yourself.
2. Open `AmsiLabPhone.xcodeproj`, choose the target **AmsiLabPhone → Signing & Capabilities**, and choose your team.
3. On the iPhone: **Settings → Privacy & Security → Developer Mode**, on. The phone restarts.
4. Connect the iPhone with a cable, choose it as the destination and press **Run**.
5. Install Tailscale on the iPhone and sign in with the account your Mac uses.
6. On the Mac choose **Connect Phone…** and scan the code with the app.

With a free Apple account the app works for seven days and is then installed again. With a paid team it works for a year.

### When another Mac holds the certificate

The Mac you build on needs no Apple account when another Mac of yours has one, with the iPhone or iPad paired in its
Xcode (Developer Mode on, connected once by cable).

1. `scripts/package_phone_app.sh user@that-mac` builds the app for a real device without a signature and puts it in
   `~/Library/Caches/amsi-lab-phone` on that Mac, with `sign.sh` (`scripts/phone_sign_install.sh`).
2. Type `ssh -t user@that-mac '~/Library/Caches/amsi-lab-phone/sign.sh'` and give that Mac's password when it asks.
   A login over ssh cannot use the keychain without it. The script takes Xcode's development profile for every app
   name, signs, and installs on each paired device the profile holds, over Wi-Fi or a cable.

The devices must be unlocked and on that Mac's network. Run step 2 again for a device that was not reached.

## Not in this version

* Recordings and meetings, Translate, Knowledge, scheduled tasks, documents and teams.
* On the device itself: tools for the small chat model, pictures, and a transcript of a recording.
* Choosing a chat's tools, its access mode and its project from the phone: those are set on the Mac.
* A film from a picture, and the settings of a picture or a song beyond the prompt.
* Work that goes on while the app is closed. A picture needs the app open; music and video go on at the Mac.
* Code blocks and tables in an answer are shown as plain text.
