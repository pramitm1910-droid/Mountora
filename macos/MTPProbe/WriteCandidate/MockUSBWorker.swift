import CryptoKit
import Foundation

@main
enum MockUSBWorker {
    private static func verifyUploadContract() throws {
        let session = MockUSBWriteSession(mode: "disk-fixture")
        let native = NativeWrites(transport: FramedWriteTransport(session: session))
        let folder = WriteLocation(storage: session.storageID, parent: session.rootHandle)
        let filename = "Caf\u{00e9}.bin"
        let payload = Data((0..<(NativeWrites.chunk * 3 + 29)).map { UInt8(truncatingIfNeeded: $0 ^ ($0 >> 8)) })
        var offset = 0
        let handle = try native.upload(filename, to: folder, size: UInt64(payload.count),
                                       retainUncertainObject: true, cancelled: {}) { count in
            defer { offset += count }
            return payload.subdata(in: offset..<(offset + count))
        }
        let selected = try session.object(handle)
        guard offset == payload.count, selected.location == folder,
              selected.name.utf8.elementsEqual(filename.utf8),
              let row = session.snapshot().first(where: { $0["handle"] as? UInt32 == handle }),
              row["size"] as? UInt64 == UInt64(payload.count),
              (row["name"] as? String)?.utf8.elementsEqual(filename.utf8) == true,
              session.operationsSeen[0x100C] == 1, session.operationsSeen[0x100D] == 1
        else { throw WriteFailure.invalidResponse }

        _ = try native.createFolder("Occupied", in: folder)
        let before = session.operationsSeen
        for name in [filename, "CAF\u{00C9}.BIN", "Cafe\u{0301}.bin", "Occupied", "occupied"] {
            do {
                _ = try native.upload(name, to: folder, size: 1, cancelled: {}) { _ in
                    throw WriteFailure.invalidResponse
                }
                throw WriteFailure.invalidResponse
            } catch WriteFailure.conflict { }
        }
        // Exclusive creation does not imply version-conditional replacement.
        do {
            _ = try native.upload(filename, to: folder, size: 1, replacing: selected, cancelled: {}) { _ in
                throw WriteFailure.invalidResponse
            }
            throw WriteFailure.invalidResponse
        } catch WriteFailure.unsupported { }
        guard before == session.operationsSeen, session.snapshot().count == 2 else {
            throw WriteFailure.conflict
        }
        var digest = SHA256()
        offset = 0
        while offset < payload.count {
            let block = try session.bytes(handle, offset: UInt64(offset), count: NativeWrites.chunk)
            guard !block.isEmpty else { throw WriteFailure.incomplete }
            digest.update(data: block)
            offset += block.count
        }
        guard offset == payload.count, digest.finalize() == SHA256.hash(data: payload),
              try session.bytes(handle, offset: UInt64(offset), count: 1).isEmpty
        else { throw WriteFailure.incomplete }
        print("PASS mock MTP payload, exact name, listing, SHA-256, file, directory, case and NFC/NFD collisions")
    }

    static func main() throws {
        let mode = CommandLine.arguments.dropFirst().first ?? "atomic"
        if mode == "verify-native-upload" {
            try verifyUploadContract()
            return
        }
        if mode == "verify-source-guard" {
            // Exercise the real command encoder with a session advertising write
            // operations but lacking the mock-only mutation exception.
            let session = MockUSBWriteSession(mode: "deny", fixtureMutations: false)
            let transport = FramedWriteTransport(session: session)
            for operation in [WriteCommand.delete, .move, .setProperty] {
                do {
                    _ = try transport.command(operation, [2], data: nil, generation: session.generation)
                    throw WriteFailure.conflict
                } catch WriteFailure.readOnly { }
            }
            do {
                _ = try transport.command(.sendInfo, [77, 1], data: Data(), generation: session.generation)
                throw WriteFailure.conflict
            } catch WriteFailure.readOnly { }
            do {
                _ = try transport.sendObject(size: 1, generation: session.generation) { _ in
                    throw WriteFailure.conflict
                }
                throw WriteFailure.conflict
            } catch WriteFailure.readOnly { }
            guard session.operationsSeen.isEmpty, session.maxPacket == 0 else { throw WriteFailure.conflict }
            return
        }
        guard ["atomic", "deny", "reject", "lost-before", "lost-after", "unknown", "unsettled", "wrong-size", "large", "experimental-large", "disk-fixture"].contains(mode) else {
            throw WriteFailure.invalidInput
        }
        let session = MockUSBWriteSession(mode: mode)
        try CandidateWriteWorker.run(session)
    }
}
