#!/bin/sh
set -eu
umask 077
source=$(CDPATH='' cd -- "$(dirname -- "$0")/../.." && pwd)
output=$(cd "$1" && pwd)
mode=${2:-release}
case "$mode" in release|mock|metadata|downloads|beta4) ;; *) exit 2 ;; esac
delete_trial=${MOUNTORA_BUILD_DELETE_TRIAL:-0}
mtp_trial=${MOUNTORA_BUILD_MTP_UPLOAD_TRIAL:-0}
file_preview=${MOUNTORA_BUILD_FILE_MANAGEMENT_PREVIEW:-0}
rename_trial=${MOUNTORA_BUILD_RENAME_TRIAL:-0}
large_trial=${MOUNTORA_BUILD_LARGE_UPLOAD:-0}
mkdir_trial=${MOUNTORA_BUILD_MKDIR_TRIAL:-0}
tree_trial=${MOUNTORA_BUILD_TREE_TRIAL:-0}
if [ "$tree_trial" != 0 ]; then
    test "$tree_trial" = 1 && test "$mkdir_trial" = 1 || exit 2
fi
if [ "$mkdir_trial" != 0 ]; then
    test "$mkdir_trial" = 1 && test "$mode" = downloads && test "$delete_trial" = 0 &&
        test "$mtp_trial" = 0 && test "$file_preview" = 0 && test "$rename_trial" = 0 &&
        test -z "${MOUNTORA_UPDATE_PUBLIC_KEY:-}" || exit 2
    test "$large_trial" = 0 || test "$tree_trial" = 1 || exit 2
    mkdir_agent=${MOUNTORA_BUILD_PINNED_MKDIR_AGENT:?set the private directory helper path}
    mkdir_digest=${MOUNTORA_BUILD_PINNED_MKDIR_AGENT_SHA256:?set the directory helper SHA-256}
    test "$(/usr/bin/shasum -a 256 < "$mkdir_agent" | cut -d ' ' -f 1)" = "$mkdir_digest"
fi
if [ "$large_trial" != 0 ]; then
    test "$large_trial" = 1 || exit 2
    test "$file_preview" = 1 || test "$tree_trial" = 1 || exit 2
    large_digest=${MOUNTORA_BUILD_PINNED_ADB_AGENT_SHA256:?set the expected checksum for the private large helper}
fi
if [ "$rename_trial" != 0 ]; then
    test "$rename_trial" = 1 && test "$file_preview" = 1 || exit 2
    rename_agent=${MOUNTORA_BUILD_PINNED_RENAME_AGENT:?set the path to the private rename helper}
    rename_digest=${MOUNTORA_BUILD_PINNED_RENAME_AGENT_SHA256:?set its expected SHA-256}
    test "$(/usr/bin/shasum -a 256 < "$rename_agent" | cut -d ' ' -f 1)" = "$rename_digest"
fi
copy_tree_agent=${MOUNTORA_BUILD_PINNED_COPY_TREE_AGENT:-}
copy_tree_digest=${MOUNTORA_BUILD_PINNED_COPY_TREE_AGENT_SHA256:-}
if [ -n "$copy_tree_agent$copy_tree_digest" ]; then
    test "$large_trial" = 1 && test "$rename_trial" = 1 && test -n "$copy_tree_digest" || exit 2
    test "$(/usr/bin/shasum -a 256 < "$copy_tree_agent" | cut -d ' ' -f 1)" = "$copy_tree_digest"
fi
if [ "$file_preview" != 0 ]; then
    test "$file_preview" = 1 && test "$delete_trial" = 1 && test "$mtp_trial" = 0 || exit 2
fi
if [ "$mtp_trial" != 0 ]; then
    test "$mtp_trial" = 1 && test "$delete_trial" = 1 || exit 2
fi
if [ "$delete_trial" != 0 ]; then
    test "$delete_trial" = 1 && test "$mode" = downloads && test -z "${MOUNTORA_UPDATE_PUBLIC_KEY:-}" || exit 2
