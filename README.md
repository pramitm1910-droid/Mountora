# <img src="docs/website/mark.svg" alt="" width="31"> Mountora

Browse compatible Android storage and copy files through Finder over USB. Mountora runs locally without accounts or telemetry.

<!-- mountora-beta:start -->
<!-- mountora-managed-tag:v0.1.0-beta.3 -->
[![Download Mountora Beta](https://img.shields.io/badge/Download-Mountora%20Beta-cc3928?style=for-the-badge&logo=apple)](https://github.com/pramitm1910-droid/Mountora/releases/download/v0.1.0-beta.3/Mountora-Beta-Installer.zip)

**Mountora 0.2.5 build 8** · [Installer ZIP](https://github.com/pramitm1910-droid/Mountora/releases/download/v0.1.0-beta.3/Mountora-Beta-Installer.zip) · [Source ZIP](https://github.com/pramitm1910-droid/Mountora/releases/download/v0.1.0-beta.3/Mountora-source.zip) · [SHA-256 checksums](https://github.com/pramitm1910-droid/Mountora/releases/download/v0.1.0-beta.3/FINAL-SHA256SUMS) · [Beta release notes](https://github.com/pramitm1910-droid/Mountora/releases/tag/v0.1.0-beta.3)
[![Release v0.1.0-beta.3](https://img.shields.io/badge/release-v0.1.0--beta.3-blue)](https://github.com/pramitm1910-droid/Mountora/releases/tag/v0.1.0-beta.3)
<!-- mountora-beta:end -->

[![CI](https://github.com/pramitm1910-droid/Mountora/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/pramitm1910-droid/Mountora/actions/workflows/ci.yml)
[![CodeQL](https://github.com/pramitm1910-droid/Mountora/actions/workflows/security.yml/badge.svg?branch=main)](https://github.com/pramitm1910-droid/Mountora/actions/workflows/security.yml)
[![MIT-licensed source](https://img.shields.io/badge/source-MIT-blue)](LICENSE)
[![macOS 26 and Apple silicon](https://img.shields.io/badge/macOS-26%2B%20%7C%20Apple%20silicon-24262c)](COMPATIBILITY.md)

[Website](https://pramitm1910-droid.github.io/Mountora/) · [Guide](https://pramitm1910-droid.github.io/Mountora/guide.html) · [Compatibility](COMPATIBILITY.md) · [Release history](CHANGELOG.md)

## What Mountora does

- Browse and copy files to and from compatible Android devices through Finder.
- See the device name and connection status in the Mountora menu.
- Check for signed beta updates manually from build 8. The installer preserves the previous version for rollback.

![Mountora Beta installer with Install Candidate and recovery controls](docs/website/installer-beta.png)

*Actual installer UI captured with an empty, isolated installation store.*

## Install, update or remove

1. Use an Apple silicon Mac on **macOS 26 or later** and a data-capable USB cable. Unlock Android and select **File Transfer (MTP)**.
2. Download the **installer ZIP** and compare its SHA-256 against the checksum file. The **source ZIP** is for building Mountora.
3. Disconnect Android, quit any previous Mountora and open the verified installer. Choose **Install Candidate** or **Upgrade Candidate**, then **Open Menu Bar Beta**. The app is ad hoc signed and unnotarized. Follow the [app-specific macOS approval instructions](https://pramitm1910-droid.github.io/Mountora/guide.html#installation). Independent clean-Mac acceptance is pending.
4. Reconnect Android and open **Locations** in Finder. Finish copies before ejecting and unplugging.

**Update:** Build 7 and earlier need a one-time manual upgrade. From build 8, use **Check for Updates…** for future signed releases. **Remove or roll back:** Finish copying, eject, unplug, quit Mountora and reopen the installer. Choose **Uninstall** or **Rollback**. [Updating and recovery](https://pramitm1910-droid.github.io/Mountora/guide.html#updater)

## Compatibility and limits

- Verified Finder MKV round trips on **Samsung Galaxy S24 FE (SM-S721B)** and **OPPO CPH2603**. Other models and storage configurations require separate evidence.
- Public uploads stop at **4 GiB−14 bytes**. Sparse allocation, in-place overwrite and automatic resume are unsupported. Keep original files and verify important copies by SHA-256.
- If a transfer stalls, cancel it, eject and reconnect before checking the destination. If Android only charges, check the cable and USB mode. [Troubleshooting](https://pramitm1910-droid.github.io/Mountora/guide.html#troubleshooting)
- [Build 3 was withdrawn](https://github.com/pramitm1910-droid/Mountora/releases/tag/v0.1.0-beta.1). Pause transfers on that build and keep originals.

## Architecture and contributing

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
