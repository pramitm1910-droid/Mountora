# Finder limits and capabilities

| Area | Finder and app behavior | Evidence |
| --- | --- | --- |
| Connect, browse, eject | Finder renders the mount and offers native Eject. The app selects the Samsung MTP interface, authenticates loopback DAV, validates listings and owns teardown. | Mock native mount and isolated lifecycle tests. Physical results require the supervised read-only run. |
| Transfers and batch | Finder owns copy UI and submits individual requests. The ordinary candidate serves reads and scoped new writes, with bounded admission. Batch is Finder orchestration and has no atomic app-wide guarantee. | Mock upload, download, remount and integrity verified. No physical write authorization for this session. |
| Large files | Ordinary upload ceiling 4,294,967,282 bytes on unverified devices. Reads beyond 32-bit offsets require supported device operations. | Synthetic reads to 128 GiB and experimental mock 100 GB upload. |
| Progress, interruption, overwrite | Finder shows progress and offers cancel. The app tracks admitted and delivered bytes, bounds transactions, checks storage and quarantines ambiguous interrupted mutations. It refuses native replacement and does not auto-resume. | Offline coverage. Partial copies can require explicit inspection. |
| File management and preview | Ordinary candidate supports scoped create, rename, move and delete. Quick Look is a Finder behavior that can request file content. The read-only acceptance lane denies writes and content reads. | Mock file management. No physical preview claim. |
| Metadata and compatibility | The app reports known names, sizes, dates and capacity. Finder chooses how to display them. Apple silicon/macOS 26 and selectable Samsung MTP are the scoped candidate configuration. | Mock complete listings and 64-bit storage verified. Physical firmware behavior remains device-specific. |

## Scale and bottleneck

The native and personal DAV directory limit is 10,000 objects. The native result pipe is limited to 12 MiB, DAV XML is limited to 8 MiB and the page cache to 20,000 rows. The guard-only 50K, 100K, 500K and 1M cases returned 507 without iterating or growing RSS. Those are rejection measurements. They do not establish backend or Finder completion at those sizes. Running full mounted cases would cross current safeguards.

Prior mock mounted WebDAVFS enumeration at 10,000 entries took about 12.7 s on both repeated reads while two matching Depth-1 handler responses totaled about 0.47 s and 8 MB. The mount issued additional Depth-0 probes and started a second list after the cache expiry window. The large gap places the next investigation after backend response construction, in response delivery, WebDAVFS processing and Finder rendering. The available mounted measurement uses filesystem enumeration and does not isolate Finder UI rendering. Use bounded traces of request count, flags, first/last response timing and user-visible completion before changing the backend.

The reconciled release suite passed 434 WebDAV tests with zero skips. The 434th test prevents a native list success without an object dataset from serving expired rows. The exact slim runtime passed 105 tests and the launcher passed 22. NetFS initially rejected the stricter policy because the mount code required a writable mount. The metadata build now requests and verifies read-only mount flags. The strict metadata mock successfully mounted, returned all 1,000 entries in 171.8 ms cold and 137.7 ms cached, and ejected through the native mount helper.

The exact extracted package passed disconnected preflight. The one authorized connection window expired without detecting the Samsung. The launcher verified cleanup and restored the daily beta. Physical timing, Get Info, storage, mount stability and native Eject remain unmeasured. There was no automatic retry.
