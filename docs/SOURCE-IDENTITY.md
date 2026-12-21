# Source identity on Android shared storage

[Issue #15](https://github.com/pramitm1910-droid/Mountora/issues/15) remains open for a qualified Android backend. Beta 8 refuses Finder deletion, rename and move on phones. Manage existing files on the device. The released Beta 6 and Beta 7 packages still contain experimental deletion.

## Why the trial was removed

1. Finder selects a file. The trial records a parent and file snapshot. In MTP-assisted sessions it also verifies two independent hashes.
2. The user approves. The service checks the snapshot again and the ADB shell checks the file immediately before removal.
3. A phone app can replace the directory entry after that last check. The shell can then remove the replacement. A subsequent check for absence can even report success.

A directory descriptor limits where a relative lookup starts. [unlinkat](https://man7.org/linux/man-pages/man2/unlink.2.html) still accepts a name without an expected source identity. [RENAME_NOREPLACE](https://man7.org/linux/man-pages/man2/rename.2.html) protects an occupied destination but cannot compare the source version. Moving a replacement into quarantine before validating it would already violate the source guarantee. A Mac-side lock cannot exclude another Android writer.

The native MTP worker previously checked object metadata and then issued a separate command. Its delete request supplies an object handle and format selector. Its move and filename commands likewise lack an expected source and parent version. A cached handle alone cannot establish those preconditions.

## Enforcement in this branch

- The Swift menu no longer offers a deletion session. The service rejects both legacy launcher variables. The ADB and Hybrid upload handlers admit only their existing upload and reservation methods.
- Personal WebDAV rejects MOVE and Android DELETE even on writable mounts. Finder may still discard local metadata. The personal device rejects delete and move RPCs independently.
- The Swift worker restricts personal mutation requests. The framed transport rejects DeleteObject, MoveObject and SetObjectPropValue before allocating a transaction on non-fixture sessions. Interrupted personal uploads retain uncertain objects for inspection. No automatic deletion is attempted.
- Only mock sessions opt into the old mutation behavior. No user-facing setting or environment variable grants the exception on a phone.

## Qualification before re-enabling

Capture the storage namespace, both parent identities where applicable, source name and version, exact destination and a one-use operation ID at confirmation. Reject ambiguous mappings. Persist intent before dispatch. Require one backend operation to check all preconditions, enforce destination absence and record the result with the effect. Precondition conflicts must preserve the entire namespace. If a mismatch is discovered after displacement, keep the displaced bytes in quarantine for inspection. No check followed by an unconditional operation qualifies.

After disconnect or process death, query an authoritative receipt bound to both ID and intent. An absent or mismatched receipt leaves the operation unresolved and blocks retries. Never infer success from a missing source or matching bytes. Keep user paths and device identifiers out of diagnostics.

Run `python3 -B validation/test-conditional-mutations.py` for a disposable SQLite model with a separate client journal. SQLite owns every entry in this fixture. The model cannot protect Android paths and is excluded from the app. For a candidate backend repeat the same tests against actual disposable device files with an independent writer, including name reuse, same-content replacements, both parent swaps, destination races, disconnect before dispatch and lost replies after commit. Record outcomes and hashes for all participants.

Run `sh validation/public-ci.sh` on macOS for the production handler refusal tests, the Swift command guard and the existing mock regressions. No test in this suite qualifies a physical device.

## Recovery and editor fixtures

The offline model captures the opened bytes and staged edit in the client journal before dispatch. The synthetic storage transaction checks parent, name, version and SHA-256. A save or deletion transfers the previous bytes to a separate quarantine table under the operation ID. A failed receipt insert rolls back the transaction. A mismatched deletion stays in quarantine as a conflict. Purge is a separate call bound to the receipt, version and expected hash.

After a lost reply, compare the receipt with live and quarantined versions in one snapshot. Recovery and explicit purge check case and normalization aliases at both names, including a vacated source. Stop on a third version, including changes through an open descriptor. Never restore or retry automatically. Repeat with an independent writer on each proposed backend and demonstrate Mac export of every retained version. The fixture models exact names with conservative case and normalization collision checks. Its database transaction cannot serialize external Android storage operations.
