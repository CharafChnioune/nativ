#!/bin/sh
# Signs the phone app with this Mac's Apple Development certificate and puts it on the iPhones and iPads that are
# paired with this Mac. In Terminal use the current login session. Over SSH, unlock the keychain interactively.
# A later install of the same signed build needs no keychain unlock. --check only lists eligible devices.
set -eu
case ${1:-} in ""|--check|--install-only) ;; *) echo "Usage: $0 [--check|--install-only]" >&2; exit 2 ;; esac

here=$(cd "$(dirname "$0")" && pwd)
app="$here/Amsi Lab.app"
bundle=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$app/Info.plist")
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

identity=$(security find-identity -v -p codesigning | awk '/Apple Development/ { print $2; exit }')
[ -n "$identity" ] || { echo "No Apple Development certificate on this Mac." >&2; exit 1; }

# A profile for every app name (*), not expired, that holds this certificate. The newest one wins.
now=$(date -u +%Y-%m-%dT%H:%M:%SZ)
best=""
for profile in "$HOME/Library/Developer/Xcode/UserData/Provisioning Profiles"/*.mobileprovision \
               "$HOME/Library/MobileDevice/Provisioning Profiles"/*.mobileprovision; do
  [ -f "$profile" ] || continue
  security cms -D -i "$profile" -o "$work/try.plist" 2>/dev/null || continue
  case $(plutil -extract Entitlements.application-identifier raw -o - "$work/try.plist" 2>/dev/null) in *.\*) ;; *) continue ;; esac
  plutil -extract Platform json -o - "$work/try.plist" 2>/dev/null | grep -q '"iOS"' || continue
  expires=$(plutil -extract ExpirationDate raw -o - "$work/try.plist")
  [ "$expires" \> "$now" ] || continue
  index=0 held=no
  while certificate=$(plutil -extract "DeveloperCertificates.$index" raw -o - "$work/try.plist" 2>/dev/null); do
    hash=$(printf %s "$certificate" | base64 -D | shasum -a 1 | awk '{ print toupper($1) }')
    [ "$hash" = "$identity" ] && held=yes
    index=$((index + 1))
  done
  [ "$held" = yes ] || continue
  if [ -z "$best" ] || [ "$expires" \> "$best" ]; then
    best=$expires
    cp "$profile" "$work/embedded.mobileprovision"
    cp "$work/try.plist" "$work/profile.plist"
  fi
done
[ -n "$best" ] || { echo "No development profile for every app name holds this Mac's certificate. Open Xcode once with a device connected." >&2; exit 1; }

team=$(plutil -extract TeamIdentifier.0 raw -o - "$work/profile.plist")
cat > "$work/app.entitlements" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>application-identifier</key><string>$team.$bundle</string>
<key>com.apple.developer.team-identifier</key><string>$team</string>
<key>get-task-allow</key><true/>
<key>keychain-access-groups</key><array><string>$team.$bundle</string></array>
</dict></plist>
EOF

# The devices this Mac is paired with and the profile holds.
xcrun devicectl list devices --json-output "$work/devices.json" >/dev/null
: > "$work/devices"
index=0
while udid=$(plutil -extract "result.devices.$index.hardwareProperties.udid" raw -o - "$work/devices.json" 2>/dev/null); do
  name=$(plutil -extract "result.devices.$index.hardwareProperties.marketingName" raw -o - "$work/devices.json" 2>/dev/null || echo device)
  if plutil -extract ProvisionedDevices json -o - "$work/profile.plist" | grep -q "\"$udid\""; then
    printf '%s\t%s\n' "$udid" "$name" >> "$work/devices"
  fi
  index=$((index + 1))
done
[ -s "$work/devices" ] || { echo "The profile holds no device that is paired with this Mac." >&2; exit 1; }
echo "Profile until $best, for: $(cut -f2 "$work/devices" | paste -sd, - | sed 's/,/, /g')"

[ "${1:-}" != "--check" ] || exit 0

if [ "${1:-}" = "--install-only" ]; then
  cmp "$work/embedded.mobileprovision" "$app/embedded.mobileprovision"
  codesign --verify --deep --strict "$app"
else
  if [ -n "${SSH_CONNECTION:-}" ]; then
    echo "Type this Mac's password to unlock the keychain for signing."
    security unlock-keychain "$HOME/Library/Keychains/login.keychain-db"
  fi
  xattr -cr "$app"
  cp "$work/embedded.mobileprovision" "$app/embedded.mobileprovision"
  for nested in "$app"/Frameworks/*; do
    [ -e "$nested" ] && codesign --force --sign "$identity" "$nested"
  done
  codesign --force --sign "$identity" --entitlements "$work/app.entitlements" "$app"
  codesign --verify --deep --strict "$app"
  echo "Signed for team $team."
fi

failed=0
while IFS="$(printf '\t')" read -r udid name; do
  if xcrun devicectl device install app --timeout 90 --device "$udid" "$app" > "$work/install.log" 2>&1; then
    echo "Installed on $name."
  else
    failed=1
    echo "Not installed on $name: unlock it, keep it on this Mac's Wi-Fi (or connect a cable) and run this again." >&2
    tail -n 3 "$work/install.log" >&2
  fi
done < "$work/devices"
exit $failed
