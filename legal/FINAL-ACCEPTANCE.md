# Final Release Readiness

11 December 2026 · Private acceptance · Public release held · Additional expenditure ₹0

## Security and legal gates

- The sealed app embeds CPython 3.14.11 and Expat 2.11.0. The WebDAV metadata and lock parsers now share size, structure and time limits and reject DTD and entity declarations before parser initialization. The dependency review separates fixed, unreachable, mitigated and unknown findings. Residual advisory applicability remains unresolved. Keep public downloads disabled and re-evaluate against upstream evidence. [XML security disposition](EXPAT-SECURITY.md).
- The Finder listener uses an ephemeral loopback socket, pinned local authority and a fresh session credential. Both request paths authenticate before the XML body is read. Offline coverage includes traversal and unauthorized deletion rejection, guarded write scopes, interrupted transfers, storage checks and bounded streaming. Normal diagnostics use fixed categories and the read-only build adds aggregate HTTP and native command counts. Review records exclude USB identifiers, filenames, hostnames, paths and credentials.
- Git ignores local environment and key-file patterns. The 548-file committed source export had zero blocked filenames and zero scanned credential markers; the tar, installer ZIP and nested standard-library archive passed review. All 50 flagged SSL files were verified as upstream PSF test fixtures, alongside two already recognized fixtures. The release omits them. Four installed personal release inventories and both frozen M12.56 manifests were verified in place.
- PortPlover remains provisional. Earlier direct USPTO and multi-office exact-name results and repeated web/marketplace screening surfaced no exact software conflict. Open Steno Plover and the U.S. PLOVER software registration merit similarity review. India’s official registry search requires verification. Market-specific similarity clearance remains pending. [Name screening and rollout draft](PORTPLOVER-CLEARANCE.md).
- The individual/free/invitation-only release and MIT preference are reflected in the private drafts. Available source and artwork history supports provenance review. It leaves actual rights, ownership and grants open. The original MIT and proprietary-freeware comparisons remain available, while no project grant is active. [Dependency and rights review](DEPENDENCY-AUDIT.md) · [Licensing options](SOFTWARE-LICENSE-OPTIONS.md) · [Adoption checklist](LICENSE-ADOPTION.md).
- The prepared policy set includes the [Privacy Policy](PRIVACY.md), [Terms](TERMS.md), [Cookie Policy](COOKIES.md), [MIT draft](options/MIT-DRAFT.md), [beta disclaimer](BETA-DISCLAIMER.md), [backup notice](DATA-SAFETY.md), [third-party notices](THIRD-PARTY-NOTICES.md), [acceptable use](ACCEPTABLE-USE.md), [security disclosure](SECURITY.md), [IP and non-affiliation](IP-NOTICES.md), and [privacy requests and contacts](LEGAL-CONTACT.md). The in-app legal section and versioned backup acknowledgment are in the package.

## Regression and package evidence

- The full offline suite contains 428 tests, including all original 424, with zero skips. The previous 37 skips disappeared when the three required native fixtures were supplied. The launcher suite contains 22 passing tests. The actual slim runtime passed its 91 baseline tests plus eight release-security tests. All 428 tests also passed on the packaged interpreter with development-only PSF extensions supplied outside the runtime.
- The synthetic read pipeline covered up to 128 GiB with bounded-memory streaming. Mock directory tests cover up to 10,000 entries. The frozen experimental 100 GB mock upload record and related regression evidence still match their six archived checksums. The 512 KiB Finder rehearsal and 64 KiB synthetic read at the 4 GiB boundary are mock results. No physical large-transfer claim is supported.
- The private candidate is ad hoc signed and unnotarized. Its service source matches commit `fea3edc1`. Its final installer ZIP and tar match the local SHA-256 manifest. All 54 payload files match both the sealed installer inventory and the tar. The installer and nested app also passed strict signature checks after extracting the exact ZIP. Four installer wrapper files and both ZIP layers were scanned. The app runs its slim bundled Python on Apple silicon macOS 26 or later and uses no external Python at runtime.
- The mock installer exercised sandboxed installation, upgrade, rollback, deactivation and recovery. The clean-machine path still needs a permitted Apple-silicon environment without a prior install. [Clean-machine checklist](CLEAN-MACHINE-CHECKLIST.md).

### Local rebuild

Use the Apple Command Line Tools and the individually verified PSF 3.14.11 universal macOS installer. Check its signature, expand it without installation, and supply the `Python_Framework.pkg/Payload/Versions/3.14` directory to the script below. Use three fresh private output directories. The `release` and `mock` modes produce their own archives and `SHA256SUMS`, while `metadata` builds the separately signed metadata-only app.

```sh
export MACDROIDBRIDGE_PYTHON_FRAMEWORK=/absolute/path/to/verified/framework/3.14
sh macos/MacdroidBridgeApp/FinderBeta/build-personal.sh /absolute/output/release release
sh macos/MacdroidBridgeApp/FinderBeta/build-personal.sh /absolute/output/mock mock
sh macos/MacdroidBridgeApp/FinderBeta/build-personal.sh /absolute/output/metadata metadata
sh validation/verify-webdav-offline.sh
PYTHONPATH="$PWD/validation:$PWD/macos/WebDAVPrototype" python3 -B -m unittest discover -s validation -v
```

The offline driver uses the repository's direct `swiftc` path when native test fixtures are needed. Each build needs its own fresh checksum and signature validation. The private candidate output is `.candidate/final-candidate`.

## Hardware and publication

- The physical mount-count failure still lacks enough evidence to reproduce or confirm a correction. In mock Finder, both files and folders completed ten Get Info cycles with one stable mount. The pinned session plan covers cold and cached listings, sizes and dates, used/free/total bytes, personalized Locations, native eject, ownership and verified restoration. It records session-local mount labels and count transitions. The metadata mock verified fixed-vocabulary HTTP totals and logged 35 admitted native commands. The final staged bundle passed disconnected preflight under normal memory pressure. [Read-only hardware plan](READ-ONLY-ACCEPTANCE.md).
- The existing guarded-write architecture and approved replacement identity remain available. The retired identity is revoked and the archived receipt is expired and claimed. After read-only acceptance, a separate 512 KiB test would use a newly approved scope and a fresh receipt through the existing owner-side signer. The ordinary ceiling remains 4,294,967,282 bytes per upload on unverified hardware. [Guarded authorization record](ACCEPTANCE-STATUS.md#guarded-write-authorization).
- The staging filesystem, daily installation, both rollback paths and frozen evidence were preserved. The Samsung remains unplugged. Public GitHub releases are empty and both download channels still show disabled controls. Marketing materials are prepared privately, including candid install copy, SEO and discovery drafts, five platform drafts and a mock demo storyboard. [Volunteer and launch materials](LAUNCH-COPY-DRAFT.md).

## Owner decisions

Please reply once with the private publisher identity and monitored privacy, security and support routes, the initial countries and code/artwork rights confirmation for MIT review, and authorization for one read-only Samsung session plus an existing clean Mac, VM or named volunteer for the private install check. The actual rename, license activation, separate guarded-write test and any publication remain later approvals. [Owner decision sheet](OWNER-DECISIONS.md).
