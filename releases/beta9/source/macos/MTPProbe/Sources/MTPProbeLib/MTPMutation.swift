#if !MACDROID_READ_ONLY_RELEASE
import Foundation
import CryptoKit
import Darwin

/// A directory is one durable operation. Keep it until the user has reconciled
/// both copies. A pending command is never automatically sent again.
public final class MTPMutation {
    public enum Failure: Error, Equatable { case invalid, busy, conflict, corrupt, uncertain, unsupported }
    public enum Phase: String, Codable {
        case opened, staged, aborted, conflict, unsupported, submitting, uncertain, verified
    }
    public enum Intent: Codable, Equatable {
        case create, save, overwrite, rename(String), move(UInt32), delete, restore
        fileprivate var operation: MTPProtection.Operation {
            switch self {
            case .create: return .create
            case .restore: return .restore
            case .save: return .save
            case .overwrite: return .overwrite
            case .rename: return .rename
            case .move: return .move
            case .delete: return .quarantine
            }
        }
    }
    public struct Item: Codable, Equatable {
        public let storage, parent, handle: UInt32
        public let name: String
        public let uid: Data
        public let folder: Bool
        public let size: UInt64

        // Swift string equality accepts canonically equivalent spellings.
        public static func == (a: Item, b: Item) -> Bool {
            a.storage == b.storage && a.parent == b.parent && a.handle == b.handle &&
            a.name.utf8.elementsEqual(b.name.utf8) && a.uid == b.uid &&
            a.folder == b.folder && a.size == b.size
        }
    }
    public struct Digest: Codable, Equatable {
        public let size: UInt64
        public let sha256: String
        static func read(_ url: URL) throws -> Digest {
            let value = try MTPFileDigest.sha256(url)
            return Digest(size: value.size, sha256: value.hex)
        }
    }
    public struct Receipt: Codable {
        public let id: UUID
        public let device: String
        public let intent: Intent
        public let scope: MTPProtection.Scope?
        public fileprivate(set) var quarantineCopy: Digest?
        public fileprivate(set) var purgePhase: Phase?
        public let parent, targetParent: Item
        public let name, targetName: String
        public let original: Item?
        public let backup: Digest?
        public fileprivate(set) var stage: Digest?
        public fileprivate(set) var result: Item?
        public fileprivate(set) var evidence: Evidence?
        public fileprivate(set) var phase: Phase
    }

    /// Only facts supplied by a conditional operation at the point of
    /// mutation qualify. Never populate this from the request or a scan.
    public struct Evidence: Codable {
        let transaction: UUID
        let device: String
        let sourceParent, targetParent: Item
        let previous: Item?
        let previousDigest: Digest?
        let destinationWasVacant: Bool
        let committed: Item?

        func matches(_ r: Receipt) -> Bool {
            let needsVacancy: Bool
            switch r.intent {
            case .create, .rename, .move, .delete, .restore: needsVacancy = true
            default: needsVacancy = false
            }
            return transaction == r.id && device == r.device &&
                sourceParent == r.parent && targetParent == r.targetParent &&
                previous == r.original && previousDigest == r.backup &&
                (!needsVacancy || destinationWasVacant) && committed == r.result
        }
    }
    struct Outcome {
        let item: Item?
        let evidence: Evidence?
    }

    // Internal so an app cannot turn a preflight or a raw MoveObject into
    // authority to publish. A qualified backend must compare the receipt's
    // version, parent and destination at commit, including stage integrity.
    protocol Transport {
        func deviceKey() throws -> String
        func item(_ handle: UInt32) throws -> Item
        func children(_ parent: Item) throws -> [UInt32]
        func download(_ file: Item, to url: URL) throws
        // Independent of matrix approval. The connected backend also has
        // to enforce version, parent and stage binding during this operation.
        func qualified(_ operation: MTPProtection.Operation) -> Bool
        func scope(storage: UInt32) throws -> MTPProtection.Scope?
        func ownedQuarantine(storage: UInt32) throws -> Item?
        func moveToQuarantine(_ receipt: Receipt) throws -> Outcome
        func purgeConfirmed(_ receipt: Receipt, retained: Item, digest: Digest) throws
        func publish(_ receipt: Receipt, stage: URL?) throws -> Outcome
    }
    private let link: Transport
    private let registry: MTPProtection.Registry
    public let directory: URL
    public var backupURL: URL { directory.appendingPathComponent("original") }
    public var stageURL: URL { directory.appendingPathComponent("proposed") }
    private var quarantineURL: URL { directory.appendingPathComponent("quarantined") }
    private var journal: URL { directory.appendingPathComponent("receipt.json") }

