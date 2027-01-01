#!/bin/sh
set -eu
umask 077
source=$(CDPATH='' cd -- "$(dirname -- "$0")/../.." && pwd)
output=$(cd "$1" && pwd -P)
mode=${2:-release}
case "$mode" in release|mock|metadata|downloads|beta4) ;; *) exit 2 ;; esac
delete_trial=${MOUNTORA_BUILD_DELETE_TRIAL:-0}
mtp_trial=${MOUNTORA_BUILD_MTP_UPLOAD_TRIAL:-0}
file_preview=${MOUNTORA_BUILD_FILE_MANAGEMENT_PREVIEW:-0}
adb_create_only=${MOUNTORA_BUILD_ADB_CREATE_ONLY:-0}
if [ "$adb_create_only" != 0 ]; then
    test "$adb_create_only" = 1 && test "$mode" = downloads && test "$delete_trial" = 0 &&
        test "$file_preview" = 0 && test -z "${MOUNTORA_UPDATE_PUBLIC_KEY:-}" || exit 2
fi
if [ "$file_preview" != 0 ]; then
    test "$file_preview" = 1 && test "$delete_trial" = 1 && test "$mtp_trial" = 0 || exit 2
fi
if [ "$mtp_trial" != 0 ]; then
    printf '%s\n' 'Native MTP publication has no qualified collision protection.' >&2
    exit 2
fi
if [ "$delete_trial" != 0 ]; then
    test "$delete_trial" = 1 && test "$mode" = downloads && test -z "${MOUNTORA_UPDATE_PUBLIC_KEY:-}" || exit 2
fi
if [ "$mode" != mock ] && [ -z "${MACDROIDBRIDGE_PYTHON_FRAMEWORK:-}" ]; then
    printf '%s\n' 'The acceptance build requires the reviewed CPython framework.' >&2
    exit 2
fi
runtime_signing=
if [ "$adb_create_only" = 1 ]; then runtime_signing=--options=runtime; fi
installer="$source/InstallerPreview/Isolated"
app="$output/payload/MacdroidBridgeBeta.app"
if [ "$mode" = downloads ]; then app="$output/payload/Mountora Downloads.app"; fi
if [ "$delete_trial" = 1 ]; then app="$output/payload/Mountora Finder Publication Preview.app"; fi
if [ "$mtp_trial" = 1 ]; then app="$output/payload/Mountora Private File Management Preview 31.app"; fi
if [ "$file_preview" = 1 ]; then app="$output/payload/Mountora File Management Preview.app"; fi
if [ "$adb_create_only" = 1 ]; then app="$output/payload/Mountora.app"; fi
resources="$app/Contents/Resources"
mkdir "$output/payload"
mkdir -p "$app/Contents/MacOS" "$resources"
branding_dir=${MOUNTORA_BRANDING_DIR:-"$source/../branding"}
if [ -n "${MOUNTORA_BRANDING_DIR:-}" ]; then
    # Explicitly branded builds must include both reviewed assets.
    (
        cd "$branding_dir"
        /usr/bin/shasum -a 256 -c "$source/../branding/Mountora.icns.sha256" \
            "$source/../branding/MenuBarTemplate.png.sha256"
    )
fi
for asset in Mountora.icns MenuBarTemplate.png; do
    if [ -f "$branding_dir/$asset" ]; then cp "$branding_dir/$asset" "$resources/"; fi
done
cp "$source/../legal/FIRST-PARTY-LICENSE.txt" "$resources/"
cp "$source/MacdroidBridgeApp/FinderBeta/extract-update.py" "$resources/"
if [ -n "${MOUNTORA_UPDATE_PUBLIC_KEY:-}" ]; then
    test "$(wc -c < "$MOUNTORA_UPDATE_PUBLIC_KEY" | tr -d ' ')" = 32
    cp "$MOUNTORA_UPDATE_PUBLIC_KEY" "$resources/MountoraUpdatePublicKey"
fi
python3 -B "$source/../scripts/build-legal-pages.py" "$resources/Legal"
for name in beta_session_state directory_spool finder_personal_service finder_ordinary_streaming finder_write_dav native_mock_dav synthetic_streaming_dav synthetic_write_dav synthetic_writes webdav; do
    cp "$source/WebDAVPrototype/$name.py" "$resources/"
done
set --
if [ "$mode" = mock ]; then
    set -- -D PERSONAL_AGENT_TEST MockUSBWriteSession.swift OrdinaryMockTransport.swift
elif [ "$mode" = metadata ]; then
    set -- -D PERSONAL_METADATA_VALIDATION
elif [ "$mode" = downloads ] || [ "$mode" = beta4 ]; then
    cp "$source/WebDAVPrototype/adb_download.py" "$source/WebDAVPrototype/adb_finder.py" "$source/WebDAVPrototype/hybrid_read.py" "$resources/"
    set -- -D PERSONAL_READ_ONLY
