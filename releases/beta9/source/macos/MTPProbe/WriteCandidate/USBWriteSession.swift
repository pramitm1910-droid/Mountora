import CryptoKit
import Foundation
import IOKit
import SQLite3
#if PERSONAL_METADATA_VALIDATION
import os
#endif

enum MTPDirectoryProperties {
    static let filename: UInt16 = 0xDC07
    static let filenamePayloadLimit = 11 * 1024 * 1024

    static func arguments(parent: UInt32, property: UInt16) -> [UInt32] {
        // Object 0 selects immediate children of a storage root on Android.
        // The all-objects sentinel and recursive enumeration are out of scope.
        parent == UInt32.max ? [0, 0, UInt32(property), 0, 0] : [parent, 0, UInt32(property), 0, 1]
    }
}

struct CandidateWriteScope {
    let deviceRegistryID: UInt64
    let storage: UInt32
    let parent: UInt32
    let parentOfRoot: UInt32
    let folderName: String
}

// A hardware-reviewed profile pins the full GetDeviceInfo payload
// (including firmware and device identity), the writable storage and its
// proven per-object ceiling.
struct VerifiedLargeUploadProfile {
    let deviceInfoSHA256: SHA256.Digest
    let storage: UInt32
    let storageVolume: String
    let maximumBytes: UInt64

    func matches(deviceInfo: Data, operations: Set<UInt16>, storage: MTPStorageInfo) -> Bool {
        guard maximumBytes > NativeWrites.maximumSize,
              maximumBytes <= NativeWrites.maximumPayload,
              self.storage == storage.storageID, storage.isWritable,
              storageVolume.utf8.elementsEqual(storage.volumeIdentifier.utf8),
              SHA256.hash(data: deviceInfo) == deviceInfoSHA256 else { return false }
        return [UInt16(0x100B), 0x100C, 0x100D, 0x9803].allSatisfy(operations.contains)
    }

    func requireCapacity(_ size: UInt64, storage: MTPStorageInfo) throws {
        guard self.storage == storage.storageID, storage.isWritable,
              storageVolume.utf8.elementsEqual(storage.volumeIdentifier.utf8),
              size <= maximumBytes else { throw WriteFailure.unsupported }
        guard storage.maxCapacity != UInt64.max, storage.freeSpaceInBytes <= storage.maxCapacity,
              storage.freeSpaceInBytes >= size, storage.freeSpaceInObjects != 0 else {
            throw WriteFailure.rejected(0x200C)
        }
    }
}

// The caller owns the selected interface. Guarded mode uses a verified folder,
// while personal mode selects one internal storage on that same session.
final class USBWriteSession: CandidateWorkerSession, SentinelUploadPermission, UploadMetadataVerifier, SafeDeletionVerifier, OrdinaryReadWindowProvider, PersonalListingProvider, PersonalLargeUploadProvider {
    private let transport: MTPTransport
    private(set) var scope: CandidateWriteScope
    private let admit: (UInt16, UInt32, [UInt32]) throws -> Void
    private let decoder = MTPReceiveDecoder()
    private let state = NSLock()
    private(set) var operations = Set<UInt16>()
    private var active: UInt32?
    private var commandSent = false
    private var next: UInt32 = 1
    private var valid = true
    private var disposed = false
    private let connection = UUID()
    private var invalidGeneration: UUID?
    private let operationTimeout: () throws -> TimeInterval
    private(set) var revision: UInt64 = 0
    private var published: [SnapshotRow]?
    private var verifiedUpload: SnapshotRow?
    private var storageRoot: Bool { scope.parent == UInt32.max }
    private(set) var personalDeviceName = "Android"
    private(set) var personalWritable = false
    private var disposableMTPUpload = false
    private var metadataOnly = false
    private var largeUploadProfile: VerifiedLargeUploadProfile?
    private var negotiatedLargeUpload = false
    private var qualificationKey: String?
    private var qualifiedBytes: UInt64 = 0
    var verifiedLargeBytes: UInt64? { negotiatedLargeUpload ? qualifiedBytes : nil }
    private var qualificationCache: UserDefaults?
    var maximumSentinelUpload: UInt64? {
        negotiatedLargeUpload ? NativeWrites.maximumPayload : largeUploadProfile?.maximumBytes
    }

    private func normalizedParent(_ value: UInt32) -> UInt32 {
        storageRoot && value == 0 ? UInt32.max : value
    }

    private struct SnapshotRow: Equatable {
        let handle: UInt32
        let parent: UInt32
        let name: String
        let format: UInt16
        let length: UInt64?
        let readable: Bool
        var modified: String = ""

        static func == (lhs: SnapshotRow, rhs: SnapshotRow) -> Bool {
            // The path shown to WebDAV is spelling-sensitive, even when
            // Unicode regards two spellings as canonically equivalent.
            lhs.handle == rhs.handle && lhs.parent == rhs.parent &&
            lhs.name.utf8.elementsEqual(rhs.name.utf8) && lhs.format == rhs.format &&
            lhs.length == rhs.length && lhs.readable == rhs.readable && lhs.modified == rhs.modified
        }

        var wire: [String: Any] {
            var row: [String: Any] = ["handle": handle, "parent": parent, "name": name, "format": format,
                                      "size": length.map { $0 as Any } ?? NSNull(), "readable": readable]
            if !modified.isEmpty { row["modified"] = modified }
            return row
        }
    }
    private let sessionToken: String
    var rootHandle: UInt32 { scope.parent }
    var storageID: UInt32 { scope.storage }

    var generation: UUID {
        state.lock(); defer { state.unlock() }
        return invalidGeneration ?? connection
    }

    var endpointPacketSize: Int { transport.bulkOutMaxPacketSize }

    private init(transport: MTPTransport, scope: CandidateWriteScope, sessionToken: String,
                 operationTimeout: @escaping () throws -> TimeInterval,
                 admit: @escaping (UInt16, UInt32, [UInt32]) throws -> Void) {
        self.transport = transport
        self.scope = scope
        self.sessionToken = sessionToken
        self.admit = admit
        self.operationTimeout = operationTimeout
    }

    convenience init(transport: MTPTransport, scope: CandidateWriteScope, sessionToken: String = "",
         expectedSerialSHA256: String? = nil, operationTimeout: @escaping () throws -> TimeInterval = { 5 },
         admit: @escaping (UInt16, UInt32, [UInt32]) throws -> Void) throws {
        self.init(transport: transport, scope: scope, sessionToken: sessionToken,
                  operationTimeout: operationTimeout, admit: admit)
        do {
            guard scope.storage != 0, scope.storage != .max, scope.parent != 0,
                  scope.parent != .max, !scope.folderName.isEmpty else { throw WriteFailure.invalidInput }
            _ = try exchange(0x1002, [1], opens: true)
            let info = try MTPDeviceInfo.parse(from: exchange(0x1001, [], dataLimit: 16384))
            if let expectedSerialSHA256 {
                guard !info.serialNumber.isEmpty,
                      SHA256.hash(data: Data(info.serialNumber.utf8)).map({ String(format: "%02x", $0) }).joined()
                        == expectedSerialSHA256 else { throw WriteFailure.conflict }
            }
            operations = Set(info.operationsSupported)
            try verifyRoot()
            guard try storageWritable(scope.storage, generation: generation) else { throw WriteFailure.readOnly }
        } catch {
            disconnect()
            throw error
        }
    }

    #if MTP_STARTUP_DIAGNOSTIC
    static func inspectStorageEvents(_ transport: MTPTransport, registryID: UInt64,
                                     window: MTPPassiveStorageWindow, terminated: @escaping () -> Bool,
                                     seconds: TimeInterval = 30, drainSeconds: TimeInterval = 2,
                                     report: (String) -> Void) throws {
        let session = USBWriteSession(transport: transport,
            scope: CandidateWriteScope(deviceRegistryID: registryID, storage: 0,
                                       parent: .max, parentOfRoot: 0, folderName: ""),
            sessionToken: "", operationTimeout: { 5 }, admit: { code, _, _ in
                guard !terminated(), [0x1002, 0x1003, 0x1004].contains(code) else {
                    throw WriteFailure.unavailable
                }
            })
        defer { session.disconnect() }
        _ = try session.exchange(0x1002, [1], opens: true)
        report("session_open")
        func inventory() throws -> [UInt32] {
            let data = try session.exchange(0x1004, [], dataLimit: 80, startupInventory: true)
            return try handles(data, maximum: 16)
        }
        let baseline = try inventory()
        report("baseline_storage_ids=\(baseline)")
        let added = try window.observe(seconds: seconds, drainSeconds: drainSeconds,
                                       terminated: terminated, report: report)
        if added {
            let ids = try inventory()
            report("store_added_storage_ids=\(ids)")
        }
        guard !terminated(), session.canRecover(generation: session.generation) else {
            throw MTPPassiveStorageWindow.Failure.terminated
        }
        try session.closeNormally()
        report("session_closed")
    }

