import CryptoKit
import Darwin
import Foundation

private struct MockObject {
    var object: WriteObject
    var size: UInt64
    var bytes = Data()
    var repeated: UInt8?
    var backing: FileHandle?
    var complete: Bool
}

// This target only simulates USB. The disk-backed mode represents bounded
// storage on the mock device and supports arbitrary file contents.
final class MockUSBWriteSession: CandidateWorkerSession, AtomicReplacement, SentinelUploadPermission, UploadMetadataVerifier {
    let fixtureMutations: Bool
    static let storage: UInt32 = 77
    static let root: UInt32 = 1
    private let mode: String
    private let freeBytes: UInt64
    private let loseUSBOnInterrupt: Bool
    private var uploadDigest = SHA256()
    private(set) var completedDigest: SHA256.Digest?
    private(set) var dataTerminators = 0
    let generation = UUID()
    let endpointPacketSize = 512
    let operations: Set<UInt16> = [0x100B, 0x100C, 0x100D, 0x1019, 0x9802, 0x9804]
    private var objects: [UInt32: MockObject] = [:]
    private var nextHandle: UInt32 = 2
    private var nextTransaction: UInt32 = 1
    private var transaction: UInt32?
    private var command: WriteCommand?
    private var parameters: [UInt32] = []
    private var metadata = Data()
    private var uploading: UInt32?
    private var received: UInt64 = 0
    private var usesSentinel = false
    private var dataStarted = false
    private var descriptorSent = false
    private var healthy = true
    private var lastUploadPacket = 0
    private var terminator = false
    private var uniformBlock = Data()
    private(set) var revision: UInt64 = 0
    private(set) var maxPacket = 0
    private(set) var maxFixtureBytes = 0
    private(set) var transferred: UInt64 = 0
    private(set) var aborts = 0
    private(set) var operationsSeen: [UInt16: Int] = [:]

    init(mode: String, freeBytes: UInt64 = 100_000_000_000, loseUSBOnInterrupt: Bool = false,
         fixtureMutations: Bool = true) {
        self.fixtureMutations = fixtureMutations
        self.mode = mode
        self.freeBytes = freeBytes
        self.loseUSBOnInterrupt = loseUSBOnInterrupt
    }
    func seedEditCopies() {
        for name in ["Edit fixture.txt", "Second edit.txt", "Unsupported fixture.webloc"] {
            let object = WriteObject(location: WriteLocation(storage: Self.storage, parent: Self.root),
                                     handle: nextHandle, format: 0x3000, name: name)
            let bytes = Data(("Opened " + name + "\n").utf8)
            objects[nextHandle] = MockObject(object: object, size: UInt64(bytes.count),
                                             bytes: bytes, complete: true)
            nextHandle += 1
        }
    }

    var permitsAtomicReplacement: Bool { !["deny", "disk-fixture", "experimental-large"].contains(mode) }
    var maximumSentinelUpload: UInt64? {
        mode == "large" || mode == "experimental-large" ? NativeWrites.maximumPayload : nil
    }