    init(_ link: Transport, directory: URL, registry: MTPProtection.Registry = MTPProtection.release) {
        self.registry = registry
        self.link = link
        self.directory = directory
    }

    private func locked<T>(_ action: () throws -> T) throws -> T {
        try Self.withJournalLock(directory, action)
    }

    private static func withJournalLock<T>(_ directory: URL, _ action: () throws -> T) throws -> T {
        guard directory.isFileURL else { throw Failure.invalid }
        let fd = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY)
        guard fd >= 0 else { throw Failure.invalid }
        defer { close(fd) }
        var fs = statfs()
        guard fstatfs(fd, &fs) == 0, fs.f_flags & UInt32(MNT_LOCAL) != 0 else { throw Failure.invalid }
        var st = stat()
        guard fstat(fd, &st) == 0, st.st_uid == geteuid(), st.st_mode & 0o077 == 0 else {
            throw Failure.invalid
        }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw Failure.busy }
        return try action()
    }

    private func sync(_ url: URL) throws {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW)
        guard fd >= 0 else { throw Failure.corrupt }
        defer { close(fd) }
        guard fsync(fd) == 0 else { throw Failure.uncertain }
    }
    private func store(_ r: Receipt) throws {
        try JSONEncoder().encode(r).write(to: journal, options: .atomic)
        try sync(journal)
        try sync(directory)
    }
    private func load(_ id: UUID) throws -> Receipt {
        let r = try JSONDecoder().decode(Receipt.self, from: Data(contentsOf: journal))
        guard r.id == id else { throw Failure.invalid }
        for (url, expected) in [(backupURL, r.backup), (stageURL, r.stage), (quarantineURL, r.quarantineCopy)] {
            guard let expected else { continue }
            let attributes = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard attributes.isRegularFile == true, attributes.isSymbolicLink == false,
                  try Digest.read(url) == expected else { throw Failure.corrupt }
        }
        return r
    }
    /// Offline recovery. Even a lost acknowledgement leaves both local files
    /// and an explicit submitting/uncertain state. No device writes here.
    public func inspect(_ id: UUID) throws -> Receipt { try locked { try load(id) } }

    public enum Observation: Equatable {
        case absent, original, proposed, different, parentChanged, ambiguous
    }
    public struct Recovery {
        public let receipt: Receipt
        public let source, destination: Observation
    }

    /// Read-only reconciliation. Identical data cannot prove which writer
    /// published it. Observations never promote an uncertain receipt.
    public func reconcile(_ id: UUID) throws -> Recovery {
        try locked {
            let r = try load(id)
            guard try link.deviceKey() == r.device,
                  try link.scope(storage: r.parent.storage) == r.scope else { throw Failure.conflict }
            func observe(_ parent: Item, _ name: String) throws -> Observation {
                guard try link.item(parent.handle) == parent else { return .parentChanged }
                do {
                    guard let item = try lookup(parent, name) else { return .absent }
                    let digest = try hash(item)
                    guard try lookup(parent, name) == item, try hash(item) == digest else { return .ambiguous }
                    if item == r.original && digest == r.backup { return .original }
                    if digest == (r.stage ?? r.backup), r.intent != .delete,
                       name.utf8.elementsEqual(r.targetName.utf8), parent == r.targetParent {
                        return .proposed
                    }
                    return .different
                } catch Failure.conflict { return .ambiguous }
            }
            let source = try observe(r.parent, r.name)
            let same = r.parent == r.targetParent && r.name.utf8.elementsEqual(r.targetName.utf8)
            let destination = same ? source : try observe(r.targetParent, r.targetName)
            return Recovery(receipt: r, source: source, destination: destination)
        }
    }

    /// Recovery never dispatches a write. A stranded intent is terminal.
    /// A new third version cannot become a restore target through replay.
    public func replay(_ id: UUID) throws -> Receipt {
        try locked {
            var r = try load(id)
            if r.phase == .opened || r.phase == .staged { r.phase = .aborted }
            if r.phase == .submitting { r.phase = .uncertain }
            if r.purgePhase == .submitting { r.purgePhase = .uncertain }
            try store(r)
            return r
        }
    }

    public enum Version { case original, proposed, quarantined }

    /// Export through a local directory descriptor. Never replace an entry.
    /// Even if another retained copy is damaged, export the intact one.
    public func export(_ id: UUID, version: Version, to folder: URL, name: String) throws {
        try Self.export(id, from: directory, version: version, to: folder, name: name)
    }

    /// Can be used after a restart without constructing a transport.
    public static func export(_ id: UUID, from directory: URL, version: Version,
                              to folder: URL, name: String) throws {
        try exportLocal(from: directory, expected: id, version: version, to: folder, name: name)
    }

    static func exportLocal(from directory: URL, expected: UUID? = nil, version: Version,
                            to folder: URL, name: String) throws {
        try withJournalLock(directory) {
            let journal = directory.appendingPathComponent("receipt.json")
            let receiptFD = open(journal.path, O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK)
            guard receiptFD >= 0 else { throw Failure.corrupt }
            let file = FileHandle(fileDescriptor: receiptFD, closeOnDealloc: true)
            defer { try? file.close() }
            var info = stat()
            guard fstat(receiptFD, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
                  info.st_uid == geteuid(), info.st_size > 0, info.st_size <= 1048576,
                  let bytes = try file.read(upToCount: 1048577), bytes.count == info.st_size else {
                throw Failure.corrupt
            }
            let r = try JSONDecoder().decode(Receipt.self, from: bytes)
            guard expected.map({ $0 == r.id }) ?? true, valid(name), folder.isFileURL else { throw Failure.invalid }
            let source: URL
            let digest: Digest?
            switch version {
            case .original: (source, digest) = (directory.appendingPathComponent("original"), r.backup)
            case .proposed: (source, digest) = (directory.appendingPathComponent("proposed"), r.stage)
            case .quarantined: (source, digest) = (directory.appendingPathComponent("quarantined"), r.quarantineCopy)
            }
            guard let digest else { throw Failure.invalid }
            let dir = open(folder.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY)
            guard dir >= 0 else { throw Failure.invalid }
            defer { close(dir) }
            var fs = statfs()
            guard fstatfs(dir, &fs) == 0, fs.f_flags & UInt32(MNT_LOCAL) != 0 else { throw Failure.invalid }
            let input = open(source.path, O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK)
            guard input >= 0 else { throw Failure.corrupt }
            let reader = FileHandle(fileDescriptor: input, closeOnDealloc: true)
            defer { try? reader.close() }
            var st = stat()
            guard fstat(input, &st) == 0, st.st_mode & S_IFMT == S_IFREG else { throw Failure.corrupt }
            guard st.st_uid == geteuid(), st.st_nlink == 1, st.st_size == digest.size else { throw Failure.corrupt }
            var before = SHA256()
            while let data = try reader.read(upToCount: 1048576), !data.isEmpty { before.update(data: data) }
            guard before.finalize().map({ String(format: "%02x", $0) }).joined() == digest.sha256 else {
                throw Failure.corrupt
            }
            try reader.seek(toOffset: 0)
            let fd = openat(dir, name, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
            guard fd >= 0 else { throw errno == EEXIST ? Failure.conflict : Failure.invalid }
            let output = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            defer { try? output.close() }
            while let data = try reader.read(upToCount: 1048576), !data.isEmpty {
                try output.write(contentsOf: data)
            }
            try output.synchronize()
            try output.seek(toOffset: 0)
            var sha = SHA256()
            var size: UInt64 = 0
            while let data = try output.read(upToCount: 1048576), !data.isEmpty {
                sha.update(data: data)
                size += UInt64(data.count)
            }
            guard size == digest.size, sha.finalize().map({ String(format: "%02x", $0) }).joined() == digest.sha256,
                  fsync(dir) == 0 else { throw Failure.uncertain }
            var named = stat(), written = stat()
            guard fstat(fd, &written) == 0, fstatat(dir, name, &named, AT_SYMLINK_NOFOLLOW) == 0,
                  named.st_dev == written.st_dev, named.st_ino == written.st_ino,
                  named.st_nlink == 1, named.st_size == digest.size else { throw Failure.uncertain }
        }
    }

    private static func valid(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && name.utf16.count < 255 &&
        !name.contains("/") && !name.contains("\\") && !name.contains("\0")
    }
    private func fold(_ name: String) -> String {
        name.folding(options: .caseInsensitive, locale: Locale(identifier: "en_US_POSIX"))
    }
    private func lookup(_ parent: Item, _ name: String) throws -> Item? {
        guard parent.folder, try link.item(parent.handle) == parent else { throw Failure.conflict }
        let first = try link.children(parent)
        guard first.count <= 16384, Set(first).count == first.count else { throw Failure.conflict }
        var names = Set<String>()
        var found: Item?
        for handle in first {
            let item = try link.item(handle)
            guard item.handle == handle, item.storage == parent.storage, item.parent == parent.handle,
                  Self.valid(item.name), names.insert(fold(item.name)).inserted else { throw Failure.conflict }
            if fold(item.name) == fold(name) {
                guard item.name.utf8.elementsEqual(name.utf8), !item.folder else { throw Failure.conflict }
                found = item
            }
        }
        let last = try link.children(parent)
        guard last.count == first.count, Set(last) == Set(first),
              try link.item(parent.handle) == parent else { throw Failure.conflict }
        return found
    }
    private func hash(_ item: Item) throws -> Digest {
        let tmp = directory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: tmp) }
        try link.download(item, to: tmp)
        let value = try Digest.read(tmp)
        guard value.size == item.size, try link.item(item.handle) == item else { throw Failure.conflict }
        return value
    }

    /// Call at selection/editor open. The editor works on a copy of original.
    /// The selected handle must be nil only for a new upload.
    public func begin(_ intent: Intent, parent: UInt32, name: String, selected: UInt32?) throws -> Receipt {
        try locked {
            let fresh = intent == .create || intent == .restore
            guard try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty,
                  Self.valid(name), fresh == (selected == nil) else { throw Failure.invalid }
            let key = try link.deviceKey()
            let folder = try link.item(parent)
            let scope = try link.scope(storage: folder.storage)
            let target: Item
            let destination: String
            switch intent {
            case .delete:
                guard let owned = try link.ownedQuarantine(storage: folder.storage),
                      owned.folder, owned.handle != parent else { throw Failure.unsupported }
                target = owned
                destination = name
            case .rename(let newName):
                guard Self.valid(newName), fold(newName) != fold(name) else { throw Failure.invalid }
                destination = newName
                target = folder
            case .move(let newParent):
                guard newParent != parent else { throw Failure.invalid }
                target = try link.item(newParent)
                destination = name
            default:
                destination = name
                target = folder
            }
            guard !key.isEmpty, target.folder, target.storage == folder.storage else { throw Failure.invalid }
            let source = try lookup(folder, name)
            guard source?.handle == selected else { throw Failure.conflict }
            var backup: Digest?
            if let source {
                try link.download(source, to: backupURL)
                try sync(backupURL)
                backup = try Digest.read(backupURL)
                guard try hash(source) == backup, try lookup(folder, name) == source else { throw Failure.conflict }
            }
            let receipt = Receipt(id: UUID(), device: key, intent: intent, scope: scope, parent: folder,
                                  targetParent: target, name: name, targetName: destination,
                                  original: source, backup: backup, phase: .opened)
            try store(receipt)
            return receipt
        }
    }

    public func stage(_ id: UUID, proposal: URL? = nil) throws -> Receipt {
        try locked {
            var r = try load(id)
            guard r.phase == .opened else { throw Failure.invalid }
            switch r.intent {
            case .create, .restore, .save, .overwrite:
                guard let proposal else { throw Failure.invalid }
                let attributes = try proposal.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                guard attributes.isRegularFile == true, attributes.isSymbolicLink == false else {
                    throw Failure.invalid
                }
                let before = try Digest.read(proposal)
                try FileManager.default.copyItem(at: proposal, to: stageURL)
                try sync(stageURL)
                guard try Digest.read(stageURL) == before, try Digest.read(proposal) == before else {
                    throw Failure.conflict
                }
                r.stage = before
            default:
                guard proposal == nil else { throw Failure.invalid }
            }
            r.phase = .staged
            try store(r)
            return r
        }
    }

    private func validate(_ r: Receipt) throws {
        guard try link.deviceKey() == r.device,
              try link.scope(storage: r.parent.storage) == r.scope,
              try lookup(r.parent, r.name) == r.original else {
            throw Failure.conflict
        }
        if r.intent == .delete {
            guard r.targetParent != r.parent,
                  try link.ownedQuarantine(storage: r.parent.storage) == r.targetParent else { throw Failure.conflict }
        }
        if let original = r.original, try hash(original) != r.backup { throw Failure.conflict }
        if r.targetParent != r.parent || r.name != r.targetName {
            guard try lookup(r.targetParent, r.targetName) == nil else { throw Failure.conflict }
        }
    }
    private func verify(_ r: inout Receipt) throws {
        guard try link.deviceKey() == r.device,
              try link.scope(storage: r.parent.storage) == r.scope, let result = r.result else {
            throw Failure.uncertain
        }
        guard result.name.utf8.elementsEqual(r.targetName.utf8), result.parent == r.targetParent.handle,
              result.storage == r.targetParent.storage, !result.folder else { throw Failure.conflict }
        guard try lookup(r.targetParent, r.targetName) == result else { throw Failure.conflict }
        if r.intent == .delete {
            try link.download(result, to: quarantineURL)
            try sync(quarantineURL)
            r.quarantineCopy = try Digest.read(quarantineURL)
            guard r.quarantineCopy == r.backup else { throw Failure.conflict }
        }
        guard try hash(result) == (r.stage ?? r.backup) else { throw Failure.conflict }
        if r.targetParent != r.parent || r.name != r.targetName {
            guard try lookup(r.parent, r.name) == nil else { throw Failure.conflict }
        }
    }

    private func permitted(_ r: Receipt, _ operation: MTPProtection.Operation) -> Bool {
        guard let scope = r.scope, scope.device == r.device, scope.storage == r.parent.storage,
              scope.transport == "native-mtp" else { return false }
        let required = MTPProtection.requirements(operation)
        return registry.permits(scope, required) && required.allSatisfy(link.qualified)
    }

    /// Separate user action. A mismatch, missing evidence or uncertain reply
    /// never authorizes a second attempt. Local retained copies stay intact.
    public func purge(_ id: UUID, confirming retained: Item) throws -> Receipt {
        try locked {
            var r = try load(id)
            guard r.intent == .delete, r.phase == .verified, r.purgePhase == nil,
                  r.result == retained, let digest = r.backup, digest == r.quarantineCopy,
                  r.evidence?.matches(r) == true, permitted(r, .purge) else { throw Failure.unsupported }
            guard try link.deviceKey() == r.device, try link.scope(storage: retained.storage) == r.scope,
                  try link.ownedQuarantine(storage: retained.storage) == r.targetParent,
                  try lookup(r.targetParent, r.targetName) == retained,
                  try hash(retained) == digest else { throw Failure.conflict }
            r.purgePhase = .submitting
            try store(r)
            do {
                try link.purgeConfirmed(r, retained: retained, digest: digest)
                guard try lookup(r.targetParent, r.targetName) == nil else { throw Failure.uncertain }
            } catch {
                r.purgePhase = .uncertain
                try store(r)
                throw Failure.uncertain
            }
            r.purgePhase = .verified
            try store(r)
            return r
        }
    }

    public func commit(_ id: UUID) throws -> Receipt {
        try locked {
            var r = try load(id)
            guard r.phase == .staged else { throw Failure.invalid }
            do { try validate(r) } catch Failure.conflict {
                r.phase = .conflict
                try store(r)
                return r
            }
            guard permitted(r, r.intent.operation) else {
                r.phase = .unsupported
                try store(r)
                return r
            }
            r.phase = .submitting
            try store(r)
            do {
                let outcome: Outcome
                if r.intent == .delete {
                    outcome = try link.moveToQuarantine(r)
                } else {
                    outcome = try link.publish(r, stage: r.stage == nil ? nil : stageURL)
                }
                r.result = outcome.item
                r.evidence = outcome.evidence
                try verify(&r)
                guard outcome.evidence?.matches(r) == true else { throw Failure.uncertain }
                _ = try load(id)
            } catch Failure.conflict {
                r.phase = .conflict
                try store(r)
                return r
            } catch {
                r.phase = .uncertain
                try store(r)
                throw Failure.uncertain
            }
            r.phase = .verified
            try store(r)
            return r
        }
    }
}

