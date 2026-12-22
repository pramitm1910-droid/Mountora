import Foundation

enum WriteCommand: UInt16, Hashable {
    case delete = 0x100B
    case sendInfo = 0x100C
    case sendObject = 0x100D
    case move = 0x1019
    case propertyDescriptor = 0x9802
    case setProperty = 0x9804
}

enum WriteFailure: Error, Equatable {
    case largeUploadApproval
    case unavailable, unsupported, readOnly, busy, conflict, invalidInput, invalidResponse, incomplete
    case directoryLimit
    case rejected(UInt16)
    case recoveryRequired(UInt32?)
}

struct WriteLocation: Equatable {
    let storage: UInt32
    let parent: UInt32
}

struct WriteObject: Equatable {
    let location: WriteLocation
    let handle: UInt32
    let format: UInt16
    let name: String
}

struct WriteReply {
    let code: UInt16
    var parameters: [UInt32] = []
    var data = Data()
}

// The fixture adapter owns transaction IDs, response framing, and connection generation.
// A real adapter must provide session-checked mutations and synchronized recovery.
protocol WriteTransport: AnyObject {
    var generation: UUID { get }
    var operations: Set<UInt16> { get }
    func storageWritable(_ storage: UInt32, generation: UUID) throws -> Bool
    func storageWritable(_ storage: UInt32, uploadBytes: UInt64, generation: UUID) throws -> Bool
    func lookup(_ location: WriteLocation, name: String, generation: UUID) throws -> WriteObject?
    func safeMove(_ object: WriteObject, to: WriteLocation, generation: UUID) throws -> Bool
    func command(_ code: WriteCommand, _ parameters: [UInt32], data: Data?,
                 generation: UUID) throws -> WriteReply
    func sendObject(size: UInt32, generation: UUID, next: (Int) throws -> Data) throws -> WriteReply
    func canRecover(generation: UUID) -> Bool
}

extension WriteTransport {
    func storageWritable(_ storage: UInt32, uploadBytes: UInt64, generation: UUID) throws -> Bool {
        try storageWritable(storage, generation: generation)
    }
}


// This capability is opt-in. Standard MTP commands cannot provide the atomic
// compare-and-swap needed to replace a file while preserving the original.
protocol AtomicReplacement: AnyObject {
    var permitsAtomicReplacement: Bool { get }
    func completedSize(_ object: WriteObject, generation: UUID) throws -> UInt64?
    func replace(staged: WriteObject, expected: WriteObject, generation: UUID) throws -> Bool
}

protocol LargeUploadTransport: AnyObject {
    var maximumSentinelUpload: UInt64? { get }
    func sendLargeObject(size: UInt64, generation: UUID, next: (Int) throws -> Data) throws -> WriteReply
}

protocol SafeDeletionVerifier: AnyObject {
    func requireEmptyCollection(_ object: WriteObject) throws
}

protocol UploadMetadataVerifier: AnyObject {
    func verifyCompletedUpload(_ object: WriteObject, size: UInt64, generation: UUID) throws
}

final class NativeWrites {
    static let chunk = 64 * 1024
    static let maximumSize = UInt64(UInt32.max) - 13
    // File offsets are signed 64-bit. USB framing arithmetic is unsigned.
    static let maximumPayload = UInt64(Int64.max)
    static let fileName: UInt16 = 0xDC07

    private let transport: WriteTransport
    private let generation: UUID
    private let lock = NSLock()

    init(transport: WriteTransport) {
        self.transport = transport
        self.generation = transport.generation
    }

    func supports(_ commands: WriteCommand...) -> Bool {
        transport.generation == generation &&
            commands.allSatisfy { transport.operations.contains($0.rawValue) }
    }

    func createFolder(_ name: String, in location: WriteLocation) throws -> UInt32 {
        try exclusive {
            try require(.sendInfo)
            try writable(location)
            try vacant(name, in: location)
            return try create(name, in: location, size: 0, folder: true)
        }
    }

