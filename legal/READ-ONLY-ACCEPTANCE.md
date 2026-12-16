# One Read-Only Hardware Acceptance Session

Ready for owner scheduling. The Samsung stays unplugged until a future, explicitly approved session reaches its connection cue. Keep the daily beta, both rollback versions, and frozen artifacts intact. The metadata-only candidate uses its own bundle identifier and has no installer step in this session.

Use the corrected launcher with the new checksum-pinned metadata-only bundle. Preserve the signed `a3727952` and `1e7bfe2e` archives as historical evidence. The launcher queries the same IOService device class that the app uses for discovery. A successful empty result means no matching devices. An invalid result, timeout or command error cannot clear the attachment or restoration gates.

The later physical run reached browsing, then macOS reported system memory pressure at warning level with no RSS, swap or disk limit breached. The busy eject left the mount in cleanup. The same staged app then reached its explicit Retry path and created a second owned mount. The new metadata bundle allows one automatic attempt for its lifetime. It has no Manual Retry and cannot mount again after USB rediscovery. The supervisor continues observing during cleanup and withholds daily restoration while any USB device, worker or WebDAV mount in the acceptance scope remains unverified. Resource thresholds and the shared lease are unchanged.

## Before the connection cue

1. Verify the exact metadata app signature, its recorded executable SHA-256 and its `metadata-only` backend. Verify the known daily executable pin, active and rollback manifests, frozen release checksums, disconnected state, that no WebDAV volume is mounted, and normal memory pressure. Use `validation/run-read-only-finder.py --preflight` with the pinned app and daily bundle. The private metadata build includes `METADATA-EXECUTABLE-SHA256` beside its payload. Obtain the daily app pin from its verified installed manifest. Repeat preflight immediately before the approved live run.
2. Use one direct data-capable USB cable and one connection. Start the existing supervised launcher with the same pins and `--run` targeting a new local private evidence file only after approval. The launcher briefly retires the daily process without changing its installation or startup configuration, verifies the staged app lease, and emits the connect cue. A pressure warning, competing process, wrong pin, or uncertain USB ownership stops the session.
3. Select Android File Transfer once. Verify one Finder Locations row and one owned WebDAV mount. The monitor records sanitized total, loopback, and other mount counts on changes. Any extra mount, unexpected origin, loss of ownership, or remount fails acceptance. Leave any unrelated mount alone.

## Browse and check Get Info

- Before the session, identify the previously slow folder, the formerly incomplete folder, and one large folder the owner is comfortable viewing. Compare independent entry counts using only directory information. Record cold and repeated listings, distinguishing cached data from Finder-only display. An incomplete or failed listing must surface as unavailable or incomplete.
- Open and close Finder Get Info twice on one known existing regular file and one folder. Confirm type and the file's known size against the independent reference. Verify the same volume and browsing remain available after closing each window. Avoid Quick Look, opening files, copying, changes, and downloads. This candidate permits metadata and session closure only.
- Compare the independently observed Internal capacity and free bytes against the app and Finder metadata where the OS shows them. Report unknown optional storage as unknown. Keep paths, filenames, Android identifiers, credentials, and images of personal files out of the report.

## Independent Android reference before connecting

Gather these values on the unplugged Samsung. Keep the mapping to exact folders private. Record the comparison values before starting the supervisor so the mount window is available for Finder.

| Reference | What to record directly on Android |
| --- | --- |
| Previously slow folder | Open the exact folder in Samsung My Files and record the number of immediate files and subfolders. |
| Formerly incomplete folder | Record the immediate item count in the same way. |
| Large folder suitable for the test | Record the immediate item count and the visibility scope, including whether hidden entries are shown. |
| File for Get Info | Record its size from Details, with the exact byte count when available. Record whether the modification date can be compared. |
| Internal storage | Record total and free space from Android’s storage view. Keep the displayed units and precision. Derive free from total minus used only when both refer to the same storage volume. |

Use My Files’ direct-list count when available or count the entries in that directory. A recursive folder size or descendant count cannot serve as the reference. Match the visibility scope between Android and Finder and mark any inaccessible or ambiguous count unavailable. A second listing of the Mac mount uses the same candidate data and cannot count as independent evidence.

During the authorized session record the app menu’s Internal total and free and Finder’s volume Get Info separately. Compare the same internal volume using the Android display’s rounding precision. A zero capacity, unavailable capacity, or irreconcilable volume difference leaves the storage check open. The new bundle exposes the same known primary quota at the WebDAV mount root and at `/Phone/`. The previous bundle exposed it only at `/Phone/`, while WebDAVFS requests filesystem capacity at the mount root.

