import CryptoKit
import Foundation

/// Mock responder for the real USBWriteSession. Content lives on simulated
/// device media, with actual MTP command, data and response frames on the wire.
final class OrdinaryMockTransport: MTPTransport {
    enum OpenFault { case sendTimeout, responseTimeout, sessionInUse }
    var openFault: OpenFault?
    private(set) var readAttempts = 0
    let bulkOutMaxPacketSize = 512
    private let backend: MockUSBWriteSession
    private let capacity: UInt64
    private let catalogCount: Int
    private let catalogBulk: Bool
    private let malformedBulk: Bool
    private let secondStorage: Bool
    private(set) var requests: [UInt16: Int] = [:]
    private var catalog: Range<UInt32> { 100..<(100 + UInt32(catalogCount)) }

    private func catalogName(_ handle: UInt32) -> String { "Café 文件 \(handle).bin" }
    private(set) var sizeQueries = 0
    var uploadedDigest: SHA256.Digest? { backend.completedDigest }
    private let storage = MockUSBWriteSession.storage
    private let root = MockUSBWriteSession.root
    private var replies: [Data] = []
    private var pendingHandles: Range<UInt32>?
    private var pendingHandlesReply: Data?
    private var writePhase: (opcode: UInt16, wireID: UInt32, mockID: UInt32)?
    private var sentData = false
    private let storageRoot: Bool

    private var emptyStorageReplies: Int
    private(set) var storageQueries = 0
    init(storageRoot: Bool = false, emptyStorageReplies: Int = 0, experimentalLarge: Bool = false,
         capacity: UInt64 = 268_435_456, catalogCount: Int = 0, catalogBulk: Bool = false,
         malformedBulk: Bool = false, secondStorage: Bool = false) {
        self.storageRoot = storageRoot
        self.emptyStorageReplies = emptyStorageReplies
        self.capacity = capacity
        self.catalogCount = catalogCount
        self.catalogBulk = catalogBulk
        self.malformedBulk = malformedBulk
        self.secondStorage = secondStorage
        backend = MockUSBWriteSession(mode: experimentalLarge ? "experimental-large" : "disk-fixture", freeBytes: capacity)
    }

    func seedEditCopies() { backend.seedEditCopies() }

    var deviceInfo: Data {
        var payload = MTPDataWriter()
        payload.writeUInt16(100); payload.writeUInt32(6); payload.writeUInt16(100)
        payload.writeMTPString("Mock")
        payload.writeUInt16(0)
        var supported = backend.operations.union([0x1001, 0x1002, 0x1003, 0x1004, 0x1005, 0x1007, 0x1008, 0x101B])
        if backend.maximumSentinelUpload != nil { supported.insert(0x9803) }
        if catalogBulk { supported.insert(0x9805) }
        payload.writeUInt32(UInt32(supported.count))
        for code in supported.sorted() { payload.writeUInt16(code) }
        for _ in 0..<4 { payload.writeUInt32(0) }
        for value in ["Fixture", "Mock", "1", "offline-only"] { payload.writeMTPString(value) }
        return payload.bytes
    }

    private func toMockParent(_ handle: UInt32) -> UInt32 {
        storageRoot && handle == UInt32.max ? root : handle
    }