    static func inspectStartup(_ transport: MTPTransport, registryID: UInt64,
                               milestone: (String) -> Void) throws {
        let session = USBWriteSession(transport: transport,
            scope: CandidateWriteScope(deviceRegistryID: registryID, storage: 0,
                                       parent: .max, parentOfRoot: 0, folderName: ""),
            sessionToken: "", operationTimeout: { 5 },
            admit: { code, _, _ in
                guard (0x1001...0x1005).contains(code) else { throw WriteFailure.readOnly }
            })
        defer { session.disconnect() }
        var sent = false
        milestone("opening_session")
        do {
            _ = try session.exchange(0x1002, [1], opens: true, commandSent: {
                sent = true
                milestone("open_session_command_sent")
            })
        } catch MTPDeviceError.transportTimedOut {
            throw sent ? PersonalSessionOpenFailure.responseTimedOut : .sendTimedOut
        } catch WriteFailure.rejected(let code) {
            throw PersonalSessionOpenFailure.rejected(code)
        }
        milestone("session_open")
        let info = try MTPDeviceInfo.parse(from: session.exchange(0x1001, [], dataLimit: 16384))
        milestone("device_info_verified")
        Self.reportSupportedEvents(info, milestone: milestone)
        let ids = try session.startupStorageIDs(milestone: milestone)
        for id in ids {
            _ = try MTPStorageInfo.parse(storageID: id,
                from: session.exchange(0x1005, [id], dataLimit: 4096))
        }
        milestone("storage_info_verified")
        try session.closeNormally()
        milestone("session_closed")
    }
    #endif

    convenience init(personalTransport transport: MTPTransport, deviceRegistryID: UInt64,
                     sessionToken: String, operationTimeout: @escaping () throws -> TimeInterval = { 5 },
                     milestone: (String) -> Void = { _ in },
                     verifiedLargeUpload: VerifiedLargeUploadProfile? = nil, localQualification: Bool = false, qualificationCache: UserDefaults? = nil,
                     metadataOnly: Bool = false, disposableMTPUpload: Bool = false,
                     storageEvents: MTPStorageEvents? = nil,
                     admit: @escaping (UInt16, UInt32, [UInt32]) throws -> Void) throws {
        self.init(transport: transport,
                  scope: CandidateWriteScope(deviceRegistryID: deviceRegistryID, storage: 0,
                                             parent: UInt32.max, parentOfRoot: 0, folderName: ""),
                  sessionToken: sessionToken, operationTimeout: operationTimeout, admit: admit)
        self.metadataOnly = metadataOnly
        self.disposableMTPUpload = disposableMTPUpload
        self.storageEvents = storageEvents
        var openedPersonalSession = false
        do {
            milestone("opening_session")
            var openCommandSent = false
            do {
                _ = try exchange(0x1002, [1], opens: true, commandSent: {
                    openCommandSent = true
                    milestone("open_session_command_sent")
                })
            } catch MTPDeviceError.transportTimedOut {
                throw openCommandSent ? PersonalSessionOpenFailure.responseTimedOut : .sendTimedOut
            } catch WriteFailure.rejected(let code) {
                throw PersonalSessionOpenFailure.rejected(code)
            }
            openedPersonalSession = true
            milestone("session_open")
            let deviceInfo = try exchange(0x1001, [], dataLimit: 16384)
            let info = try MTPDeviceInfo.parse(from: deviceInfo)
            operations = Set(info.operationsSupported)
            guard info.vendorExtensionID == 6,
                  [UInt16(0x1003), 0x1004, 0x1005, 0x1007, 0x1008].allSatisfy(operations.contains),
                  operations.contains(0x101B) || operations.contains(0x95C1) else { throw WriteFailure.unsupported }
            milestone("device_info_verified")
            Self.reportSupportedEvents(info, milestone: milestone)
            storageEvents?.startAndArm()
            let ids = try startupStorageIDs(milestone: milestone)
            guard !ids.allSatisfy({ storageEvents?.readiness.isRemoved($0) == true })
            else { throw WriteFailure.unavailable }
            let storages = try availableStores(ids)
            guard !storages.isEmpty else { throw PersonalStorageFailure.descriptorsUnavailable }
            let selected = try Self.primaryStore(storages)
            guard storageEvents?.readiness.isRemoved(selected.storageID) != true
            else { throw WriteFailure.unavailable }
            // With an unavailable descriptor we cannot tell whether a locked
            // internal store is missing. A removable label alone is insufficient.
            guard storages.count == ids.count || selected.storageType == MTPStorageType.fixedRAM.rawValue
            else { throw PersonalStorageFailure.descriptorsUnavailable }
            milestone("internal_storage_verified")
            personalPrimary = selected
            personalStorages = storages
            storageSampleUptime = ProcessInfo.processInfo.systemUptime
            scope = CandidateWriteScope(deviceRegistryID: deviceRegistryID, storage: selected.storageID,
                                        parent: UInt32.max, parentOfRoot: 0, folderName: selected.displayName)
            if let label = info.displayModel,
               label.rangeOfCharacter(from: .controlCharacters) == nil {
                personalDeviceName = String(label.prefix(48))
            }
            #if !PERSONAL_READ_ONLY
            personalWritable = transport.isOfflineFixture && !metadataOnly && selected.accessCapability == 0 &&
                [UInt16(0x100B), 0x100C, 0x100D].allSatisfy(operations.contains)
            #endif
            if disposableMTPUpload {
                personalWritable = transport.isOfflineFixture && !metadataOnly && selected.accessCapability == 0 &&
                    [UInt16(0x100C), 0x100D].allSatisfy(operations.contains) &&
                    canReadFullObject(8 * 1024 * 1024)
            }
            if personalWritable, let profile = verifiedLargeUpload,
               profile.matches(deviceInfo: deviceInfo, operations: operations, storage: selected) {
                largeUploadProfile = profile
            }
            negotiatedLargeUpload = !disposableMTPUpload && localQualification && personalWritable &&
                [UInt16(0x95C1), 0x9803].allSatisfy(operations.contains)
            self.qualificationCache = qualificationCache ?? UserDefaults(suiteName: "org.macdroidbridge.large-uploads")
            if negotiatedLargeUpload, !info.serialNumber.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               selected.storageType == MTPStorageType.fixedRAM.rawValue || !selected.volumeIdentifier.isEmpty {
                let storageIdentity = [String(selected.storageID), String(selected.storageType),
                                       String(selected.filesystemType), String(selected.maxCapacity),
                                       selected.volumeIdentifier, selected.storageDescription]
                var identity = Data("large-upload-v1".utf8)
                identity.append(contentsOf: SHA256.hash(data: deviceInfo))
                identity.append(try JSONEncoder().encode(storageIdentity))
                let key = SHA256.hash(data: identity).map { String(format: "%02x", $0) }.joined()
                qualificationKey = key
                if let cached = self.qualificationCache?.string(forKey: key).flatMap(UInt64.init),
                   cached <= NativeWrites.maximumPayload {
                    qualifiedBytes = cached
                }
            }
        } catch let error as StartupStorageFailure {
            // Storage probing has its own ownership and close policy.
            stopAdmission()
            storageEvents?.stopAndDrain()
            disconnect()
            throw error
        } catch {
            storageEvents?.stopAndDrain()
            // A rejected OpenSession can mean another client owns the session.
            if openedPersonalSession && canRecover(generation: generation) {
                do {
                    try closeNormally()
                    milestone("failed_start_session_closed")
                } catch {
                    milestone("failed_start_close_unconfirmed")
                }
            } else {
                disconnect()
            }
            throw error
        }
    }

    private static func reportSupportedEvents(_ info: MTPDeviceInfo, milestone: (String) -> Void) {
        let codes = info.eventsSupported.prefix(64).map { String(format: "0x%04X", $0) }.joined(separator: ",")
        milestone("device_events_supported count=\(info.eventsSupported.count) codes=\(codes.isEmpty ? "none" : codes)")
    }

    private func startupStorageIDs(milestone: (String) -> Void) throws -> [UInt32] {
        let ownedGeneration = generation
        let ids = try queryStartupStorageIDs()
        let baselineAt = ProcessInfo.processInfo.systemUptime
        milestone("storage_baseline count=\(ids.count) uptime=\(baselineAt)")
        if !ids.isEmpty {
            storageEvents?.readiness.finishBaseline()
            milestone("storage_ids_received count=\(ids.count)")
            return ids
        }
        milestone("storage_inventory_empty_valid")
        if let storageEvents {
            switch storageEvents.readiness.followUp(baselineAt: baselineAt) {
            case .storeAdded(let id):
                let fresh = try queryStartupStorageIDs()
                milestone("storage_event_inventory count=\(fresh.count) event_id_present=\(fresh.contains(id)) uptime=\(ProcessInfo.processInfo.systemUptime)")
                if !fresh.isEmpty { return fresh }
            case .empty: break
            case .failed: throw StartupStorageFailure.transport
            case .terminated: throw StartupStorageFailure.terminated
            }
            storageEvents.stopAndDrain()
        }
        guard canRecover(generation: ownedGeneration) else { throw StartupStorageFailure.emptyCloseUnconfirmed }
        do {
            try closeNormally()
            milestone("empty_storage_session_closed")
        } catch {
            milestone("empty_storage_close_unconfirmed")
            throw StartupStorageFailure.emptyCloseUnconfirmed
        }
        throw StartupStorageFailure.empty
    }

    private func queryStartupStorageIDs() throws -> [UInt32] {
        do {
            let data = try exchange(0x1004, [], dataLimit: 80, startupInventory: true)
            return try Self.handles(data, maximum: 16)
        } catch WriteFailure.rejected(let code) {
            throw StartupStorageFailure.rejected(code)
        } catch where error is MTPFramingError || error is MTPParseError
                || error as? WriteFailure == .invalidResponse || error is GuardedHostFailure {
            throw StartupStorageFailure.invalidReply
        } catch {
            throw StartupStorageFailure.transport
        }

    }

    // The streaming path switches to bounded batches above this threshold.
    // It is also the cap for callers of the legacy single-reply listing.
    static let personalDirectoryLimit = 10_000
    private var bulkDirectoryEnabled = true
    private var bulkModifiedEnabled = true
    private var personalPrimary: MTPStorageInfo?
    private var personalStorages: [MTPStorageInfo] = []
    private var storageEvents: MTPStorageEvents?
    private var storageSampleUptime: TimeInterval = 0

