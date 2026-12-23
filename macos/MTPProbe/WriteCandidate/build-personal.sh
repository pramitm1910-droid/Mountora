#!/bin/sh
set -eu
target=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
cd "$target"
output=$1
shift
set -- "$@"
for file in ../Sources/MTPProbeLib/*.swift; do
    case "$file" in */MTPFolderBrowserMetadataSource.swift) ;; *) set -- "$@" "$file";; esac
done
/usr/bin/swiftc -O "$@" NativeWrites.swift FramedWriteTransport.swift UploadDataPhase.swift     CandidateWriteWorker.swift OrdinaryFinderBoundary.swift GuardedHardwareHost.swift GuardedWitness.swift     USBWriteSession.swift CandidateUSBInterface.swift OrdinaryFinderBudget.swift RetainedCopyExport.swift PersonalUSBMain.swift -o "$output"
