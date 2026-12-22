#!/bin/sh
set -eu
[ "$#" = 2 ] || { echo "Usage: sh build.sh NEW_OUTPUT STAGED_PYTHON_RUNTIME" >&2; exit 2; }
runtime=$(cd "$2" && pwd -P)
test -x "$runtime/bin/python3"
mkdir "$1"
out=$(cd "$1" && pwd -P)
cd "$(dirname "$0")/source"
shasum -a 256 -c ../SHA256SUMS
# Never inherit a developer's experimental compile flags or updater settings.
env -i HOME="$HOME" PATH=/usr/bin:/bin:/usr/sbin:/sbin \
  MACDROIDBRIDGE_PYTHON_FRAMEWORK="$runtime" MOUNTORA_REUSE_STAGED_RUNTIME=1 \
  sh macos/MacdroidBridgeApp/FinderBeta/build-personal.sh "$out" downloads
app="$out/payload/Mountora Downloads.app"
info="$app/Contents/Info.plist"
plutil -replace CFBundleVersion -string 45 "$info"
plutil -replace CFBundleShortVersionString -string 0.2.9 "$info"
for key in CFBundleName CFBundleDisplayName; do
  plutil -replace "$key" -string 'Mountora Read Only Local' "$info"
done
plutil -insert MountoraLocalSourceCommit -string 9cfa8ebcc31b77612c6798fe20e247ef8f9ec431 "$info"
codesign --force --sign - --timestamp=none "$app"
codesign --verify --strict --deep "$app"
test "$(plutil -extract USBBackendKind raw "$info")" = downloads-only
test "$("$app/Contents/Resources/MacdroidBridgePersonalAgent" --mode-check)" = downloads-only
test "$("$app/Contents/MacOS/MacdroidBridgeBeta" --offline-updater-check)" = '0.2.9 45 manual-only'
