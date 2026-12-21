# Native MTP publication evidence

No physical Android profile in this source is qualified for exclusive creation or conditional replacement. Standard browsing requires no USB debugging. The experimental ADB helper in Advanced and Hybrid is a separate transport and cannot qualify Standard.

The [Android reference implementation of SendObject](https://android.googlesource.com/platform/frameworks/av/+/refs/heads/main/media/mtp/MtpServer.cpp#1243) opens a pathname with O_CREAT and O_TRUNC. An item created after the host's listing can therefore lose its contents. A returned handle, a random name, a hash after transfer and repeated successful tests cannot rule this out. Vendor implementations may differ. The Android [DocumentsContract API](https://developer.android.com/reference/android/provider/DocumentsContract) also exposes no expected version argument on moveDocument or renameDocument.

Run `sh validation/public-ci.sh` to exercise framed SendObjectInfo and SendObject against disk-backed synthetic media. The test checks the returned name byte for byte, listing, size, EOF and SHA-256. It independently checks file, directory, case and Unicode aliases and rejects replacement on a create-only fixture. A second fixture advertises the opcodes without permission to mutate and must emit no packets. No mock result enables a device.

## Device acceptance

1. Record a private device key, model, DeviceVersion, firmware, Android version, storage identity, transport and operation. Invalidate a result on any change. Keep identifiers out of reports.
2. Require an implementation guarantee that all writers are serialized at publication. For creation require an exclusive destination. For replacement require source version, parent, retained prior bytes and atomic conditional publication. Evaluate the two operations separately. No physical writes until the guarantee is reviewed and the owner authorizes disposable fixtures.
3. With debugging off, test complete payloads and empty, existing, directory, case and NFC/NFD destinations. Inject a competing creator after the last lookup. Compare all original hashes and the final returned name, listing, length and full readback hash. Record observations separately from guarantees.
4. Journal before dispatch. Interrupt at allocation, mid-payload, final response and verification. Preserve every version for Mac export. Unknown outcomes block reissue. Stop on a third version. Never automatically restore a path. A firmware change requires fresh qualification.
