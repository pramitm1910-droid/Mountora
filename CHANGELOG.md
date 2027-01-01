# Mountora changelog

[Download Mountora stable · 0.2.10 build 51](https://github.com/pramitm1910-droid/Mountora/releases/tag/v0.2.10). Earlier builds are historical records. The build 3 installer was withdrawn.

Mountora began as MacdroidBridge. The milestones below summarize checkpoints backed by repository or archive records. Source dates refer to commits. Package dates refer to retained archives. Public release times come from GitHub and are given in UTC. A version number by itself does not establish a public release.

## Stable · 0.2.10 build 51 · 2027-01-01

[DMG](https://github.com/pramitm1910-droid/Mountora/releases/download/v0.2.10/Mountora-0.2.10-51-arm64.dmg) · [SHA-256 checksums](https://github.com/pramitm1910-droid/Mountora/releases/download/v0.2.10/SHA256SUMS.txt) · [Installation guide](https://github.com/pramitm1910-droid/Mountora/releases/download/v0.2.10/INSTALLATION.md) · [Release notes](https://github.com/pramitm1910-droid/Mountora/releases/tag/v0.2.10) · [Tagged source](https://github.com/pramitm1910-droid/Mountora/tree/v0.2.10)

Advanced (ADB) now accepts new-file uploads directly from Finder once USB debugging is authorized and the included helper is installed. The limit is 8 MiB per nonempty file in **Phone → Download**. Overwrite, editing, rename, move, delete, and folder creation are disabled. Standard (MTP) and Hybrid mount Android read-only.

We removed the previous app and reinstalled Build 51 from the checksum-verified GitHub DMG. The test used macOS 26.6.2 and a Samsung Galaxy S24 FE. Mountora preferences, USB debugging authorization, and the Android upload helper were already in place.

- **Open Anyway.** We applied download quarantine to test first launch. macOS blocked the app and opened it after we chose Open Anyway and authenticated. Gatekeeper stayed enabled.
- **Advanced (ADB).** Finder uploaded a new file without an enable-uploads prompt. The Android copy matched the Mac original by SHA-256.
- **Standard (MTP).** After a USB reconnect, Android mounted read-only. Finder disabled Paste, direct file creation returned a read-only filesystem error, and the test file was absent on Android.

The DMG is **ad hoc signed and unnotarized**. **Installation on an independent clean Mac has not been tested.**

1. Verify the DMG's SHA-256 against the release manifest. Open the DMG, drag **Mountora.app** to **Applications**, and try to open it.
2. If macOS blocks the verified app because it cannot verify the developer, open **System Settings → Privacy & Security**, scroll to the Mountora notice, choose **Open Anyway**, then confirm with **Open**. [Apple’s instructions](https://support.apple.com/en-us/102445#openanyway)

## Stable · 0.2.9 build 49 · 2026-12-31

[DMG](https://github.com/pramitm1910-droid/Mountora/releases/download/v0.2.9/Mountora-0.2.9-49-arm64.dmg) · [SHA-256 checksums](https://github.com/pramitm1910-droid/Mountora/releases/download/v0.2.9/SHA256SUMS.txt) · [Installation guide](https://github.com/pramitm1910-droid/Mountora/releases/download/v0.2.9/INSTALLATION.md) · [Release notes](https://github.com/pramitm1910-droid/Mountora/releases/tag/v0.2.9) · [Tagged source](https://github.com/pramitm1910-droid/Mountora/tree/v0.2.9)

Standard MTP and Hybrid mount Android storage read-only. Advanced ADB supports opt-in uploads of new, nonempty files up to 8 MiB into **Phone → Download** after USB debugging is authorized and the upload helper is installed. Overwrite, editing, rename, move, delete, and folder creation are disabled.

On a Samsung Galaxy S24 FE with macOS 26.6.2, the live Finder tests used the packaged Build 49 service and a separate test launcher on the development Mac.

- **New ADB upload.** Finder copied a disposable file to Android, and the phone's SHA-256 matched the Mac original.
- **ADB overwrite protection.** Finder refused a same-name replacement with a permissions error. The Android original's SHA-256 stayed the same.
- **Standard MTP.** Finder browsed a read-only mount and disabled Paste. A direct file creation failed with a read-only filesystem error, and the fixture was absent on Android.

The DMG is **ad hoc signed and unnotarized**. Installation on an independent clean Mac and startup through the app menu have not been verified. Verify the checksum before opening the DMG. If macOS blocks the verified app, the installation guide describes the app-specific **Open Anyway** steps.

## Beta 9 · 0.2.9 build 45

[**Download Beta 9 DMG**](https://github.com/pramitm1910-droid/Mountora/releases/download/v0.1.0-beta.9/Mountora-Beta9-0.2.9-45-arm64.dmg) · [Original ZIP](https://github.com/pramitm1910-droid/Mountora/releases/download/v0.1.0-beta.9/Mountora-Beta9-0.2.9-45-arm64.zip) · [SHA-256 checksums](https://github.com/pramitm1910-droid/Mountora/releases/download/v0.1.0-beta.9/SHA256SUMS-Beta9.txt) · [Installation guide](https://github.com/pramitm1910-droid/Mountora/releases/download/v0.1.0-beta.9/INSTALLATION-Beta9.md)

Read-only in every mode. The DMG enables Hardened Runtime for the Mac app, USB agent and DAV parser. Bundled Python retains its original ad hoc signing. Both packages are unnotarized. See [test scope](BETA-9.md).

## Public builds and source

| GitHub release | App version | Build | Source and distribution |
| --- | --- | ---: | --- |
| [Beta 8](https://github.com/pramitm1910-droid/Mountora/releases/tag/v0.1.0-beta.8) | 0.2.9 | 34 | [Tagged source](https://github.com/pramitm1910-droid/Mountora/tree/v0.1.0-beta.8) and [build instructions](BUILD.md). |
| [Beta 7](https://github.com/pramitm1910-droid/Mountora/releases/tag/v0.1.0-beta.7) | 0.2.9 | 33 | [Audited source snapshot](https://github.com/pramitm1910-droid/Mountora/tree/v0.1.0-beta.7). |
| [Beta 6](https://github.com/pramitm1910-droid/Mountora/releases/tag/v0.1.0-beta.6) | 0.2.9 | 19 | [Audited source snapshot](https://github.com/pramitm1910-droid/Mountora/tree/v0.1.0-beta.6). |
| [Beta 5](https://github.com/pramitm1910-droid/Mountora/releases/tag/v0.1.0-beta.5) | 0.2.9 | 13 | Read-only release ZIP and checksum. The GitHub tag records publication. |
| [Beta 4](https://github.com/pramitm1910-droid/Mountora/releases/tag/v0.1.0-beta.4) | 0.2.9 | 12 | Release ZIP, checksum and [build notes](docs/BETA-4.md). The GitHub tag records publication. |
| [Beta 3](https://github.com/pramitm1910-droid/Mountora/releases/tag/v0.1.0-beta.3) | 0.2.5 | 8 | [Source ZIP](https://github.com/pramitm1910-droid/Mountora/releases/download/v0.1.0-beta.3/Mountora-source.zip). |
| [Beta 2](https://github.com/pramitm1910-droid/Mountora/releases/tag/v0.1.0-beta.2) | 0.2.4 | 7 | [Source ZIP](https://github.com/pramitm1910-droid/Mountora/releases/download/v0.1.0-beta.2/Mountora-source.zip). |
| [Beta 1](https://github.com/pramitm1910-droid/Mountora/releases/tag/v0.1.0-beta.1) | 0.2 | 3 | Installer withdrawn. See the historical provenance below. |

## 0.2.9 build 34 · Beta 8 Finder reliability prerelease

- Standard MTP preserves session ownership after a failed OpenSession and distinguishes send and response timeouts. Five Samsung Galaxy S24 FE reconnections mounted read-only without timeouts. [#12](https://github.com/pramitm1910-droid/Mountora/issues/12)
- Finder eject recovers from a busy mount after USB disconnect. A physical unplug during a copy produced Finder error −36. Normal eject succeeded after the busy hold was released, and Mountora closed the old listener. [#13](https://github.com/pramitm1910-droid/Mountora/issues/13)
- WebDAV validates streamed reads before completing the body. In an offline Finder test, the interrupted copy returned error −8084 and left no destination file. The control copy matched 16,777,216 bytes and SHA-256. [#14](https://github.com/pramitm1910-droid/Mountora/issues/14)

Finder deletion, move and rename on Android are disabled while source identity protection remains open. [#15](https://github.com/pramitm1910-droid/Mountora/issues/15)

## 0.2.9 build 33 · Beta 7 experimental file management prerelease

The separate preview starts read-only. Advanced and Hybrid support opt-in ADB uploads for disposable, nonempty .bin files up to 8 MiB. Standard native MTP uploads are disabled. Interruptions may leave incomplete files. Every deletion requires separate confirmation and authorized ADB. Deletion is permanent and a same-path replacement can race the final check. The app is ad hoc signed and unnotarized. Independent second-Mac installation remains pending.

The versioned Android helper can coexist with existing versions. One physical Samsung Hybrid Finder upload passed on the exact candidate. [Release](https://github.com/pramitm1910-droid/Mountora/releases/tag/v0.1.0-beta.7) · [Installation and helper setup](https://github.com/pramitm1910-droid/Mountora/releases/download/v0.1.0-beta.7/INSTALLATION.md)

## 0.2.9 build 19 · Beta 6 experimental deletion prerelease

[Release and checksum](https://github.com/pramitm1910-droid/Mountora/releases/tag/v0.1.0-beta.6). The frozen Build 19 app adds per-session, ADB-authorized deletion for disposable files, with a separate confirmation of the filename, Android path and size for each file. Deletion is permanent and a same-path replacement can still race the final check. Uploads are disabled. The app is ad hoc signed and unnotarized. Independent second-Mac installation testing is pending.

## 0.2.5 build 8 · Public beta.3

Adds **Check for Updates…**, a manual check of official GitHub releases. Mountora verifies Ed25519-signed metadata, the exact installer asset and SHA-256 before opening a compatible upgrade. The existing installer retains rollback and requires user confirmation. Finish copies, eject, disconnect Android and resolve uncertain writes before upgrading. Build 7 requires a manual upgrade to this first updater-enabled release. The upload ceiling, sparse-file limitation and Gatekeeper protections carry forward.

## Development checkpoints, October–December 2026

| Date | Source checkpoint | Changes and limits |
| --- | --- | --- |
| 2026-10-10 | `cb811811` | Initial project commit. No installer or public release recorded. |
| 2026-10-24 | `73acf20f` | Read-only FSKit M0A prototype and path resources. |
| 2026-10-28 | `5d018bac`, `4118d447`, `0414b4c6` | MTP and USB foundations, Finder WebDAV and device metadata integration. These were development checkpoints. |
| 2026-11-08 | `eb3b0dd3`, `ab6d5d47` | M12.37 candidate and bounded M12.38 hardware validation. The retained manifest digest was `085ad15afdeaa107e1d6459b3ef72111bc697ace33f3378329b12af3d1246fa3`. The candidate was ad hoc signed and had no general distribution qualification. |
| 2026-12-11 | `eaa9157a`, `f5f9a28e`, `255b7d17`, `0cdfad00` | Finder 0.2 build 2 source snapshot, private review and candidate hardening, plus bounded directory streaming. No public release or verified matching build 2 installer date or checksum is recorded here. |

No independently identifiable Finder build 1 package, hash or release date was verified. These prototype references do not assign that build number retroactively.

## 0.2 build 3 · Public beta.1, withdrawn

Packaged 2026-12-12. [v0.1.0-beta.1 and integrity warning](https://github.com/pramitm1910-droid/Mountora/releases/tag/v0.1.0-beta.1), published at 07:53:33 UTC. Mountora branding and public installer packaging were introduced at source checkpoint `e44d8731b0b5b2e7546b7839515d1e677108c07d`. The distribution tag is a historical publication checkpoint separate from the installer source.

Finder could report error −36 or leave an incomplete or misleading transfer result. The installer download was withdrawn. Keep original files and verify previous copies. Archived installer SHA-256 `5884bacc2b012162a11f62d20982e92bfd1b331a6ed2d0d3a8ad6f5018bea068`.

## 0.2.1 build 4 · Local evaluation, 2026-12-12

Installer upgrade and recovery checks, fixes for MKV verification and directory delivery, grouped reads and overlap between input and USB writes. The mutation fence blocks unsafe continuation after an uncertain native write. The final verification package used application source `009d9e1f0140d333aac35bca330b801f344ddb3e`. Device-restricted large-file diagnostics were separate from ordinary upload admission. No public release or independent clean-Mac acceptance.

The following digests identify distinct retained build 4 installer variants. They have no download links.

| Variant | SHA-256 |
| --- | --- |
| Fenced | `6db40b676a06108cbd48b13aecc5b717d809b9d36e86b2123633cf08e5473779` |
| Evaluation | `431db944b41006c32504009a34308cd51dd45a726b9f7d0ddbd3d7ad464ef401` |
| Performance | `c75c271ac0f3be09a1224aa0ff94efd37e5fb59ba7e81096489e330dd18289f5` |
| Pipelined | `d4a129f0df5a8e5273f79de03eab6dcb142db07e1e52194dafd4b01124d58e6c` |
| Verification | `8fc3fbfd82d94828314958018986f831552a1a2e060139a6eaba3a4e8844dadc` |

## 0.2.2 build 5 · Local evaluation, 2026-12-12

Reported the verified USB link rate, paced read batches and passed 1 MiB and 100 MiB OPPO SHA-256 round trips. Uploads above 4 GiB−14 bytes remained disabled. Source reference `23ceecbf48da8c7a9786f5e543926865f413c583`. Archived installer SHA-256 `a5ddfa2892ceb3299a4adc34bf630188edf75fbf7c4b787f3b4b7235fa789f08`.

## 0.2.3 build 6 · Private verification, 2026-12-12

Added full chunked-body validation before native file creation, an artwork-free build path and a signed qualification for specific fixed storage. OPPO passed the ordinary 4 GiB−14 byte boundary and Samsung passed a qualified 10 GiB diagnostic. The qualification was local. The larger test used WebDAV and native readback. Sparse allocation remained unsupported. Source reference `50bb5f78c043982db72b8a867395e9bf2f33fb65`. Archived branded installer SHA-256 `dbe1818d76eb5bebc6eea0adebb22c28077bd5a08fcdd46623aef4ff7950eae2`.

## 0.2.4 build 7 · Public beta.2, previous release

Packaged 2026-12-12. [v0.1.0-beta.2](https://github.com/pramitm1910-droid/Mountora/releases/tag/v0.1.0-beta.2), published at 17:00:04 UTC. Added verified small-directory response caching, recognizable device names and Finder locations. The packaged runtime passed Finder MKV checks on Samsung and OPPO. The OPPO verified boundary was 4,294,967,282 bytes. Samsung’s qualified 10 GiB result remains engineering evidence. The shipped upload ceiling is 4 GiB−14 bytes and the public package includes no large-write qualification.

Sparse allocation, automatic transfer resume and in-place overwrite are unsupported. The installers are unnotarized. Independent clean-Mac acceptance, USB 3 and Windows performance remain pending.

[Published SHA256SUMS](https://github.com/pramitm1910-droid/Mountora/releases/download/v0.1.0-beta.2/SHA256SUMS) covers the branded installer, generic installer and exact source ZIP. The recommended branded installer digest is `0e38b5f62a940f542822d1abe0eec409319f4a8d95f82a6d30d5621407beb988`.

## Rights-cleared source references

The build inputs below were separately exported under the scoped MIT grant with third-party notices. Earlier commit IDs above record provenance. They do not grant rights to additional material in historical trees. Original artwork remains reserved.

| Build | Exported source revision | Source ZIP SHA-256 and availability |
| --- | --- | --- |
| 5 | `23ceecbf48da8c7a9786f5e543926865f413c583` | `4018d1a71a79c52556bdd69b98cb1b2e92c9d3a30a289d1460bf8e54fd36def9` · retained source reference |
| 6 | `50bb5f78c043982db72b8a867395e9bf2f33fb65` | `af9c2b1c76543f282fabf56775901662a76d17d7a9ec336ae13a14587a727a97` · retained source reference |
| 7 | `36cbabc6239ed8b8eb25d84f3fc460898dd8991a` | `0e9d2cf082c7a7abde4ba0e127e22f1755602e02a031dc114121f680fffa17fe` · [exact MIT source ZIP](https://github.com/pramitm1910-droid/Mountora/releases/download/v0.1.0-beta.2/Mountora-source.zip) and [public source tag](https://github.com/pramitm1910-droid/Mountora/tree/v0.1.0-beta.2) |