    func upload(_ name: String, to location: WriteLocation, size: UInt64,
                replacing expected: WriteObject? = nil, retainUncertainObject: Bool = false,
                onAllocated: (UInt32) throws -> Void = { _ in }, cancelled: () throws -> Void,
                read: (Int) throws -> Data) throws -> UInt32 {
        try exclusive {
            try require(.sendInfo, .sendObject)
            if !retainUncertainObject { try require(.delete) }
            guard expected == nil || !retainUncertainObject else { throw WriteFailure.unsupported }
            if size > Self.maximumSize {
                guard expected == nil else { throw WriteFailure.unsupported }
                guard let limit = (transport as? LargeUploadTransport)?.maximumSentinelUpload,
                      transport is UploadMetadataVerifier,
                      size <= min(limit, Self.maximumPayload) else { throw WriteFailure.invalidInput }
            }
            try writable(location, uploadBytes: size)
            if let expected {
                guard expected.location == location, expected.name == name, expected.format != 0x3001,
                      let atomic = transport as? AtomicReplacement, atomic.permitsAtomicReplacement else {
                    throw WriteFailure.unsupported
                }
                try current(expected)
                let temporary = ".macdroidbridge-write-\(UUID().uuidString)"
                try vacant(temporary, in: location)
                let handle = try transfer(temporary, to: location, size: size, onAllocated: onAllocated, cancelled: cancelled, read: read)
                let staged = WriteObject(location: location, handle: handle, format: 0x3000, name: temporary)
                // An ambiguous swap must be reconciled in the same session. Never
                // delete either handle when the original or staged identity moved.
                do {
                    guard try atomic.completedSize(staged, generation: generation) == size else {
                        throw WriteFailure.incomplete
                    }
                    try cancelled()
                } catch {
                    try discard(staged)
                    throw error
                }
                do {
                    if try atomic.replace(staged: staged, expected: expected, generation: generation) {
                        return handle
                    }
                } catch {
                    guard transport.generation == generation, transport.canRecover(generation: generation),
                          let winner = try? transport.lookup(location, name: name, generation: generation) else {
                        throw WriteFailure.recoveryRequired(handle)
                    }
                    if winner.handle == handle, winner.format == staged.format {
                        guard (try? atomic.completedSize(winner, generation: generation)) == size else {
                            throw WriteFailure.recoveryRequired(handle)
                        }
                        return handle
                    }
                    guard winner == expected else { throw WriteFailure.recoveryRequired(handle) }
                    try discard(staged)
                    throw error
                }
                try discard(staged)
                throw WriteFailure.conflict
            }
            try vacant(name, in: location)
            return try transfer(name, to: location, size: size, retainUncertainObject: retainUncertainObject,
                                onAllocated: onAllocated, cancelled: cancelled, read: read)
        }
    }

    private func transfer(_ name: String, to location: WriteLocation, size: UInt64, retainUncertainObject: Bool = false,
                          onAllocated: (UInt32) throws -> Void, cancelled: () throws -> Void, read: (Int) throws -> Data) throws -> UInt32 {
        try cancelled()
        let handle = try create(name, in: location, size: size <= Self.maximumSize ? size : UInt64(UInt32.max), folder: false)
        let staged = WriteObject(location: location, handle: handle, format: 0x3000, name: name)
        var remaining = size
        do {
            try onAllocated(handle)
            try cancelled()
            func nextChunk(_ capacity: Int, _ cancelled: () throws -> Void, _ read: (Int) throws -> Data) throws -> Data {
                try cancelled()
                guard self.transport.generation == self.generation else { throw WriteFailure.unavailable }
                guard capacity > 0 else { throw WriteFailure.invalidInput }
                if remaining == 0 { return Data() }
                let limit = Int(min(remaining, UInt64(min(capacity, Self.chunk))))
                let data = try read(limit)
                guard !data.isEmpty, data.count <= limit else { throw WriteFailure.incomplete }
                try cancelled()
                remaining -= UInt64(data.count)
                return data
            }
            let reply: WriteReply
            if size <= Self.maximumSize {
                reply = try transport.sendObject(size: UInt32(size), generation: generation) {
                    try nextChunk($0, cancelled, read)
                }
            } else {
                guard let large = transport as? LargeUploadTransport else { throw WriteFailure.unsupported }
                reply = try large.sendLargeObject(size: size, generation: generation) { try nextChunk($0, cancelled, read) }
            }
            try check(reply)
            guard remaining == 0 else { throw WriteFailure.incomplete }
            try cancelled()
            try (transport as? UploadMetadataVerifier)?.verifyCompletedUpload(staged, size: size, generation: generation)
            return handle
        } catch {
            if retainUncertainObject { throw WriteFailure.recoveryRequired(handle) }
            try discard(staged)
            throw error
        }
    }