    private func availableStores(_ ids: [UInt32]) throws -> [MTPStorageInfo] {
        try ids.compactMap { id in
            do {
                return try MTPStorageInfo.parse(storageID: id, from: exchange(0x1005, [id], dataLimit: 4096))
            } catch WriteFailure.rejected(let code) where
                    (code == 0x2008 || code == 0x2013) && canRecover(generation: generation) {
                // A card can disappear between GetStorageIDs and GetStorageInfo.
                return nil
            }
        }
    }

    private static func primaryStore(_ stores: [MTPStorageInfo]) throws -> MTPStorageInfo {
        // Android labels can be localized. Some responders also mark their internal
        // store as removable, so retain the existing unambiguous label fallback.
        let fixed = stores.filter { $0.storageType == MTPStorageType.fixedRAM.rawValue }
        let named = stores.filter { ["Internal storage", "Internal shared storage"].contains($0.displayName) }
        if fixed.count == 1, named.isEmpty { return fixed[0] }
        if named.count == 1, fixed.isEmpty || fixed.contains(where: { $0.storageID == named[0].storageID }) {
            return named[0]
        }
        throw PersonalStorageFailure.ambiguous
    }

    private func verifyPrimary(_ fresh: MTPStorageInfo?) throws {
        guard let original = personalPrimary, let fresh,
              fresh.maxCapacity == original.maxCapacity,
              fresh.storageID == original.storageID, fresh.storageType == original.storageType,
              fresh.filesystemType == original.filesystemType,
              fresh.volumeIdentifier == original.volumeIdentifier,
              !original.volumeIdentifier.isEmpty || fresh.storageDescription == original.storageDescription
        else {
            // Never retarget cached handles to a replacement volume within this session.
            stopAdmission()
            throw WriteFailure.unavailable
        }
    }

    func refreshPersonalStorages() throws {
        let ids = try Self.handles(exchange(0x1004, [], dataLimit: 80), maximum: 16)
        let fresh = try availableStores(ids)
        try verifyPrimary(fresh.first { $0.storageID == scope.storage })
        personalStorages = fresh
        storageSampleUptime = ProcessInfo.processInfo.systemUptime
    }

    func personalStorageStatus(refresh: Bool) throws -> [[String: Any]] {
        if refresh, storageEvents == nil, ProcessInfo.processInfo.systemUptime - storageSampleUptime >= 3 {
            try refreshPersonalStorages()
        }
        return personalStorages.filter { storageEvents?.readiness.isInvalidated($0.storageID) != true }.prefix(16).map { info in
            let total = info.maxCapacity, free = info.freeSpaceInBytes
            let known = total > 0 && total < UInt64.max && free <= total
            return ["name": String(info.displayName.unicodeScalars.filter {
                        !CharacterSet.controlCharacters.contains($0)
                    }.prefix(32)), "primary": info.storageID == scope.storage,
                    "total": known ? total as Any : NSNull(), "free": known ? free as Any : NSNull()]
        }
    }

    func listPersonal(_ parent: UInt32) throws -> [[String: Any]] {
        guard storageRoot else { throw WriteFailure.invalidInput }
        let location = WriteLocation(storage: storageID, parent: parent)
        try directory(location)
        var handles = try childHandles(location)
        if handles.isEmpty {
            handles = try childHandles(location)
            if handles.isEmpty { return [] }
        }
        return try personalRows(location, handles: handles)
    }

    private func personalRows(_ location: WriteLocation, handles: [UInt32]) throws -> [[String: Any]] {
        let parent = location.parent
        if bulkDirectoryEnabled, operations.contains(0x9805) {
            do {
                return try bulkPersonalRows(location, handles: handles)
            } catch WriteFailure.conflict {
                throw WriteFailure.conflict
            } catch {
                guard canRecover(generation: generation) else { throw error }
                // A recoverable malformed or unsupported scope falls back for
                // this page. Only operation-wide rejection disables later bulk.
                if error as? WriteFailure == .rejected(0x2005) { bulkDirectoryEnabled = false }
            }
        }
        let rows = try verifiedChildren(location, handles: handles).map { item in
            let length = item.isDirectory ? nil : try size(of: item)
            return SnapshotRow(handle: item.objectHandle, parent: parent, name: item.filename,
                               format: item.objectFormat, length: length,
                               readable: length.map(canReadFullObject) ?? false,
                               modified: item.dateModified).wire
        }
        guard Set(try childHandles(location)) == Set(handles) else { throw WriteFailure.conflict }
        return rows
    }

    func streamPersonal(_ parent: UInt32, batch: ([[String: Any]]) throws -> Void) throws -> Int {
        guard storageRoot else { throw WriteFailure.invalidInput }
        let location = WriteLocation(storage: storageID, parent: parent)
        try directory(location)
        // An anonymous scratch file stores the protocol's handle sequence.
        // Cap consumers by available disk and transfer deadlines, not row count.
        guard let scratch = tmpfile() else { throw WriteFailure.unavailable }
        defer { fclose(scratch) }
        var stats = statfs()
        guard fstatfs(fileno(scratch), &stats) == 0 else { throw WriteFailure.unavailable }
        let freeBytes = UInt64(stats.f_bavail) * UInt64(stats.f_bsize)
        let reserve: UInt64 = 1 << 30
        guard freeBytes > reserve else { throw WriteFailure.directoryLimit }
        var first = try scanPersonalHandles(location, output: scratch, scratchBudget: freeBytes - reserve)
        if first.count == 0 { first = try scanPersonalHandles(location, output: scratch, scratchBudget: freeBytes - reserve) }
        if first.count == 0 { return 0 }
        guard fflush(scratch) == 0, fseek(scratch, 0, SEEK_SET) == 0 else { throw WriteFailure.unavailable }
        if first.count <= Self.personalDirectoryLimit {
            var handles = [UInt32](repeating: 0, count: first.count)
            guard fread(&handles, MemoryLayout<UInt32>.stride, first.count, scratch) == first.count
            else { throw WriteFailure.unavailable }
            handles = handles.map(UInt32.init(littleEndian:))
            guard Set(handles).count == first.count,
                  handles.allSatisfy({ $0 != 0 && $0 != UInt32.max && $0 != parent }) else {
                throw WriteFailure.invalidResponse
            }
            let rows = try personalRows(location, handles: handles)
            for start in stride(from: 0, to: rows.count, by: 128) {
                try batch(Array(rows[start..<min(start + 128, rows.count)]))
            }
            return rows.count
        }

        var outstanding = first.count
        var buffer = [UInt32](repeating: 0, count: 128)
        while outstanding > 0 {
            let limit = min(buffer.count, outstanding)
            guard fread(&buffer, MemoryLayout<UInt32>.stride, limit, scratch) == limit else {
                throw WriteFailure.unavailable
            }
            try autoreleasepool {
                var rows: [[String: Any]] = []
                var sliceStart = ProcessInfo.processInfo.systemUptime
                for raw in buffer.prefix(limit) {
                    let handle = UInt32(littleEndian: raw)
                    guard handle != 0, handle != UInt32.max, handle != parent else {
                        throw WriteFailure.invalidResponse
                    }
                    let item = try info(handle)
                    guard item.storageID == location.storage,
                          normalizedParent(item.parentObject) == location.parent else { throw WriteFailure.conflict }
                    let length = item.isDirectory ? nil : try size(of: item)
                    rows.append(SnapshotRow(handle: handle, parent: parent, name: item.filename,
                                            format: item.objectFormat, length: length,
                                            readable: length.map(canReadFullObject) ?? false, modified: item.dateModified).wire)
                    if ProcessInfo.processInfo.systemUptime - sliceStart >= 0.25 {
                        try batch(rows)
                        rows.removeAll(keepingCapacity: true)
                        sliceStart = ProcessInfo.processInfo.systemUptime
                    }
                }
                if !rows.isEmpty { try batch(rows) }
            }
            outstanding -= limit
        }
        let verified = try scanPersonalHandles(location, output: nil)
        guard first.count == verified.count, first.digest == verified.digest else { throw WriteFailure.conflict }
        return first.count
    }

