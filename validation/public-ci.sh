#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
python3 -B validation/test-conditional-mutations.py
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
(
  cd macos/MTPProbe/WriteCandidate
  /usr/bin/swiftc -O ../Sources/MTPProbeLib/MTPConstants.swift ../Sources/MTPProbeLib/MTPPacket.swift \
    ../Sources/MTPProbeLib/USBTargetSelection.swift NativeWrites.swift FramedWriteTransport.swift \
    UploadDataPhase.swift GuardedHardwareHost.swift GuardedWitness.swift CandidateWriteWorker.swift \
    OrdinaryFinderBoundary.swift MockUSBWriteSession.swift MockUSBWorker.swift -o "$scratch/mock-usb-worker"
)
export MACDROIDBRIDGE_MOCK_USB_WORKER="$scratch/mock-usb-worker"
"$MACDROIDBRIDGE_MOCK_USB_WORKER" verify-source-guard
"$MACDROIDBRIDGE_MOCK_USB_WORKER" verify-native-upload
export PYTHONPATH="$PWD/macos/WebDAVPrototype:$PWD/macos/WebDAVPrototype/tests"
python3 -B -m unittest test_source_identity test_beta_session_recovery test_finder_ordinary_streaming test_personal_directory_cache
python3 -B - <<'PY'
import ast
from pathlib import Path
for root in ("macos", "scripts", "validation"):
    for file in Path(root).rglob("*.py"):
        ast.parse(file.read_bytes(), filename=str(file))
PY
python3 -B -m unittest test_download_integrity test_upload_recovery test_verified_download
finder=macos/MacdroidBridgeApp/FinderBeta
installer=macos/InstallerPreview/Isolated
/usr/bin/swiftc -typecheck -D PERSONAL_USE -D MOUNTORA_UPDATER -D MOUNTORA_INSTALL_INTERLOCK \
  -D PERSONAL_READ_ONLY -D MOUNTORA_UPLOAD_TRIAL -D MOUNTORA_FILE_MANAGEMENT_PREVIEW \
  "$finder/FinderBeta.swift" "$finder/FinderBetaStatus.swift" "$finder/FinderStopObserver.swift" \
  "$finder/PersonalAttachment.swift" "$finder/MountoraUpdater.swift" \
  "$installer/Installation.swift" "$installer/MountoraLauncher.swift" "$installer/UpdateActivation.swift" \
  macos/MTPProbe/Sources/MTPProbeLib/USBTargetSelection.swift macos/MTPProbe/Sources/MTPProbeLib/FinderUSBLease.swift
python3 -B "$finder/write-beta-info.py" "$scratch/Beta8.plist" \
  --personal --downloads --delete-trial --file-management-preview
test "$(/usr/bin/plutil -extract CFBundleShortVersionString raw "$scratch/Beta8.plist")" = 0.2.9
test "$(/usr/bin/plutil -extract CFBundleVersion raw "$scratch/Beta8.plist")" = 34
sh validation/test-mountora-updater.sh

# Check the frozen release independently of the development tree.
(
  cd releases/beta9/source
  shasum -a 256 -c ../SHA256SUMS
  # Hosted runners lack the reviewed runtime. Compile the actual read-only
  # targets offline without packaging a substitute Python framework.
  sh macos/MTPProbe/WriteCandidate/build-personal.sh "$scratch/beta9-agent" -D PERSONAL_READ_ONLY
  test "$("$scratch/beta9-agent" --mode-check)" = downloads-only
  /usr/bin/swiftc -parse-as-library -D PERSONAL_USE -D MOUNTORA_UPDATER \
    -D MOUNTORA_INSTALL_INTERLOCK -D PERSONAL_READ_ONLY -D BUNDLED_PYTHON \
    "$finder/FinderBeta.swift" "$finder/FinderBetaStatus.swift" "$finder/FinderStopObserver.swift" \
    "$finder/PersonalAttachment.swift" "$finder/MountoraUpdater.swift" \
    "$installer/Installation.swift" "$installer/MountoraLauncher.swift" "$installer/UpdateActivation.swift" \
    macos/MTPProbe/Sources/MTPProbeLib/USBTargetSelection.swift macos/MTPProbe/Sources/MTPProbeLib/FinderUSBLease.swift \
    -framework NetFS -o "$scratch/beta9-app"
  python3 -B "$finder/write-beta-info.py" "$scratch/Beta9.plist" --personal --downloads
  test "$(plutil -extract USBBackendKind raw "$scratch/Beta9.plist")" = downloads-only
)
