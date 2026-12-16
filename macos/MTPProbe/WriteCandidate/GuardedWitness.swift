import CryptoKit
import Darwin
import Foundation

// One file per approved identity. No reopen, salvage, truncate, or reset.
final class GuardedRecordFile {
    private let file: FileHandle
    private let path: URL
    private var expectedSize: off_t = 0

    init(directory: URL, identity: UUID) throws {
        guard directory.isFileURL, directory.path.hasPrefix("/") else { throw GuardedHostFailure.approval }
        let parent = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard parent >= 0 else { throw GuardedHostFailure.approval }
        defer { _ = Darwin.close(parent) }
        var attributes = stat()
        guard fstat(parent, &attributes) == 0, attributes.st_uid == geteuid(), attributes.st_mode & 0o777 == 0o700 else {
            throw GuardedHostFailure.approval
        }
        let fd = openat(parent, "\(identity.uuidString).journal", O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw GuardedHostFailure.approval }
        guard fsync(fd) == 0, fsync(parent) == 0 else {
            _ = Darwin.close(fd)
            throw GuardedHostFailure.witness
        }
        self.file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        self.path = directory.appendingPathComponent("\(identity.uuidString).journal")
    }

    func append(_ bytes: Data) throws {
        guard bytes.count < 3072 else { throw GuardedHostFailure.witness }
        try verifyIdentity()
        let line = bytes.base64EncodedData() + Data([10])
        try file.write(contentsOf: line)
        try file.synchronize()
        expectedSize += off_t(line.count)
        try verifyIdentity()
    }
    private func verifyIdentity() throws {
        var opened = stat(), named = stat()
        guard fstat(file.fileDescriptor, &opened) == 0, lstat(path.path, &named) == 0,
              opened.st_dev == named.st_dev, opened.st_ino == named.st_ino,
              named.st_mode & S_IFMT == S_IFREG, named.st_uid == geteuid(),
              named.st_mode & 0o777 == 0o600, named.st_nlink == 1, named.st_size == expectedSize
        else { throw GuardedHostFailure.witness }
    }
}

// Run under the witness custodian. Its private signing key and journal
// directory must be unavailable to the host. The host accepts signed
// acknowledgements only after the witness has durably advanced.
final class GuardedWitnessJournal {
    private let plan: GuardedWritePlan
    private let planSHA: String
    private let receiptSHA: String
    private let key: Curve25519.Signing.PrivateKey
    private let file: GuardedRecordFile
    private var previous: String
    private var index = 0
    private var used: [UInt16: Int] = [:]
    private var failed = false

    init(plan: GuardedWritePlan, planSHA: String, receiptSHA: String,
         key: Curve25519.Signing.PrivateKey, directory: URL) throws {
        guard key.publicKey.rawRepresentation == plan.witnessPublicKey else { throw GuardedHostFailure.witness }
        self.plan = plan
        self.planSHA = planSHA
        self.receiptSHA = receiptSHA
        self.previous = receiptSHA
        self.key = key
        self.file = try GuardedRecordFile(directory: directory, identity: plan.witnessIdentity)
    }

    func acknowledge(_ bytes: Data) throws -> Data {
        do {
            guard !failed, Int64(Date().timeIntervalSince1970) < plan.expires,
                  index <= plan.commandBudget else { throw GuardedHostFailure.budget }
            let record = try JSONDecoder().decode(GuardedCommandRecord.self, from: bytes)
            guard record.session == plan.session, record.plan == planSHA, record.receipt == receiptSHA,
                  record.ledger == plan.ledgerIdentity, record.witness == plan.witnessIdentity,
                  record.index == index, record.previous == previous,
                  record.parameters.count <= 5,
                  (index == 0 ? record.opcode == nil && record.stage == "bootstrap" : record.opcode != nil)
            else { throw GuardedHostFailure.witness }
            if let opcode = record.opcode {
                guard record.transaction != nil, let limit = plan.limits[opcode], used[opcode, default: 0] < limit else {
                    throw GuardedHostFailure.budget
                }
                used[opcode, default: 0] += 1
            }
            try file.append(bytes)
            previous = guardedSHA(bytes)
            index += 1
            return try key.signature(for: bytes)
        } catch {
            failed = true
            throw error
        }
    }
}