    private func discard(_ staged: WriteObject) throws {
        guard transport.generation == generation, transport.canRecover(generation: generation) else {
            throw WriteFailure.recoveryRequired(staged.handle)
        }
        do {
            let current = try transport.lookup(staged.location, name: staged.name, generation: generation)
            // A device may already have discarded an interrupted upload.
            guard let current else { return }
            guard current == staged else { throw WriteFailure.conflict }
            try check(transport.command(.delete, [staged.handle, 0], data: nil, generation: generation))
        } catch {
            throw WriteFailure.recoveryRequired(staged.handle)
        }
    }

    func rename(_ object: WriteObject, to name: String) throws {
        try exclusive {
            try require(.propertyDescriptor, .setProperty)
            try writable(object.location)
            try current(object)
            if name == object.name { return }
            try vacant(name, in: object.location, excluding: object)
            try requireWritableFilename(format: object.format)
            var writer = MTPDataWriter()
            writer.writeMTPString(name)
            try check(transport.command(.setProperty, [object.handle, UInt32(Self.fileName)],
                                        data: writer.bytes, generation: generation))
        }
    }

    private func requireWritableFilename(format: UInt16) throws {
        let reply = try transport.command(.propertyDescriptor,
                                          [UInt32(Self.fileName), UInt32(format)],
                                          data: nil, generation: generation)
        try check(reply)
        var reader = MTPDataReader(data: reply.data)
        guard let property = try? reader.readUInt16(), property == Self.fileName,
              let type = try? reader.readUInt16(), type == 0xFFFF,
              let access = try? reader.readUInt8(), access == 1 else { throw WriteFailure.unsupported }
    }

    func move(_ object: WriteObject, to destination: WriteLocation) throws {
        try exclusive {
            try require(.move)
            try writable(object.location)
            try writable(destination)
            try current(object)
            if object.location == destination { return }
            guard object.location.storage == destination.storage,
                  try transport.safeMove(object, to: destination, generation: generation) else {
                throw WriteFailure.unsupported
            }
            try vacant(object.name, in: destination)
            try check(transport.command(.move, [object.handle, destination.storage, destination.parent],
                                        data: nil, generation: generation))
        }
    }

    func replaceByMove(_ source: WriteObject, expected: WriteObject) throws {
        try exclusive {
            guard source.format != 0x3001, expected.format != 0x3001,
                  let atomic = transport as? AtomicReplacement, atomic.permitsAtomicReplacement else {
                throw WriteFailure.unsupported
            }
            try writable(source.location)
            try writable(expected.location)
            try current(source)
            try current(expected)
            if source == expected { return }
            guard let size = try atomic.completedSize(source, generation: generation) else {
                throw WriteFailure.unsupported
            }
            do {
                if try atomic.replace(staged: source, expected: expected, generation: generation) { return }
            } catch {
                guard transport.generation == generation, transport.canRecover(generation: generation),
                      let winner = try? transport.lookup(expected.location, name: expected.name,
                                                         generation: generation) else {
                    throw WriteFailure.recoveryRequired(source.handle)
                }
                if winner.handle == source.handle, winner.format == source.format {
                    guard (try? atomic.completedSize(winner, generation: generation)) == size else {
                        throw WriteFailure.recoveryRequired(source.handle)
                    }
                    return
                }
                guard winner == expected,
                      (try? transport.lookup(source.location, name: source.name, generation: generation)) == source
                else { throw WriteFailure.recoveryRequired(source.handle) }
                throw error
            }
            throw WriteFailure.conflict
        }
    }

