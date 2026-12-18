#!/bin/bash
# Private, unnotarized image for Macs using this fork's local signing certificate.
set -euo pipefail
umask 077
fail() { echo "error: $*" >&2; exit 1; }
[[ $# == 3 ]] || fail "usage: $0 SIGNED_APP FULL_REVISION OUTPUT.dmg"
app=$1
revision=$2
output=$3
name=$(basename "$output")
scripts=$(cd "$(dirname "$0")" && pwd -P)
[[ -d "$app" && ! -L "$app" ]] || fail "expected an app bundle"
[[ "$revision" =~ ^[0-9a-f]{40}$ ]] || fail "expected a full source revision"
[[ "$name" == ?*.dmg && "$name" != -* ]] || fail "expected a .dmg filename"
for path in "$output" "$output.sha256"; do
    [[ ! -e "$path" && ! -L "$path" ]] || fail "output exists: $path"
done

# Use the local updater's revision, bundle, deep signature and certificate checks.
verify_app() {
    python3 -IB - "$scripts" "$1" "$revision" <<'PY'
import plistlib, sys
from pathlib import Path
sys.path.insert(0, sys.argv[1])
from local_update import APP, verify_pair
installed = plistlib.loads((APP / "Contents/Info.plist").read_bytes())
verify_pair(Path(sys.argv[2]), installed["NativForkRevision"], sys.argv[3])
PY
}
verify_app "$app"

mkdir -p "$(dirname "$output")"
temporary=$(mktemp -d "$(dirname "$output")/.amsi-local.XXXXXX")
mount="$temporary/mount"
image="$temporary/$name"
attached=false
cleanup() {
    if $attached; then hdiutil detach -quiet "$mount" || return; fi
    rm -rf "$temporary"
}
trap cleanup EXIT
mkdir "$temporary/contents" "$mount"
ditto "$app" "$temporary/contents/Amsi Nativ.app"
ln -s /Applications "$temporary/contents/Applications"
hdiutil create -quiet -fs HFS+ -format UDZO -volname 'Amsi Nativ' -srcfolder "$temporary/contents" "$image"

python3 -IB - "$scripts" "$app" "$revision" "$image" <<'PY'
import subprocess, sys
from pathlib import Path
sys.path.insert(0, sys.argv[1])
from local_update import verified
from sign_macos_local import identity
leaf = verified(Path(sys.argv[2]), sys.argv[3])
signer = identity()
if signer == ["--sign", "-"]:
    raise SystemExit("Local signing identity unavailable")
subprocess.run(["/usr/bin/codesign", *signer, "--timestamp=none", sys.argv[4]], check=True)
subprocess.run(["/usr/bin/codesign", "--verify", "--strict", f'-R=certificate leaf = H"{leaf}"', sys.argv[4]], check=True)
PY

hdiutil verify -quiet "$image"
hdiutil attach -quiet -readonly -nobrowse -mountpoint "$mount" "$image"
attached=true
[[ "$(readlink "$mount/Applications")" == /Applications ]] || fail "missing Applications shortcut"
verify_app "$mount/Amsi Nativ.app"
hdiutil detach -quiet "$mount"
attached=false

(cd "$temporary" && shasum -a 256 "$name" > "$name.sha256" && shasum -a 256 -c "$name.sha256")
mv "$image" "$output"
mv "$image.sha256" "$output.sha256"
echo "Verified local DMG (not notarized): $output"