fi
if [ "$mode" != mock ] && [ -z "${MACDROIDBRIDGE_PYTHON_FRAMEWORK:-}" ]; then
    printf '%s\n' 'The acceptance build requires the reviewed CPython framework.' >&2
    exit 2
fi
installer="$source/InstallerPreview/Isolated"
app="$output/payload/MacdroidBridgeBeta.app"
if [ "$mode" = downloads ]; then app="$output/payload/Mountora Downloads.app"; fi
if [ "$delete_trial" = 1 ]; then app="$output/payload/Mountora Finder Publication Preview.app"; fi
if [ "$mtp_trial" = 1 ]; then app="$output/payload/Mountora Private File Management Preview 31.app"; fi
if [ "$file_preview" = 1 ]; then app="$output/payload/Mountora File Management Preview.app"; fi
if [ "$rename_trial" = 1 ]; then app="$output/payload/Mountora Beta 8 File Management Preview.app"; fi
if [ "$large_trial" = 1 ] && [ "$rename_trial" = 1 ]; then
    app="$output/payload/Mountora Private File Operations.app"
elif [ "$large_trial" = 1 ]; then app="$output/payload/Mountora Private Large Upload Preview.app"; fi
if [ "$mkdir_trial" = 1 ]; then app="$output/payload/Mountora Private Folder Creation Preview.app"; fi
if [ "$tree_trial" = 1 ]; then app="$output/payload/Mountora Private Folder Copy Preview.app"; fi
if [ "$tree_trial" = 1 ] && [ "$large_trial" = 1 ]; then
    app="$output/payload/Mountora Private Advanced ADB Preview.app"
fi
resources="$app/Contents/Resources"
mkdir "$output/payload"
mkdir -p "$app/Contents/MacOS" "$resources"
for asset in Mountora.icns MenuBarTemplate.png; do
    if [ -f "$source/../branding/$asset" ]; then cp "$source/../branding/$asset" "$resources/"; fi
done
cp "$source/../legal/FIRST-PARTY-LICENSE.txt" "$resources/"
cp "$source/MacdroidBridgeApp/FinderBeta/extract-update.py" "$resources/"
if [ -n "${MOUNTORA_UPDATE_PUBLIC_KEY:-}" ]; then
    test "$(wc -c < "$MOUNTORA_UPDATE_PUBLIC_KEY" | tr -d ' ')" = 32
    cp "$MOUNTORA_UPDATE_PUBLIC_KEY" "$resources/MountoraUpdatePublicKey"
fi
python3 -B "$source/../scripts/build-legal-pages.py" "$resources/Legal"
for name in beta_session_state directory_spool download_staging finder_personal_service finder_ordinary_streaming finder_write_dav native_mock_dav synthetic_streaming_dav synthetic_write_dav synthetic_writes verified_download verified_export webdav; do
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
/usr/bin/codesign --force --sign - --timestamp=none "$resources/MacdroidBridgePersonalAgent"
"$resources/MacdroidBridgePersonalAgent" --offline-check
/usr/bin/swiftc -target arm64-apple-macosx26.0 -O -parse-as-library \
    "$source/MacdroidBridgeApp/FinderBeta/DAVRequestXML.swift" -o "$resources/MacdroidBridgeDAVRequestXML"
/usr/bin/codesign --force --sign - --timestamp=none "$resources/MacdroidBridgeDAVRequestXML"
set --
if [ "$mode" = mock ]; then set -- -D PERSONAL_AGENT_TEST; fi
if [ "$mode" = metadata ]; then set -- -D PERSONAL_METADATA_VALIDATION; fi
if [ "$mode" = downloads ]; then set -- -D PERSONAL_READ_ONLY; fi
if [ "$delete_trial" = 1 ]; then
    cp "$source/WebDAVPrototype/adb_delete_trial.py" "$source/WebDAVPrototype/adb_upload_trial.py" \
        "$source/WebDAVPrototype/upload_journal.py" "$resources/"
    set -- "$@" -D MOUNTORA_DELETE_TRIAL -D MOUNTORA_UPLOAD_TRIAL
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
if [ "$rename_trial" = 1 ]; then
    cp "$source/WebDAVPrototype/adb_rename_trial.py" "$resources/"
    /usr/bin/install -m 644 "$rename_agent" "$resources/mountora-exclusive-move-probe"
    set -- "$@" -D MOUNTORA_RENAME_TRIAL
