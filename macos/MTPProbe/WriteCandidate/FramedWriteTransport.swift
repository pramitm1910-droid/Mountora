import Foundation

protocol SentinelUploadPermission: AnyObject {
    var maximumSentinelUpload: UInt64? { get }
}

// An isolated MTP session. Implementations must bind I/O to the supplied generation,
// consume complete containers within the given limit, and serialize session access.
protocol WriteSession: AnyObject {
    var fixtureMutations: Bool { get }
    var generation: UUID { get }
    var operations: Set<UInt16> { get }
    var endpointPacketSize: Int { get }
    func allocateTransaction(generation: UUID) throws -> UInt32
    func write(_ packet: Data, generation: UUID) throws
    func receive(maximum: Int, generation: UUID) throws -> Data
    func settle(_ transaction: UInt32, generation: UUID)
    func interrupt(_ transaction: UInt32, generation: UUID)
    func canRecover(generation: UUID) -> Bool
    func storageWritable(_ storage: UInt32, generation: UUID) throws -> Bool
    func storageWritable(_ storage: UInt32, uploadBytes: UInt64, generation: UUID) throws -> Bool
    func lookup(_ location: WriteLocation, name: String, generation: UUID) throws -> WriteObject?
    func safeMove(_ object: WriteObject, to: WriteLocation, generation: UUID) throws -> Bool
}

extension WriteSession {
    var fixtureMutations: Bool { false }

    func storageWritable(_ storage: UInt32, uploadBytes: UInt64, generation: UUID) throws -> Bool {
        try storageWritable(storage, generation: generation)
    }
}


final class FramedWriteTransport: WriteTransport, AtomicReplacement, LargeUploadTransport, UploadMetadataVerifier, SafeDeletionVerifier {
    private let session: WriteSession
    var didSendUploadPayload: ((UInt64) throws -> Void)?
    // Only the two fixed upload opcodes and their numeric replies are retained.
    private(set) var uploadResponses: [UInt16: UInt16] = [:]
    func resetUploadResponses() { uploadResponses.removeAll(keepingCapacity: true) }

    init(session: WriteSession) {
        self.session = session
    }

    var generation: UUID { session.generation }
    var operations: Set<UInt16> { session.operations }

    func storageWritable(_ storage: UInt32, generation: UUID) throws -> Bool {
        try session.storageWritable(storage, generation: generation)
    }

    func storageWritable(_ storage: UInt32, uploadBytes: UInt64, generation: UUID) throws -> Bool {
        try session.storageWritable(storage, uploadBytes: uploadBytes, generation: generation)
    }

    func lookup(_ location: WriteLocation, name: String, generation: UUID) throws -> WriteObject? {
        try session.lookup(location, name: name, generation: generation)
    }

    func safeMove(_ object: WriteObject, to: WriteLocation, generation: UUID) throws -> Bool {
        try session.safeMove(object, to: to, generation: generation)
    }

    func canRecover(generation: UUID) -> Bool {
        session.canRecover(generation: generation)
    }

    var permitsAtomicReplacement: Bool {
        (session as? AtomicReplacement)?.permitsAtomicReplacement == true
    }

    func completedSize(_ object: WriteObject, generation: UUID) throws -> UInt64? {
        guard let atomic = session as? AtomicReplacement, atomic.permitsAtomicReplacement else {
            throw WriteFailure.unsupported
        }
        return try atomic.completedSize(object, generation: generation)
    }

    func replace(staged: WriteObject, expected: WriteObject, generation: UUID) throws -> Bool {
        guard let atomic = session as? AtomicReplacement, atomic.permitsAtomicReplacement else {
            throw WriteFailure.unsupported
        }
        return try atomic.replace(staged: staged, expected: expected, generation: generation)
    }

    func command(_ code: WriteCommand, _ parameters: [UInt32], data: Data?,
                 generation: UUID) throws -> WriteReply {
        // Also cover indirect callers such as failed-upload cleanup. No
        // physical session may unlink a handle after a separate lookup.
        switch code {
        case .delete, .move, .setProperty, .sendInfo:
            guard session.fixtureMutations else { throw WriteFailure.readOnly }
        case .sendObject, .propertyDescriptor:
            break
        }
        guard code != .sendObject, data?.count ?? 0 <= 4096 else { throw WriteFailure.invalidInput }
        return try transaction(code, parameters, generation: generation) { transaction in
            if let data {
                try MTPDataPacket.write(code: code.rawValue, transactionID: transaction, payload: data,
                                        maxTransferSize: NativeWrites.chunk,
                                        endpointPacketSize: session.endpointPacketSize) { packet in
                    try session.write(packet, generation: generation)
                }
            }
        }
    }