Samsung My Files showed 176.4 GB used of the advertised 256 GB. An independent handset-side read with `df -k -P /storage/emulated/0` measured 240,868,392,960 total bytes, which rounds to the Mac menu’s MTP total of 240.87 GB. This verifies the shared-filesystem capacity and explains the different device-level total. The handset reported 79,326,810,112 bytes available. The earlier Mac reading was 79.66 GB available. Verify free space with contemporaneous samples before arming guarded writes, since these two samples were taken at different times. The saved listing, Get Info and Finder Eject results remain valid. [Samsung model specifications](https://www.samsung.com/in/smartphones/galaxy-s/galaxy-s24-fe-graphite-256gb-sm-s721bzkcins/) · [Android MTP filesystem accounting](https://android.googlesource.com/platform/frameworks/base/+/3766a7a27535101e62af958b1d2d710daa166d7d/media/mtp/MtpStorage.cpp)

## Eject and close

Use Finder's native eject control. Confirm the entry is gone, submit the compact summary as one newline-terminated JSON object, and wait for the disconnect cue. Unplug once and let the launcher verify closure before restoring the daily process. On an unexpected mount or uncertain closure, preserve the evidence and stop rather than forcing a retry or touching an unrelated mount. The launcher requires a positive closure observation before daily restoration. This is a read-only session with no write authorization.

The JSON requires top-level `slowFolder`, `missingFolder`, `largeFolder`, `storage`, `locations`, `getInfo`, and `nativeEject`. Each folder has `entries`, `referenceEntries`, `coldMs`, `cachedMs`, and `cacheSource` (`backend` or `finder-only`). Each storage row has `totalBytes`, `freeBytes` and `androidComparison` (`matched`, `matched-with-rounding` or for optional storage `unavailable`). Put the internal storage row first. The `locations` object records `personalized`, `ejectIcon` and `disappeared`. The `getInfo` object records `fileCycles`, `folderCycles`, `fileBytes`, `referenceFileBytes`, `fileTypeConfirmed`, `folderTypeConfirmed`, `sameMount`, and `browseAfter`. Record observations from the actual session. The complete object must fit on a single line of 4096 characters or less.

See [acceptance verification and constraints](ACCEPTANCE-STATUS.md) and the launcher usage from `python3 -B validation/run-read-only-finder.py --help`.

## Final evidence fields and limits

The current launcher also requires `usedBytes` in each storage row. Where total and free are known, used is their difference. In `getInfo`, supply `timestamp` as `matched` or `unavailable`. Compare dates privately and record the outcome only. The launcher gives the owned mount a session-local label and records lifecycle cues with monotonic timestamps. Paths, hosts, port numbers, names and identifiers stay out of the shared record.

Capture closure counters from the local unified log in the launcher session window. Filter `/usr/bin/log show --start … --end … --style ndjson` by `eventMessage CONTAINS "metadata_acceptance_http" OR eventMessage BEGINSWITH "stage=metadata_acceptance_native"`. Record only the fixed HTTP method/status-class totals and the integer admitted native command count from the matching session. The HTTP count covers responses sent. The native count covers commands admitted to transport, including session close. A missing or duplicate closure counter leaves the evidence incomplete. Retain the launcher's monotonic cue and resource records alongside the counts. Leave the raw unified log local.

## Separate 512 KiB transfer acceptance

After the read-only session, require a pass and verified restoration before staging a separate bounded attempt. Obtain separate owner approval for the exact guarded worker and sacrificial scope. Verify the worker pin and existing approved public key, then obtain fresh disconnected observations, a scope-bound receipt and a one-use owner-signed envelope through the existing verifier. The previous receipt is expired and consumed. Use generated bytes and record source digest, upload duration and automatic size refresh. Download independently of the first Finder cache, compare SHA-256, rename, move within the approved scope, and remove only the verified sacrificial objects. Record byte counts and durations for the exact run, then verify normal eject, physical disconnect and daily restoration. Keep the 4,294,967,282-byte upload ceiling for unverified physical devices.

## Consolidated package and timing procedure

Use the verified extraction of the new `read-only-acceptance.zip` and its matching `METADATA-EXECUTABLE-SHA256` for this session. The GUI installer is the ordinary private beta for clean-machine checks. Stage the metadata app through the supervised launcher using `--preflight` before any approved `--run`. A normal disconnected pressure reading clears preflight only. A warning during browsing still stops acceptance.

Start each cold reading on a first listing or after allowing the three-second backend cache to expire. Immediately repeat on the same folder and record whether Finder reused its own view or issued another DAV listing. Correlate with the redacted session counters. Report a Finder-only timing when there is no attributable backend measurement. Compare actual entry counts for a small reference folder, the previously slow or incomplete folders, and one large folder. Retain delays, errors, and unavailable results as observations. Do not substitute a partial result or manual retry for the original sample. Complete Get Info, used/free/total storage, one owned mount, native Eject and supervised restoration in the same authorized connection.
