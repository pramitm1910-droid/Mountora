# Mounted Finder scalability

## Installed WebDAVFS

Disposable, metadata-only mock mounts on stock macOS. The reader used `scandir` and checked the complete count. It did not open a physical USB device or measure the Finder window's own rendering. A 120-second observation replaced the prior 30-second deadline.

| Listing | Previous text encoding | CDATA href encoding |
| --- | ---: | ---: |
| 10,001 entries | 11.44 s | 5.84 s |
| 25,000 entries | 86.89 s | 29.16 s |
| WebDAVFS CPU at 25K | 82.96 s | 26.93 s |
| WebDAVFS sampled peak RSS at 25K | 126.3 MiB | 142.3 MiB |

The 25K directory completed in both runs. Most baseline samples were inside the SAX character path and a string search. After CDATA, the hot stack shifted to CoreFoundation Unicode comparisons from stripped WebDAVFS frames. Apple's published directory registration uses a linear sibling lookup. This explains why the client stays expensive after reducing parsing work. The observed memory increase is a tradeoff from these runs. The client is still the limiting layer. Native Finder UI latency and larger mounted completion remain unverified. [Apple SAX href callback](https://github.com/apple-oss-distributions/webdavfs/blob/main/mount.tproj/webdav_parse.c#L951-L987) · [Apple sibling lookup](https://github.com/apple-oss-distributions/webdavfs/blob/main/mount.tproj/webdav_cache.c#L638-L645).

The spool emits the same percent-encoded href as XML character data. It shares the DAV and AppleDouble namespace bindings and preserves per-entry 404 for the unavailable AppleDouble property. AppleDouble adds about 25 bytes per response row. The XML parser used for incoming HTTP requests is unchanged.

At 1M synthetic entries, the exact standard and AppleDouble property requests verified every href and complete Content-Length. Standard took 58.82 seconds and 370.8 MB. AppleDouble took 55.86 seconds and 395.8 MB. Each used 150.5 MB in 7,814 native IPC frames, about 42.4 MiB Python-plus-verifier RSS and 8.0 MiB native RSS. These timings are single runs under differing load and do not establish that AppleDouble is faster.

## Native alternatives

These are developer-process probes using the repository's FSKit metadata adapter and File Provider store/item conversion with injected synthetic catalogs. Counts were exact. Times start after fixture creation. RSS includes the fixture and is not extension or Finder RSS.

| Prototype | 25K time / peak RSS | 100K time / peak RSS |
| --- | ---: | ---: |
| FSKit metadata adapter | 84 ms / 42.7 MiB | 458 ms / 143.3 MiB |
| File Provider store and item construction | 232 ms / 19.8 MiB | 1,064 ms / 55.1 MiB |

FSKit's cookie and packer support can provide a native mount, but the current repository adapter materializes the full directory. The existing Personal Team rejected the module entitlement. File Provider offers paged enumeration and Finder integration, but the local prototype returns a single page and lacks signed, provisioned app-group and registered-domain evidence. Neither probe establishes mounted performance or writable USB behavior. Keep WebDAVFS while these paths remain unqualified. [FSKit](https://developer.apple.com/documentation/fskit) · [File Provider enumeration](https://developer.apple.com/documentation/fileprovider/nsfileproviderenumerating).

## Mutation safety and regression coverage

Personal mutation lookup now scans handles into scratch, reads metadata in batches of 128, uses a private integer uniqueness index, compares the full handle sequence across scans and rechecks the matching object's identity. It retains disk and time guards. Empty-folder deletion requires two empty scans. The personal ancestry walk checks cycles and time instead of a fixed depth. The guarded authorization scope is unchanged. A native mock with 10,001 siblings verified lookup, create, rename and delete. A physical write was outside this check.

The 439/23 tests at the starting pin tested its new stream protocol. The available sibling final log recorded 448 WebDAV tests. The new candidate passed 448 WebDAV, 25 launcher and 119 packaged-runtime tests, all with zero skips. The sibling suite supplied additional framing, disk reserve, replay and ownership coverage, and a different policy that accepts local Finder sidecar PUTs. This branch preserves strict no-write acceptance and verifies equivalent invariants against its own acknowledged batches and disk spool. It adds shared lock fencing and waits for a competing worker to leave within the existing cleanup window. Neither worker ownership nor kernel resources are forcibly taken over.

## Independent runtime checks

Expat 2.11.0 remains the latest published upstream release found. The already-merged DTD fixes do not close open CVE-2025-66382. This candidate retains the reviewed signed-runtime inputs and the existing pre-parser restrictions. [Expat releases](https://github.com/libexpat/libexpat/releases/latest) · [Open Expat advisory](https://github.com/libexpat/libexpat/issues/1076).

The Python spool uses the bundled SQLite 3.50.4 extension. Native mutation validation links the OS SQLite library, which reported 3.51.0 on this host. Both use fixed SQL and process-owned scratch databases. No API accepts SQL or a database from WebDAV or USB. Trusted schema and journal replay are disabled for these stores, and they use no FTS or WAL. This avoids the documented paths for the current CTE, FTS and WAL advisories. A broader SQLite review or an updated runtime remains a public distribution gate. [SQLite release history](https://www.sqlite.org/chronology.html) · [SQLite advisory list](https://www.sqlite.org/cves.html).

The repinned, signed metadata-only archive passed disconnected preflight at normal memory pressure. The Samsung stayed unplugged. Both rollbacks and the daily beta remained in place. Public downloads remained disabled. Spend was ₹0.
