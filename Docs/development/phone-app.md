# The iPhone app

Amsi Lab for iPhone is a remote for your own Mac. It runs no model. It talks to Amsi Lab on the Mac through the
phone door, over your Tailscale network. The door and its security rules are in
[computer-use.md](../features/computer-use.md#the-phone-app).

| Page | What it does | Route on the Mac |
| --- | --- | --- |
| Chat | Conversations with the Mac's chosen model, as a stream. A photo, speech in, read aloud. The model menu is the Mac's menu. | `/chat/v1/chat/completions`, `/model`, `/hear`, `/speak` |
| Amsi | A task by text or voice, a photo with it, Amsi's screen or your own, the brake, Stop, the answer in Amsi's voice. | `/task`, `/say`, `/photo`, `/frame/…`, `/answer`, `/stop`, `/voice/…`, each signed by the phone |
| Create | A picture, music or a film from the models on the Mac. | `/api/v1/images/generations`, `/api/v1/music/…`, `/api/v1/video/…` |
| Settings | The Mac, the chat model, Disconnect. | `/app`, `/unpair` |

The chats are kept on the phone, one file per chat. They are not the Mac's chats.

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

The screen test walks through the whole app against a real Mac: pair, one chat turn, one task for Amsi, the Create
page, Disconnect. It needs a fresh link, so it is skipped without one.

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

* The Mac's own chats, projects and documents. The phone has its own chats.
* Tools in a chat, recordings and meetings, Translate, Knowledge, scheduled tasks, model downloads.
* A film from a picture, and the settings of a picture or a song beyond the prompt.
* Work that goes on while the app is closed. A picture needs the app open; music and video go on at the Mac.
* Code blocks and tables in an answer are shown as plain text.
