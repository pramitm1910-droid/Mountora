# Consolidated Finder Performance Acceptance

11 December 2026. Private hardware and install candidates. Public downloads stay disabled.

## Scope and correctness

The changes outside the earlier pin were copied into an isolated worktree. The original worktree and original artifacts were preserved. The consolidated build indexes Finder display names by directory, coalesces simultaneous cold requests, and caches a single bounded serialized response for repeated Depth-1 requests of at least 128 entries. The page cache retains complete listings for up to three seconds. It is bounded by page and row counts. Failed refreshes never become empty-success pages. Mutations invalidate affected pages or subtrees, and simulated detach invalidates cached results and outstanding response validation.

Native bulk enumeration checks exact handle coverage, storage, parent and property types, and rechecks membership before returning. Recoverable bulk failures use verified per-object reads. A failed or changing listing produces an error rather than a partial success. Returned sizes preserve 64-bit values, while unrepresentable sentinel sizes and dates without an unambiguous timezone are reported as unknown. The optional timestamp query does not force per-item fallback for the rest of the listing.

On read-only storage, the service denies authenticated writes before consuming PUT framing or its body. This includes zero-length placeholders and Finder sidecar names. The wire smoke sent only headers for refused PUT requests and confirmed immediate 403 responses, with 401 for invalid authentication. The metadata-only Agent separately enforces its native allowlist.

## Benchmark and remaining bottleneck

Median wall time in milliseconds for a full authenticated loopback HTTP response on Apple silicon with macOS 26.6.2. Each column uses seven fresh mock USB sessions and 21 repeated samples per folder size. Baseline and consolidated runs used their corresponding staged metadata service and native metadata mock, with bundled Python 3.14.11. The benchmark loaded a development-only resource measurement extension and verified the full XML response count after timing.

| Entries | Previous cold | Consolidated cold | Previous cached | Consolidated cached |
| ---: | ---: | ---: | ---: | ---: |
| 10 | 1.38 | 1.35 | 0.72 | 0.73 |
| 100 | 4.54 | 5.33 | 2.90 | 2.82 |
| 1,000 | 37.08 | 35.54 | 25.81 | 0.91 |
| 10,000 | 395.13 | 384.09 | 294.67 | 3.23 |

At 10,000 entries, file metadata response time fell from 49.99 to 0.95 ms, and folder metadata response time fell from 47.25 to 9.92 ms. Each cold sample performed one native list RPC. Cached repeats needed zero. The profile identifies XML serialization as the main remaining mock cold-path cost. The 10,000-entry smoke delivered about 5.7 MB of XML. The current design holds one serialized response to bound memory. Changing property requests or alternating large folders can miss that cache. The native fixture used eight commands for 10,000 entries on the bulk path and 10,002 on the per-object path. Physical USB latency, firmware fallback and Finder rendering remain unmeasured.

## Verification and exact artifacts

The full offline WebDAV suite passed 433 tests with zero skips, comprising the earlier 428 and five directory-cache cases. The packaged interpreter also passed all 433 tests with the development-only extensions supplied separately. The slim packaged suite passed 104 tests and the launcher passed 22. The native, wire and metadata tests checked complete listings, 64-bit storage, Unicode names, cache expiry and documented read-only status codes. The mock GUI installer passed installation, upgrade, rollback, deactivation and recovery tests.

The signed metadata bundle is distributed as a staging ZIP for the supervised launcher. Its checksum and executable pin are in `.candidate/consolidated/metadata`. The signed GUI installer in `.candidate/consolidated/release` is the ordinary build for the separate clean-machine install check. Use the staged metadata bundle for hardware acceptance. All staged service modules match candidate source commit `29b777a0`. The exact extracted metadata app passed disconnected preflight at normal memory pressure. Both apps share the consolidated directory code. The GUI installer’s sealed manifest matched all 54 payload files. Both archives use ad hoc signed apps.

The daily beta and rollback inventory and both frozen checksum manifests verified in place. The Samsung stayed unplugged. Both public download controls were checked live and remained disabled. Additional expenditure was ₹0.

[Read-only session and reported observations](READ-ONLY-ACCEPTANCE.md) · [Clean-machine alternatives](CLEAN-MACHINE-CHECKLIST.md) · [Expat decision](EXPAT-SECURITY.md) · [PortPlover review](PORTPLOVER-CLEARANCE.md) · [MIT ownership review](LICENSE-ADOPTION.md) · [Owner decisions](OWNER-DECISIONS.md).
