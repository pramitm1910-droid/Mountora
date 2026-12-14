# Compatibility

Apple silicon and macOS 26 or later. Use an unlocked Android device with a data-capable cable and USB File Transfer mode. These examples do not qualify other firmware, removable storage or every device in the same family.

| Build 7 physical device | Verified result |
| --- | --- |
| Samsung Galaxy S24 FE (SM-S721B) | Finder MKV SHA-256 round trip at USB 2.0 |
| OPPO CPH2603 | Finder MKV round trip and 4 GiB−14 byte SHA-256 round trip via bundled WebDAV at USB 2.0 |

The public upload ceiling is 4,294,967,282 bytes. Samsung's local qualified 10 GiB result is engineering evidence. Sparse allocation, automatic resume and in-place overwrite are unsupported. If a write is uncertain, eject, reconnect and inspect the destination against the original. Report compatibility with the model family, software versions, negotiated link, file size and results. Omit identifiers and private content.


## Beta 4 preview

Build 12 targets Apple silicon (arm64) and macOS 26 or later. Physical acceptance ran on macOS 26.6.2 (25G83) with a Samsung Galaxy S24 FE (SM-S721B). Standard worked with debugging off. Authorized Advanced and Hybrid, SHA-256 downloads, mode switching, reconnection in Standard and Advanced, and Finder cancellation and recovery were verified.

Earlier connection-only reports cover OPPO and iQOO. Build 12 transfers on those devices and compatibility with Motorola and other devices remain unverified. Independent clean-Mac installation is **PENDING**. See the [Beta 4 preview guide](docs/BETA-4.md) for setup and limitations.