    var maximumSentinelUpload: UInt64? {
        guard session is UploadMetadataVerifier else { return nil }
        return (session as? SentinelUploadPermission)?.maximumSentinelUpload
    }

    func requireEmptyCollection(_ object: WriteObject) throws {
        try (session as? SafeDeletionVerifier)?.requireEmptyCollection(object)
    }

    func verifyCompletedUpload(_ object: WriteObject, size: UInt64, generation: UUID) throws {
        try (session as? UploadMetadataVerifier)?.verifyCompletedUpload(object, size: size, generation: generation)
    }

    func sendObject(size: UInt32, generation: UUID, next: (Int) throws -> Data) throws -> WriteReply {
        try send(size: UInt64(size), generation: generation, allowSentinel: false, next: next)
    }

    func sendLargeObject(size: UInt64, generation: UUID, next: (Int) throws -> Data) throws -> WriteReply {
        guard let limit = maximumSentinelUpload, size > NativeWrites.maximumSize, size <= limit else {
            throw WriteFailure.unsupported
        }
        return try send(size: size, generation: generation, allowSentinel: true, next: next)
    }

    private func send(size: UInt64, generation: UUID, allowSentinel: Bool,
                      next: (Int) throws -> Data) throws -> WriteReply {
        // A supported opcode is not an exclusive-create guarantee. This
        // also guards the large-object path before reading the first byte.
        guard session.fixtureMutations else { throw WriteFailure.readOnly }
        return try transaction(.sendObject, [], generation: generation) { transaction in
            var wireBytes: UInt64 = 0
            try UploadDataPhase.send(size: size, transaction: transaction,
                                     endpointPacketSize: session.endpointPacketSize,
                                     transferSize: NativeWrites.chunk, allowSentinel: allowSentinel, next: next) { packet in
                try session.write(packet, generation: generation)
                if let didSendUploadPayload {
                    wireBytes += UInt64(packet.count)
                    if wireBytes > 12 { try didSendUploadPayload(wireBytes - 12) }
                }
            }
        }
    }

    private func transaction(_ code: WriteCommand, _ parameters: [UInt32], generation: UUID,
                             sendData: (UInt32) throws -> Void) throws -> WriteReply {
        guard parameters.count <= 5 else { throw WriteFailure.invalidInput }
        let identifier = try session.allocateTransaction(generation: generation)
        do {
            var command = MTPDataWriter()
            command.writeUInt32(UInt32(12 + parameters.count * 4))
            command.writeUInt16(MTPContainerType.command.rawValue)
            command.writeUInt16(code.rawValue)
            command.writeUInt32(identifier)
            for parameter in parameters { command.writeUInt32(parameter) }
            if code == .sendInfo || code == .sendObject { uploadResponses[code.rawValue] = 0 }
            try session.write(command.bytes, generation: generation)
            try sendData(identifier)

            var reply = try session.receive(maximum: code == .propertyDescriptor ? 4096 : 32,
                                            generation: generation)
            var data = Data()
            if code == .propertyDescriptor, reply.count >= 12,
               reply[reply.startIndex + 4] == UInt8(MTPContainerType.data.rawValue) {
                guard reply.count <= 4096, try lengthMatches(reply) else { throw WriteFailure.invalidResponse }
                let descriptor = try MTPDataContainer.parse(from: reply).get()
                guard descriptor.transactionID == identifier, descriptor.operationCode == code.rawValue else {
                    throw WriteFailure.invalidResponse
                }
                data = descriptor.payload
                reply = try session.receive(maximum: 32, generation: generation)
            }
            guard reply.count <= 32, try lengthMatches(reply) else { throw WriteFailure.invalidResponse }
            let response = try MTPResponseContainer.parse(from: reply).get()
            guard response.transactionID == identifier, session.generation == generation else {
                throw WriteFailure.invalidResponse
            }
            session.settle(identifier, generation: generation)
            if code == .sendInfo || code == .sendObject { uploadResponses[code.rawValue] = response.responseCode }
            return WriteReply(code: response.responseCode, parameters: response.parameters, data: data)
        } catch {
            if session.generation == generation { session.interrupt(identifier, generation: generation) }
            throw error
        }
    }

    private func lengthMatches(_ bytes: Data) throws -> Bool {
        var reader = MTPDataReader(data: bytes)
        return try reader.readUInt32() == bytes.count
    }
}