fi
if [ "$mtp_trial" = 1 ]; then set -- "$@" -D MOUNTORA_MTP_UPLOAD_TRIAL; fi
sh "$source/MTPProbe/WriteCandidate/build-personal.sh" "$resources/MacdroidBridgePersonalAgent" "$@"
/usr/bin/codesign --force --sign - --timestamp=none ${runtime_signing:+$runtime_signing} "$resources/MacdroidBridgePersonalAgent"
"$resources/MacdroidBridgePersonalAgent" --offline-check
if [ "$mode" = mock ]; then
    "$resources/MacdroidBridgePersonalAgent" --verify-open-session
    "$resources/MacdroidBridgePersonalAgent" --verify-storage-readiness
fi
/usr/bin/swiftc -target arm64-apple-macosx26.0 -O -parse-as-library \
    "$source/MacdroidBridgeApp/FinderBeta/DAVRequestXML.swift" -o "$resources/MacdroidBridgeDAVRequestXML"
/usr/bin/codesign --force --sign - --timestamp=none ${runtime_signing:+$runtime_signing} "$resources/MacdroidBridgeDAVRequestXML"
set --
if [ "$mode" = mock ]; then set -- -D PERSONAL_AGENT_TEST; fi
if [ "$mode" = metadata ]; then set -- -D PERSONAL_METADATA_VALIDATION; fi
if [ "$mode" = downloads ]; then set -- -D PERSONAL_READ_ONLY; fi
edit_copy=0
if [ "$mode" = mock ] || { [ "$mode" = downloads ] && [ "$delete_trial" = 0 ] && [ "$adb_create_only" = 0 ]; }; then
    edit_copy=1
    set -- "$@" -D MOUNTORA_EDIT_COPY
fi
if [ "$delete_trial" = 1 ] || [ "$adb_create_only" = 1 ]; then
    cp "$source/WebDAVPrototype/adb_upload_trial.py" \
        "$source/WebDAVPrototype/upload_journal.py" "$resources/"
    set -- "$@" -D MOUNTORA_UPLOAD_TRIAL
fi
if [ "$mtp_trial" = 1 ]; then
    cp "$source/WebDAVPrototype/mtp_upload_trial.py" "$resources/"
    set -- "$@" -D MOUNTORA_MTP_UPLOAD_TRIAL
fi
if [ "$mtp_trial" = 1 ] || [ "$file_preview" = 1 ]; then
    cp "$source/WebDAVPrototype/mtp_catalog_upload.py" "$source/WebDAVPrototype/hybrid_upload_trial.py" "$resources/"
fi
if [ "$file_preview" = 1 ]; then
    cp "$source/MacdroidBridgeApp/FinderBeta/install-android-upload-helper.sh" "$resources/"
    cp -R "$source/MacdroidBridgeApp/FinderBeta/android-helper-notices" "$resources/AndroidHelperNotices"
    set -- "$@" -D MOUNTORA_FILE_MANAGEMENT_PREVIEW
fi
if [ "$adb_create_only" = 1 ]; then
    cp "$source/MacdroidBridgeApp/FinderBeta/install-android-upload-helper.sh" "$resources/"
    cp -R "$source/MacdroidBridgeApp/FinderBeta/android-helper-notices" "$resources/AndroidHelperNotices"
    zig cc -target aarch64-linux-musl -static -D__ANDROID__=1 -DMOUNTORA_ADB_CREATE_ONLY \
        -std=c11 -O2 -fno-inline-functions -Wall -Wextra -Werror -s \
        "$source/../validation/adb-atomic/staged-upload.c" -o "$resources/mountora-exclusive-upload-probe"
    chmod 644 "$resources/mountora-exclusive-upload-probe"
    set -- "$@" -D MOUNTORA_ADB_CREATE_ONLY
fi
if [ "$mode" = beta4 ]; then set -- -D PERSONAL_READ_ONLY -D MOUNTORA_BETA4; fi
if [ -n "${MACDROIDBRIDGE_PYTHON_FRAMEWORK:-}" ]; then
    if [ "${MOUNTORA_REUSE_STAGED_RUNTIME:-0}" = 1 ] && { [ "$mode" = beta4 ] || [ "$mode" = downloads ]; }; then
        cp -R "$MACDROIDBRIDGE_PYTHON_FRAMEWORK" "$resources/PythonRuntime"
    else
        upload_runtime=
        if [ "$delete_trial" = 1 ] || [ "$adb_create_only" = 1 ]; then upload_runtime=--upload-trial; fi
        python3 -B "$source/MacdroidBridgeApp/FinderBeta/stage-python-runtime.py" \
            "$MACDROIDBRIDGE_PYTHON_FRAMEWORK" "$resources/PythonRuntime" ${upload_runtime:+--upload-trial}
    fi
    /usr/bin/env -i PATH=/usr/bin:/bin "$resources/PythonRuntime/bin/python3" -I -S -B -c '
import hashlib, importlib.util, os, sys
from pathlib import Path
runtime, resources = sys.argv[1:]
assert sys.version_info[:3] == (3, 14, 11)
assert importlib.util.find_spec("pyexpat") is None and importlib.util.find_spec("_elementtree") is None
assert sys.prefix == runtime and all(path.startswith(runtime + os.sep) for path in sys.path)
sys.path.insert(0, resources)
import finder_personal_service
import webdav
if (Path(resources) / "adb_upload_trial.py").is_file():
    import adb_upload_trial
    import fcntl
