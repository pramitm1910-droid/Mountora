# Acceptance Status

11 December 2026 · Prior acceptance record · Public distribution remains disabled

See [final release readiness](FINAL-ACCEPTANCE.md) for the refreshed package, regression results, current security assessment and owner decisions.

## Finder Get Info and unexpected mount count

The archived native Finder rehearsals reproduced Get Info on a regular file and folder with mock USB. Both completed ten open/close cycles, with a stable single WebDAV mount across 109 and 112 samples and browsing still available. The separate authenticated capacity probe returned the expected 96 GB free and 32 GB used on the mock Internal storage endpoint. Treat those as sample values. Finder volume quota presentation outside that endpoint was not established.

The earlier physical session reported an unexpected WebDAV mount count and later indicated an unresponsive server. The journal did not retain the actual count or mount identities and cannot establish that Get Info created a second mount. The extra-mount stop is now exercised in an offline test. The launcher records sanitized counts on transitions and requires Get Info evidence in the [single read-only hardware plan](READ-ONLY-ACCEPTANCE.md). Physical reproduction and correction of the original mount-count failure remain unverified.

## Key-like files

Rechecked the original expanded CPython 3.14.11 package against a fresh extraction of the same independently verified Apple-notarized Python Software Foundation installer. All **50** unclassified flagged PEM files and the **two** already recognized fixtures matched byte for byte. The files are deliberate upstream SSL test fixtures, including test credentials and certificates. The candidate Git index, payload archive, installer ZIP and nested standard library archives omit them. This closed the original flags. The audit compared fixture hashes only and left owner key files outside its content scope.

## Expat security disposition

The previous integrated package reported Expat 2.7.5. The prepared acceptance package reports **CPython 3.14.11 and Expat 2.11.0** from the signed PSF framework. The packaging path now requires the reviewed framework and checks the runtime versions before signing the app. It excludes the optional SSL extension, package installers and test fixtures. Match the accompanying CPython, Expat, and HACL attribution to the shipped version. [Python release](https://www.python.org/downloads/release/python-31411/) · [Expat release](https://github.com/libexpat/libexpat/releases/tag/R_2_11_0)

The component version remains in the affected range for CVE-2026-141595 and CVE-2026-141596. The two reachable product XML request handlers are bounded and authenticated on loopback. Both decode explicitly before passing text to Expat and reject embedded NULs, including unsupported byte encodings that would leave NULs. PROPFIND refuses DTD and entity declarations. LOCK refuses declaration markup and caps its body at 4 KiB. These controls exclude the documented DTD/default-attribute or internal-entity prerequisites at the reviewed handlers. The product does not register a handler that suspends Expat inside an entity. [Debian CVE-2026-141595](https://security-tracker.debian.org/tracker/CVE-2026-141595) · [Debian CVE-2026-141596](https://security-tracker.debian.org/tracker/CVE-2026-141596)

The product exposure review is complete for private acceptance. The upstream version remains affected. Before final public sign-off, recheck the advisory status and record the exact dependency disposition for the release. This review does not claim an upstream fix.

## Guarded-write authorization

The earlier owner-approved replacement Ed25519 public key is present in the existing guarded release records. Its fingerprint matches the saved public-key approval and preserved scope. The recorded worker matches its pinned SHA-256 and embeds that public key. The retired identity remains excluded. The saved receipt expired in both time windows, and its attempt was already claimed. It cannot authorize another session.

Keep the existing owner-controlled replacement key and signing utility. No replacement key, private-key use, fresh grant, or guarded attempt is needed for the read-only session. If a write test is later selected, use the existing approved-key architecture with the exact approved scope, a fresh disconnected receipt and a one-use owner-signed envelope. Keep signing on the owner's side. The integrated review worker remains non-armable by design.

## Validation and preservation

- The development WebDAV runner retained all **424 tests with zero skips** after the XML change. The launcher suite passed **22 tests**, including the Get Info report and unexpected-mount inventory cases.
- The bundled runtime passed 91 application-facing WebDAV tests. The full 424-test suite also passed with zero skips on the bundled 3.14.11 interpreter supplied with test-only extensions from the verified framework. Those extensions remain outside the slim app runtime.
- The acceptance installer and app passed strict ad hoc signature and SHA-256 checks. The archive carries the reviewed notices and the same offline legal pages. The package is unnotarized.
- The pinned metadata-only app passed the disconnected preflight. Samsung USB presence was false. The actual daily app and rollback files were not reinstalled, replaced, or run via a new handoff. Four personal release inventories and both frozen M12.56 checksum manifests were verified in place.
- [Clean-machine preparation](CLEAN-MACHINE-CHECKLIST.md), [license adoption](LICENSE-ADOPTION.md), and [launch materials](LAUNCH-COPY-DRAFT.md) are prepared. Clean-machine execution and the one physical read-only acceptance session remain pending.

## Current owner decisions

See the [consolidated decision sheet](OWNER-DECISIONS.md).