    private func scanPersonalHandles(_ location: WriteLocation, output: UnsafeMutablePointer<FILE>?,
                                     scratchBudget: UInt64 = 0)
        throws -> (count: Int, digest: SHA256.Digest) {
        let generation = self.generation
        let id = try allocate(generation, opens: false)
        var digest = SHA256()
        var prefix = Data()
        var count = 0
        var headerBytes = 0
        var written = 0
        do {
            var command = MTPDataWriter()
            command.writeUInt32(24); command.writeUInt16(1); command.writeUInt16(0x1007); command.writeUInt32(id)
            command.writeUInt32(location.storage); command.writeUInt32(0); command.writeUInt32(location.parent)
            try write(command.bytes, generation: generation)
            let deadline = ProcessInfo.processInfo.systemUptime + 30
            let header = try decoder.receive(read: {
                try self.check(generation, id)
                let remaining = deadline - ProcessInfo.processInfo.systemUptime
                guard remaining > 0 else { throw WriteFailure.unavailable }
                return try self.transport.read(maxSize: NativeWrites.chunk,
                                               timeout: min(remaining, self.operationTimeout()))
            }, onHeader: {
                guard $0.transactionID == id else { throw WriteFailure.invalidResponse }
                if $0.containerType == MTPContainerType.data.rawValue {
                    guard $0.code == 0x1007, $0.containerLength >= 16,
                          ($0.containerLength - 16).isMultiple(of: 4) else { throw WriteFailure.invalidResponse }
                    headerBytes = Int($0.containerLength)
                    if output != nil && UInt64(headerBytes - 16) > scratchBudget {
                        throw WriteFailure.directoryLimit
                    }
                }
            }, onPayload: { incoming in
                if headerBytes == 0 {
                    prefix.append(incoming)
                    return
                }
                var bytes = incoming[...]
                if prefix.count < 4 {
                    let amount = min(bytes.count, 4 - prefix.count)
                    prefix.append(contentsOf: bytes.prefix(amount))
                    bytes = bytes.dropFirst(amount)
                    if prefix.count == 4 {
                        var reader = MTPDataReader(data: prefix)
                        count = Int(try reader.readUInt32())
                        guard count == (headerBytes - 16) / 4 else { throw WriteFailure.invalidResponse }
                    }
                }
                digest.update(data: bytes)
                if let output, !bytes.isEmpty {
                    guard bytes.withUnsafeBytes({ fwrite($0.baseAddress, 1, $0.count, output) }) == bytes.count
                    else { throw WriteFailure.unavailable }
                }
                written += bytes.count
            })
            if headerBytes == 0 {
                settle(id, generation: generation)
                throw WriteFailure.rejected(header.code)
            }
            let wire = try receive(maximum: 32, generation: generation, expectedCode: nil, expectedTransaction: id)
            let response = try MTPResponseContainer.parse(from: wire).get()
            settle(id, generation: generation)
            guard response.isOK else { throw WriteFailure.rejected(response.responseCode) }
            guard prefix.count == 4, written == count * 4 else { throw WriteFailure.invalidResponse }
            return (count, digest.finalize())
        } catch {
            interrupt(id, generation: generation)
            throw error
        }
    }

    private func bulkPersonalRows(_ location: WriteLocation, handles: [UInt32]) throws -> [[String: Any]] {
        let expected = Set(handles)
        func values<T>(_ property: UInt16, type: UInt16, limit: Int,
                       parse: (inout MTPDataReader) throws -> T) throws -> [UInt32: T] {
            let args = MTPDirectoryProperties.arguments(parent: location.parent, property: property)
            var reader = MTPDataReader(data: try exchange(0x9805, args, dataLimit: limit))
            let count = try reader.readUInt32()
            guard count <= Self.personalDirectoryLimit * 2 else { throw WriteFailure.invalidResponse }
            var result = [UInt32: T](minimumCapacity: handles.count)
            for _ in 0..<count {
                let handle = try reader.readUInt32()
                guard try reader.readUInt16() == property, try reader.readUInt16() == type else {
                    throw WriteFailure.invalidResponse
                }
                let value = try parse(&reader)
                if expected.contains(handle), result.updateValue(value, forKey: handle) != nil {
                    throw WriteFailure.invalidResponse
                }
            }
            guard reader.bytesRemaining == 0, result.count == handles.count else { throw WriteFailure.invalidResponse }
            return result
        }
        let stores = try values(0xDC01, type: 0x0006, limit: 250_000) { try $0.readUInt32() }
        let parents = try values(0xDC0B, type: 0x0006, limit: 250_000) { try $0.readUInt32() }
        let formats = try values(0xDC02, type: 0x0004, limit: 210_000) { try $0.readUInt16() }
        let sizes = try values(0xDC04, type: 0x0008, limit: 330_000) { try $0.readUInt64() }
        let names = try values(MTPDirectoryProperties.filename, type: 0xFFFF,
                               limit: MTPDirectoryProperties.filenamePayloadLimit) {
            try $0.readMTPString(strict: true)
        }
        var modified: [UInt32: String] = [:]
        if bulkModifiedEnabled {
            do {
                modified = try values(0xDC09, type: 0xFFFF, limit: 11 * 1024 * 1024) {
                    try $0.readMTPString(strict: true)
                }
            } catch {
                guard canRecover(generation: generation) else { throw error }
                // Missing optional timestamps never require per-object USB
                // reads. Continue to use bulk for the required metadata.
                switch error as? WriteFailure {
                case .rejected(0x2005), .rejected(0x200A), .rejected(0xA80A):
                    bulkModifiedEnabled = false
                default: break
                }
            }
        }
        guard Set(try childHandles(location)) == expected else { throw WriteFailure.conflict }
        return try handles.map { handle in
            guard stores[handle] == location.storage, let actualParent = parents[handle],
                  normalizedParent(actualParent) == location.parent, let format = formats[handle],
                  let name = names[handle], let size = sizes[handle] else { throw WriteFailure.invalidResponse }
            let length = format == 0x3001 || size == UInt64.max ? nil : size
            return SnapshotRow(handle: handle, parent: location.parent, name: name, format: format,
                               length: length, readable: length.map(canReadFullObject) ?? false,
                               modified: modified[handle] ?? "").wire
        }
    }

    deinit { disconnect() }

    func closeNormally() throws {
        defer { disconnect() }
        _ = try exchange(0x1003, [])
    }

    func stopAdmission() {
        state.lock(); defer { state.unlock() }
        if valid {
            valid = false
            invalidGeneration = UUID()
        }
    }

    func disconnect() {
        stopAdmission()
        state.lock()
        if disposed { state.unlock(); return }
        disposed = true
        state.unlock()
        transport.abort()
        transport.close()
    }

    private func check(_ generation: UUID, _ transaction: UInt32? = nil) throws {
        state.lock(); defer { state.unlock() }
        guard valid, generation == connection, transaction == nil || transaction == active else {
            throw WriteFailure.unavailable
        }
    }

    func allocateTransaction(generation: UUID) throws -> UInt32 {
        try allocate(generation, opens: false)
    }

    private func allocate(_ generation: UUID, opens: Bool) throws -> UInt32 {
        state.lock(); defer { state.unlock() }
        guard valid, generation == connection else { throw WriteFailure.unavailable }
        guard active == nil, next != UInt32.max else { throw WriteFailure.busy }
        let id: UInt32 = opens ? 0 : next
        if !opens { next += 1 }
        active = id
        commandSent = false
        return id
    }

    func settle(_ transaction: UInt32, generation: UUID) {
        state.lock(); defer { state.unlock() }
        if valid, generation == connection, active == transaction { active = nil }
    }

    func interrupt(_ transaction: UInt32, generation: UUID) {
        // USB bulk abort cannot prove responder phase alignment. Never resync,
        // reopen, or issue cleanup writes on this connection after ambiguity.
        if (try? check(generation, transaction)) != nil { disconnect() }
    }

    func canRecover(generation: UUID) -> Bool {
        state.lock(); defer { state.unlock() }
        return valid && generation == connection && active == nil
    }

    func write(_ packet: Data, generation: UUID) throws {
        try check(generation)
        guard packet.count <= NativeWrites.chunk else { throw WriteFailure.invalidInput }
        if let transaction = try firstCommand(generation) {
            var reader = MTPDataReader(data: packet)
            let size = try reader.readUInt32()
            let type = try reader.readUInt16()
            let opcode = try reader.readUInt16()
            let identifier = try reader.readUInt32()
            guard type == 1, size == packet.count, packet.count <= 32, identifier == transaction else {
                throw WriteFailure.invalidResponse
            }
            var parameters: [UInt32] = []
            while reader.bytesRemaining > 0 { parameters.append(try reader.readUInt32()) }
            if opcode != 0x1003, storageEvents?.readiness.isRemoved(scope.storage) == true {
                throw WriteFailure.unavailable
            }
            if !transport.isOfflineFixture {
                // Positive read allowlist. Unknown vendor writes cannot inherit
                // access from GetDeviceInfo or an experimental build flag.
                switch opcode {
                case 0x1001...0x1009, 0x100A, 0x1014, 0x1015, 0x101B,
                     0x9801, 0x9802, 0x9803, 0x9805, 0x95C1: break
                default: throw WriteFailure.readOnly
                }
            }
            try admit(opcode, transaction, parameters)
            try check(generation, transaction)
        }
        try autoreleasepool { try transport.write(data: packet, timeout: operationTimeout()) }
        try check(generation)
    }

    private func firstCommand(_ generation: UUID) throws -> UInt32? {
        state.lock(); defer { state.unlock() }
        guard valid, generation == connection, let active else { throw WriteFailure.unavailable }
        if commandSent { return nil }
        commandSent = true
        return active
    }

    func receive(maximum: Int, generation: UUID) throws -> Data {
        try receive(maximum: maximum, generation: generation, expectedCode: nil, expectedTransaction: nil)
    }

    private func receive(maximum: Int, generation: UUID, expectedCode: UInt16?,
                         expectedTransaction: UInt32?) throws -> Data {
        try check(generation, expectedTransaction)
        var payload = Data()
        let header = try decoder.receive(read: {
            try self.check(generation, expectedTransaction)
            let piece = try self.transport.read(maxSize: NativeWrites.chunk, timeout: self.operationTimeout())
            try self.check(generation, expectedTransaction)
            return piece
        }, onHeader: {
            guard expectedTransaction == nil || $0.transactionID == expectedTransaction,
                  $0.containerType != MTPContainerType.data.rawValue || expectedCode == nil || $0.code == expectedCode
            else { throw WriteFailure.invalidResponse }
            if $0.containerLength > maximum, self.storageRoot, expectedCode == 0x1007,
               $0.containerType == MTPContainerType.data.rawValue,
               ($0.containerLength - 16).isMultiple(of: 4) {
                // Match only the current handle-array response. Do not drain
                // the oversized payload or reuse its interrupted transaction.
                throw WriteFailure.directoryLimit
            }
            guard $0.containerLength <= maximum else { throw WriteFailure.invalidResponse }
        }, onPayload: { payload.append($0) })
        var writer = MTPDataWriter()
        writer.writeUInt32(header.containerLength)
        writer.writeUInt16(header.containerType)
        writer.writeUInt16(header.code)
        writer.writeUInt32(header.transactionID)
        return writer.bytes + payload
    }

