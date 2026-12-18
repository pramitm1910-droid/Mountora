# Building Mountora

The public source on `main` includes the audited inputs for **Beta 7, app version 0.2.9 build 33**. The [Beta 7 source tag](https://github.com/pramitm1910-droid/Mountora/tree/v0.1.0-beta.7) identifies the frozen public snapshot recorded in `REVISION`. [CHANGELOG.md](CHANGELOG.md) links the earlier releases and records which ones have build-matched source.

## Local checks

Use an Apple silicon Mac with macOS 26 or later, Command Line Tools with Apple Swift 6.3.3, and Python 3.13 for the build scripts.

```sh
sh validation/public-ci.sh
out=$(mktemp -d)
sh macos/MacdroidBridgeApp/FinderBeta/build-personal.sh "$out" mock
(cd "$out" && shasum -a 256 -c SHA256SUMS)
```

The mock installer uses local fixtures. Historical signed-update and installer checks use disposable stores. See [updater trust provisioning](docs/UPDATE-SIGNING.md) for the signed installer workflow.

## Beta 7 · standalone file management preview

Select the `downloads` build mode and enable both preview flags shown below. It produces **Mountora File Management Preview.app**. Each mount starts read-only. See the [Beta 7 release](https://github.com/pramitm1910-droid/Mountora/releases/tag/v0.1.0-beta.7) for the scope of the experimental write features.

Use the reviewed arm64 CPython 3.14.11 framework directory ending in `Versions/3.14`. The original build reused the reviewed staged Build 31 runtime. The build script also supports staging the framework directly. Compile the Android helper with Zig 0.15.2 and verify its pinned digest.

```sh
out=$(mktemp -d)
zig cc -target aarch64-linux-musl -static -D__ANDROID__=1 -std=c11 \
  -O2 -fno-inline-functions -Wall -Wextra -Werror -s \
  validation/adb-atomic/staged-upload.c -o "$out/mountora-exclusive-upload-probe"
printf '%s  %s\n' \
  6402566fb14af6ef8d63bae8dc27322a8627a02e2e89e9c6ff53b11cd9659659 \
  "$out/mountora-exclusive-upload-probe" | shasum -a 256 -c

MACDROIDBRIDGE_PYTHON_FRAMEWORK=/absolute/path/to/Python.framework/Versions/3.14 \
MOUNTORA_BUILD_DELETE_TRIAL=1 \
MOUNTORA_BUILD_FILE_MANAGEMENT_PREVIEW=1 \
MOUNTORA_BUILD_PINNED_ADB_AGENT="$out/mountora-exclusive-upload-probe" \
  sh macos/MacdroidBridgeApp/FinderBeta/build-personal.sh "$out" downloads

app="$out/payload/Mountora File Management Preview.app"
codesign --verify --deep --strict "$app"
/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$app/Contents/Info.plist"
/usr/libexec/PlistBuddy -c 'Print CFBundleVersion' "$app/Contents/Info.plist"
```

Expect `0.2.9` and `33`. If using the reviewed pre-staged runtime from the original build, set `MOUNTORA_REUSE_STAGED_RUNTIME=1` and point `MACDROIDBRIDGE_PYTHON_FRAMEWORK` at that staged directory. The official build used reserved artwork recorded under `branding/`. Local signatures are ad hoc. Compiler, runtime, archive and artwork inputs can change binary hashes. Verify the published ZIP against the checksum on its release page.
