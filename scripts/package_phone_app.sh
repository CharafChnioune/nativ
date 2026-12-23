#!/bin/bash
# Builds the phone app for a real device, without a signature, and puts it with the signing script on the Mac that
# holds the Apple Development certificate. The owner signs and installs there: Docs/development/phone-app.md.
set -euo pipefail

target=${1:?"usage: scripts/package_phone_app.sh user@the-mac-that-signs"}
cd "$(dirname "$0")/.."

xcodegen generate --spec AmsiLabPhone.yml
xcodebuild -project AmsiLabPhone.xcodeproj -scheme AmsiLabPhone -configuration Release -sdk iphoneos \
  -destination 'generic/platform=iOS' -derivedDataPath build/PhoneDeviceDerivedData \
  -skipMacroValidation -skipPackagePluginValidation CODE_SIGNING_ALLOWED=NO build

products=build/PhoneDeviceDerivedData/Build/Products/Release-iphoneos
# Leave the previous signed copy usable until the whole new bundle has arrived and passed preflight.
stage=$(ssh "$target" 'cd "$HOME/Library/Caches" && mktemp -d amsi-lab-phone.build.XXXXXX')
[[ "$stage" =~ ^amsi-lab-phone\.build\.[a-zA-Z0-9]+$ ]]
folder="Library/Caches/$stage"
# Without this, tar adds "._" files that a signature refuses.
COPYFILE_DISABLE=1 tar -C "$products" -cf - "Amsi Lab.app" | ssh "$target" "tar -C $folder -xf -"
ssh "$target" "cat > $folder/sign.sh && chmod 700 $folder/sign.sh" < scripts/phone_sign_install.sh
ssh "$target" /bin/bash -s -- "$stage" <<'STAGE'
set -eu
cd "$HOME/Library/Caches"
name=amsi-lab-phone
"$1/sign.sh" --check
cat > "$1/Install.command" <<'INSTALL'
#!/bin/bash
set -eo pipefail
cd "$(dirname "$0")"
./sign.sh 2>&1 | tee install.log
INSTALL
chmod 700 "$1/Install.command"
if [ -d "$name" ]; then mv "$name" "$1.previous"; fi
if ! mv "$1" "$name"; then
    if [ -d "$1.previous" ]; then mv "$1.previous" "$name"; fi
    exit 1
fi
if [ -d "$1.previous" ]; then rm -rf "$1.previous"; fi
STAGE

echo "On $target, open ~/Library/Caches/amsi-lab-phone/Install.command in Terminal to sign and install."
echo "Or sign and install over SSH with an interactive keychain unlock"
echo "  ssh -t $target '~/Library/Caches/amsi-lab-phone/sign.sh'"
echo "To retry an already signed build"
echo "  ssh $target '~/Library/Caches/amsi-lab-phone/sign.sh --install-only'"
