#!/bin/sh
# Builds the phone app for a real device, without a signature, and puts it with the signing script on the Mac that
# holds the Apple Development certificate. The owner signs and installs there: Docs/development/phone-app.md.
set -eu

target=${1:?"usage: scripts/package_phone_app.sh user@the-mac-that-signs"}
cd "$(dirname "$0")/.."

xcodegen generate --spec AmsiLabPhone.yml
xcodebuild -project AmsiLabPhone.xcodeproj -scheme AmsiLabPhone -configuration Release -sdk iphoneos \
  -destination 'generic/platform=iOS' -derivedDataPath build/PhoneDeviceDerivedData CODE_SIGNING_ALLOWED=NO build

products=build/PhoneDeviceDerivedData/Build/Products/Release-iphoneos
folder='"$HOME/Library/Caches/amsi-lab-phone"'
ssh "$target" "rm -rf $folder && mkdir -m 700 -p $folder"
# Without this, tar adds "._" files that a signature refuses.
COPYFILE_DISABLE=1 tar -C "$products" -cf - "Amsi Lab.app" | ssh "$target" "tar -C $folder -xf -"
ssh "$target" "cat > $folder/sign.sh && chmod 700 $folder/sign.sh" < scripts/phone_sign_install.sh

echo "The app is on $target. Now type, and give that Mac's password when it asks:"
echo "  ssh -t $target '~/Library/Caches/amsi-lab-phone/sign.sh'"
