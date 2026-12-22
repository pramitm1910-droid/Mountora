# Mountora Beta 10 · 0.2.9 build 46

Recommended read-only beta for Apple silicon and macOS 26 or later. Build 46 keeps Open in Finder and Eject at the top level. Verification & Recovery contains verified downloads, saved-copy verification, retained-copy export and Download Help. The 16 MiB streaming guidance is in Download Help. An incomplete transfer still shows a warning.

Android uploads, overwrites, edits, rename, move, delete and folder creation are disabled in every mode. Recovery exports to the Mac only.

On a Galaxy S24 FE in Standard MTP with USB debugging off, Finder browsing passed. Download a Verified Copy saved both disposable fixtures (0 and 4,097 bytes), which matched the recorded SHA-256 hashes. Normal eject removed the volume and closed the listener. The development Mac was used. Independent clean-Mac testing is pending.

The DMG ships an ad hoc signed, unnotarized app. The Mac executable and native helpers have Hardened Runtime enabled. Bundled Python retains its original signing. Verify SHA256SUMS before opening the DMG and see INSTALLATION.md. Beta 9 remains available for rollback.

## Source and packaging

The release tag records the menu patch against the [Beta 9 snapshot](https://github.com/pramitm1910-droid/Mountora/tree/main/releases/beta9/source). Apply the patch to a copy of that snapshot with `patch -p1 < FinderBeta.patch` from the source root. The package uses the Beta 9 downloads-only compile configuration and unchanged Beta 9 DMG resources, with the app executable rebuilt from the patched source. The bundle version is 46, both bundle names are Mountora, and it uses manual updates.