    func write(data: Data, timeout: TimeInterval) throws {
        if let phase = writePhase {
            let packet: Data
            if !sentData {
                packet = replacingID(data, with: phase.mockID)
                sentData = true
            } else {
                packet = data
            }
            try backend.write(packet, generation: backend.generation)
            return
        }
        let header = try MTPContainerHeader.parse(from: data).get()
        guard header.containerType == 1, header.containerLength == data.count,
              (12...32).contains(data.count), (data.count - 12).isMultiple(of: 4),
              replies.isEmpty else { throw WriteFailure.invalidResponse }
        let id = header.transactionID
        let op = header.code
        requests[op, default: 0] += 1
        var reader = MTPDataReader(data: Data(data.dropFirst(12)))
        let args = try (0..<((data.count - 12) / 4)).map { _ in try reader.readUInt32() }
        var payload = MTPDataWriter()
        switch (op, args.count) {
        case (0x1002, 1):
            guard args == [1], id == 0 else { throw WriteFailure.invalidResponse }
            if openFault == .sendTimeout { throw MTPDeviceError.transportTimedOut }
            if openFault == .sessionInUse {
                replies.append(response(id, code: MTPResponseCode.sessionAlreadyOpen.rawValue, parameters: [2]))
                return
            }
        case (0x1003, 0):
            break
        case (0x1001, 0):
            replies.append(MTPDataPacket.serialise(code: op, transactionID: id, payload: deviceInfo))
        case (0x1004, 0):
            storageQueries += 1
            payload.writeUInt32(emptyStorageReplies > 0 ? 0 : (secondStorage ? 2 : 1))
            if emptyStorageReplies > 0 { emptyStorageReplies -= 1 }
            else {
                payload.writeUInt32(storage)
                if secondStorage { payload.writeUInt32(storage + 1) }
            }
        case (0x1005, 1):
            guard args == [storage] || (secondStorage && args == [storage + 1]) else { throw WriteFailure.conflict }
            payload.writeUInt16(4); payload.writeUInt16(2); payload.writeUInt16(0)
            if args == [storage] {
                payload.writeUInt64(capacity); payload.writeUInt64(secondStorage ? capacity - capacity / 4 : capacity); payload.writeUInt32(128)
                payload.writeMTPString("Internal storage"); payload.writeMTPString("Fixture")
            } else {
                payload.writeUInt64(UInt64.max); payload.writeUInt64(UInt64.max); payload.writeUInt32(128)
                payload.writeMTPString("SD card"); payload.writeMTPString("Fixture Card")
            }
        case (0x1007, 3):
            guard args[0] == storage, args[1] == 0 else { throw WriteFailure.conflict }
            let children = backend.snapshot().filter { ($0["parent"] as? UInt32) == toMockParent(args[2]) }
            let generated = args[2] == UInt32.max ? catalog : 100..<100
            let count = children.count + generated.count
            if storageRoot, count > USBWriteSession.personalDirectoryLimit, children.isEmpty {
                payload.writeUInt32(UInt32(16 + count * 4))
                payload.writeUInt16(MTPContainerType.data.rawValue)
                payload.writeUInt16(op)
                payload.writeUInt32(id)
                payload.writeUInt32(UInt32(count))
                replies.append(payload.bytes)
                pendingHandles = generated
                pendingHandlesReply = response(id)
                return
            }
            payload.writeUInt32(UInt32(count))
            for handle in generated { payload.writeUInt32(handle) }
            for child in children {
                guard let handle = child["handle"] as? UInt32 else { throw WriteFailure.invalidResponse }
                payload.writeUInt32(handle)
            }
        case (0x9805, 5) where catalogBulk:
            guard args[0] == 0, args[1] == 0, args[3] == 0, args[4] == 0 else { throw WriteFailure.conflict }
            let handles = malformedBulk ? catalog.dropLast() : catalog[...]
            payload.writeUInt32(UInt32(handles.count))
            for handle in handles {
                payload.writeUInt32(handle)
                payload.writeUInt16(UInt16(args[2]))
                switch args[2] {
                case 0xDC01: payload.writeUInt16(0x0006); payload.writeUInt32(storage)
                case 0xDC0B: payload.writeUInt16(0x0006); payload.writeUInt32(0)
                case 0xDC02: payload.writeUInt16(0x0004); payload.writeUInt16(0x3000)
                case 0xDC04: payload.writeUInt16(0x0008); payload.writeUInt64(UInt64(handle))
                case 0xDC07: payload.writeUInt16(0xFFFF); payload.writeMTPString(catalogName(handle))
                case 0xDC09: payload.writeUInt16(0xFFFF); payload.writeMTPString("20261211T080000Z")
                default: throw WriteFailure.unsupported
                }
            }
        case (0x1008, 1) where catalog.contains(args[0]):
            replies.append(MTPDataPacket.serialise(code: op, transactionID: id,
                payload: MTPObjectInfoDataset.serialise(storageID: storage, parentObject: 0,
                    objectFormat: 0x3000, filename: catalogName(args[0]), fileSize: UInt64(args[0]))))
        case (0x1008, 1):
            let object: WriteObject
            if args == [root] {
                object = WriteObject(location: WriteLocation(storage: storage, parent: 0), handle: root,
                                     format: 0x3001, name: "MacdroidBridge-Test")
            } else {
                object = try backend.object(args[0])
            }
            let size = try backend.completedSize(object, generation: backend.generation) ?? 0
            replies.append(MTPDataPacket.serialise(code: op, transactionID: id,
                payload: MTPObjectInfoDataset.serialise(storageID: storage, parentObject: storageRoot && object.location.parent == root ? 0 : object.location.parent,
                    objectFormat: object.format, filename: object.name, fileSize: min(size, UInt64(UInt32.max)))))
        case (0x9803, 2):
            guard args[1] == 0xDC04, backend.maximumSentinelUpload != nil else { throw WriteFailure.unsupported }
            let object = try backend.object(args[0])
            guard let size = try backend.completedSize(object, generation: backend.generation) else {
                throw WriteFailure.incomplete
            }
            sizeQueries += 1
            payload.writeUInt64(size)
        case (0x101B, 3):
            let windows = storageRoot ? OrdinaryReadWindow.personalBatchWindows : 1
            guard args[2] <= OrdinaryReadWindow.size * windows else { throw WriteFailure.invalidInput }
            var bytes = Data()
            while bytes.count < Int(args[2]) {
                let count = min(Int(args[2]) - bytes.count, NativeWrites.chunk)
                let part = try backend.bytes(args[0], offset: UInt64(args[1]) + UInt64(bytes.count), count: count)
                bytes.append(part)
                if part.count < count { break }
            }
            replies.append(MTPDataPacket.serialise(code: op, transactionID: id, payload: bytes))
            replies.append(response(id, parameters: [UInt32(bytes.count)]))
            return
        default:
            guard backend.operations.contains(op) else { throw WriteFailure.unsupported }
            let mockID = try backend.allocateTransaction(generation: backend.generation)
            writePhase = (op, id, mockID)
            sentData = false
            var command = replacingID(data, with: mockID)
            if storageRoot && (op == 0x100C || op == 0x1019) {
                let offset = op == 0x100C ? 16 : 20
                let parent = args[op == 0x100C ? 1 : 2]
                var field = MTPDataWriter()
                field.writeUInt32(toMockParent(parent))
                command.replaceSubrange(offset..<(offset + 4), with: field.bytes)
            }
            try backend.write(command, generation: backend.generation)
            return
        }
        if !payload.bytes.isEmpty {
            replies.append(MTPDataPacket.serialise(code: op, transactionID: id, payload: payload.bytes))
        }
        replies.append(response(id))
    }

