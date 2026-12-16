# Candidate Verification

11 December 2026 • `codex/legal-readiness` • Tests and non-production checks used no real Android writes.

## Website

- The live GitHub Pages configuration still points to the existing publication branch. GitHub returned no public repository releases and the served page retained disabled stable and beta controls and empty release tags.
- The candidate home and guide expose persistent legal links. An in-app browser displayed the disabled download controls, followed the footer to the legal index, and rendered the Privacy Policy. Local link and asset checks passed across the 13 candidate HTML pages. The site script contains no identified storage API, network fetch or beacon call. The sampled live response did not set a cookie.
- The packaged offline legal pages match the website policy pages. Their index links work within the bundle without site assets or scripts.

## App, installer and rollback

- Built the arm64 personal candidate and a separate mock with Python 3.13.13. The bundle and GUI installer passed strict ad hoc signature verification. The release archive and installer ZIP matched their generated SHA-256 checksums. The candidate is unnotarized.
- The installed mock verified that an unacknowledged safety notice blocks automatic and manual connection. After the simulated acknowledgment, tests covered delayed File Transfer, auto-mount, normal eject, reconnect fencing, explicit retry and disconnect. The installed mock Finder test created and browsed folders, uploaded, remounted, verified readback, moved, deleted and ejected synthetic files.
- The AppKit installer test passed. Eight isolated installation and state tests plus a packaged mock lifecycle check covered installation, rollback, deactivation, tamper resistance and state consistency. Offline mock tests used a private temporary mount root.
- All four existing personal release manifests and their payload hashes checked in place. Both frozen M12.56 release checksum manifests verified. No installer was applied to the daily beta or the recovery installations.

## Folder browsing, storage and transport

- The M14 WebDAV suite ran 420 tests with 37 skips and no failures. Coverage included metadata browsing, storage status, request boundaries, resource limits, cancellation and large-file simulation.
- The standalone mock pipeline passed 9 native MTP checks, 5 targeted USB regressions, 13 native adapter checks and 31 Python bridge tests. Its transfer above 4 GiB used a simulated USB device.
- The packaged mock Agent passed storage readiness for initially ready, delayed ready and persistently empty storage in the same session. The full SwiftPM XCTest suite was blocked by a local PackageDescription linker mismatch. A direct XCTest build also lacked the XCTest module in the Command Line Tools environment.
- The legal candidate has no new physical hardware results. No bandwidth, maximum file size or cross-device compatibility claim is based on the simulation.

## Package contents and privacy

- The 55 regular candidate files in the tar matched the installer manifest and embedded payload byte for byte. Archive scan checked the exact allowlist, common private-key and provider-token patterns, local paths and media extensions. The release executable excludes the mock mount-check and storage readiness commands. The scan covered the staged website and unpacked Python standard library.
- Removed bundled CPython build configuration and debug symbols that carried upstream build paths. Thirty-five compiled-in path strings matched the original upstream framework binaries byte for byte. The scan found no candidate-specific personal paths, private keys, common provider tokens, hardware evidence or test media in the reviewed package. This was a scoped check, without a full historical scan of public Git objects or private development files.
- The candidate includes PSF, historical CPython and incorporated-software notices, plus HACL's MIT text. See the [dependency audit](DEPENDENCY-AUDIT.md) for project and artwork clearance items.