    private func exchange(_ code: UInt16, _ parameters: [UInt32], dataLimit: Int = 0,
                          opens: Bool = false, responseCount: UInt32? = nil, startupInventory: Bool = false,
                          commandSent: () -> Void = {}) throws -> Data {
        if code != 0x1003, storageEvents?.readiness.isRemoved(scope.storage) == true {
            throw WriteFailure.unavailable
        }
        let generation = self.generation
        let id = try allocate(generation, opens: opens)
        let response: MTPResponseContainer
        var data: Data?
        do {
            var writer = MTPDataWriter()
            writer.writeUInt32(UInt32(12 + parameters.count * 4))
            writer.writeUInt16(1)
            writer.writeUInt16(code)
            writer.writeUInt32(id)
            for parameter in parameters { writer.writeUInt32(parameter) }
            try write(writer.bytes, generation: generation)
            commandSent()
            var reply = try receive(maximum: max(32, dataLimit), generation: generation,
                                    expectedCode: code, expectedTransaction: id)
            if dataLimit != 0, reply[reply.startIndex + 4] == 2 {
                data = try MTPDataContainer.parse(from: reply).get().payload
                reply = try receive(maximum: 32, generation: generation, expectedCode: nil, expectedTransaction: id)
            }
            response = try MTPResponseContainer.parse(from: reply).get()
            try check(generation, id)
            settle(id, generation: generation)
        } catch {
            #if PERSONAL_METADATA_VALIDATION
            if error as? MTPDeviceError == .transportTimedOut {
                let log = Logger(subsystem: "org.macdroidbridge.personal", category: "usb-agent")
                log.error("stage=mtp outcome=transport_timeout opcode=\(code, format: .hex, privacy: .public)")
            }
            #endif
            interrupt(id, generation: generation)
            if opens || startupInventory || error as? WriteFailure == .directoryLimit { throw error }
            throw WriteFailure.unavailable
        }
        guard response.isOK else { throw WriteFailure.rejected(response.responseCode) }
        if startupInventory && !response.parameters.isEmpty { throw WriteFailure.invalidResponse }
        if let responseCount, response.parameters != [responseCount] { throw WriteFailure.invalidResponse }
        if dataLimit != 0, data == nil { throw WriteFailure.invalidResponse }
        return data ?? Data()
    }

    private func info(_ handle: UInt32) throws -> MTPObjectInfo {
        guard handle != 0, handle != .max else { throw WriteFailure.invalidInput }
        return try MTPObjectInfo.parse(objectHandle: handle, from: exchange(0x1008, [handle], dataLimit: 4096), strict: true)
    }

    private func verifyRoot() throws {
        if storageRoot { return }
        let root = try info(scope.parent)
        guard root.storageID == scope.storage, root.parentObject == scope.parentOfRoot,
              root.isDirectory, root.protectionStatus == 0, root.filename == scope.folderName else {
            throw WriteFailure.conflict
        }
    }

    private func directory(_ location: WriteLocation, excluding excluded: UInt32? = nil) throws {
        guard location.storage == scope.storage else { throw WriteFailure.conflict }
        try verifyRoot()
        if !storageRoot {
            var visited = Set<UInt32>()
            var handle = location.parent
            while handle != scope.parent {
                guard visited.count < 16, visited.insert(handle).inserted, handle != excluded else {
                    throw WriteFailure.conflict
                }
                handle = try verifiedDirectoryParent(handle)
            }
            return
        }

        // Brent cycle detection visits each ancestor without a depth-sized set.
        let deadline = ProcessInfo.processInfo.systemUptime + 30
        var handle = location.parent, checkpoint = handle
        var span = 1, offset = 0
        while handle != scope.parent {
            guard ProcessInfo.processInfo.systemUptime < deadline, handle != excluded else {
                throw WriteFailure.conflict
            }
            handle = try verifiedDirectoryParent(handle)
            offset += 1
            guard handle != checkpoint else { throw WriteFailure.conflict }
            if offset == span {
                checkpoint = handle
                span *= 2
                offset = 0
            }
        }
    }

    private func verifiedDirectoryParent(_ handle: UInt32) throws -> UInt32 {
        let item = try info(handle)
        guard item.isDirectory, item.storageID == scope.storage, item.protectionStatus == 0 else {
            throw WriteFailure.conflict
        }
        return normalizedParent(item.parentObject)
    }

    func storageWritable(_ storage: UInt32, generation: UUID) throws -> Bool {
        try checkStorageWritable(storage, uploadBytes: nil, generation: generation)
    }

    func storageWritable(_ storage: UInt32, uploadBytes: UInt64, generation: UUID) throws -> Bool {
        try checkStorageWritable(storage, uploadBytes: uploadBytes, generation: generation)
    }

    private func checkStorageWritable(_ storage: UInt32, uploadBytes: UInt64?, generation: UUID) throws -> Bool {
        try check(generation)
        guard storage == scope.storage else { return false }
        let allowed = try MTPStorageInfo.parse(storageID: storage, from: exchange(0x1005, [storage], dataLimit: 4096))
        if storageRoot { try verifyPrimary(allowed) }
        guard allowed.accessCapability == 0, !storageRoot || personalWritable else { return false }
        if !negotiatedLargeUpload, let uploadBytes, uploadBytes > NativeWrites.maximumSize {
            guard let largeUploadProfile else { throw WriteFailure.unsupported }
            try largeUploadProfile.requireCapacity(uploadBytes, storage: allowed)
        } else if storageRoot, let uploadBytes,
                  (allowed.maxCapacity == UInt64.max || allowed.freeSpaceInBytes > allowed.maxCapacity
                   || uploadBytes > allowed.freeSpaceInBytes || allowed.freeSpaceInObjects == 0) {
            throw WriteFailure.rejected(0x200C)
        }
        return true
    }

    private func childHandles(_ location: WriteLocation) throws -> [UInt32] {
        let limit = storageRoot ? Self.personalDirectoryLimit : 256
        let data = try exchange(0x1007, [location.storage, 0, location.parent],
                                dataLimit: storageRoot ? 16 + limit * 4 : 4120)
        let handles = try Self.handles(data, maximum: limit)
        guard !handles.contains(scope.parent) else { throw WriteFailure.conflict }
        return handles
    }

    private func verifiedChildren(_ location: WriteLocation, handles: [UInt32]) throws -> [MTPObjectInfo] {
        try handles.map { handle in
            let item = try info(handle)
            guard item.storageID == location.storage, normalizedParent(item.parentObject) == location.parent else {
                throw WriteFailure.conflict
            }
            return item
        }
    }

    private func children(_ location: WriteLocation) throws -> [MTPObjectInfo] {
        try directory(location)
        return try verifiedChildren(location, handles: childHandles(location))
    }

    private func lookupPersonal(_ location: WriteLocation, name: String, generation: UUID) throws -> MTPObjectInfo? {
        try directory(location)
        guard let scratch = tmpfile() else { throw WriteFailure.unavailable }
        defer { fclose(scratch) }
        var filesystem = statfs()
        guard fstatfs(fileno(scratch), &filesystem) == 0 else { throw WriteFailure.unavailable }
        let free = UInt64(filesystem.f_bavail) * UInt64(filesystem.f_bsize)
        let reserve: UInt64 = 1 << 30
        guard free > reserve else { throw WriteFailure.directoryLimit }
        let first = try scanPersonalHandles(location, output: scratch, scratchBudget: free - reserve)
        if first.count == 0 {
            guard try scanPersonalHandles(location, output: nil).count == 0 else { throw WriteFailure.conflict }
            return nil
        }
        guard fflush(scratch) == 0, fseek(scratch, 0, SEEK_SET) == 0 else { throw WriteFailure.unavailable }
        let decisionDeadline = ProcessInfo.processInfo.systemUptime + 30
        let temporary = FileManager.default.temporaryDirectory
        var template = Array(temporary.appendingPathComponent("macdroid-mutation-XXXXXX").path.utf8CString)
        guard let path = template.withUnsafeMutableBufferPointer({ bytes in
            mkdtemp(bytes.baseAddress!).map { String(cString: $0) }
        }) else { throw WriteFailure.unavailable }
        let directoryURL = URL(fileURLWithPath: path, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directoryURL) }
        var database: OpaquePointer?
        defer { sqlite3_close(database) }
        let indexURL = directoryURL.appendingPathComponent("handles.sqlite")
        guard sqlite3_open_v2(indexURL.path, &database, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK,
              statfs(directoryURL.path, &filesystem) == 0 else { throw WriteFailure.unavailable }
        let indexFree = UInt64(filesystem.f_bavail) * UInt64(filesystem.f_bsize)
        guard indexFree > reserve else { throw WriteFailure.directoryLimit }
        let pageBudget = (indexFree - reserve) / 4096
        let schema = """
            PRAGMA page_size=4096;
            PRAGMA max_page_count=\(pageBudget);
            PRAGMA journal_mode=OFF;
            PRAGMA cache_size=-1024;
            PRAGMA trusted_schema=OFF;
            CREATE TABLE handles (id INTEGER PRIMARY KEY);
            BEGIN;
            """
        guard sqlite3_exec(database, schema, nil, nil, nil) == SQLITE_OK else { throw WriteFailure.unavailable }
        var insert: OpaquePointer?
        defer { sqlite3_finalize(insert) }
        guard sqlite3_prepare_v2(database, "INSERT INTO handles VALUES (?)", -1, &insert, nil) == SQLITE_OK
        else { throw WriteFailure.unavailable }

        let locale = Locale(identifier: "en_US_POSIX")
        var match: MTPObjectInfo?
        var remaining = first.count
        var batch = [UInt32](repeating: 0, count: 128)
        while remaining > 0 {
            try check(generation)
            let amount = min(remaining, batch.count)
            guard fread(&batch, MemoryLayout<UInt32>.stride, amount, scratch) == amount else {
                throw WriteFailure.unavailable
            }
            try autoreleasepool {
                for raw in batch.prefix(amount) {
                    guard ProcessInfo.processInfo.systemUptime < decisionDeadline else { throw WriteFailure.unavailable }
                    let handle = UInt32(littleEndian: raw)
                    guard handle != scope.parent, handle != location.parent,
                          sqlite3_bind_int64(insert, 1, Int64(handle)) == SQLITE_OK else { throw WriteFailure.conflict }
                    switch sqlite3_step(insert) {
                    case SQLITE_DONE: break
                    case SQLITE_CONSTRAINT: throw WriteFailure.conflict
                    case SQLITE_FULL: throw WriteFailure.directoryLimit
                    default: throw WriteFailure.unavailable
                    }
                    guard sqlite3_reset(insert) == SQLITE_OK else { throw WriteFailure.unavailable }
                    let item = try info(handle)
                    guard item.storageID == location.storage,
                          normalizedParent(item.parentObject) == location.parent else { throw WriteFailure.conflict }
                    if item.filename.compare(name, options: [.caseInsensitive], locale: locale) == .orderedSame {
                        guard match == nil else { throw WriteFailure.conflict }
                        match = item
                    }
                }
            }
            remaining -= amount
        }
        let final = try scanPersonalHandles(location, output: nil)
        guard first.count == final.count, first.digest == final.digest else { throw WriteFailure.conflict }
        if let match {
            let fresh = try info(match.objectHandle)
            guard fresh.filename.utf8.elementsEqual(match.filename.utf8), fresh.storageID == match.storageID,
                  fresh.parentObject == match.parentObject, fresh.objectFormat == match.objectFormat,
                  fresh.protectionStatus == match.protectionStatus else { throw WriteFailure.conflict }
        }
        return match
    }