    func read(maxSize: Int, timeout: TimeInterval) throws -> Data {
        readAttempts += 1
        if openFault == .responseTimeout { throw MTPDeviceError.transportTimedOut }
        if let phase = writePhase {
            let response = try backend.receive(maximum: maxSize, generation: backend.generation)
            if try MTPContainerHeader.parse(from: response).get().containerType == 3 {
                backend.settle(phase.mockID, generation: backend.generation)
                writePhase = nil
            }
            var result = replacingID(response, with: phase.wireID)
            if storageRoot && phase.opcode == 0x100C && result.count == 24 {
                var metadata = MTPDataReader(data: Data(result.dropFirst(16)))
                if try metadata.readUInt32() == root {
                    result.replaceSubrange(16..<20, with: [0, 0, 0, 0])
                }
            }
            return result
        }
        if replies.isEmpty, let handles = pendingHandles {
            if handles.isEmpty {
                pendingHandles = nil
                if let reply = pendingHandlesReply { replies.append(reply) }
                pendingHandlesReply = nil
            } else {
                let end = min(handles.upperBound, handles.lowerBound + UInt32(maxSize / 4))
                var chunk = MTPDataWriter()
                for handle in handles.lowerBound..<end { chunk.writeUInt32(handle) }
                pendingHandles = end..<handles.upperBound
                return chunk.bytes
            }
        }
        guard !replies.isEmpty else { throw WriteFailure.incomplete }
        let first = replies.removeFirst()
        if first.count > maxSize {
            replies.insert(Data(first.dropFirst(maxSize)), at: 0)
            return Data(first.prefix(maxSize))
        }
        return first
    }

    func abort() {}
    func close() {}
    func isTerminalError(_ error: Error) -> Bool { false }

    private func replacingID(_ packet: Data, with id: UInt32) -> Data {
        var prefix = MTPDataWriter()
        prefix.writeUInt32(id)
        var result = packet
        result.replaceSubrange(8..<12, with: prefix.bytes)
        return result
    }

    private func response(_ id: UInt32, code: UInt16 = 0x2001, parameters: [UInt32] = []) -> Data {
        var writer = MTPDataWriter()
        writer.writeUInt32(UInt32(12 + parameters.count * 4))
        writer.writeUInt16(3); writer.writeUInt16(code); writer.writeUInt32(id)
        for value in parameters { writer.writeUInt32(value) }
        return writer.bytes
    }
}
