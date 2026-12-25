# Fork maintenance and releases

This is `CharafChnioune/nativ`, based on `Neywa-Labs/nativ`. The product and scheme
remain `Nativ`; people see the display name `Amsi Lab` (`NATIV_DISPLAY_NAME` in
`Configuration/Fork.xcconfig`, installed locally as `/Applications/Amsi Lab.app`); its app
identity is `io.github.charafchnioune.nativ`. It is not an
official upstream distribution. The initial source baseline is
`5cb79ed65659414774745c1331cce08397d16055`; upstream stable `v0.4.5`
(`9b876ef199adec3018e352b3a7c51864e7c5bb8a`) is already an ancestor. Discovering
that release must do nothing, rather than replace the fork with the older tag.

The live read-only discovery completed successfully on 2026-11-08 at
12:49:14 UTC. `build/validation/upstream-live-final/report.json` records
`status: noop` for the exact fork base above and stable `v0.4.5` at the exact
upstream SHA above. No candidate, PR or release was created. This later success
supersedes the two earlier HTTP503 discovery attempts; it does not establish
that a live candidate publication or merge has been exercised.

## Amsi Lab 1.1.0

The official [Nativ 1.1.0 tag](https://github.com/Neywa-Labs/nativ/tree/cf31526ac4c88bd12b577eb0abe3a73b87af17e5)
is an ancestor of the integrated upstream commit `8d75c1b0`. The app and runtime trees at that tag
match those at v0.4.8. The [release notes](https://github.com/Neywa-Labs/nativ/releases/tag/v1.1.0)
describe a binary with features absent from those public sources. Compare again when new sources land.

```sh
git diff --stat 2ddea92fbfecaa9a69f2dd59349290c33fc79bb6 cf31526ac4c88bd12b577eb0abe3a73b87af17e5 -- Sources PythonDistribution Extensions
```

The version of this fork is independent. Amsi Lab already uses MLX-VLM 0.8.6. Keep the
[weighted placement and peer pairing](../features/cluster.md) until there is an upstream implementation
that supports Macs with very different memory capacities. Amsi Lab 1.1.0 adds
[live voice interaction](../features/computer-use.md#speaking) and optional conversational context
in the [signed app API](../features/app-api.md).

## Source synchronization

`fork-upstream-sync.yml` runs daily at 05:17 UTC (and on demand). It merges
`Neywa-Labs/nativ` main into the fork and only moves fork main when everything
below holds; otherwise main stays untouched and the run fails, so GitHub emails
the owner.

1. **Merge** uses fork main and a copy of upstream history that follows the
   [contribution policy](../../NO-ANTHROPIC.md). The sync preserves each tree,
   human credit, timestamp and parent order. Rewritten commits lose their
   signatures. `Configuration/UpstreamBaseline.json` records the original
   upstream SHA. The daily job checks that SHA against upstream and its
   corresponding commit against fork main. Both sync paths merge the cleaned
   history so old credits stay out of the fork.
2. **Stops on:** a merge conflict (the summary lists the files), a merge that
   would delete a file the fork added, or upstream workflow changes (GITHUB_TOKEN
   cannot push those; merge such an update by hand).
3. **Validation:** the candidate is pushed as `sync/upstream-<sha>-<run>-<attempt>` and runs the
   complete fork validation (`translation-ci.yml`: Python, Swift package and the
   full native app suite). Candidate code only ever runs with a read-only token.
4. **Promotion:** a plain push of the validated commit to main. GitHub refuses it
   when main moved in the meantime; the next daily run then starts fresh.

`upstream-sync.yml` and `scripts/sync_upstream.py` remain available manually for
reviewed release candidates (draft PR, protected `fork-sync` environment).

GitHub Actions must be enabled for the fork (Actions tab → enable workflows);
GitHub disables workflows on forks and schedules after long inactivity.

## Validation and token behavior

`translation-ci.yml` builds/tests the exact candidate commit, checks that it
contains the current main base, runs all Python tests, all TranslationKit SwiftPM
tests, the native app build and all configured XCTest classes. The aggregate gate
runs with `always()` and rejects missing, skipped, cancelled, failed or stale
jobs. Native test results must actually contain successful test cases in every
class of `REQUIRED` in `scripts/verify_translation_test_results.py`: Translate, music and
video generation, automatic speaker names and Knowledge. That set is the list; it is not
copied here. The speaker naming tests run against the real upstream voice matcher, so they
fail loudly when an upstream change breaks the assumptions in `MeetingSpeakerNaming.swift`.

The result bundle is retained. A green unrelated run or an empty test plan is
insufficient. Main changes require a new candidate and new validation. Repository
rules must require an up-to-date base and review; the workflow cannot prevent an
owner bypass if the repository permits one.

The preferred sync credential is a GitHub App installed only on this fork, with
Contents and Pull requests write permissions. Keep the private key in the
protected `fork-sync` environment. Imported workflow changes may additionally
need the App's Workflows permission; do not broaden the token to other repos.
`FORK_SYNC_APP_ID` and `FORK_SYNC_APP_PRIVATE_KEY` select this mode.

Without that App, the workflow uses `GITHUB_TOKEN` and explicitly reports the
approval step. As verified on 2026-11-08, pushes using `GITHUB_TOKEN` do not trigger
new push workflows. PR `opened`, `synchronize` and `reopened` events produce
approval-required runs; a person with write access must choose **Approve
workflows to run** in the PR. `workflow_dispatch`/`repository_dispatch` do start
runs. The sync job does not wait indefinitely for checks that cannot start and
does not invent a successful status. See [GitHub's token event documentation](https://docs.github.com/en/actions/concepts/security/github_token).

Inherited Pages deployment/statistics writes and upstream release publication
are owner-guarded. The fork does not publish the upstream website. The inherited
Dev Build is also upstream-only; the fork uses the complete validation workflow.
All Actions are pinned to resolved commit SHAs and validation checkouts do not
retain credentials. The contributor-reminder workflow is API-only and does not
execute PR code in its `pull_request_target` job.

## Isolated binary identity

`Configuration/Signing.xcconfig` includes `Fork.xcconfig`, then optional ignored
`Signing.local.xcconfig`. App/framework/extension identities share the fork
namespace. The real `@AppExtensionPoint.Bind` host literals and embedded
`EXExtensionPointIdentifier` use the same identity; `fork_release.py sources`
checks them. The macro needs a compile-time literal, so changing the namespace
requires an intentional coordinated source/configuration change.

Application Support (including Diagnostics), the speech-model cache
(`~/Library/Caches/io.github.charafchnioune.nativ/SpeechModels`), keychain services
(including GitHub OAuth), routine/launch locks and server defaults are separate.
Local builds without a team signature use the login keychain for optional API credentials
when the data protection keychain is unavailable. The test runner never uses that fallback.
Changing an unrelated setting must leave those credentials untouched, even if a read failed.
MLX pairing has no Keychain dependency. The app passes only approved device IDs to the
embedded gateway over the authenticated local control channel. The gateway owns the
[per-session keys](../features/cluster.md#pair-macs). Preserve the saved device list across updates.
Earlier builds wrote Diagnostics and the Parakeet cache under upstream's `Nativ`
paths; those are now namespaced, not migrated (diagnostics and a re-downloadable
cache). Since 2026-12-09 dictation no longer uses that Core AI Parakeet cache at all. The default local server port is 8181. No upstream data is migrated or deleted. Existing shared model caches remain model artifacts, not conversation
history; Translate settings stay in this fork's preferences.

### Local updates

The local signer marks this Mac's build for the source updater. Check for Updates
reads the owner's public fork main and displays the installed revision, integrated
source revision and latest upstream release separately. The app plist comes from
`Configuration/UpstreamBaseline.json` in both Debug and Release. Only exact tag
matches receive a tag. Do not edit the baseline to advertise a binary release.

An ancestry check and an untruncated local diff exclude website history, documentation,
tests, CI and a baseline-only bump. The app downloads no upstream binary. After
**Build and Test**, a temporary checkout of the chosen fork SHA runs
`scripts/build_local_update.sh` with Xcode, XcodeGen, CMake, Python and the local
certificate on this Mac. It exercises the packaged Python, SwiftPM and full native
suites before archiving and signing. A changed main requires another check.

**Restart and Install** uses the normal shutdown and then a separate helper.
Installation is limited to `/Applications/Amsi Lab.app`, the same bundle identity
and signing certificate, using an atomic same-volume swap. A failed launch
restores the previous app. The previous bundle and a private copy of settings,
chats, audio and media databases remain in
`~/Library/Application Support/io.github.charafchnioune.nativ.backups/`.
Model downloads are excluded. Data is never automatically overwritten during rollback.
Run regression suites on build products before signing. Subprocesses can otherwise
write Python bytecode into the signed framework.

### Published releases

Both Sparkle feeds for published builds are explicit configuration values:

- Stable: `https://github.com/CharafChnioune/nativ/releases/latest/download/appcast.xml`
- Preview: `https://github.com/CharafChnioune/nativ/releases/download/preview/appcast.xml`

The fork's public Sparkle key is configured in `Configuration/Fork.xcconfig` by
`scripts/sparkle_setup.py`; its private key stays in the macOS Keychain account
`io.github.charafchnioune.nativ`, service `https://sparkle-project.org`.
`SoftwareUpdater` does not start until the actual app identifier, both fork feeds
and a valid non-upstream public key match. The UI explains incomplete configuration.
Both `SURequireSignedFeed` and `SUVerifyUpdateBeforeExtraction` must also be true;
missing/disabled flags fail the app's configuration check and release validation.
The upstream key, feeds and archive
URLs are rejected. There is no inherited team/profile fallback. The upstream
provisioning file remains historical source material, but the signing script
requires an explicit owner profile for Developer ID signing.

Public fork versions start at `1.0.0`; positive numeric build numbers advance
independently, using the maximum of the UTC clock and all prior signed fork
builds. Upstream tag/SHA and fork source revision are separate Info.plist metadata.
Version suffixes outside the existing numeric/`rcN` grammar are not used.

### Local signing certificate

`scripts/sign_macos_local.py` signs with the certificate `Amsi Nativ Local Signing` when the
keychain `~/Library/Keychains/amsi-nativ-signing.keychain-db` exists, and ad-hoc otherwise.
The certificate, its keychain and the `amsi-nativ://` link scheme keep the app's former name
(Amsi Nativ, until 19 December 2026): renaming them would change the code identity or break links.
With the certificate every local build has the same designated requirement
(`identifier … and certificate leaf = H"…"`) for privacy grants and updater checks.
The login keychain can still associate an item with the specific code hash of a self-signed
build and require consent after the hash changes. Test the paired catalog after installing a
different signed build and again after a normal restart, without passing a pairing flag.
The self-signed certificate is for local development. Gatekeeper does not trust it and the
disk image stays unnotarized.

The keychain holds only that key, has an empty password and is not in the keychain search list,
so signing never asks for the owner's password. This gives away nothing new: any process of this
user can already sign with a key that `codesign` may use without asking. To create it on another Mac:

```sh
openssl req -x509 -newkey rsa:2048 -sha256 -days 3650 -nodes -config req.cnf -keyout key.pem -out cert.pem
openssl pkcs12 -export -inkey key.pem -in cert.pem -name "Amsi Nativ Local Signing" -out id.p12 -passout pass:x
K=~/Library/Keychains/amsi-nativ-signing.keychain-db
security create-keychain -p "" "$K" && security set-keychain-settings "$K" && security unlock-keychain -p "" "$K"
security import id.p12 -k "$K" -P x -T /usr/bin/codesign
security set-key-partition-list -S apple-tool:,apple: -s -k "" "$K"
rm key.pem id.p12
```

`req.cnf` sets the common name and, under `x509_extensions`, `basicConstraints = critical,CA:FALSE`,
`keyUsage = critical,digitalSignature` and `extendedKeyUsage = critical,codeSigning`. A new
certificate is a new identity, so macOS asks for the grants once more.

## Owner setup before publication

The local Sparkle Keychain setup is separate from distribution credentials.
No repository rules, protected environments or publication were created by this
implementation. The inspected fork had Issues disabled, no visible rulesets and
no published releases. Configure these concrete gates before enabling writes:

1. Protect `main`: require PR review, dismiss stale approvals, require the
   `Required validation gate` from `Live Translate validation`, require the branch
   to be up to date, and disallow force pushes/deletions and routine admin bypass.
   Permit merge commits; do not squash/rebase upstream sync PRs.
2. Create `fork-sync` and `fork-release` environments restricted to `main`, with
   required reviewers. Keep signing/sync secrets in those environments, never as
   unrestricted repository secrets available to arbitrary same-repository branches.
3. Optionally install the fork-only sync App and configure `FORK_SYNC_APP_ID`
   (variable) / `FORK_SYNC_APP_PRIVATE_KEY` (secret). Otherwise explicitly approve
   token-created PR validation runs.
4. The public Sparkle key is read from the reviewed `Fork.xcconfig`. Optional
   repository variable `FORK_SPARKLE_PUBLIC_KEY` must exactly match it when set;
   a stale/different override fails the release build. GitHub login is optional:
   either leave both `FORK_GITHUB_APP_CLIENT_ID` and `FORK_GITHUB_APP_SLUG` empty,
   or configure both for the owner's actual OAuth App with device flow. A partial
   OAuth configuration fails validation; an absent one does not disable updates.
5. Set `FORK_APPLE_TEAM_ID` and protected release secrets
   `FORK_DEVELOPER_ID_APPLICATION_P12_BASE64`,
   `FORK_DEVELOPER_ID_APPLICATION_P12_PASSWORD`,
   `FORK_PROVISIONING_PROFILE_BASE64`, `FORK_SPARKLE_PRIVATE_KEY`,
   `FORK_APPLE_API_KEY_P8_BASE64`, `FORK_APPLE_API_KEY_ID`, and
   `FORK_APPLE_API_ISSUER_ID`.
   The local audit found an Apple Development identity, not a Developer ID
   Application identity. The owner must supply a valid Developer ID Application
   certificate with its private key, a matching fork provisioning profile covering
   the actual entitlements/identities, and an App Store Connect notarization API
   key with its real key/issuer IDs. None is replaced by the development identity.
   The Sparkle private key exists locally in Keychain; it has not been exported or
   installed as a GitHub secret. CI must receive that same key via the protected
   environment before publication can run. Secret setup is still an owner gate.
6. After review/merge and exact-main validation, create an immutable numeric fork
   tag at that combined SHA. Dispatch **Publish fork macOS release** from `main`
   with the exact `commit` and `tag`; approve the protected environment.

`fork-release.yml` is the only fork publisher. Its unsigned build job has no
signing or write secrets. It explicitly embeds the public Sparkle override and
fork revision, then validates the actual app/embedded framework/extension/helper
contents. The signing job downloads that same run's artifact, revalidates
tag/main/check identities, and signs nested code without executing it. It then
packages, notarizes and publishes immutable assets. Preview refresh is explicitly
chained, since a `GITHUB_TOKEN` release event does not launch a second workflow.
Local appcast generation requires `NATIV_GITHUB_REPOSITORY=CharafChnioune/nativ`;
there is no upstream fallback.

`sparkle_feed.py` authenticates any feed already signed by `generate_appcast`,
then applies RC display metadata to a temporary copy, signs the final XML and
verifies it before replacing the staging output. A failed signature or signing
operation leaves the original file intact. The preview publisher verifies every
source release feed before parsing/merging, signs and verifies the composed XML,
and only then creates/uploads/promotes the rolling feed. No further XML rewriting
occurs after signing. The post-publication check verifies downloaded fork feed
signatures as well as byte equality. CI passes its protected Sparkle secret only
to the official tools over stdin; helper diagnostics never expose the key.

Publication re-derives the normal merge tree with `git merge-tree --write-tree`
(Git 2.38 or later), allowing only the exact deterministic integration metadata
in addition. A bundle with correct parents but injected content is rejected.
Candidate branch creation uses an empty expected-ref lease; even a fast-forward
is refused if the branch appeared after discovery. Stable release tag identities
are retained and rechecked regardless of their naming prefix.

Before extracting a release ZIP, the publisher rejects traversal paths, special
file types, external symlinks and symlink cycles; internal versioned-framework
links are supported. It requires both Audio and Translate extension runtimes.
Source validation also requires each first-party manifest ID, host extension point,
runtime bundle identifier and runtime context guard to use the same fork identity.
The signing workflow prepares Sparkle's official 2.9.4 binary archive in a
separate step before signing credentials enter the environment, verifying SHA256
`cb6fdbdc8884f15d62a616e79face92b08322410fd2d425edc6596ccbf4ba3b0`
from the [official package manifest](https://github.com/sparkle-project/Sparkle/blob/2.9.4/Package.swift).
The privileged publisher never evaluates Swift package manifests or builds code.

The native-test gate requires every class in `REQUIRED` and every case in
`REQUIRED_CASES` of `scripts/verify_translation_test_results.py`. Only the case in
`OPTIONAL_QUALIFICATION` (inference with a real model) may be skipped. It is printed as
**unrun qualification** and cannot stand in for deterministic coverage. Missing or
skipped required cases fail even when their class has another passing test.

Without these resources only local development builds are deliverable. Signed
notarization, real feed publication and an actual older-fork→newer-fork Sparkle
installation preserving Translate settings remain open acceptance gates. Unit
tests of identity rejection do not constitute that installation test.

## Local verification

Eenmalige lokale Sparkle-configuratie, vanaf de repositoryroot:

```sh
python3 scripts/sparkle_setup.py --prepare-tools --initialize
python3 scripts/sparkle_setup.py
python3 scripts/verify_sparkle_channel.py --output build/validation/sparkle-local-20261108
```

Het eerste commando downloadt alleen indien nodig de officiële Sparkle 2.9.4
tools. Het controleert de gepinde archiefhash én de daadwerkelijk uitgevoerde
binarybytes voordat het de Keychain benadert. Alleen de unieke fork-account kan
worden aangemaakt, alleen met `--initialize`, en uitsluitend wanneer zowel de
Keychain-account als de openbare configuratie leeg zijn. Het schrijft uitsluitend
de openbare sleutel naar `Fork.xcconfig`; de rest van het bestand blijft behouden.
Herhalen met dezelfde sleutel verandert niets. Een mismatch, vergrendelde
Keychain of al vastgelegde sleutel zonder bijbehorende private key blokkeert
de operatie. Er is geen export, import of automatische sleutelrotatie. Op een
andere Mac moet de eigenaar toegang tot de bestaande sleutel herstellen; een
nieuwe sleutel zou eerder uitgebrachte installaties hun vertrouwde updateketen
ontnemen.

De proef gebruikt dezelfde Keychain-account, ondertekent een klein testarchief
en een XML-feed met de echte `sign_update` tool, downloadt beide uitsluitend via
`127.0.0.1`, en verifieert de ontvangen bytes. Daarna moeten gewijzigde versies
van zowel archief als feed op een ongeldige signature worden afgewezen. Een nieuwe
outputmap bewaart de originele ondertekende artifacts en een `report.json`, zonder
private key. Dit is bewijs van ondertekening, transport en integriteit; het
testarchief is geen installeerbare app. Het vervangt geen oud-naar-nieuw
Sparkle-installatietest of notarized release. De productie-app behoudt uitsluitend
de eigen HTTPS GitHub-feed/archief-URL's; localhost wordt daar niet toegestaan.

Sparkle-documentatie:
[sleutelbeheer](https://sparkle-project.org/documentation/),
[appcast- en archiefondertekening](https://sparkle-project.org/documentation/publishing/).
De productie-app vereist nu ook de feedsignature: `SURequireSignedFeed=true`,
samen met het door Sparkle vereiste `SUVerifyUpdateBeforeExtraction=true`.
De proef controleert aanvullend de echte RC-postprocessor en de samengestelde
preview-feed, inclusief afwijzing na sabotage van beide. Zie
[Sparkle-configuratie](https://sparkle-project.org/documentation/customization/).

Op 8 november 2026 is de eigen Keychain-sleutel werkelijk aangemaakt en de
openbare sleutel vastgelegd:
`YAX1zGfcsvfAec12FrJ0y+q0tsiqe6F65Y2Fvs36AR8=`.
De eerste vijfchecks-proef staat lokaal onder
`build/validation/sparkle-local-20261108c/`. De uitgebreide proef slaagde met alle
acht checks onder `build/validation/sparkle-publisher-20261108/`:
archiefsignature, feedsignature, loopbackdownload, weigering gewijzigd archief,
weigering gewijzigde feed, ondertekende RC-postprocessing, ondertekende preview
en weigering van gewijzigde publisher-/preview-feed. Het
[vastgelegde meetrapport](sparkle-signature-evidence.json) bevat tijdstip, toolpin,
openbare sleutel en artifacthashes. Er is geen private key geëxporteerd en geen
release gepubliceerd. Een echte oude-naar-nieuwe appinstallatie, notarization en
publiek bereikbare updatefeeds zijn hiermee niet aangetoond.

```sh
python3 -m unittest discover -s scripts/tests -v
python3 scripts/fork_release.py sources
actionlint
shellcheck scripts/publish_fork_release.sh scripts/generate_macos_appcast.sh scripts/sign_macos_release.sh
python3 scripts/sync_upstream.py discover --output build/upstream-review
```

Discovery is read-only remotely. Do not invoke `publish` or the release publisher
as a test against production. Git fixtures cover conflicts, no-op mutation
protection, changed bases, existing human edits, moved tags and pre-push workflow
blocking. Release fixtures cover exact validated commits, skipped checks, numeric
ordering and rejection of upstream update identities.

## Executed development validation

The final Make/Xcode build succeeded with app source revision
`e1cf3640ef066cf3bd7e1f149701c6294bf5a0f9`. The complete native suite ran
1,802 logical cases: 1,794 passed, eight explicit optional model/integration
checks skipped, zero failures. The 1,799 passed invocations include dynamic
parameter variants and are not a separate total. All eleven required classes
passed the result-bundle verifier. SwiftPM's 53 tests overlap the native framework
target. Local Python: 123 discovered, 122 passed, one explicit optional check skipped.
See [machine-readable evidence](validation-results.json) for counts and skipped names.

The original Desktop checkout encountered a TCC test-startup prompt and absolute
debug-library paths that stalled app launch. The source snapshot and DerivedData
under `~/Library/Developer/NativLiveTranslationValidation/20261108-1352` resolved
those obstacles without changing macOS privacy settings. Only owned runners were
stopped. The native run exposed baseline CoreAI reflection, PDF assertion and
WebKit recovery problems; those were reproduced, corrected and passed in the
full suite. The [audit and reviews](live-translation-acceptance.md) retain the evidence.
One trailing blank line was removed after that suite's compilation; the exact final
Whisper source was rebuilt and its two deterministic tests passed again, with the
optional artifact test explicitly skipped. All 649 final compiled inputs match
the canonical repository.

The final owned preview passed Apple Development deep/strict signature verification
and visibly opened outside Desktop. [Bundle evidence](development-bundle-evidence.json)
checks the actual app, three framework identities, both extension bindings and
bundled arm64 helper. [UI observations](live-translation-ui.md) include accessible
extension labels and shared idle language direction across two windows. The initial
ad-hoc attempt was not a successful UI launch; use the verified
[local build/signing route](../features/live-translation.md).

The review is [draft PR #1](https://github.com/CharafChnioune/nativ/pull/1), branch
`codex/live-translation`. GitHub checks validate each exact review HEAD; consult the
PR for current run links. Git commits are unsigned, so no GitHub Verified status is
claimed. Evidence/documentation commits after the app revision do not change its
production code. Main, upstream and releases were not modified.

This is a development PR. Active audio concurrency, physical devices, overlay/notch,
VoiceOver, sleep/lock, human voice/meaning acceptance and actual 128 GB hardware
remain qualification gates. The first endurance run was guard-aborted; a second
cohort was not started because its independent baseline remained under warning
pressure. See [measurements](technical-performance.md). Apple Development signing
is not Developer ID signing, notarization, publication or a working Sparkle update.
The owner/distribution setup above remains required.


Native CI-artifacts gebruiken de bron-SHA én `github.run_attempt` in hun naam. Daardoor blijven uitkomsten van herhaalde runs ondubbelzinnig aan hun poging gekoppeld. Er wordt geen `overwrite` gebruikt: een eerdere mislukte poging blijft bewijs. Dit is een verbetering van bewijstoewijzing, geen claim dat GitHub dubbele artifactnamen bij reruns altijd afwijst.

## Interface language

The fork ships a Dutch interface next to English; macOS picks the one matching the
system language. All translations live in the fork-owned String Catalog
`Sources/Nativ/Resources/Localizable.xcstrings` (permission prompts in
`InfoPlist.xcstrings`). The English source text is the key.

The Swift compiler lists every string of the app target that it can see as localizable
(`SWIFT_EMIT_LOC_STRINGS`): a literal given straight to a SwiftUI view or modifier, a
`LocalizedStringKey` parameter, or `String(localized:)`. Text that travels as a plain
`String` is never looked up and stays English, so the fork edits upstream sources where
that happens. Three rules, by how a text reaches the screen:

| The text | What to do |
|---|---|
| goes through a building block that only shows it, and every caller passes a literal | Type the parameter `LocalizedStringKey`. Never keep a `String` overload next to it: the compiler picks that one and the text stays English. |
| is needed as a `String` (AppKit menus, alerts and panels, a computed property, a fallback after `??`, a sentence with values) | Keep `String` and wrap each literal in `String(localized:)`. Write a sentence as one interpolated literal, not as parts joined with `+`. |
| is data with other readers (an enum raw value, a manifest title, a server status, a label the issue report also prints) | Leave the source English. Show it as `text.uiLocalized` (`Utilities/Formatting.swift`) and give the catalog a manual key with `scripts/localize.py add`. |

English on purpose: everything sent to the language model (prompts, tool names,
descriptions, results and errors, skill instructions), log lines, exported files, the
issue report, product and model names.

Mistakes that give no error:

- An interpolated `Int` is printed with grouping separators. Ports, years and ids go in
  as `\(String(n))`.
- `LocalizedStringKey` renders Markdown. A literal with `*`, `_` or backticks changes its
  look when its parameter is retyped.
- Wrap a text where it is shown, not where it is made, when the same text is also
  compared, stored, exported or sent to the model.
- The same English text is the same key everywhere, with one translation.
- `uiLocalized` translates every text that equals a key, also one a person typed. For the
  name of a speaker or the title of a chat or tab, compare with the stored default and
  translate only that (`AudioDiarization.displaySpeakerName`, the sidebar's "New chat").
- A default that is stored (the title of a new recording, a list, a recovered chat) is
  written in the interface language of that moment and does not follow a later switch.
- The test bundle has no catalog. `String(localized:)` and `uiLocalized` return English
  there, so the tests keep asserting English text.

After an upstream merge that adds or rewords interface text:

```sh
make xcode-build                              # the compiler writes .stringsdata
make localize                                 # merge new keys into the catalog
python3 scripts/localize.py missing > /tmp/missing.json   # translate the values
python3 scripts/localize.py apply /tmp/missing.json       # rejects changed format arguments
python3 scripts/localize.py stats
```

`make localize` marks a key the code stopped using as `stale`; `stats` and `missing` skip
it. Delete it from the catalog once no source text equals it.

`scripts/tests/test_localize.py` fails while a key is untranslated. It cannot see new
upstream text that travels as a `String`: that stays English until someone reads the page.

### Names for VoiceOver

An icon-only `Button` carries `.help("X").accessibilityLabel("X")`. An icon-only `Menu`
carries its name on the icon inside its `label:` closure
(`Image(systemName: "ellipsis").accessibilityLabel("Actions")`): a label on the `Menu`
itself is lost as soon as an alert or sheet has opened, and the menu then reads as the name
of its symbol.

A name must never land on a `Text`. The app turns on text selection everywhere, and a
view-level `.accessibilityLabel` on a selectable text makes SwiftUI recurse until the stack
overflows, as soon as VoiceOver or another accessibility client reads a text that appeared
after its first read (any page you navigate to). The name lands on a text when it is set:

- on the text after a view modifier (`Text(x).fixedSize().accessibilityLabel(…)`);
- on a `Label` or a `LabeledContent`;
- on a stack, a group or a view of your own with a loose text inside, such as the content
  of a settings row: the name is copied to every element in it;
- on any view, also a button or a shape, that shows a text in an `overlay` or `background`
  earlier in the same chain. A bubble that appears on hover counts: that crashed the
  Dashboard whenever the pointer rested on a heatmap cell.

A name on a control is harmless for the text the control itself shows (the label of a
`Button`, the title of a `Toggle` or `Picker`), because the control is the element. Make the
view one element first (`.accessibilityElement(children: .ignore)`) or replace it
(`.accessibilityRepresentation`); a text with `.accessibilityHidden(true)` is out of reach
too. `.accessibilityValue`, `.accessibilityHint` and `.help` do not have this problem.
`scripts/tests/test_accessibility_labels.py` fails on these forms as far as one file shows
them: a text inside a view of your own it cannot see. A decorative image is
`Image(decorative:)`; otherwise it is read by the name of its asset.

## Translate speech helper

Translate runs its speech model on MLX through the fork's own helper,
`PythonDistribution/Overlay/nativ_speech_helper.py` (packaged by `build_mlx_vlm_server.py`, checked by
`fork_release.py`); the bundled model is listed in `Sources/Nativ/Resources/TranslationSpeechModel.json`.
There is no GGUF model and no llama.cpp in the app (owner decision, 8 December 2026).

- Protocol tests without a model: run `scripts/tests/test_speech_helper.py` with the built runtime's Python
  (`…/mlx-vlm-server/python/bin/python3 -I -B -m unittest discover -s scripts/tests -p test_speech_helper.py`);
  the system Python skips them.
- Speech check: the helper loads Silero VAD (`mlx-audio`) from `PythonDistribution/Overlay/nativ_speech_vad/`.
  That folder is an overlay package, so the runtime build copies it and `fork_release.py` checks it like
  `nativ_music`. Its README names the Hub revision and the digests. `SpeechCheckTests` in the same test file
  runs the bundled model on a quiet `say` word, on 64 ms of that word, on noise and on clicks.
- After a change to the overlay, a Debug test build with `NATIV_SKIP_PYTHON_RESOURCE_BUILD=YES` stops with
  "Cached Python runtime is missing or stale". Build once without that setting.
- Real model through the app's own controller: `TEST_RUNNER_NATIV_LFM_TEST_ROOT=<folder>` with `model/` (the
  downloaded MLX model folder) and `probe.wav` (16 kHz mono PCM16) runs
  `TranslationRuntimeTests.testExplicitLocalRuntimeIntegration` and prints the time to the first audio.
- A newer `mlx-vlm` can change the voices: measure both routes again before raising its pin
  (see [Live Translate](../features/live-translation.md#routes)).
- The helper sends speech at the tempo it is heard, half a second ahead (`LEAD`). The model makes speech about
  six times faster than real time, and the app keeps at most two seconds of speech in transit
  (`TranslationAudioTransportBudget`). Sent at full speed, a turn failed with "audio transport exceeded two
  seconds" as soon as the app did not read for a third of a second: one of two turns in the installed app on
  8 December 2026. At this tempo the app may pause for more than a second.
  `test_speech_is_sent_at_the_tempo_it_is_heard` holds it.
- Real audio devices: `TranslationAudioTests.testRealRouteMonitorStaysQuietWhileTheOutputDeviceStaysTheSame` and
  `testRealPlaybackPlaysAChunkToItsEndOnTheOutputDevice` use the Mac's own output device (the chunk is silence)
  and are skipped on a Mac without one. Run them with the lid open. While the Mac sleeps with the lid closed,
  the output device plays nothing and `AVAudioPlayerNode.play()` raises "player did not see an IO cycle". Swift
  cannot catch that Objective-C exception, so the test process aborts. That happened in two full runs on
  9 December 2026. The app pauses Translate before the Mac sleeps, so it never plays at that moment.
  The other audio tests use stand-ins for the devices. Those hid three
  faults until 8 December 2026: a session with speech stopped at its start, the app would have stopped at the
  first spoken sentence, and a 12 second sentence paused the session. After a change to the capture or
  playback code, press Start on the Translate page of the installed app and say one sentence.

## Owner rules for agents

`AGENTS.md` at the repository root holds the owner's rules for anyone who changes the fork: local
models run on MLX only, on the MLX libraries of Nativ's founder (`mlx-vlm`, `mlx-audio`,
`mlx-video`), with a table of the exceptions. `CLAUDE.md` imports it. Upstream's `.gitignore`
ignores `AGENTS.md`; the fork tracks it anyway (added once with `git add -f`), so the ignore
line can stay as upstream has it.

## Mistral 5 Nano on MLX

mlx-vlm holds the Mistral 5 loader since 0.8.6 ([Prince Canuma's PR
#3013](https://github.com/Neywa-Labs/mlx-vlm/pull/3013)). Until 23 December 2026 the fork
spliced that pull request into 0.8.5 from a pinned archive; that overlay is gone. No Nano
model was on the owner's Mac that day, so the check below was not repeated on 0.8.6: run it
after the next Nano download.

Discover recognizes two Nano layouts. Both use four-bit MXFP4 routed experts and Tekken.

| Repository | Other precision | Weight shards |
| --- | --- | --- |
| `mistralai/NemoChonk-Nano-95B-A7B-Preview` | Native FP8 scaling | 4 consolidated |
| `OpenUncensored/NemoChonk-Nano-95B-A7B-Uncensored` | Native FP8 scaling | 4 consolidated |
| `Duckets/NemoChonk-Nano-95B-A7B-MLX-MXFP4` | BF16 | 14 MLX |

All three entries support text, vision and tool calling. For OpenUncensored
the four shards already contain the published changes. Discover excludes the
standalone `abliteration_edit.safetensors` from the download and size calculation.

Use the local 4-bit filter. The `mistral_large5` and `nemochonk` conversions use
different loaders. Neither Nano layout has a multi-Mac partition plan. Check the
live memory estimate before loading, even if the files fit on disk.

Admission counts all 95B parameters at their stored precision. For these two shard
inventories the 28 routed layers use 47,915,728,896 bytes of packed weights and
scales. The kernels gather from those buffers directly. The workspace estimate
reserves the full 4 GiB allocator cache plus 25% of the remaining weights for staging.
The KV cache, per-request allowance and macOS reserve are separate. A changed
inventory falls back to the full generic estimate until requalified.

After downloading a model, run this test with the matching repository ID and the
app's interpreter. It runs offline, uses normal memory admission, checks the model
list, tests regular and streamed text, a blue test image and a streamed tool
call with a fresh result, then unloads the model.
Set `HF_HUB_CACHE` if the app uses a custom cache.

```sh
python="/Applications/Amsi Lab.app/Contents/Frameworks/NativServerKit.framework/Resources/mlx-vlm-server/python/bin/python3"
"$python" -I -B scripts/verify_nemochonk.py mistralai/NemoChonk-Nano-95B-A7B-Preview
```

## DeepSeek V4.1 from an expert-offload folder

DeepSeek V4.1 Flash is 410 GB at four bits, more than a 128 GB Mac holds. `mlx_vlm.moe_offload` keeps its
routed experts on disk behind a cache and reads the rows of the two Engram tables from their file. mlx-vlm
0.8.6 can load such a folder (one with `offload_index.json`) but not yet run this model from it. The fork
adds what is missing, in `PythonDistribution/Overlay`:

| Gap in mlx-vlm 0.8.6 | Fork addition | Test |
| --- | --- | --- |
| The offloaded expert layer takes `(x, indices)`; V4.1 also passes the route weights | `install_offloaded_route_weights` in `nativ_server.py` | `scripts/tests/test_offloaded_route_weights.py` |
| The tool parser knows V4's `<｜DSML｜tool_calls>`, V4.1 writes `<｜DSML｜ calls>` | `install_deepseek_v41_tool_parser` in `nativ_server.py` | `scripts/tests/test_deepseek_v41_tool_calls.py` |
| The automatic expert cache size counts the Engram tables as resident and comes out at 0, which means no limit | `model_memory.py` sets `EXPERT_CACHE_GB` before the load | `scripts/tests/test_memory_policy.py` |

Take each addition out when a release of mlx-vlm does the same; its test then fails or is skipped.

Admission counts the resident tensors without the Engram tables, plus the expert cache: the size of all
experts, at most half of the Mac's memory (`expert_offload` in `nativ_generation/memory.py`). When other apps leave
too little, the cache shrinks, by half at most, until a request has 8 GiB beside it (`fit_expert_cache`). On 128 GB
that is 11 GB resident and a 64 GiB cache. What the cache holds counts as used memory from the next
request on. The app shows no "does not fit" label for such a folder, because the folder size says nothing.

The model's own chat template accepts `thinking_mode` "chat" or "thinking" only, and mlx-vlm sends
"enabled" or "disabled". A folder made for the app maps these two in its `chat_template.jinja`.

## Chat prompt cache

Upstream sends the chat's id as prompt-cache tenant (`X-APC-Tenant`). The server then keeps the
cache of every chat apart, and a new chat prefills the whole system prompt and tool list again:
about 7,200 tokens, 35 seconds before the first word with a 27B 8-bit model. The fork changes
three lines; keep them on a merge conflict:

- `ChatViewModel.swift`: the tenant is the constant `"chat"` for every chat.
- `NativSettings.launchEnvironment`: `APC_CHECKPOINT_ENTRIES=3`. With the library's default of 2
  a hybrid model (its cache cannot be cut back to a shorter prefix) keeps two checkpoints per
  request: the end of the saved conversation and the end of the prompt. The third one lands on
  the point where the prompt leaves an earlier one, which for a new chat is the end of the
  system prompt (`checkpoint_lengths` in `mlx_vlm/apc_coordinator.py`).
- `ChatCompactionState`: format version 3. A compaction capsule is sealed for its tenant; a
  version 2 capsule belongs to a chat's own tenant and is rebuilt once from the transcript.

How to check: send the first message of three new chats and read `ttft_ms` of the newest rows in
`request_events` (`Analytics.sqlite3`). The first one after a change of the system prompt, the
tool list or the model pays the full prefill; the next ones start within a second or two.
`GET /v1/settings` shows `apc_checkpoint_entries`, and the snapshot files under
`~/.cache/mlx-vlm/apc/<model>` carry `extra_hash` (the tenant) and the token count in their
safetensors header.

## Media generation additions

The fork adds profiles to upstream's music and video catalogs. On a merge conflict in these
files keep both sides; the fork's lines only add entries.

- Music: `nativ_music/catalog.py` and `workers.py`. They add Stable Audio 3 Medium and a
  300-second MiniMax ceiling. Local music is MLX only (owner decision): ACE-Step through
  acestep.cpp with GGUF weights was added on 7 December 2026 and removed a day later, with its
  CMake step in `MusicRuntimes/manage.py`.
- Stable Audio 3 runs on mlx-audio 0.6.10 since 8 December 2026 (before: Stability AI's own MLX
  code): `run_stable` in `workers.py`, manifests `stable-audio-3-small-mlx-audio-0.6.10.json`
  and `stable-audio-3-medium-mlx-audio-0.6.10.json`, `locks/stable-audio.in` and its compiled
  lock. The worker refuses another mlx-audio version than the one in the lock; move both
  together.
- MiniMax-Music3 stays on mlx-audio 0.6.4 in its own hashed lock (`locks/minimax.in` and
  `locks/minimax-macos-arm64.txt`, since 9 December 2026). Before, it copied the app's main
  runtime, which moved to mlx-audio 0.6.10. Every music runtime now installs only its own lock
  (`MusicRuntimes/manage.py`).
- The generation library keeps the time an asset went to Trash in the `trashed` column and deletes
  the asset and its poster 30 days later, when the server starts (`AssetStore.purge_trash`).
  The API still reports `trashed` as true or false.
- ACE Music V1 Flash (20 December 2026): provider `ace_music_mlx`, `run_ace_music` in `workers.py`,
  manifest `ace-music-v1-flash-mlx-audio-0.6.12.json`, `locks/ace-music.in` and its compiled lock.
  It runs on the released mlx-audio 0.6.12 with the publisher's own checkpoint (`lm/`, `dit/`,
  `decoder/`); the worker adds nothing to the library but a check of the file it wrote. The
  licence asks for the text "ACE Music" with acemusic.ai where music is made: the profile's
  `attribution` shows it. The worker refuses another mlx-audio version than the one in the lock.
- ACE-Step 1.5 XL Turbo on MLX: provider `acestep_mlx`, `run_ace_mlx` in `workers.py`, manifest
  `acestep-xl-turbo-mlx-1e8264a.json`, `locks/acestep-mlx.in` and its compiled lock. The model
  code is a pinned source archive of mlx-audio's `pc/add-ace` branch; the runtime installs no
  mlx-audio package. When the `.in` changes, compile the lock with the command in its header
  and put the new SHA-256 in the manifest (a test compares them). When mlx-audio releases
  ACE-Step, pin that release instead and check which of the worker's additions it still needs:
  the XL encoder sizes, the voice-colour token, decoding in windows, the peak at -1 dBFS.
  - The pinned code calls ACE-Step's planner model in a format the model was not trained on and
    cannot hold a length (a 180-second request gave 130 seconds), so the worker does not use
    it. XL sings supplied lyrics without a planner; the smaller Turbo model does not (word
    error rate 0.24–0.91), which is why only XL has a profile.
- Video: `nativ_video/catalog.py`, `workers.py` and `providers/__init__.py`, and
  `VideoRuntimes/manage.py` (a manifest can name the packages to copy from its source
  archive). They add LTX-2.5 on ltx-2-mlx and LTX-2.3 with the heretic Gemma 3 encoder.
  Manifests: `ltx-2.5-distilled-local.json`, `ltx-2.3-distilled-heretic-local.json`,
  `locks/ltx-2-mlx.in` and `locks/ltx-2-mlx-macos-arm64.txt` (regenerate the lock with the
  `uv pip compile` command in its header when the ltx-2-mlx pin moves).