    func lookup(_ location: WriteLocation, name: String, generation: UUID) throws -> WriteObject? {
        try check(generation)
        let found: MTPObjectInfo?
        if storageRoot {
            found = try lookupPersonal(location, name: name, generation: generation)
        } else {
            let matches = try children(location).filter {
                $0.filename.compare(name, options: [.caseInsensitive], locale: Locale(identifier: "en_US_POSIX")) == .orderedSame
            }
            guard matches.count <= 1 else { throw WriteFailure.conflict }
            found = matches.first
        }
        guard let item = found else { return nil }
        guard item.protectionStatus == 0 else { throw WriteFailure.readOnly }
        return WriteObject(location: location, handle: item.objectHandle, format: item.objectFormat, name: item.filename)
    }

    func safeMove(_ object: WriteObject, to: WriteLocation, generation: UUID) throws -> Bool {
        try check(generation)
        guard object.handle != scope.parent else { return false }
        do {
            try directory(to, excluding: object.handle)
            return true
        } catch WriteFailure.conflict {
            return false
        }
    }

    func verifyCompletedUpload(_ object: WriteObject, size: UInt64, generation: UUID) throws {
        verifiedUpload = nil
        try check(generation)
        guard let actual = try lookup(object.location, name: object.name, generation: generation) else {
            throw WriteFailure.conflict
        }
        if storageRoot {
            // Android can classify a completed upload by extension, for example
            // changing the generic format we send to the Matroska format.
            guard actual.handle == object.handle, actual.location == object.location,
                  actual.name.utf8.elementsEqual(object.name.utf8),
                  actual.format != 0, actual.format != 0x3001 else { throw WriteFailure.conflict }
        } else {
            guard actual == object else { throw WriteFailure.conflict }
        }
        let metadata = try info(object.handle)
        if storageRoot {
            guard metadata.objectHandle == object.handle, metadata.storageID == object.location.storage,
                  normalizedParent(metadata.parentObject) == object.location.parent,
                  metadata.objectFormat == actual.format, metadata.protectionStatus == 0,
                  metadata.filename.utf8.elementsEqual(object.name.utf8) else { throw WriteFailure.conflict }
        }
        if metadata.objectCompressedSize == UInt32.max {
            guard operations.contains(0x9803) else { throw WriteFailure.unsupported }
            var reader = MTPDataReader(data: try exchange(0x9803, [object.handle, 0xDC04], dataLimit: 20))
            guard reader.bytesRemaining == 8, try reader.readUInt64() == size else { throw WriteFailure.incomplete }
        } else if UInt64(metadata.objectCompressedSize) != size {
            throw WriteFailure.incomplete
        }
        if storageRoot {
            verifiedUpload = SnapshotRow(handle: object.handle, parent: object.location.parent,
                                         name: metadata.filename, format: metadata.objectFormat,
                                         length: size, readable: canReadFullObject(size),
                                         modified: metadata.dateModified)
        }
    }

