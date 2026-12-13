#!/bin/bash
# Called in an isolated checkout of the exact approved revision. No publication.
set -euo pipefail
cd "$(dirname "$0")/.."
sha="$(git rev-parse --verify HEAD)"
[[ "$sha" == "${1:?expected source revision}" ]]
status="${2:?progress file}"
test_dir="$PWD/build/NativDevelopmentDerivedData"
results="$PWD/build/Local-$sha-$$.xcresult"
archive="$PWD/dist/archive/Local-$sha-$$.xcarchive"
built="$archive/Products/Applications/Nativ.app"
export NATIV_REQUIRE_MANAGED_CODECS=YES
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
verify_sources() {
    test "$(git rev-parse HEAD)" = "$sha"
    git diff --exit-code HEAD -- .
}
verify_sources
echo codecs > "$status"
python3 -B scripts/fork_release.py sources
if [[ ! -f dist/codec-runtime/receipt.json ]]; then
    python3 -B PythonDistribution/CodecRuntime/manage.py build
fi
echo build > "$status"
# Public dependencies must resolve in a background process without a Keychain dialog.
make xcode-build NATIV_FORK_REVISION="$sha" XCODE_BUILD_JOBS=6 \
    XCODE_PACKAGE_FLAGS="-packageAuthorizationProvider netrc -disableAutomaticPackageResolution"
verify_sources
echo tests > "$status"
"$test_dir/Build/Products/Debug/Nativ.app/Contents/Frameworks/NativServerKit.framework/Resources/mlx-vlm-server/python/bin/python3" \
    -B -m unittest discover -s scripts/tests
swift test --parallel
xcodebuild -project Nativ.xcodeproj -scheme Nativ -configuration Debug -jobs 6 \
    -packageAuthorizationProvider netrc -disableAutomaticPackageResolution \
    -derivedDataPath "$test_dir" -resultBundlePath "$results" \
    CODE_SIGNING_ALLOWED=NO NATIV_FORK_REVISION="$sha" NATIV_SKIP_PYTHON_RESOURCE_BUILD=YES test
python3 -B scripts/verify_translation_test_results.py "$results"
echo archive > "$status"
scripts/archive_macos_release.sh --skip-generate --archive-path "$archive" --revision "$sha" \
    --build-number "$(date -u +%Y%m%d%H%M%S)"
verify_sources
echo signing > "$status"
python3 -B scripts/sign_macos_local.py "$built"
python3 -B scripts/fork_release.py bundle "$built" --sha "$sha" --verify-imports
codesign --verify --deep --strict "$built"
printf '%s\n' "$built" > "$status.app"