final class GuardedPipe {
    private let fd: Int32
    private let timeout: () throws -> Int32

    init(_ file: FileHandle, timeout: @escaping () throws -> Int32) throws {
        var attributes = stat()
        let flags = fcntl(file.fileDescriptor, F_GETFL)
        guard fstat(file.fileDescriptor, &attributes) == 0, attributes.st_mode & S_IFMT == S_IFIFO,
              flags >= 0, fcntl(file.fileDescriptor, F_SETFL, flags | O_NONBLOCK) == 0 else {
            throw GuardedHostFailure.approval
        }
        self.fd = file.fileDescriptor
        self.timeout = timeout
    }

    private func ready(_ events: Int16) throws -> Bool {
        while true {
            var descriptor = pollfd(fd: fd, events: events, revents: 0)
            let result = poll(&descriptor, 1, try timeout())
            if result < 0 && errno == EINTR { continue }
            if result == 0 { continue }
            guard result > 0, descriptor.revents & Int16(POLLERR | POLLNVAL) == 0 else {
                throw GuardedHostFailure.witness
            }
            if descriptor.revents & events != 0 { return true }
            if descriptor.revents & Int16(POLLHUP) != 0 { return false }
        }
    }

    func read(_ count: Int) throws -> Data {
        guard count >= 0, count <= NativeWrites.chunk else { throw GuardedHostFailure.scope }
        var data = Data(count: count)
        var offset = 0
        try data.withUnsafeMutableBytes { buffer in
            while offset < count {
                guard try ready(Int16(POLLIN)) else { throw GuardedHostFailure.witness }
                let amount = Darwin.read(fd, buffer.baseAddress!.advanced(by: offset), count - offset)
                if amount < 0 && (errno == EINTR || errno == EAGAIN) { continue }
                guard amount > 0 else { throw GuardedHostFailure.witness }
                offset += amount
            }
        }
        return data
    }

    func line(_ limit: Int = 4096) throws -> Data? {
        var data = Data()
        while data.count < limit {
            if try !ready(Int16(POLLIN)) {
                if data.isEmpty { return nil }
                throw GuardedHostFailure.witness
            }
            var byte: UInt8 = 0
            let result = Darwin.read(fd, &byte, 1)
            if result < 0 && (errno == EINTR || errno == EAGAIN) { continue }
            if result == 0 && data.isEmpty { return nil }
            guard result == 1 else { throw GuardedHostFailure.witness }
            if byte == 10 { return data }
            data.append(byte)
        }
        throw GuardedHostFailure.scope
    }

    func write(_ bytes: Data) throws {
        try bytes.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                guard try ready(Int16(POLLOUT)) else { throw GuardedHostFailure.witness }
                let amount = Darwin.write(fd, raw.baseAddress!.advanced(by: offset), raw.count - offset)
                if amount < 0 && (errno == EINTR || errno == EAGAIN) { continue }
                guard amount > 0 else { throw GuardedHostFailure.witness }
                offset += amount
            }
        }
    }
}

enum GuardedWitnessProtocol {
    static func signer(journal: GuardedWitnessJournal, input: GuardedPipe, output: GuardedPipe) throws {
        while let line = try input.line() {
            guard let record = Data(base64Encoded: line) else { throw GuardedHostFailure.witness }
            let signature = try journal.acknowledge(record)
            try output.write(signature.base64EncodedData() + Data([10]))
        }
    }

    static func request(_ record: Data, input: GuardedPipe, output: GuardedPipe) throws -> Data {
        try output.write(record.base64EncodedData() + Data([10]))
        guard let line = try input.line(128), let signature = Data(base64Encoded: line), signature.count == 64 else {
            throw GuardedHostFailure.witness
        }
        return signature
    }
}
