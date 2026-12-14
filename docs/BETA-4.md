# Mountora Beta 4 · 0.2.9 build 12

Browse Android shared storage and copy files to your Mac through Finder. Choose **Connection Mode** in Mountora, then **Open in Finder**.

| Mode | How it connects |
|---|---|
| Standard (MTP) | Select USB File Transfer on the unlocked phone. USB debugging is unnecessary. |
| Advanced (ADB) | Browse and download through Finder from primary shared storage. Requires Google-signed Android SDK Platform-Tools, USB debugging, and authorization for this Mac on the phone. |
| Hybrid (MTP + ADB) | Browse the same Finder experience using MTP. Eligible repeat reads can use authorized ADB. MTP remains available when ADB is unavailable. If an ADB read fails after delivery starts, retry the incomplete copy. |

Android storage is read-only in every mode. Uploading, overwriting, deleting, moving, and renaming Android files are disabled. Eject in Mountora before switching modes or disconnecting.

Requires an Apple silicon Mac running macOS 26 or later. Build 12 passed physical tests with a Samsung Galaxy S24 FE (SM-S721B) on macOS 26.6.2, including all three modes, checksum-verified copies, reconnection, and Finder cancellation and recovery. See the compatibility matrix for the scope of testing.

## Public preview and installation

**Public preview — independent clean-Mac installation testing pending. Unnotarized.** Mountora is free (₹0) and all three modes use Finder.

[Download the installer ZIP](https://github.com/pramitm1910-droid/Mountora/releases/download/v0.1.0-beta.4/Mountora-Beta4-0.2.9-12-arm64.zip) · [SHA-256 checksum](https://github.com/pramitm1910-droid/Mountora/releases/download/v0.1.0-beta.4/SHA256SUMS) · [Release notes](https://github.com/pramitm1910-droid/Mountora/releases/tag/v0.1.0-beta.4)

Compare the ZIP with the SHA-256 for the exact accepted build.

```text
6693571cc3e25713d67acf52b3169de120a60de392ebf581a5043f9c1d95da69  Mountora-Beta4-0.2.9-12-arm64.zip
```

1. Finish transfers, eject Android, and quit earlier Mountora sessions. Expand the verified ZIP and open **Mountora-Beta-Installer.app**.
2. The app is ad hoc signed and unnotarized. If macOS offers app-specific approval for the verified copy you trust, use **System Settings → Privacy & Security → Open Anyway**, then confirm **Open**. Keep Gatekeeper and quarantine enabled. Stop if approval is unavailable or macOS reports damage or malware. [Apple’s instructions](https://support.apple.com/en-us/102445#openanyway)
3. Choose **Install Mountora** and **Open Mountora**. The launcher stays in `~/Applications/Mountora Beta 4 Finder/Mountora.app` after deleting the original installer or ZIP. Eject before changing modes. If Advanced or Hybrid needs ADB, install [Google’s free Platform-Tools](https://developer.android.com/tools/releases/platform-tools) and authorize the Mac on the phone.

## Moving from Beta 3

Install Beta 4 side by side manually after quitting Beta 3. Keep the Beta 3 app, preferences, and rollback store. Beta 4 uses a separate profile. Re-select any preferences you want and run one version at a time. Beta 3’s in-app updater cannot install this package. The manual installation was checked with disposable stores. A genuine public in-app upgrade remains unverified.

See the [compatibility matrix](../COMPATIBILITY.md#beta-4-preview).
