# Mountora Beta 9 · Recommended daily read-only build

**0.2.9 build 45** for Apple silicon and macOS 26 or later. This is the current read-only baseline. Stable v1.0 remains open.

[**Download Beta 9 DMG**](https://github.com/pramitm1910-droid/Mountora/releases/download/v0.1.0-beta.9/Mountora-Beta9-0.2.9-45-arm64.dmg) · [Original ZIP](https://github.com/pramitm1910-droid/Mountora/releases/download/v0.1.0-beta.9/Mountora-Beta9-0.2.9-45-arm64.zip) · [SHA-256 checksums](https://github.com/pramitm1910-droid/Mountora/releases/download/v0.1.0-beta.9/SHA256SUMS-Beta9.txt) · [Installation guide](https://github.com/pramitm1910-droid/Mountora/releases/download/v0.1.0-beta.9/INSTALLATION-Beta9.md)

The DMG enables Hardened Runtime for the Mac app, USB agent and DAV parser. Bundled Python retains its original ad hoc signing. Both packages are unnotarized. The installed DMG passed Finder browsing, size and SHA-256 comparison with previously verified 0-byte and 4,097-byte fixtures, and normal eject on the development Mac with a Galaxy S24 FE in Standard MTP. No ADB interface was present.

Browse Android storage in Finder, download a verified copy or verify a saved Finder copy. Standard MTP works with USB debugging off. Advanced and Hybrid require authorized ADB. Retained versions can be exported to the Mac. There is no automatic restore.

Android uploads, overwrites, edits, folder creation, rename, move and delete are disabled across all modes. Beta 8 remains a separate reliability preview with experimental writes. Beta 5 is the older read-only option.

**Test scope** — Samsung Galaxy S24 FE on the development Mac, Standard MTP with debugging off. Finder browsing, Finder and verified copies of 0-byte and 4,097-byte disposable files matched in size and SHA-256. Normal eject removed the volume and listener. Motorola descriptor selection was checked offline only. Other devices and Macs remain unqualified.

**Installation** — Ad hoc signed, unnotarized, manual updates only. Independent clean-Mac testing pending. Check SHA256SUMS-Beta9.txt before opening and follow INSTALLATION-Beta9.md. Keep originals. Interrupted Finder streams above 16 MiB may leave incomplete copies.

**Provenance** — The public tag records release metadata on top of 6205acb. The binary came from a separate local source revision 9cfa8ebcc31b77612c6798fe20e247ef8f9ec431, downloads-only configuration. The original tag predates the [build 45 source import](releases/beta9/source) on main. See [build instructions](BUILD.md) and [input hashes](releases/beta9/SHA256SUMS).

DMG SHA-256 `60c77a02cfbccf925372883ec4f8bbde6fe4e363d494e04ab73ebcc00769ce84`

Original ZIP and its executables

```
7e318f4712465065ec3780fa5f17681d6c718d819877c4d717ee64ee0e917414  MacdroidBridgeBeta
627802bdfa2a5ed2ab8f27a0d4e8a7353ff0996518e17ac1ab8a67f9aa2df324  MacdroidBridgePersonalAgent
a5ad12788cbdbc50fda8a957c92c2b1b436e8d3df6c90fd51af3e7f5ebd2d57a  Mountora-Beta9-0.2.9-45-arm64.zip
```
