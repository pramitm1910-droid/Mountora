# Final Release Preparation

11 December 2026 • Private candidate • Owner approvals and public downloads are pending.

This is the previous integration record. See [current acceptance status](ACCEPTANCE-STATUS.md) for the refreshed 3.14.11 package and read-only session preparation.

## Candidate integration

The isolated worktree starts at the verified legal candidate and includes the current hardened reliability source snapshot. Its personal build retains the separate legal-review bundle identifiers, installer root, offline policy pages and versioned backup acknowledgment. It adds the hardened directory cache, storage display and Finder quota reporting, bounded USB/WebDAV request handling, and the guarded hardware validation path. The compiled ordinary release has no verified physical large-upload profile.

The standalone metadata-only validation app has a separate identifier, uses the native operation allowlist and carries the same legal pages. The launcher verifies the sealed app and its supplied executable hash, rejects the ordinary and mock bundles as staged hardware candidates, and verifies the existing daily bundle before handoff. It checks resource limits, USB absence, exclusive ownership and verified restoration. Running its live lane requires a physical connect, inspection, native eject and disconnect. The helper and launcher bind refresh, remount and eject to the session and current mount ID. The private HTTP server supplies completed response evidence to the launcher for the readback gate. The guarded write lane requires a trusted signature, the bound receipt, four original observations, the process handoff and a forward-permission pipe. Its review build has no provisioned approval public key, so it cannot arm physical writes. Neither lane installs over the daily beta.

## Previously skipped WebDAV coverage

The skips came from three Swift fixture binaries missing at discovery. The affected test classes are shown below.

| Fixture | Test classes | Tests |
| --- | --- | ---: |
| Mock USB worker | FinderTests, MixedDeviceStorageTests, NativeMockDAVTests, SessionRecoveryTests, StreamingTests | 31 |
| Guarded host fixture | GuardedHostSmokeTests | 3 |
| USB adapter fixture | GuardedUSBHTTPTests | 3 |
| Total | Seven fixture-dependent classes | 37 |

Built all three fixtures and ran the integrated suite. Result excerpt follows.

```text
Ran 424 tests in 76.013s
OK
```

The runner fails if any test skips. It exercised the 37 fixture-dependent tests, including Finder requests and sidecars, mock USB and session recovery, streaming, mixed-device storage, guarded host sequencing and the USB adapter bridge. Large transfers in this suite use synthetic content and a simulated USB transport.

```sh
sh validation/verify-webdav-offline.sh
PYTHONPATH="$PWD/validation:$PWD/macos/WebDAVPrototype" python3 -B -m unittest discover -s validation -v
```

## Hardware launcher and offline checks

- Twenty launcher tests passed. They cover guarded handoff and receipts, startup fencing, rollback to the daily process after verified cleanup, resource and timeout cases, and empty or nested USB registry reports.
- The metadata-only mock allowed directory and capacity reporting and rejected content reads and mutations. The staged hardware app passed its strict signature, executable pin, bundle identity and native mode checks. Verification rejected an incorrect pin and the write-capable bundle.
- The real disconnected preflight initially stopped at the existing memory-pressure guard. A retry passed after the build and test workload had finished. macOS detected no attached Samsung device. No physical Finder session or device mutation took place.
- Offline capacity and directory tests passed with up to 10,000 synthetic entries, cache reuse and expiry, a failed enumeration surfaced as unavailable, and separate 64-bit storage reports. The Finder mock exercised mutations, refresh, remount, readback, explicit retry and eject.
- One AppKit installer lifecycle test, eight isolated state tests and one packaged mock rollback lifecycle passed. The guarded rehearsal used Finder on a private NetFS mount with mock USB. It reproduced the stale zero-byte size, observed the refreshed 524,288-byte file, covered the entire returned file from a fresh mount, and verified the 129-command cleanup and eject sequence. A 65,536-byte read at the 4 GiB boundary used synthetic device data.

Build the metadata-only app with an empty local output directory and the verified CPython 3.13.13 framework:

```sh
mkdir /absolute/new/metadata-output
MACDROIDBRIDGE_PYTHON_FRAMEWORK=/Library/Frameworks/Python.framework/Versions/3.13 \
  sh macos/MacdroidBridgeApp/FinderBeta/build-personal.sh /absolute/new/metadata-output metadata
```

Use `python3 -B validation/run-read-only-finder.py --help` for staged verification, disconnected preflight and the explicit live lane that creates a private evidence file. The live lane expects one bounded, newline-terminated report with folder counts and timings, Android storage comparisons, and the Finder Locations and eject observations. Current physical validation remains pending.

## Artifacts and preservation

- Final arm64 app and GUI installer signatures and archive SHA-256 checks passed. The 57 payload files matched the installer’s sealed manifest and the tar byte for byte. The candidate carries version-matched Python, Expat and HACL notices and retains the previous private-path and secret scan. The candidate uses ad hoc signatures and has no Apple notarization.
- The live site still serves the disabled stable and beta controls. The repository returned zero public releases. The candidate serves its owner-review drafts and embeds the same documents inside the app and installer.
- All four existing personal release inventories and both frozen M12.56 manifests matched their hashes in place. The candidate did not write to the preserved installation or change its startup registration.
- [Owner decision sheet](OWNER-DECISIONS.md), [licensing drafts](SOFTWARE-LICENSE-OPTIONS.md) and [ranked names](NAME-SHORTLIST.md) are private review materials. No name, license or publication is approved by this package.
