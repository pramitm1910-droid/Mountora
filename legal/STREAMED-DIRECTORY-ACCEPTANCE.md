# Streamed directory development candidate

Compared the December worktrees before editing. `e4c1e096` capped personal handle arrays at 10,000 and translated overflow to 507. The sibling `56554f0c` uses a 20,000-handle bulk limit, a 12 MiB reply, and an 8 MiB XML limit that rejects one of Apple's property projections at 20,000. The streaming worktree starts at `e4c1e096` and retains its strict read-only mount and PUT policy. The sibling is unchanged.

## Boundaries

- The negotiated native browse path reads the MTP handle array in transport-sized pieces into a private anonymous file. It verifies the opcode, transaction, header length, and handle count. It checks the handle sequence again after metadata for large listings. Changed membership or order rejects the whole snapshot. The MTP container format and free scratch space still bound the operation. Handle scans have a 30-second deadline. Existing bounded bulk metadata is the small-directory fast path. Large listings currently use serial ObjectInfo and can incur one or more commands per entry on a physical device.
- Swift sends at most 128 metadata rows per IPC frame and waits for the consumer's acknowledgement. Metadata batches are generation-, parent- and sequence-bound. Python stores large snapshots in a private indexed SQLite database, rejects duplicate handles and incomplete terminators, and publishes only after the complete snapshot validates. Memory cache eviction, native capacity checks, existing authentication, detach invalidation, and strict metadata mode remain in force. The conservative native mutation verification limit remains separate from browsing.
- DAV serializes rows incrementally to private scratch before committing a complete Content-Length response. It streams the sealed result in bounded chunks, checking snapshot ownership and stopping on transport failure. Cancellation between synchronized batches discards the scratch result. The native smoke reused the same generation after cancellation. An interrupted MTP frame still requires quarantine because device synchronization cannot be proven.
- The single prepared DAV response and current three-second metadata freshness window are unchanged in principle. Long cold renders can consume the freshness window and cause an immediate repeat to relist. A complete cold response still takes time to prepare before the first byte. A successful HTTP benchmark does not establish a Finder or physical performance guarantee.

## Offline synthetic MTP through authenticated HTTP

The offline native responder and the production IPC and DAV paths verified every href in order and the exact Content-Length. HTTP totals include client parsing. RSS is the Python benchmark plus server process and the separate Swift child high-water mark. MB uses decimal units and RSS uses MiB.

| Entries | Cold first byte / complete | Immediate repeat | Cold IPC | Python / Swift peak RSS |
| ---: | ---: | ---: | ---: | ---: |
| 10,000 | 0.500 / 0.573 s | 0.074 s | 80 frames, 1.42 MB | 37.7 / 20.4 MiB |
| 10,001 | 0.481 / 0.549 s | 0.069 s | 80 frames, 1.45 MB | 37.8 / 7.8 MiB |
| 25,000 | 1.222 / 1.391 s | 0.168 s | 197 frames, 3.66 MB | 38.6 / 7.9 MiB |
| 50,000 | 2.399 / 2.737 s | 0.336 s | 392 frames, 7.36 MB | 39.7 / 7.9 MiB |
| 100,000 | 5.004 / 5.694 s | 5.589 s | 783 frames, 14.75 MB | 43.2 / 7.9 MiB |
| 250,000 | 12.551 / 14.289 s | 14.005 s | 1,955 frames, 37.37 MB | 44.5 / 7.9 MiB |
| 500,000 | 25.176 / 28.867 s | 29.718 s | 3,908 frames, 75.07 MB | 42.0 / 7.9 MiB |
| 1,000,000 | 50.616 / 58.189 s | 60.952 s | 7,814 frames, 150.46 MB | 42.0 / 7.9 MiB |

The 1M case delivered a 508.7 MB XML response. Repeats through 50K reused the cache without native IPC. The longer 100K through 1M runs relisted. Both mounted timings and large physical latency remain independent of this table.

## Apple WebDAVFS

The disposable read-only mock mount returned all 10,000 entries in 12.287 s and 10,001 in 11.435 s, with 17.2 MiB peak RSS in the reader. The 25,000 case hit the 30-second client deadline and larger mounted runs were stopped. The client process measurement excludes WebDAVFS and kernel RSS. Apple's published code registers directory entries through a sibling-list lookup that linearly compares names. This supports a superlinear client bottleneck and the observed gap between authenticated HTTP and the mounted filesystem. It does not identify the precise process or symbol on the installed macOS build. [Directory registration](https://github.com/apple-oss-distributions/webdavfs/blob/main/mount.tproj/webdav_parse.c#L1566-L1594) · [Sibling lookup](https://github.com/apple-oss-distributions/webdavfs/blob/main/mount.tproj/webdav_cache.c#L638-L645).

## USB and restoration

The existing physical logs showed no Samsung registry presence, mount or native worker. USB mode, permission denial and competing ownership remain unevidenced causes for that timeout. The launcher now logs vendor-presence transitions and verifies the native worker's image and parent against the staged bundle. If the staged process has already exited, it permits restoration only after disconnect, empty mount state and absence of a remaining worker. The sibling's shared cross-root mount lease remains independent of this investigation. No live run took place.

## Dependencies

Three upstream Expat patches are merged but the released 2.11.0 and the signed CPython 3.14.11 package still lack them. CVE-2025-66382 remains open. A private backport could limit its changes to the vendored Expat sources and verify those inputs, rebuild only the native parser, and repin the full package. It would cover the disclosed DTD cases already blocked by the DAV gate. It would leave the unresolved advisory and replace the PSF-native binary provenance. The staged runtime therefore retains the signed upstream inputs. Public release remains blocked. [Upstream fixes and remaining exposure](EXPAT-SECURITY.md).

The private spool adds the PSF SQLite 3.50.4 extension. It uses fixed SQL and bound data, no device-supplied databases or schema, no WAL or FTS, and disables trusted schema. The public dependency review must include this extension and remaining SQLite advisories. [SQLite upstream advisories](https://www.sqlite.org/cves.html).

## Regression and artifacts

439 WebDAV tests passed with zero skips, including the original 436. The launcher passed 23 tests and the packaged CPython core passed 110. The development metadata app passed strict signatures, native mode, and checksum verification. No hardware launch or publication was performed.