    func uploadPersonal(_ native: NativeWrites, name: String, location: WriteLocation,
                        size: UInt64, approved: Bool, checkClient: () throws -> Void,
                        onAllocated: (UInt32) throws -> Void, read: (Int) throws -> Data) throws -> UInt32 {
        let extended = size > NativeWrites.maximumSize
        if disposableMTPUpload {
            guard !approved, (1...(8 * 1024 * 1024)).contains(size),
                  name.range(of: #"\AMountora-Upload-[0-9a-f]{16,32}\.bin\z"#, options: .regularExpression) != nil,
                  location.parent != rootHandle, location.storage == storageID else { throw WriteFailure.invalidInput }
            let folder = try object(location.parent)
            guard folder.location == WriteLocation(storage: storageID, parent: rootHandle),
                  folder.name == "Download", folder.format == 0x3001 else { throw WriteFailure.conflict }
        }
        guard disposableMTPUpload || approved || (negotiatedLargeUpload && extended) else {
            return try native.upload(name, to: location, size: size, cancelled: {}, read: read)
        }
        guard canReadFullObject(size), !extended || negotiatedLargeUpload else {
            throw WriteFailure.unsupported
        }
        guard !extended || size <= qualifiedBytes || approved else { throw WriteFailure.largeUploadApproval }
        guard disposableMTPUpload || name.range(of: #"\AMountora-[0-9a-f]{32}(?:\.[A-Za-z0-9]{1,16})?\z"#,
                         options: .regularExpression) != nil else { throw WriteFailure.invalidInput }
        try checkClient()
        var sourceHash = SHA256()
        let handle: UInt32
        var allocated = false
        do {
            handle = try native.upload(name, to: location, size: size, retainUncertainObject: disposableMTPUpload,
                                       onAllocated: { handle in
                                           allocated = true
                                           if disposableMTPUpload { try onAllocated(handle) }
                                       },
                                       cancelled: { if disposableMTPUpload { try checkClient() } }) { count in
                let block = try read(count)
                sourceHash.update(data: block)
                return block
            }
        } catch {
            if extended && (allocated || (error as? WriteFailure) == .rejected(0xA809)) {
                invalidateLargeUpload()
            }
            throw error
        }
        guard let staged = try? object(handle), staged.location == location,
              staged.name.utf8.elementsEqual(name.utf8) else {
            if extended { invalidateLargeUpload() }
            throw WriteFailure.recoveryRequired(handle)
        }
        do {
            let identity = PersonalObjectIdentity(parent: location.parent, storage: location.storage,
                                                  name: name, format: staged.format, size: size)
            var actual = SHA256()
            var offset: UInt64 = 0
            let window = OrdinaryReadWindow.size * personalReadBatchWindows
            while offset < size {
                if offset % (16 << 20) == 0 { try checkClient() }
                let count = Int(min(UInt64(window), size - offset))
                try autoreleasepool {
                    let data = try ordinaryReadWindow(handle, offset: offset, count: count, identity: identity)
                    guard data.count == count else { throw WriteFailure.incomplete }
                    actual.update(data: data)
                }
                offset += UInt64(count)
            }
            guard actual.finalize() == sourceHash.finalize() else { throw WriteFailure.incomplete }
            try checkClient()
            try verifyCompletedUpload(staged, size: size, generation: generation)
        } catch {
            if extended { invalidateLargeUpload() }
            // A completed object with unverified contents may have changed
            // on the phone. Keep it for inspection and fence the connection.
            throw WriteFailure.recoveryRequired(handle)
        }
        if extended, size > qualifiedBytes {
            qualifiedBytes = size
            if let qualificationKey { qualificationCache?.set(String(size), forKey: qualificationKey) }
        }
        return handle
    }

    private func invalidateLargeUpload() {
        qualifiedBytes = 0
        if let qualificationKey { qualificationCache?.removeObject(forKey: qualificationKey) }
    }

    func takeVerifiedPersonalUpload(_ handle: UInt32) throws -> [String: Any] {
        defer { verifiedUpload = nil }
        guard let verifiedUpload, verifiedUpload.handle == handle else { throw WriteFailure.recoveryRequired(handle) }
        return verifiedUpload.wire
    }

    func capabilities() -> [String: Any] {
        var result: [String: Any] = ["mock": false, "atomicReplacement": false,
                                     "sessionToken": sessionToken, "operations": operations.sorted()]
        if storageRoot, let maximumSentinelUpload {
            result["verifiedLargeUploadLimit"] = maximumSentinelUpload
            if negotiatedLargeUpload { result["largeUploadQualifiedBytes"] = qualifiedBytes }
        }
        return result
    }

    func snapshot() throws -> [[String: Any]] {
        var dirs = [rootHandle]
        var visited = Set<UInt32>()
        var result: [SnapshotRow] = []
        while let parent = dirs.popLast() {
            guard visited.insert(parent).inserted else { throw WriteFailure.conflict }
            for item in try children(WriteLocation(storage: storageID, parent: parent)) {
                guard result.count < 128 else { throw WriteFailure.conflict }
                if item.isDirectory { dirs.append(item.objectHandle) }
                let length = item.isDirectory ? nil : try size(of: item)
                result.append(SnapshotRow(handle: item.objectHandle, parent: parent, name: item.filename,
                                          format: item.objectFormat, length: length,
                                          readable: length.map(canReadFullObject) ?? false))
            }
        }
        let stable = result.sorted { $0.handle < $1.handle }
        if stable != published {
            revision += 1
            published = stable
        }
        return stable.map(\.wire)
    }

    func object(_ handle: UInt32) throws -> WriteObject {
        guard handle != rootHandle else { throw WriteFailure.conflict }
        let item = try info(handle)
        let location = WriteLocation(storage: item.storageID, parent: normalizedParent(item.parentObject))
        guard let found = try lookup(location, name: item.filename, generation: generation),
              found.handle == handle else { throw WriteFailure.conflict }
        return found
    }

    private func canReadFullObject(_ size: UInt64) -> Bool {
        !metadataOnly && (operations.contains(0x95C1) || (operations.contains(0x101B) && size <= UInt32.max))
    }

    private func size(of info: MTPObjectInfo) throws -> UInt64? {
        if info.objectCompressedSize != UInt32.max { return UInt64(info.objectCompressedSize) }
        guard operations.contains(0x9803) else { return nil }
        var reader = MTPDataReader(data: try exchange(0x9803, [info.objectHandle, 0xDC04], dataLimit: 20))
        guard reader.bytesRemaining == 8 else { throw WriteFailure.invalidResponse }
        return try reader.readUInt64()
    }

    func bytes(_ handle: UInt32, offset: UInt64, count: Int) throws -> Data {
        try readWindow(handle, offset: offset, count: count, limit: NativeWrites.chunk)
    }

    func requireIdentity(_ identity: PersonalObjectIdentity?, for object: WriteObject) throws {
        guard storageRoot, let identity else { throw WriteFailure.conflict }
        let item = try info(object.handle)
        let current = WriteObject(location: WriteLocation(storage: item.storageID, parent: normalizedParent(item.parentObject)),
                                  handle: object.handle, format: item.objectFormat, name: item.filename)
        guard item.protectionStatus == 0, current == object,
              item.filename.utf8.elementsEqual(object.name.utf8) else { throw WriteFailure.conflict }
        try identity.require(current, length: item.isDirectory ? nil : try size(of: item))
    }

    var personalReadBatchWindows: Int {
        storageRoot && !metadataOnly ? OrdinaryReadWindow.personalBatchWindows : 1
    }

    func ordinaryReadWindow(_ handle: UInt32, offset: UInt64, count: Int,
                            identity: PersonalObjectIdentity? = nil) throws -> Data {
        let windows = identity == nil ? 1 : personalReadBatchWindows
        return try readWindow(handle, offset: offset, count: count,
                              limit: OrdinaryReadWindow.size * windows, identity: identity)
    }

    private func readWindow(_ handle: UInt32, offset: UInt64, count: Int, limit: Int, identity: PersonalObjectIdentity? = nil) throws -> Data {
        guard (0...limit).contains(count) else { throw WriteFailure.invalidInput }
        let target: WriteObject
        let initialInfo: MTPObjectInfo
        if storageRoot {
            let item = try info(handle)
            let location = WriteLocation(storage: item.storageID, parent: normalizedParent(item.parentObject))
            try directory(location)
            initialInfo = item
            target = WriteObject(location: location, handle: handle, format: item.objectFormat, name: item.filename)
        } else {
            target = try object(handle)
            initialInfo = try info(handle)
        }
        guard target.format != 0x3001, let size = try size(of: initialInfo),
              offset <= size else { throw WriteFailure.invalidInput }
        try identity?.require(target, length: size)
        guard canReadFullObject(size) else { throw WriteFailure.unsupported }
        let originalSize = Int(min(UInt64(count), size - offset))
        // A negotiated batch must fit the requested object. Preserve the
        // existing single-window EOF probe and short final read semantics.
        guard count <= OrdinaryReadWindow.size || count == originalSize else { throw WriteFailure.invalidInput }
        if originalSize == 0 { return Data() }
        let originalGeneration = generation
        var result: Data
        if storageRoot {
            // One partial-object transaction, never read past the requested
            // range. The decoder checks cancellation on each 64 KiB USB read.
            try check(originalGeneration)
            result = try readPartial(handle: handle, offset: offset, requested: UInt32(originalSize))
        } else {
            result = Data()
            result.reserveCapacity(originalSize)
            while result.count < originalSize {
                try check(originalGeneration)
                let length = min(originalSize - result.count, NativeWrites.chunk)
                result.append(try readPartial(handle: handle, offset: offset + UInt64(result.count),
                                              requested: UInt32(length)))
            }
        }
        if storageRoot || originalSize > NativeWrites.chunk {
            let after = try info(handle)
            guard after.storageID == target.location.storage, normalizedParent(after.parentObject) == target.location.parent,
                  after.filename.utf8.elementsEqual(target.name.utf8), after.objectFormat == target.format,
                  (storageRoot || after.protectionStatus == 0), try self.size(of: after) == size else { throw WriteFailure.conflict }
        }
        try check(originalGeneration)
        return result
    }

    private func readPartial(handle: UInt32, offset: UInt64, requested: UInt32) throws -> Data {
        let code: UInt16
        let args: [UInt32]
        if operations.contains(0x101B), offset <= UInt64(UInt32.max),
           UInt64(requested) <= UInt64(UInt32.max) - offset {
            code = 0x101B
            args = [handle, UInt32(offset), requested]
        } else if operations.contains(0x95C1) {
            code = 0x95C1
            args = [handle, UInt32(truncatingIfNeeded: offset), UInt32(offset >> 32), requested]
        } else {
            throw WriteFailure.unsupported
        }
        let data = try exchange(code, args, dataLimit: Int(requested) + 12, responseCount: requested)
        guard data.count == requested else { throw WriteFailure.incomplete }
        return data
    }

    func requireEmptyCollection(_ object: WriteObject) throws {
        if object.format != 0x3001 { return }
        let location = WriteLocation(storage: object.location.storage, parent: object.handle)
        if storageRoot {
            try directory(location)
            for _ in 0..<2 {
                guard try scanPersonalHandles(location, output: nil).count == 0 else { throw WriteFailure.conflict }
            }
        } else if try !children(location).isEmpty {
            throw WriteFailure.conflict
        }
    }
}

enum PersonalSessionOpenFailure: Error, Equatable {
    case sendTimedOut
    case responseTimedOut
    case rejected(UInt16)
}

enum PersonalStorageFailure: Error { case descriptorsUnavailable, ambiguous }

enum StartupStorageFailure: Error, Equatable {
    case empty, emptyCloseUnconfirmed, terminated, transport, invalidReply, rejected(UInt16)
}

enum SacrificialDiscoveryFailure: String, Error {
    case rootInventoryInvalid = "root_inventory_invalid"
    case rootObjectMetadataInvalid = "root_object_metadata_invalid"
    case parentMissing = "parent_missing"
    case parentAmbiguous = "parent_ambiguous"
    case parentNotDirectory = "parent_not_directory"
    case parentStorageMismatch = "parent_storage_mismatch"
    case parentNotAtStorageRoot = "parent_not_at_storage_root"
    case parentProtected = "parent_protected"
    case parentNotEmpty = "parent_not_empty"
}

extension USBWriteSession {
    static let discoveryLimits: [UInt16: Int] = [
        0x1002: 1, 0x1001: 1, 0x1004: 1, 0x1005: 16, 0x1007: 2, 0x1008: 256, 0x1003: 1
    ]

    static func discoveryLimits(allowExplicitRefresh: Bool) -> [UInt16: Int] {
        var limits = discoveryLimits
        if allowExplicitRefresh { limits[0x1004] = 2 }
        return limits
    }

    static func verifyRegistrySerial(_ properties: [String: Any], expected: String) throws {
        let values = ["USB Serial Number", "SerialNumber"].compactMap { properties[$0] as? String }
        guard let first = values.first, !first.isEmpty,
              values.allSatisfy({ $0 == first }), guardedSHA(Data(first.utf8)) == expected else {
            throw GuardedHostFailure.scope
        }
    }