if (Path(resources) / "hybrid_upload_trial.py").is_file():
    import hybrid_upload_trial
    import fcntl
if (Path(resources) / "mtp_upload_trial.py").is_file():
    import mtp_upload_trial
webdav.use_native_request_parser(Path(resources) / "MacdroidBridgeDAVRequestXML")
assert webdav.prop_request(b"<propfind xmlns=\"DAV:\"><allprop/></propfind>") == ("allprop", [])
assert hashlib.sha256(b"abc").hexdigest() == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
' "$resources/PythonRuntime" "$resources"
    set -- "$@" -D BUNDLED_PYTHON
fi
/usr/bin/swiftc -target arm64-apple-macosx26.0 -O -parse-as-library -D PERSONAL_USE -D MOUNTORA_UPDATER "$@"     "$source/MacdroidBridgeApp/FinderBeta/FinderBeta.swift"     "$source/MacdroidBridgeApp/FinderBeta/FinderBetaStatus.swift" "$source/MacdroidBridgeApp/FinderBeta/FinderStopObserver.swift" \
    "$installer/Installation.swift" "$installer/MountoraLauncher.swift" "$installer/UpdateActivation.swift" -D MOUNTORA_INSTALL_INTERLOCK \
    "$source/MacdroidBridgeApp/FinderBeta/MountoraUpdater.swift" \
    "$source/MacdroidBridgeApp/FinderBeta/PersonalAttachment.swift" \
    "$source/MacdroidBridgeApp/FinderBeta/EditCopy.swift" \
    "$source/MTPProbe/Sources/MTPProbeLib/USBTargetSelection.swift" "$source/MTPProbe/Sources/MTPProbeLib/FinderUSBLease.swift" -framework NetFS     -o "$app/Contents/MacOS/MacdroidBridgeBeta"
set --
if [ "$mode" = mock ]; then
    "$app/Contents/MacOS/MacdroidBridgeBeta" --offline-eject-check
    set -- --offline-mock
fi
if [ "$mode" = metadata ]; then set -- --metadata; fi
if [ "$mode" = downloads ]; then set -- --downloads; fi
if [ "$delete_trial" = 1 ]; then set -- "$@" --delete-trial; fi
if [ "$mtp_trial" = 1 ]; then set -- "$@" --mtp-upload-trial; fi
if [ "$file_preview" = 1 ]; then set -- "$@" --file-management-preview; fi
if [ "$adb_create_only" = 1 ]; then set -- "$@" --adb-create-only; fi
if [ "$mode" = beta4 ]; then set -- --beta4; fi
python3 -B "$source/MacdroidBridgeApp/FinderBeta/write-beta-info.py" "$app/Contents/Info.plist" --personal "$@"
if [ "$edit_copy" = 1 ]; then
    python3 -B "$source/MacdroidBridgeApp/FinderBeta/build-edit-copy-action.py" \
        "$resources/EditCopy.workflow" "$app/Contents/Info.plist"
fi
if [ "$mtp_trial" = 1 ] || [ "$file_preview" = 1 ]; then
    digest=$(/usr/bin/plutil -extract MountoraADBUploadAgentSHA256 raw "$app/Contents/Info.plist")
    pinned_agent=${MOUNTORA_BUILD_PINNED_ADB_AGENT:?set the path to the verified Android upload helper}
    test "$(/usr/bin/shasum -a 256 < "$pinned_agent" | cut -d ' ' -f 1)" = "$digest"
    /usr/bin/install -m 644 "$pinned_agent" "$resources/mountora-exclusive-upload-probe"
fi
/usr/bin/codesign --force --sign - --timestamp=none ${runtime_signing:+$runtime_signing} "$app"
/usr/bin/codesign --verify --strict --deep "$app"
if [ "$mode" = mock ]; then
    "$app/Contents/MacOS/MacdroidBridgeBeta" --offline-edit-copy-check
fi
if [ "$mode" = downloads ]; then
    test "$("$resources/MacdroidBridgePersonalAgent" --mode-check)" = downloads-only
    exit 0
fi
if [ "$mode" = metadata ]; then
    test "$("$resources/MacdroidBridgePersonalAgent" --mode-check)" = metadata-only
    exit 0
fi
if [ "$mode" = mock ]; then
    stem=Mountora-Mock
else
    stem=Mountora-Beta
fi
archive="$stem-candidate.tar.gz"
setup="$stem-Installer.app"
python3 -B "$installer/archive-beta.py" tar "$output/payload" "$output/$archive"
python3 -B "$installer/build-installer.py" --personal "$@" "$output/$archive" "$output/$setup"
python3 -B "$installer/archive-beta.py" zip "$output/$setup" "$output/$stem-Installer.zip"
cd "$output"
/usr/bin/shasum -a 256 "$archive" "$stem-Installer.zip" > SHA256SUMS
