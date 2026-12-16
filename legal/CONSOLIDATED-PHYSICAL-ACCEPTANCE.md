# Consolidated physical acceptance pin

One private candidate based on the `1e7bfe2e` physical baseline and the existing `9ee31419` mount-root quota correction. Keep earlier packages as evidence. The read-only launcher, host observer and guarded coordinator path remain on this branch. No connection is authorized by this record.

| Artifact | Verified SHA-256 |
| --- | --- |
| Metadata-only ZIP | `a8025a6c923b44c82de816ad540570207ff133dccdb3271a51eff23106acf9ae` |
| Metadata-only executable | `6c35e9ac890db3fa7e4bef69e6d3d3b6903ca5dbc3dd6b5d6e9fff0c51f93482` |
| Ordinary read/write installer ZIP | `983ad1297d06a75ec7cc37dcaf6eb55e54fe9bb390b120e82acbbdd6b92effc8` |
| Ordinary release archive checksum manifest | `0aa155a3c1709574aba77a44d6412e34f9c5d1a6dcdb2daa2e39c36d6489269b` |
| Acceptance launcher checksum manifest | `5881bd5de7d1c69b8af78958694ad802c2ff683d775bbb36c2206957f8fddaac` |

The physical bundle is the verified extraction under `.candidate/read-only-root-quota.auglCo/`. The ordinary package and launcher checksum manifest are under `.candidate/consolidated-rw/`. The signed packages passed both parser contract checks, 54 sealed installer file checks and the disconnected preflight with the pinned daily beta. The native agent reported the correct mode in each app. The signed Foundation helper handled bounded PROPFIND and LOCK. Neither packaged runtime shipped the Expat extensions or exported Expat parser entry points. Both frozen rollback manifests verified.

## Supervisor-only ownership correction

The frozen product binaries remain those of `13d5b23c`. Use `.candidate/consolidated-rw/LAUNCHER-OWNERSHIP-SHA256SUMS` for the next run. This updated launcher manifest has SHA-256 `64c236cd4cae5be839e6aa3e541a5b10f83ae6e1fa0b207734fbfbe399a023fb`. Keep the original launcher manifest with the earlier evidence.

In the physical run Samsung appeared at 8.94 seconds, the kernel listed one loopback read-only mount at 9.98 seconds, and the supervisor timed out at 99.99 seconds during mount verification. It verified the ownership marker for that mount at 100.05 seconds during cleanup. Unplug and daily restoration were verified. The app's NetFS log also reported success late in that interval. Ownership was verified late. The evidence does not show an unrelated mount or establish why NetFS took that long.

The supervisor now compares the mount-table target and open lease path lexically. It checks the private local directory and ownership marker without resolving the mounted leaf. A matching kernel mount whose marker is still missing or empty is pending. Pending ownership yields neither a browse cue nor permission to eject or restore. The original origin, parent identity, marker and lease checks remain in force. The 28 affected tests passed, including delayed registration and unrelated mount rejection. Disconnected preflight and both artifact checksums passed again.

For the next freshly approved connection, reuse Android's direct-child references of 19, 842 and 5. For the folder with 5 immediate entries, leave its recursive count and size out of the comparison. Reuse 176.2 GB used of 256 GB total and the 1,048,576-byte file if unchanged. Check each folder once and repeat once for the required evidence. Check the test file and one folder twice in Get Info, check Internal capacity in the menu and Finder, then eject and unplug at the cue. No larger sweep is needed. After the read-only pass and verified restoration, request the separate one-use M14 grant for the 512 KiB SHA-256 round trip, scoped cleanup and Eject.

## Follow-up lease probe

The `739f290` session saw USB and one read-only kernel mount. The browse cue was withheld. Default `lsof` tried to stat the WebDAV filesystem and timed out during lease checks. On that same stalled mount, `lsof -b` returned the exact staged process's open lease path in 6 ms. The supervisor now requests this nonblocking mode and still requires the exact path. All 14 affected tests passed. The updated manifest is `.candidate/consolidated-rw/LAUNCHER-LEASE-SHA256SUMS` at SHA-256 `a917dc61dcfdf5e569b799cc3716f8d09c4d54b0a14702285b908bace144e376`.

NetFS did not record completed mount ownership during this attempt. The user disconnected Samsung, but the kernel continued to list one mount and the local ownership marker was absent at the cleanup deadline. Daily restoration was withheld. The nonblocking probe fixes the confirmed supervisor stall. Physical mount completion and cleanup still need verification. Do not begin another session until the staged mount and worker have cleared and the pinned daily beta is restored.

## Product-level mount recovery