    static func discover(transport: MTPTransport, timeout: @escaping () throws -> TimeInterval,
                         confirmRefresh: (() throws -> Void)? = nil,
                         reserve: @escaping (UInt16, UInt32, [UInt32]) throws -> Void) throws -> [String: Any] {
        let readOnly = DiscoveryTransport(transport: transport, timeout: timeout,
                                          limits: discoveryLimits(allowExplicitRefresh: confirmRefresh != nil),
                                          reserve: reserve)
        let device = MTPDevice(transport: readOnly, logsDiagnostics: false)
        defer { device.shutdown() }
        try device.openSession()
        var storageIDs = try discoverStorageIDs(device)
        var refreshed = false
        if storageIDs.isEmpty {
            guard let confirmRefresh else { throw DiscoveryStorageFailure("storage_empty_success") }
            try confirmRefresh()
            refreshed = true
            storageIDs = try discoverStorageIDs(device)
            guard !storageIDs.isEmpty else { throw DiscoveryStorageFailure("storage_empty_after_explicit_refresh") }
        }
        let matches = try storageIDs.map { id in
            try MTPStorageInfo.parse(storageID: id, from: device.discoveryMetadata(.getStorageInfo, [id]))
        }.filter { ["Internal storage", "Internal shared storage"].contains($0.displayName) }
        guard matches.count == 1, let storage = matches.first, storage.accessCapability == 0 else {
            throw GuardedHostFailure.scope
        }
        let info = try MTPDeviceInfo.parse(from: device.discoveryMetadata(.getDeviceInfo))
        let mtpSerial: String? = info.serialNumber.isEmpty ? nil : guardedSHA(Data(info.serialNumber.utf8))
        let inventory = try device.discoveryMetadata(.getObjectHandles, [storage.storageID, 0, .max])
        let root: [UInt32]
        do { root = try handles(inventory, maximum: 256) }
        catch { throw SacrificialDiscoveryFailure.rootInventoryInvalid }
        let entries: [MTPObjectInfo]
        do { entries = try root.map { handle in
            try MTPObjectInfo.parse(objectHandle: handle, from: device.discoveryMetadata(.getObjectInfo, [handle]), strict: true)
        } }
        catch { throw SacrificialDiscoveryFailure.rootObjectMetadataInvalid }
        let folders = entries.filter { $0.filename == "MacdroidBridge-Test" }
        guard !folders.isEmpty else { throw SacrificialDiscoveryFailure.parentMissing }
        guard folders.count == 1, let folder = folders.first else { throw SacrificialDiscoveryFailure.parentAmbiguous }
        guard folder.isDirectory else { throw SacrificialDiscoveryFailure.parentNotDirectory }
        guard folder.storageID == storage.storageID else { throw SacrificialDiscoveryFailure.parentStorageMismatch }
        guard folder.parentObject == 0 || folder.parentObject == UInt32.max else {
            throw SacrificialDiscoveryFailure.parentNotAtStorageRoot
        }
        guard folder.protectionStatus == 0 else { throw SacrificialDiscoveryFailure.parentProtected }
        let children = try handles(device.discoveryMetadata(.getObjectHandles, [storage.storageID, 0, folder.objectHandle]), maximum: 256)
        try device.closeSession()
        guard children.isEmpty else { throw SacrificialDiscoveryFailure.parentNotEmpty }
        return ["storage": storage.storageID, "parent": folder.objectHandle, "parentOfRoot": folder.parentObject,
                "parentName": folder.filename, "empty": true, "mtpSerialSHA256": mtpSerial.map { $0 as Any } ?? NSNull(),
                "operations": info.operationsSupported.sorted(), "refreshUsed": refreshed]
    }

    static func discoverStorageIDs(_ device: MTPDevice) throws -> [UInt32] {
        let payload: Data
        do { payload = try device.discoveryMetadata(.getStorageIDs) }
        catch let error as MTPDeviceError {
            switch error {
            case .mtpTransferFailed(_, _, _, let code, _, _, _), .protocolRejected(let code):
                throw DiscoveryStorageFailure(code == 0x2001 ? "storage_response_missing_data" : "storage_device_error", response: code)
            case .receiveDataFailed: throw DiscoveryStorageFailure("storage_transaction_or_opcode_mismatch")
            case .transportTimedOut: throw DiscoveryStorageFailure("storage_transport_timeout")
            case .deviceDisconnected: throw DiscoveryStorageFailure("storage_transport_disconnected")
            default: throw DiscoveryStorageFailure("storage_transport_failure")
            }
        } catch is MTPDiscoveryContainerLimit {
            throw DiscoveryStorageFailure("storage_container_limit_exceeded")
        } catch is MTPParseError {
            throw DiscoveryStorageFailure("storage_malformed_response")
        } catch is MTPFramingError {
            throw DiscoveryStorageFailure("storage_malformed_response")
        } catch is GuardedHostFailure {
            throw DiscoveryStorageFailure("storage_guard_validation_failed")
        } catch {
            throw DiscoveryStorageFailure(MTPTransportErrorClassifier.isTimeout(error) ? "storage_transport_timeout" : "storage_transport_failure")
        }
        var reader = MTPDataReader(data: payload)
        let ids: [UInt32]
        do { ids = try reader.readUInt32Array() }
        catch { throw DiscoveryStorageFailure("storage_malformed_array") }
        guard reader.bytesRemaining == 0 else { throw DiscoveryStorageFailure("storage_malformed_array") }
        guard ids.count <= 16, Set(ids).count == ids.count, ids.allSatisfy({ $0 != 0 && $0 != .max }) else {
            throw DiscoveryStorageFailure("storage_invalid_ids")
        }
        return ids
    }

    static func handles(_ data: Data, maximum: Int) throws -> [UInt32] {
        var reader = MTPDataReader(data: data)
        let count = Int(try reader.readUInt32())
        guard count <= maximum, reader.bytesRemaining == count * 4 else { throw GuardedHostFailure.scope }
        let values = try (0..<count).map { _ in try reader.readUInt32() }
        guard Set(values).count == count, values.allSatisfy({ $0 != 0 && $0 != .max }) else {
            throw GuardedHostFailure.scope
        }
        return values
    }
}


struct DiscoveryStorageFailure: Error, CustomStringConvertible {
    let code: String
    let response: UInt16?

    init(_ code: String, response: UInt16? = nil) {
        self.code = code
        self.response = response
    }

    var description: String {
        response.map { "\(code) (response=0x" + String($0, radix: 16) + ")" } ?? code
    }
}

final class DiscoveryTransport: MTPOfflineFixture {
    var simulatedOnly: Bool { transport.isOfflineFixture }
    private let transport: MTPTransport
    private let deadline: () throws -> TimeInterval
    private let reserve: (UInt16, UInt32, [UInt32]) throws -> Void
    private var used: [UInt16: Int] = [:]
    private let limits: [UInt16: Int]

    init(transport: MTPTransport, timeout: @escaping () throws -> TimeInterval, limits: [UInt16: Int],
         reserve: @escaping (UInt16, UInt32, [UInt32]) throws -> Void) {
        self.transport = transport
        self.deadline = timeout
        self.limits = limits
        self.reserve = reserve
    }

    var bulkOutMaxPacketSize: Int { transport.bulkOutMaxPacketSize }

    func write(data: Data, timeout: TimeInterval) throws {
        let header = try MTPContainerHeader.parse(from: data).get()
        guard header.containerType == MTPContainerType.command.rawValue, header.containerLength == data.count,
              (12...32).contains(data.count), (data.count - 12).isMultiple(of: 4),
              let cap = limits[header.code], used[header.code, default: 0] < cap else {
            throw GuardedHostFailure.budget
        }
        var reader = MTPDataReader(data: Data(data.dropFirst(12)))
        let parameters = try (0..<((data.count - 12) / 4)).map { _ in try reader.readUInt32() }
        _ = try deadline()
        try reserve(header.code, header.transactionID, parameters)
        used[header.code, default: 0] += 1
        try transport.write(data: data, timeout: min(timeout, deadline()))
    }

    func read(maxSize: Int, timeout: TimeInterval) throws -> Data {
        try transport.read(maxSize: maxSize, timeout: min(timeout, deadline()))
    }

    func abort() { transport.abort() }
    func close() { transport.close() }
    func isTerminalError(_ error: Error) -> Bool { transport.isTerminalError(error) }
}

extension USBWriteSession {
    /// Stream one exact, previously uploaded object into a synchronous sink.
    /// Any ambiguous frame fences the entire session before cleanup is considered.
    func streamBenchmarkObject(_ target: WriteObject, size: UInt64, sink: (Data) throws -> Void) throws {
        guard operations.contains(0x1009), size > 0, size <= 1_073_741_824,
              try object(target.handle) == target, target.format != 0x3001,
              try self.size(of: info(target.handle)) == size else { throw WriteFailure.conflict }
        let generation = self.generation
        let id = try allocateTransaction(generation: generation)
        do {
            let command = MTPCommandContainer(code: .getObject, transactionID: id, parameters: [target.handle])
            try write(command.serialise(), generation: generation)
            var consumed: UInt64 = 0
            _ = try decoder.receive(read: {
                try self.check(generation, id)
                let bytes = try self.transport.read(maxSize: NativeWrites.chunk, timeout: self.operationTimeout())
                try self.check(generation, id)
                return bytes
            }, expectedDataLength: size, onHeader: { header in
                guard header.containerType == MTPContainerType.data.rawValue,
                      header.transactionID == id, header.code == 0x1009,
                      UInt64(header.containerLength) == size + 12 else { throw WriteFailure.invalidResponse }
            }, onPayload: { chunk in
                guard UInt64(chunk.count) <= size - consumed else { throw WriteFailure.invalidResponse }
                try sink(chunk)
                consumed += UInt64(chunk.count)
            })
            let bytes = try receive(maximum: 32, generation: generation, expectedCode: nil, expectedTransaction: id)
            let reply = try MTPResponseContainer.parse(from: bytes).get()
            guard reply.isOK, reply.transactionID == id, consumed == size else { throw WriteFailure.invalidResponse }
            settle(id, generation: generation)
        } catch {
            interrupt(id, generation: generation)
            throw error
        }
    }
}