fi
if [ "$large_trial" = 1 ] && [ "$rename_trial" = 1 ]; then
    cp "$source/WebDAVPrototype/adb_copy_trial.py" "$source/WebDAVPrototype/adb_edit_snapshot.py" "$resources/"
    set -- "$@" -D MOUNTORA_LOCAL_EDIT
fi
if [ -n "$copy_tree_agent" ]; then
    for module in adb_recursive_copy adb_tree_trial adb_mkdir_trial; do
        cp "$source/WebDAVPrototype/$module.py" "$resources/"
    done
    /usr/bin/install -m 644 "$copy_tree_agent" "$resources/mountora-exclusive-tree-probe"
fi
if [ "$large_trial" = 1 ]; then
    cp "$source/WebDAVPrototype/adb_large_upload.py" "$resources/"
    set -- "$@" -D MOUNTORA_LARGE_ADB_UPLOAD -D MOUNTORA_UPLOAD_TRIAL
fi
if [ "$mkdir_trial" = 1 ]; then
    for module in adb_mkdir_trial adb_large_upload adb_upload_trial upload_journal; do
        cp "$source/WebDAVPrototype/$module.py" "$resources/"
    done
    cp "$source/MacdroidBridgeApp/FinderBeta/install-android-upload-helper.sh" "$resources/"
    cp -R "$source/MacdroidBridgeApp/FinderBeta/android-helper-notices" "$resources/AndroidHelperNotices"
    if [ "$tree_trial" = 1 ]; then
        cp "$source/WebDAVPrototype/adb_tree_trial.py" "$resources/"
        /usr/bin/install -m 644 "$mkdir_agent" "$resources/mountora-exclusive-tree-probe"
        set -- "$@" -D MOUNTORA_TREE_TRIAL
    else
        /usr/bin/install -m 644 "$mkdir_agent" "$resources/mountora-exclusive-mkdir-probe"
    fi
    set -- "$@" -D MOUNTORA_MKDIR_TRIAL
fi
if [ "$mode" = beta4 ]; then set -- -D PERSONAL_READ_ONLY -D MOUNTORA_BETA4; fi
if [ -n "${MACDROIDBRIDGE_PYTHON_FRAMEWORK:-}" ]; then
    if [ "${MOUNTORA_REUSE_STAGED_RUNTIME:-0}" = 1 ] && { [ "$mode" = beta4 ] || [ "$mode" = downloads ]; }; then
        cp -R "$MACDROIDBRIDGE_PYTHON_FRAMEWORK" "$resources/PythonRuntime"
    else
        upload_runtime=
        if [ "$delete_trial" = 1 ] || [ "$mkdir_trial" = 1 ]; then upload_runtime=--upload-trial; fi
        python3 -B "$source/MacdroidBridgeApp/FinderBeta/stage-python-runtime.py" \
            "$MACDROIDBRIDGE_PYTHON_FRAMEWORK" "$resources/PythonRuntime" \
            --cpython-source "${MOUNTORA_CPYTHON_SOURCE:?Set the verified CPython source archive}" \
            --sqlite-amalgamation "${MOUNTORA_SQLITE_AMALGAMATION:?Set the verified SQLite amalgamation archive}" \
            ${upload_runtime:+--upload-trial}
    fi
    /usr/bin/env -i PATH=/usr/bin:/bin "$resources/PythonRuntime/bin/python3" -I -S -B -c '
