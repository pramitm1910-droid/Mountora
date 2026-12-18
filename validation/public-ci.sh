#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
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
export PYTHONPATH="$PWD/macos/WebDAVPrototype:$PWD/macos/WebDAVPrototype/tests"
python3 -B -m unittest test_beta_session_recovery test_finder_ordinary_streaming test_personal_directory_cache
python3 -B - <<'PY'
import ast
from pathlib import Path
for root in ("macos", "scripts", "validation"):
    for file in Path(root).rglob("*.py"):
        ast.parse(file.read_bytes(), filename=str(file))
PY
finder=macos/MacdroidBridgeApp/FinderBeta
installer=macos/InstallerPreview/Isolated
/usr/bin/swiftc -typecheck -D PERSONAL_USE -D MOUNTORA_UPDATER -D MOUNTORA_INSTALL_INTERLOCK \
  -D PERSONAL_READ_ONLY -D MOUNTORA_DELETE_TRIAL -D MOUNTORA_UPLOAD_TRIAL -D MOUNTORA_FILE_MANAGEMENT_PREVIEW \
  "$finder/FinderBeta.swift" "$finder/FinderBetaStatus.swift" "$finder/FinderStopObserver.swift" \
  "$finder/PersonalAttachment.swift" "$finder/MountoraUpdater.swift" \
  "$installer/Installation.swift" "$installer/MountoraLauncher.swift" "$installer/UpdateActivation.swift" \
  macos/MTPProbe/Sources/MTPProbeLib/USBTargetSelection.swift macos/MTPProbe/Sources/MTPProbeLib/FinderUSBLease.swift
python3 -B "$finder/write-beta-info.py" "$scratch/Beta7.plist" \
  --personal --downloads --delete-trial --file-management-preview
test "$(/usr/bin/plutil -extract CFBundleShortVersionString raw "$scratch/Beta7.plist")" = 0.2.9
test "$(/usr/bin/plutil -extract CFBundleVersion raw "$scratch/Beta7.plist")" = 33
sh validation/test-mountora-updater.sh
