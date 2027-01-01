<picture>
  <source media="(prefers-color-scheme: dark)" srcset="contour/dark.svg">
  <img alt="Mountora — Android storage in Finder" src="contour/light.svg" width="100%">
</picture>

# <img src="docs/website/mountora-mark.svg" alt="" width="31"> Mountora

Browse Android storage in Finder over USB. Standard MTP and Hybrid mount Android read-only. Advanced ADB supports direct uploads of new files from Finder. No account or telemetry is required.

[Compatibility](COMPATIBILITY.md) · [Setup guide](https://pramitm1910-droid.github.io/Mountora/guide.html) · [Architecture](docs/ARCHITECTURE.md)

> [!WARNING]
> **Beta 2 and Beta 3 upload safety.** Stop using Beta 2 (0.2.4 build 7) and Beta 3 (0.2.5 build 8) to upload files to Android via Finder. A file created at the same destination name by another app during an upload may be overwritten, even during small uploads. If an upload was interrupted or a file changed unexpectedly, stop writes to the affected folder, keep your originals, and verify the destination before retrying or deleting anything.

## Download stable · 0.2.10 build 51

[**Download the stable DMG**](https://github.com/pramitm1910-droid/Mountora/releases/download/v0.2.10/Mountora-0.2.10-51-arm64.dmg) · [SHA-256 checksums](https://github.com/pramitm1910-droid/Mountora/releases/download/v0.2.10/SHA256SUMS.txt) · [Installation guide](https://github.com/pramitm1910-droid/Mountora/releases/download/v0.2.10/INSTALLATION.md) · [Release notes](https://github.com/pramitm1910-droid/Mountora/releases/tag/v0.2.10)

**Ad hoc signed and unnotarized. Installation on an independent clean Mac has not been tested.** Requires Apple silicon and macOS 26 or later.

1. Verify the DMG against the SHA-256 checksum. Open the DMG, drag **Mountora.app** to **Applications**, and try to open the app.
2. If macOS blocks the verified app because it cannot verify the developer, go to **System Settings → Privacy & Security**, scroll to the Mountora notice, choose **Open Anyway**, then confirm with **Open**. [Apple’s instructions](https://support.apple.com/en-us/102445#openanyway)

- **Standard (MTP)** and **Hybrid** support browsing and downloads in Finder with read-only mounts.
- **Advanced (ADB)** supports new-file uploads after you authorize USB debugging and install the included helper. Copy nonempty files up to 8 MiB directly into **Phone → Download** without a session prompt. Overwrite, editing, rename, move, delete, and folder creation are disabled.

**Fresh Build 51 install verified on macOS 26.6.2 with a Galaxy S24 FE.** We reinstalled from the checksum-verified GitHub DMG. Open Anyway worked after we applied download quarantine and authenticated. Advanced ADB uploaded a new file in Finder without an enable-uploads prompt, and its SHA-256 matched the Mac original. Standard MTP stayed read-only and Finder disabled Paste. The Mac kept its existing Mountora preferences, and the phone already had the Android helper. [Test details](CHANGELOG.md#stable--0210-build-51--2027-01-01)

[![CI](https://github.com/pramitm1910-droid/Mountora/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/pramitm1910-droid/Mountora/actions/workflows/ci.yml)
[![CodeQL](https://github.com/pramitm1910-droid/Mountora/actions/workflows/security.yml/badge.svg?branch=main)](https://github.com/pramitm1910-droid/Mountora/actions/workflows/security.yml)

[MIT-licensed source](LICENSE) · [macOS 26 and Apple silicon](COMPATIBILITY.md)

[Website](https://pramitm1910-droid.github.io/Mountora/) · [Guide](https://pramitm1910-droid.github.io/Mountora/guide.html) · [Compatibility](COMPATIBILITY.md) · [Release history](CHANGELOG.md)

[Build 51 source](https://github.com/pramitm1910-droid/Mountora/tree/v0.2.10) · [Build 51 build instructions](https://github.com/pramitm1910-droid/Mountora/blob/v0.2.10/BUILD.md) · [Build 45 source](releases/beta9/source) · [Release provenance](BETA-9.md) · [Earlier read-only Beta 5](https://github.com/pramitm1910-droid/Mountora/releases/tag/v0.1.0-beta.5)

## Beta 9 read-only rollback · 0.2.9 build 45

[DMG](https://github.com/pramitm1910-droid/Mountora/releases/download/v0.1.0-beta.9/Mountora-Beta9-0.2.9-45-arm64.dmg) · [Original ZIP](https://github.com/pramitm1910-droid/Mountora/releases/download/v0.1.0-beta.9/Mountora-Beta9-0.2.9-45-arm64.zip) · [SHA-256 checksums](https://github.com/pramitm1910-droid/Mountora/releases/download/v0.1.0-beta.9/SHA256SUMS-Beta9.txt) · [Installation guide](https://github.com/pramitm1910-droid/Mountora/releases/download/v0.1.0-beta.9/INSTALLATION-Beta9.md) · [Release notes](https://github.com/pramitm1910-droid/Mountora/releases/tag/v0.1.0-beta.9)

**Free (₹0).** No Android companion app or root is required.

- **Standard (MTP)** uses USB File Transfer through Finder with no USB debugging.
- **Advanced (ADB)** browses primary shared storage and downloads through Finder. Requires Google-signed Platform-Tools, USB debugging, and authorization for this Mac.
- **Hybrid** uses MTP for browsing and can use authorized ADB for eligible repeat reads. MTP is available without ADB. Retry an incomplete copy after an interrupted ADB transfer.

All three modes mount Android storage read-only. Downloads were verified by SHA-256 in acceptance testing. Upload, overwrite, delete, move, and rename are disabled. Folder creation and edits are also disabled. Keep originals and use Download a Verified Copy for important files. Interrupted Finder streams above 16 MiB may be incomplete.

1. On an Apple silicon Mac running macOS 26 or later, verify the selected asset against the Beta 9 SHA-256 checksum above.
2. Eject the previous mount and quit the older Mountora. Open the DMG or expand the ZIP. Move **Mountora Read Only 45.app** to Applications or `~/Applications`. Eject the disk image if used and open the installed app.
3. The app is ad hoc signed and unnotarized. If macOS blocks it because the developer cannot be verified, follow the [app-specific Open Anyway instructions from Apple](https://support.apple.com/en-us/102445#openanyway) after verifying the download.

Install Beta 9 separately alongside earlier versions and keep their preferences and rollback data. Updates are manual. Run one Mountora version at a time.

## Edit a Copy in development builds

In a downloads-only build from the current source, choose **Install Edit a Copy Quick Action…** in Mountora. In Finder, select one file on the Mountora volume and choose **Quick Actions → Edit a Copy**. Supported text documents assigned to TextEdit open there automatically. For other files, Mountora reveals the verified Mac copy so you can choose an editor.

Recover or export saved copies through **Local Edits**, even after disconnecting Android. Edits stay on the Mac. **Export a Copy** requires a destination that supports hard links so Mountora can preserve any existing file. For an exFAT drive, export to an APFS folder on your Mac first and then copy the exported file to the drive in Finder.

## Beta 8 Finder reliability preview · 0.2.9 build 34

Beta 8 improves Standard MTP startup diagnostics, Finder eject after USB disconnect, and interrupted-copy reporting. Finder deletion, move, and rename on Android are disabled.

[Beta 8 prerelease](https://github.com/pramitm1910-droid/Mountora/releases/tag/v0.1.0-beta.8) · [Installation](https://github.com/pramitm1910-droid/Mountora/releases/download/v0.1.0-beta.8/INSTALLATION.md) · [Source and build instructions](BUILD.md#beta-8--standalone-file-management-preview)

## Beta 7 experimental file management · 0.2.9 build 33

The separate preview starts read-only. Advanced and Hybrid support opt-in ADB uploads for disposable, nonempty .bin files up to 8 MiB. Standard native MTP uploads are disabled. Interruptions may leave incomplete files. Every deletion requires separate confirmation and authorized ADB. Deletion is permanent and a same-path replacement can race the final check. The app is ad hoc signed and unnotarized. Independent second-Mac installation remains pending.

[Beta 7 prerelease](https://github.com/pramitm1910-droid/Mountora/releases/tag/v0.1.0-beta.7) · [Install and set up the versioned helper](https://github.com/pramitm1910-droid/Mountora/releases/download/v0.1.0-beta.7/INSTALLATION.md) · [Frozen Beta 7 source](https://github.com/pramitm1910-droid/Mountora/tree/v0.1.0-beta.7)

## Beta 6 experimental deletion · 0.2.9 build 19

[Beta 6 prerelease and downloads](https://github.com/pramitm1910-droid/Mountora/releases/tag/v0.1.0-beta.6) · Apple silicon · macOS 26 or later · Unnotarized

Beta 6 starts read-only and offers a separate opt-in session for deletion of disposable files. Each file requires its own confirmation and authorized USB ADB. Deletion is permanent, with no undo, and a same-path replacement can still race the final check. Uploads and other write operations are disabled. Independent second-Mac installation testing is pending.

## Historical Beta 4 · 0.2.9 build 12

[Beta 4 release and downloads](https://github.com/pramitm1910-droid/Mountora/releases/tag/v0.1.0-beta.4) · [Beta 4 notes, installation, and Beta 3 migration](docs/BETA-4.md) · [Beta 4 compatibility](COMPATIBILITY.md#beta-4-preview)

## Older Beta 3 and Beta 2

<!-- mountora-beta:start -->
<!-- mountora-managed-tag:v0.1.0-beta.3 -->
[Download older Beta 3](https://github.com/pramitm1910-droid/Mountora/releases/download/v0.1.0-beta.3/Mountora-Beta-Installer.zip)

**Mountora 0.2.5 build 8** · [Installer ZIP](https://github.com/pramitm1910-droid/Mountora/releases/download/v0.1.0-beta.3/Mountora-Beta-Installer.zip) · [Source ZIP](https://github.com/pramitm1910-droid/Mountora/releases/download/v0.1.0-beta.3/Mountora-source.zip) · [SHA-256 checksums](https://github.com/pramitm1910-droid/Mountora/releases/download/v0.1.0-beta.3/FINAL-SHA256SUMS) · [Beta release notes](https://github.com/pramitm1910-droid/Mountora/releases/tag/v0.1.0-beta.3)
[Release v0.1.0-beta.3](https://github.com/pramitm1910-droid/Mountora/releases/tag/v0.1.0-beta.3)
<!-- mountora-beta:end -->

### Beta 3 features

- Browse and copy files to and from compatible Android devices through Finder.
- See the device name and connection status in the Mountora menu.
- Check for signed beta updates manually from build 8. The installer preserves the previous version for rollback.

![Mountora Beta installer with Install Candidate and recovery controls](docs/website/installer-beta.png)

*Actual installer UI captured with an empty, isolated installation store.*

### Install, update or remove Beta 3

1. Use an Apple silicon Mac on **macOS 26 or later** and a data-capable USB cable. Unlock Android and select **File Transfer (MTP)**.
2. Download the **installer ZIP** and compare its SHA-256 against the checksum file. The **source ZIP** is for building Mountora.
3. Disconnect Android, quit any previous Mountora and open the verified installer. Choose **Install Candidate** or **Upgrade Candidate**, then **Open Menu Bar Beta**. The app is ad hoc signed and unnotarized. Follow the [app-specific macOS approval instructions](https://pramitm1910-droid.github.io/Mountora/guide.html#installation). Independent clean-Mac acceptance is pending.
4. Reconnect Android and open **Locations** in Finder. Finish copies before ejecting and unplugging.

**Update:** Build 7 and earlier need a one-time manual upgrade. Beta 3 supports compatible signed updates. Install Beta 4 manually alongside it. Its in-app updater cannot install build 12. **Remove or roll back:** Finish copying, eject, unplug, quit Mountora and reopen the installer. Choose **Uninstall** or **Rollback**. [Updating and recovery](https://pramitm1910-droid.github.io/Mountora/guide.html#updater)

### Earlier beta compatibility and limits

- Verified Finder MKV round trips on **Samsung Galaxy S24 FE (SM-S721B)** and **OPPO CPH2603**. Other models and storage configurations require separate evidence.
- See the upload-safety warning above. Keep original files and verify important downloads by SHA-256.
- If a transfer stalls, cancel it, eject and reconnect before checking the destination. If Android only charges, check the cable and USB mode. [Troubleshooting](https://pramitm1910-droid.github.io/Mountora/guide.html#troubleshooting)
- [Build 3 was withdrawn](https://github.com/pramitm1910-droid/Mountora/releases/tag/v0.1.0-beta.1). Pause transfers on that build and keep originals.

## Architecture and contributing

Start with the [stable v1.0 tracker (#19)](https://github.com/pramitm1910-droid/Mountora/issues/19) to find the highest-priority blockers and suggested first contributions.

```mermaid
flowchart LR
    Finder <-->|Loopback WebDAV| Service[Local WebDAV service]
    Service <-->|Bounded IPC| Agent[Swift USB agent]
    Agent <-->|USB MTP| Android[Android storage]
    Menu[Mountora menu] -->|Owns session lease| Service
    Menu -->|Manual signed update check| Releases[Official GitHub releases]
    Releases -->|Verified installer| Installer[Upgrade and rollback]
```

[Architecture](docs/ARCHITECTURE.md) · [Build and verify](BUILD.md) · [Benchmarks and fixtures](docs/MAINTAINERS.md) · [Roadmap](ROADMAP.md) · [Contribute](CONTRIBUTING.md) · [Compatibility reports](https://github.com/pramitm1910-droid/Mountora/issues/new?template=compatibility.yml) · [Discussions](https://github.com/pramitm1910-droid/Mountora/discussions) · [Security](SECURITY.md)

The [MIT license](LICENSE) covers eligible first-party code and documentation. Original branding is reserved. See the [license scope](legal/FIRST-PARTY-LICENSE.txt) and [third-party notices](legal/THIRD-PARTY-NOTICES.md). © 2026 Pramit M.