import hashlib, importlib.util, os, sqlite3, sys
from pathlib import Path
runtime, resources = sys.argv[1:]
assert sys.version_info[:3] == (3, 14, 11)
assert sqlite3.sqlite_version == "3.55.0"
with sqlite3.connect(":memory:") as db:
    assert db.execute("SELECT sqlite_source_id()").fetchone()[0] == "2026-12-07 14:18:39 c63252be05c68d554991a6c822b67595ea358916c16f2c27d1c611000e56a985"
assert importlib.util.find_spec("pyexpat") is None and importlib.util.find_spec("_elementtree") is None
assert sys.prefix == runtime and all(path.startswith(runtime + os.sep) for path in sys.path)
sys.path.insert(0, resources)
import finder_personal_service
import webdav
if (Path(resources) / "adb_upload_trial.py").is_file():
    import adb_upload_trial
if (Path(resources) / "hybrid_upload_trial.py").is_file():
    import hybrid_upload_trial
    import fcntl
if (Path(resources) / "adb_large_upload.py").is_file():
    import adb_large_upload
if (Path(resources) / "adb_copy_trial.py").is_file():
    import adb_copy_trial
    import adb_edit_snapshot
if (Path(resources) / "adb_rename_trial.py").is_file():
    import adb_rename_trial
if (Path(resources) / "adb_mkdir_trial.py").is_file():
    import adb_mkdir_trial
if (Path(resources) / "adb_recursive_copy.py").is_file():
    import adb_recursive_copy
if (Path(resources) / "adb_tree_trial.py").is_file():
    import adb_tree_trial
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
    "$source/MTPProbe/Sources/MTPProbeLib/USBTargetSelection.swift" "$source/MTPProbe/Sources/MTPProbeLib/FinderUSBLease.swift" -framework NetFS     -o "$app/Contents/MacOS/MacdroidBridgeBeta"
set --
if [ "$mode" = mock ]; then set -- --offline-mock; fi
if [ "$mode" = metadata ]; then set -- --metadata; fi
if [ "$mode" = downloads ]; then set -- --downloads; fi
if [ "$delete_trial" = 1 ]; then set -- "$@" --delete-trial; fi
if [ "$mtp_trial" = 1 ]; then set -- "$@" --mtp-upload-trial; fi
if [ "$file_preview" = 1 ]; then set -- "$@" --file-management-preview; fi
if [ "$rename_trial" = 1 ]; then set -- "$@" "--rename-agent-sha256=$rename_digest"; fi
if [ "$large_trial" = 1 ]; then set -- "$@" "--large-agent-sha256=$large_digest"; fi
if [ "$tree_trial" = 1 ]; then
    set -- "$@" "--tree-agent-sha256=$mkdir_digest"
elif [ "$mkdir_trial" = 1 ]; then
    set -- "$@" "--mkdir-agent-sha256=$mkdir_digest"
fi
if [ -n "$copy_tree_agent" ]; then set -- "$@" "--copy-tree-agent-sha256=$copy_tree_digest"; fi
if [ "$mode" = beta4 ]; then set -- --beta4; fi
python3 -B "$source/MacdroidBridgeApp/FinderBeta/write-beta-info.py" "$app/Contents/Info.plist" --personal "$@"
if [ "$mtp_trial" = 1 ] || [ "$file_preview" = 1 ] || [ "$large_trial" = 1 ]; then
    digest=$(/usr/bin/plutil -extract MountoraADBUploadAgentSHA256 raw "$app/Contents/Info.plist")
    pinned_agent=${MOUNTORA_BUILD_PINNED_ADB_AGENT:?set the path to the verified Android upload helper}
    test "$(/usr/bin/shasum -a 256 < "$pinned_agent" | cut -d ' ' -f 1)" = "$digest"
    /usr/bin/install -m 644 "$pinned_agent" "$resources/mountora-exclusive-upload-probe"
fi
/usr/bin/codesign --force --sign - --timestamp=none "$app"
/usr/bin/codesign --verify --strict --deep "$app"
if [ "$tree_trial" = 1 ]; then
    "$app/Contents/MacOS/MacdroidBridgeBeta" --offline-updater-check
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