    private func simulatedStorage() throws -> FileHandle {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("macdroid-mock-object.XXXXXX")
        var name = Array(root.path.utf8CString)
        let fd = name.withUnsafeMutableBufferPointer { buffer -> Int32 in
            guard let path = buffer.baseAddress else { return -1 }
            let value = mkstemp(path)
            guard value >= 0 else { return -1 }
            if unlink(path) != 0 {
                close(value)
                return -1
            }
            return value
        }
        guard fd >= 0 else { throw WriteFailure.rejected(0x200C) }
        return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    func allocateTransaction(generation: UUID) throws -> UInt32 {
        try check(generation)
        guard transaction == nil, nextTransaction != UInt32.max else { throw WriteFailure.busy }
        let id = nextTransaction
        nextTransaction += 1
        transaction = id
        return id
    }

    func write(_ packet: Data, generation: UUID) throws {
        try check(generation)
        guard let transaction, packet.count <= NativeWrites.chunk else { throw WriteFailure.invalidResponse }
        maxPacket = max(maxPacket, packet.count)
        if command == nil {
            var reader = MTPDataReader(data: packet)
            let length = try reader.readUInt32()
            let kind = try reader.readUInt16()
            let op = try reader.readUInt16()
            let id = try reader.readUInt32()
            guard length == packet.count, packet.count <= 32, kind == 1, id == transaction,
                  let parsed = WriteCommand(rawValue: op) else { throw WriteFailure.invalidResponse }
            while reader.bytesRemaining > 0 { parameters.append(try reader.readUInt32()) }
            command = parsed
            operationsSeen[op, default: 0] += 1
            return
        }
        if command != .sendObject {
            guard !dataStarted || packet.isEmpty, packet.count <= 4096 else { throw WriteFailure.invalidResponse }
            if packet.isEmpty { return }
            let phase = try MTPDataContainer.parse(from: packet).get()
            guard phase.transactionID == transaction, phase.operationCode == command?.rawValue,
                  packet.count == phase.payload.count + 12 else { throw WriteFailure.invalidResponse }
            dataStarted = true
            metadata = phase.payload
            return
        }
        guard let handle = uploading, var object = objects[handle], !terminator else { throw WriteFailure.invalidResponse }
        var payload = packet[...]
        if !dataStarted {
            var reader = MTPDataReader(data: packet)
            let length = try reader.readUInt32()
            let type = try reader.readUInt16()
            let code = try reader.readUInt16()
            let id = try reader.readUInt32()
            usesSentinel = length == UInt32.max && object.size == UInt64(UInt32.max)
            guard (usesSentinel ? maximumSentinelUpload != nil : UInt64(length) == object.size + 12),
                  type == 2, code == 0x100D, id == transaction else { throw WriteFailure.invalidResponse }
            payload = packet.dropFirst(12)
            dataStarted = true
        } else if packet.isEmpty {
            guard (usesSentinel || received == object.size), lastUploadPacket % endpointPacketSize == 0 else {
                throw WriteFailure.invalidResponse
            }
            terminator = true
            dataTerminators += 1
            return
        } else if lastUploadPacket != NativeWrites.chunk {
            throw WriteFailure.invalidResponse
        }
        let limit = usesSentinel ? (maximumSentinelUpload ?? 0) : object.size
        guard received <= limit, UInt64(payload.count) <= limit - received else { throw WriteFailure.incomplete }
        if mode == "experimental-large" { uploadDigest.update(data: payload) }
        if let backing = object.backing {
            try backing.write(contentsOf: Data(payload))
        } else if object.size <= 1024 * 1024 {
            object.bytes.append(contentsOf: payload)
        } else if let first = payload.first {
            if object.repeated == nil {
                object.repeated = first
                uniformBlock = Data(repeating: first, count: NativeWrites.chunk)
            }
            guard payload == uniformBlock.prefix(payload.count) else { throw WriteFailure.rejected(0x201D) }
        }
        maxFixtureBytes = max(maxFixtureBytes, object.bytes.count, uniformBlock.count)
        objects[handle] = object
        received += UInt64(payload.count)
        transferred += UInt64(payload.count)
        lastUploadPacket = packet.count
    }

    func receive(maximum: Int, generation: UUID) throws -> Data {
        try check(generation)
        guard let transaction, let command else { throw WriteFailure.invalidResponse }
        var status: UInt16 = 0x2001
        var response: [UInt32] = []
        switch command {
        case .sendInfo:
            guard parameters.count == 2, parameters[0] == Self.storage, dataStarted,
                  objects.count < 128 else { return try packet(0x200C, [], limit: maximum) }
            var reader = MTPDataReader(data: metadata)
            let storage = try reader.readUInt32()
            let format = try reader.readUInt16()
            _ = try reader.readUInt16()
            let size = UInt64(try reader.readUInt32())
            let location = WriteLocation(storage: storage, parent: parameters[1])
            var strings = MTPDataReader(data: Data(metadata.dropFirst(52)))
            let name = try strings.readMTPString()
            guard storage == Self.storage, directory(location.parent), lookup(location, name) == nil else {
                return try packet(0x201D, [], limit: maximum)
            }
            if format != 0x3001 && size <= 1024 * 1024,
               UInt64(size) + objects.values.reduce(UInt64(0), { $0 + UInt64($1.bytes.count) }) > 8 * 1024 * 1024 {
                return try packet(0x200C, [], limit: maximum)
            }
            let folder = format == 0x3001
            if mode == "disk-fixture", !folder {
                let capacity: UInt64 = 256 * 1024 * 1024
                let allocated = objects.values.reduce(UInt64(0)) { $0 + $1.size }
                guard size <= capacity, allocated <= capacity - size else {
                    return try packet(0x200C, [], limit: maximum)
                }
            }
            let handle = nextHandle
            nextHandle += 1
            let object = WriteObject(location: location, handle: handle, format: format, name: name)
            let backing = mode == "disk-fixture" && !folder ? try simulatedStorage() : nil
            objects[handle] = MockObject(object: object, size: size, backing: backing, complete: folder)
            if folder { revision += 1 } else { uploading = handle }
            response = [storage, location.parent, handle]
        case .sendObject:
            guard let handle = uploading, dataStarted, var object = objects[handle],
                  (usesSentinel ? received > NativeWrites.maximumSize : received == object.size),
                  terminator == ((received + 12) % UInt64(endpointPacketSize) == 0) else {
                return try packet(0x2007, [], limit: maximum)
            }
            object.complete = true
            object.size = received
            if mode == "experimental-large" { completedDigest = uploadDigest.finalize() }
            objects[handle] = object
            uploading = nil
            revision += 1
        case .delete:
            guard parameters.count == 2, parameters[1] == 0, objects[parameters[0]] != nil,
                  !objects.values.contains(where: { $0.object.location.parent == parameters[0] }) else {
                return try packet(0x200D, [], limit: maximum)
            }
            objects.removeValue(forKey: parameters[0])
            revision += 1
            if uploading == parameters[0] { uploading = nil }
        case .move:
            guard parameters.count == 3, var item = objects[parameters[0]], directory(parameters[2]) else {
                return try packet(0x201D, [], limit: maximum)
            }
            let location = WriteLocation(storage: parameters[1], parent: parameters[2])
            guard try safeMove(item.object, to: location, generation: generation),
                  lookup(location, item.object.name) == nil else {
                return try packet(0x201D, [], limit: maximum)
            }
            item.object = WriteObject(location: location, handle: item.object.handle,
                                      format: item.object.format, name: item.object.name)
            objects[item.object.handle] = item
            revision += 1
        case .propertyDescriptor:
            guard parameters.count == 2, parameters[0] == 0xDC07 else {
                return try packet(0xA801, [], limit: maximum)
            }
            if !descriptorSent {
                descriptorSent = true
                let descriptor = MTPDataPacket.serialise(code: command.rawValue, transactionID: transaction,
                                                         payload: Data([0x07, 0xDC, 0xFF, 0xFF, 1]))
                guard descriptor.count <= maximum else { throw WriteFailure.invalidResponse }
                return descriptor
            }
        case .setProperty:
            guard parameters.count == 2, parameters[1] == 0xDC07, var item = objects[parameters[0]], dataStarted else {
                return try packet(0xA801, [], limit: maximum)
            }
            var reader = MTPDataReader(data: metadata)
            let name = try reader.readMTPString()
            if let candidate = lookup(item.object.location, name), candidate != item.object {
                status = 0x201D
            } else {
                item.object = WriteObject(location: item.object.location, handle: item.object.handle,
                                          format: item.object.format, name: name)
                objects[item.object.handle] = item
                revision += 1
            }
        }
        return try packet(status, response, limit: maximum)
    }

    private func packet(_ code: UInt16, _ values: [UInt32], limit: Int) throws -> Data {
        guard let transaction, 12 + 4 * values.count <= limit else { throw WriteFailure.invalidResponse }
        var writer = MTPDataWriter()
        writer.writeUInt32(UInt32(12 + 4 * values.count))
        writer.writeUInt16(3)
        writer.writeUInt16(code)
        writer.writeUInt32(transaction)
        for value in values { writer.writeUInt32(value) }
        return writer.bytes
    }

    func settle(_ transaction: UInt32, generation: UUID) {
        if self.transaction == transaction, self.generation == generation { reset() }
    }

    func interrupt(_ transaction: UInt32, generation: UUID) {
        guard self.transaction == transaction, self.generation == generation else { return }
        aborts += 1
        if mode == "unsettled" || loseUSBOnInterrupt { healthy = false }
        reset()
    }

    private func reset() {
        transaction = nil
        command = nil
        parameters = []
        metadata = Data()
        received = 0
        usesSentinel = false
        dataStarted = false
        descriptorSent = false
        lastUploadPacket = 0
        terminator = false
        uniformBlock = Data()
        uploadDigest = SHA256()
    }

    func canRecover(generation: UUID) -> Bool {
        generation == self.generation && healthy && transaction == nil
    }

    private func check(_ generation: UUID) throws {
        guard healthy, self.generation == generation else { throw WriteFailure.unavailable }
    }

    private func directory(_ handle: UInt32) -> Bool {
        handle == Self.root || objects[handle]?.object.format == 0x3001
    }

    func storageWritable(_ storage: UInt32, generation: UUID) throws -> Bool {
        try check(generation)
        return storage == Self.storage
    }

    func storageWritable(_ storage: UInt32, uploadBytes: UInt64, generation: UUID) throws -> Bool {
        guard try storageWritable(storage, generation: generation) else { return false }
        if mode == "experimental-large" {
            let used = objects.values.reduce(UInt64(0)) { $0 + $1.size }
            guard used <= freeBytes, uploadBytes <= freeBytes - used else { throw WriteFailure.rejected(0x200C) }
        }
        return true
    }

    func verifyCompletedUpload(_ object: WriteObject, size: UInt64, generation: UUID) throws {
        try check(generation)
        guard let found = objects[object.handle], found.complete, found.object == object, found.size == size else {
            throw WriteFailure.incomplete
        }
    }

    private func lookup(_ location: WriteLocation, _ name: String) -> WriteObject? {
        objects.values.first {
            $0.object.location == location && $0.object.name.compare(name, options: [.caseInsensitive],
                                                                     locale: Locale(identifier: "en_US_POSIX")) == .orderedSame
        }?.object
    }

    func lookup(_ location: WriteLocation, name: String, generation: UUID) throws -> WriteObject? {
        try check(generation)
        return lookup(location, name)
    }

    func safeMove(_ object: WriteObject, to: WriteLocation, generation: UUID) throws -> Bool {
        try check(generation)
        guard to.storage == object.location.storage, directory(to.parent) else { return false }
        var ancestor = to.parent
        while ancestor != Self.root {
            guard ancestor != object.handle, let item = objects[ancestor] else { return false }
            ancestor = item.object.location.parent
        }
        return true
    }

    func completedSize(_ object: WriteObject, generation: UUID) throws -> UInt64? {
        try check(generation)
        guard let found = objects[object.handle], found.complete, found.object == object else { return nil }
        if mode == "wrong-size" && object.name.hasPrefix(".macdroidbridge-write-") {
            return UInt64(found.size) + 1
        }
        return UInt64(found.size)
    }

    func replace(staged: WriteObject, expected: WriteObject, generation: UUID) throws -> Bool {
        try check(generation)
        guard permitsAtomicReplacement, mode != "reject", transaction == nil,
              var source = objects[staged.handle], source.complete, source.object == staged,
              let previous = objects[expected.handle], previous.complete, previous.object == expected,
              staged.handle != expected.handle, staged.format != 0x3001, expected.format != 0x3001 else { return false }
        if mode == "lost-before" { throw WriteFailure.unavailable }
        source.object = WriteObject(location: expected.location, handle: staged.handle,
                                    format: staged.format, name: expected.name)
        objects.removeValue(forKey: expected.handle)
        objects[staged.handle] = source
        revision += 1
        if mode == "lost-after" { throw WriteFailure.unavailable }
        if mode == "unknown" { healthy = false; throw WriteFailure.unavailable }
        return true
    }

    var rootHandle: UInt32 { Self.root }
    var storageID: UInt32 { Self.storage }

    func capabilities() -> [String: Any] {
        var value: [String: Any] = [
            "mock": true, "sentinelUpload": maximumSentinelUpload != nil,
            "packets": Dictionary(uniqueKeysWithValues: operationsSeen.map { (String($0.key), $0.value) }),
            "maxPacket": maxPacket, "maxFixtureBytes": maxFixtureBytes, "transferred": transferred,
            "aborts": aborts, "pending": pendingObjects,
        ]
        if mode == "experimental-large" {
            value["experimentalUploadLimit"] = maximumSentinelUpload
            value["uploadSHA256"] = completedDigest.map { $0.map { String(format: "%02x", $0) }.joined() }
        }
        var usage = rusage()
        if getrusage(RUSAGE_SELF, &usage) == 0 { value["peakRSS"] = usage.ru_maxrss }
        return value
    }

    func snapshot() -> [[String: Any]] {
        objects.values.filter {
            $0.complete && !$0.object.name.hasPrefix(".macdroidbridge-write-")
        }.sorted { $0.object.handle < $1.object.handle }.map {
            ["handle": $0.object.handle, "parent": $0.object.location.parent, "name": $0.object.name,
             "format": $0.object.format, "size": $0.size]
        }
    }

    func object(_ handle: UInt32) throws -> WriteObject {
        guard let item = objects[handle], item.complete,
              !item.object.name.hasPrefix(".macdroidbridge-write-") else { throw WriteFailure.conflict }
        return item.object
    }

    func bytes(_ handle: UInt32, offset: UInt64, count: Int) throws -> Data {
        _ = try object(handle)
        guard let item = objects[handle], item.object.format != 0x3001, offset <= item.size,
              (0...NativeWrites.chunk).contains(count) else { throw WriteFailure.invalidInput }
        let size = min(count, Int(UInt64(item.size) - offset))
        if let backing = item.backing {
            guard size > 0 else { return Data() }
            try backing.seek(toOffset: offset)
            let bytes = try BoundedTransferInput.read(backing.fileDescriptor, maximum: size)
            guard bytes.count == size else { throw WriteFailure.incomplete }
            return bytes
        }
        if let value = item.repeated { return Data(repeating: value, count: size) }
        return item.bytes.subdata(in: Int(offset)..<(Int(offset) + size))
    }

    var pendingObjects: Int {
        objects.values.filter { !$0.complete || $0.object.name.hasPrefix(".macdroidbridge-write-") }.count
    }
}