extension MTPMutation {
    /// Use a new, empty, owner-only directory for each transaction. Reopen
    /// the same directory for inspection after a crash.
    public convenience init(device: MTPDevice, directory: URL) {
        self.init(Native(device: device), directory: directory)
    }

    struct Native: Transport {
        let device: MTPDevice
        func deviceKey() throws -> String {
            let info = try device.getDeviceInfo()
            guard !info.serialNumber.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw Failure.invalid
            }
            let data = try JSONEncoder().encode([info.manufacturer, info.serialNumber])
            return Data(SHA256.hash(data: data)).base64EncodedString()
        }
        func item(_ handle: UInt32) throws -> Item {
            let m = try device.getObjectInfo(objectHandle: handle)
            guard m.objectHandle == handle, m.storageID != 0, m.storageID != .max,
                  m.objectCompressedSize != .max || m.isDirectory else { throw Failure.invalid }
            return Item(storage: m.storageID, parent: m.parentObject, handle: handle, name: m.filename,
                        uid: try device.mutationUID(handle), folder: m.isDirectory,
                        size: m.isDirectory ? 0 : UInt64(m.objectCompressedSize))
        }
        func children(_ parent: Item) throws -> [UInt32] {
            try device.getObjectHandles(storageID: parent.storage, parent: parent.handle)
        }
        func download(_ file: Item, to url: URL) throws {
            try device.getObject(handle: file.handle, to: url, expectedSize: file.size)
        }
        // No tested MTP operation binds the approved version and namespace
        // to dispatch. Do not substitute SendObject, MoveObject or an edit.
        func qualified(_ operation: MTPProtection.Operation) -> Bool { false }
        func scope(storage: UInt32) throws -> MTPProtection.Scope? { nil }
        func ownedQuarantine(storage: UInt32) throws -> Item? { nil }
        func moveToQuarantine(_ receipt: Receipt) throws -> Outcome { throw Failure.unsupported }
        func purgeConfirmed(_ receipt: Receipt, retained: Item, digest: Digest) throws { throw Failure.unsupported }
        func publish(_ receipt: Receipt, stage: URL?) throws -> Outcome { throw Failure.invalid }
    }
}
#endif