The incident log retained 199 mount-time PROPFIND responses in the 5xx class and two successful responses. The first failing route and reason were not recorded. Replaying root and Phone requests through the exact sealed predecessor and root-quota successor with the same mock native worker returned HTTP 207 for all 24 healthy requests. Known root quota is the expected difference. Leave that correction in place. A deliberately unavailable mock produces 503 in both builds. The new read-only diagnostic records the first PROPFIND 5xx with an exact status, a redacted route class and a fixed reason. The targeted test verified a forced 503 and the redacted native-request-failed reason. The original device-specific failure has not been reproduced.

The app uses cancellable asynchronous NetFS opening with a 20-second wait and up to two additional seconds for cancellation. An unresolved opening retains its private mount path and shared lease and blocks another launch. When the request has settled, cleanup can adopt the matching provisional kernel mount only after checking the original private directory and exact origin. Normal eject still applies. The separately pinned M14 helper retains its existing supervised lifecycle.

Thirty-seven affected tests passed. An offline Swift fixture verified that unresolved opening blocks retry and closure and that settled cancellation allows cleanup of the private path. A packaged loopback mock verified root quota and a 512 KiB SHA-256 round trip with rename, cross-folder move and deletion. The daily beta held the shared lease, so no real Finder mount was attempted. The previous physical binaries remain preserved as evidence.

## Evidence and capacity decision

- **Physical baseline.** The recorded run discovered Samsung, kept one kernel-read-only mount through Finder browsing and Get Info, observed native Eject and unplug, and restored the daily beta. The reported folder counts lacked independent Android counts. Finder and macOS reported zero capacity and free bytes. The run did not pass the full acceptance gate.
- **Directory integrity.** Targeted reruns passed missing, duplicate, interrupted and out-of-order listing checks, plus quota, read-only, and Finder file-operation checks. The source publishes only after a complete validated dataset. Physical completeness still requires matching same-scope Android direct-child counts on the exact selected folders. A zero listing with no independent reference is inconclusive.
- **Capacity.** The older Finder mount queried quota at the collection root, where the prior app omitted it. The pinned build returns known primary capacity at both that root and `/Phone/`. Unknown or stale capacity stays unavailable. The new native fixture test shows that actual zero free bytes block a 512 KiB ordinary upload before MTP allocation or data writes. Finder's displayed zero does not establish native capacity or whether Finder will attempt the transfer. A reported zero, unclear quota or inadequate native space holds the write phase. Keep the native space and object-count gates unchanged.
- **Write evidence.** Mock Finder tests exercised upload and byte-exact download, create, rename, move and delete behavior. Guarded regressions checked scope, host sequencing and stale or truncated readback rejection. No physical transfer was run. The existing M14 runner admits the approved range read, sacrificial directory creation, one 512 KiB upload, independent hash-verified download, scoped deletion and native Eject. Its scope expressly rejects rename and move. Physical approval for those operations requires a reviewed scope that explicitly supports them. Do not use the ordinary installer to bypass the guarded phase.

## Phase A · Read-only

Obtain fresh approval for the pinned metadata-only app. Before the connect cue, use My Files to record direct-child counts for the three approved folders, with matching visibility settings. Record one regular file's exact size and timestamp if available, and Internal total/free from the phone. Do not share paths, filenames or identifiers. Verify the archive, launcher pins, daily beta and disconnected preflight before using the existing supervised launcher.

Connect once at the cue. Confirm one owned read-only mount and one Finder Locations entry. Compare all three Finder counts with their independent references. Verify file and folder Get Info, browsing after Get Info, and primary quota in both the menu and Finder. Eject from Finder and unplug at the cue. Require closure counters, the positive unplug transition and verified daily restoration. Stop on discrepancies, unknown capacity, missing evidence, pressure, unexpected mounts or failure to restore. Keep the shared lease and both rollbacks intact. [Read-only launcher and report](READ-ONLY-ACCEPTANCE.md)

## Phase B · Guarded read/write

After Phase A passes and daily restoration is verified, obtain separate owner approval for an exact guarded worker and scope. Check the approved existing signer and exact worker, mount helper, scope and fixture pins. The M14 scope needs the existing authorized large-range fixture, an empty sacrificial parent, one generated 512 KiB fixture and its SHA-256. The owner must sign a new one-use grant bound to the fresh disconnected receipt and four original observations. The old receipt and grant are spent. Nothing here arms the worker.

Only run the signed sequence. Compare native capacity against the fixture and required object reserve before allocation. Verify source and independent downloaded SHA-256, exact byte count, listing refresh and cleanup of only the scoped objects. Require native Eject, unplug and verified daily restoration. Record and stop on uncertain residue. Leave out any operation that the approved worker cannot admit.

Developer ID signing, notarization, clean-machine Gatekeeper verification and owner release approvals remain separate. No public downloads or spending are authorized. [Owner approvals](OWNER-DECISIONS.md)
