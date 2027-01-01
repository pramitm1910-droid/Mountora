# Building Mountora

## ADB new-file upload candidate

Build this profile on Apple silicon with macOS 26 or later, Zig 0.15.2, and the reviewed CPython 3.14.11 runtime. Use an empty output directory. For a previously verified app with a staged runtime that includes `fcntl`, use its `Contents/Resources/PythonRuntime` directory and set `MOUNTORA_REUSE_STAGED_RUNTIME=1`.

```sh
out=$(mktemp -d)
MACDROIDBRIDGE_PYTHON_FRAMEWORK=/absolute/path/to/Python.framework/Versions/3.14 \
  MOUNTORA_BUILD_ADB_CREATE_ONLY=1 \
  sh macos/MacdroidBridgeApp/FinderBeta/build-personal.sh "$out" downloads
codesign --verify --deep --strict "$out/payload/Mountora.app"
```

For a branded build, set `MOUNTORA_BRANDING_DIR` to the directory containing the reserved `Mountora.icns` and `MenuBarTemplate.png` files. The build verifies both against the manifests in [branding](branding/).

Standard and Hybrid mount Android storage read-only. Advanced mounts with new-file uploads enabled. Standard is the default connection mode. To qualify uploads, connect an arm64 Android phone by USB, authorize USB debugging, and install the helper from the verified app with Google Platform-Tools.

```sh
sh "/Applications/Mountora.app/Contents/Resources/install-android-upload-helper.sh" \
  /absolute/path/to/platform-tools/adb
```

Choose **Advanced (ADB)** and open the mounted phone in Finder. Copy a nonempty file up to 8 MiB into **Phone → Download**. The app refuses existing names and verifies the final file by SHA-256. Overwrite, editor saves, rename, move, delete, and folder creation are disabled. Cancellation or disconnect can leave a partial file visible on Android. The recovery journal is under `~/.mountora-adb-uploads`. Keep the source if the upload result is uncertain.

This build is ad hoc signed. Before a stable release, qualify the exact build on supported Android hardware, including successful Finder uploads, existing-name conflicts, disconnect recovery, and read-only MTP. Sign and notarize the final distribution image and check it on a clean Mac.

## Beta 9 · Recommended read-only build 45

[The source snapshot](releases/beta9/source) contains the first-party build inputs from revision `9cfa8ebcc31b77612c6798fe20e247ef8f9ec431`. The versioned directory keeps those inputs separate from ongoing development under `macos/`. The release tag predates the source import. See [release provenance](BETA-9.md).

Use Apple silicon, macOS 26+, Swift command line tools and a trusted, pre-staged CPython runtime matching the release. If you already have a verified Beta 9 app, its runtime is under Contents/Resources/PythonRuntime. The runtime executes during the build. Reserved icons are optional and their hashes are in [branding](branding/).

```sh
sh releases/beta9/build.sh "$HOME/Mountora-build45" "/Applications/Mountora Read Only 45.app/Contents/Resources/PythonRuntime"
```

Choose a new output directory. The script verifies the input hashes, clears inherited trial flags, builds the downloads-only configuration, stamps the release metadata and checks the ad hoc signature, agent mode and manual updater. The app is under payload. The wrapper reconstructs the release steps and is separate from the original inputs. Compiler, runtime, artwork and signing differences may change file hashes. No phone is needed.

## Historical Beta 8 build

The standalone preview builds as **Beta 8, app version 0.2.9 build 34**. The [Beta 8 tag](https://github.com/pramitm1910-droid/Mountora/tree/v0.1.0-beta.8) pins its source. The [Beta 7 source tag](https://github.com/pramitm1910-droid/Mountora/tree/v0.1.0-beta.7) identifies the historical snapshot recorded in `REVISION`. See [CHANGELOG.md](CHANGELOG.md) for earlier builds.

## Local checks

Use an Apple silicon Mac with macOS 26 or later, Command Line Tools with Apple Swift 6.3.3, and Python 3.13 for the build scripts.

```sh
sh validation/public-ci.sh
out=$(mktemp -d)
sh macos/MacdroidBridgeApp/FinderBeta/build-personal.sh "$out" mock
(cd "$out" && shasum -a 256 -c SHA256SUMS)
```

The mock installer uses local fixtures. Historical signed-update and installer checks use disposable stores. See [updater trust provisioning](docs/UPDATE-SIGNING.md) for the signed installer workflow.

## Beta 8 · standalone file management preview

Beta 8 withdraws Finder deletion, move and rename on Android. The historical `MOUNTORA_BUILD_DELETE_TRIAL` build flag still selects the preview packaging profile and upload support. It cannot activate deletion. Use the frozen tag when comparing historical Beta 7 behavior. See [source identity](docs/SOURCE-IDENTITY.md).

Select the `downloads` build mode and enable both preview flags shown below. It produces **Mountora File Management Preview.app**. Each mount starts read-only. See the [Beta 8 release](https://github.com/pramitm1910-droid/Mountora/releases/tag/v0.1.0-beta.8) for the scope of the experimental upload feature.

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

Expect `0.2.9` and `34`. If using the reviewed pre-staged runtime from the original build, set `MOUNTORA_REUSE_STAGED_RUNTIME=1` and point `MACDROIDBRIDGE_PYTHON_FRAMEWORK` at that staged directory. The official build used reserved artwork recorded under `branding/`. Local signatures are ad hoc. Compiler, runtime, archive and artwork inputs can change binary hashes. Verify the published ZIP against the checksum on its release page.