    func delete(_ object: WriteObject) throws {
        try exclusive {
            try require(.delete)
            try writable(object.location)
            try current(object)
            try (transport as? SafeDeletionVerifier)?.requireEmptyCollection(object)
            try check(transport.command(.delete, [object.handle, 0], data: nil, generation: generation))
        }
    }

    private func exclusive<T>(_ work: () throws -> T) throws -> T {
        guard lock.try() else { throw WriteFailure.busy }
        defer { lock.unlock() }
        guard transport.generation == generation else { throw WriteFailure.unavailable }
        return try work()
    }

    private func require(_ commands: WriteCommand...) throws {
        guard commands.allSatisfy({ transport.operations.contains($0.rawValue) }) else {
            throw WriteFailure.unsupported
        }
    }

    private func check(_ reply: WriteReply) throws {
        guard transport.generation == generation else { throw WriteFailure.unavailable }
        switch reply.code {
        case 0x2001: return
        case 0x2005, 0x2006, 0x2014, 0xA801, 0xA80A: throw WriteFailure.unsupported
        case 0x200E, 0x200D: throw WriteFailure.readOnly
        default: throw WriteFailure.rejected(reply.code)
        }
    }

    private func writable(_ location: WriteLocation, uploadBytes: UInt64? = nil) throws {
        guard location.storage != 0, location.storage != UInt32.max, location.parent != 0 else {
            throw WriteFailure.invalidInput
        }
        let allowed: Bool
        if let uploadBytes {
            allowed = try transport.storageWritable(location.storage, uploadBytes: uploadBytes, generation: generation)
        } else {
            allowed = try transport.storageWritable(location.storage, generation: generation)
        }
        guard allowed else { throw WriteFailure.readOnly }
    }

    private func vacant(_ name: String, in location: WriteLocation, excluding: WriteObject? = nil) throws {
        guard !name.isEmpty, name.utf16.count <= 254, name != ".", name != "..",
              name.rangeOfCharacter(from: CharacterSet.controlCharacters.union(CharacterSet(charactersIn: "/\\"))) == nil
        else { throw WriteFailure.invalidInput }
        if let found = try transport.lookup(location, name: name, generation: generation), found != excluding {
            throw WriteFailure.conflict
        }
    }

    private func current(_ object: WriteObject) throws {
        guard object.handle != 0, object.handle != UInt32.max,
              try transport.lookup(object.location, name: object.name, generation: generation) == object else {
            throw WriteFailure.conflict
        }
    }

    private func create(_ name: String, in location: WriteLocation, size: UInt64, folder: Bool) throws -> UInt32 {
        var data = MTPObjectInfoDataset.serialise(storageID: location.storage, parentObject: location.parent,
                                                 objectFormat: folder ? 0x3001 : 0x3000,
                                                 filename: name, fileSize: size)
        if folder {
            // AssociationType follows ParentObject in the standard ObjectInfo dataset.
            data.replaceSubrange(42..<44, with: [1, 0])
        }
        let reply: WriteReply
        do {
            reply = try transport.command(.sendInfo, [location.storage, location.parent],
                                          data: data, generation: generation)
        } catch {
            throw WriteFailure.recoveryRequired(nil)
        }
        guard transport.generation == generation else { throw WriteFailure.recoveryRequired(nil) }
        try check(reply)
        guard reply.parameters.count == 3, reply.parameters[0] == location.storage,
              reply.parameters[1] == (location.parent == UInt32.max ? 0 : location.parent) ||
                reply.parameters[1] == location.parent,
              reply.parameters[2] != 0, reply.parameters[2] != UInt32.max else {
            throw WriteFailure.recoveryRequired(nil)
        }
        return reply.parameters[2]
    }
}
