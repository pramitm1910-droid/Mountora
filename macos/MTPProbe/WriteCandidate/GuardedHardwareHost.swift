import CryptoKit
import Darwin
import Foundation

enum GuardedHostFailure: Error {
    case approval, scope, budget, witness, deadline, cleanupReserve
}

struct GuardedWritePlan: Codable {
    let session: UUID
    let expires: Int64
    let device: UInt64
    let interface: UInt64
    let interfaceNumber: Int
    let serialSHA256: String
    let workerImageSHA256: String
    let storage: UInt32
    let parent: UInt32
    let parentOfRoot: UInt32
    let parentName: String
    let folder: String
    let original: String
    let renamed: String
    let fixtureSize: Int
    let fixtureSHA256: String
    let commandBudget: Int
    let limits: [UInt16: Int]
    let ledgerIdentity: UUID
    let witnessIdentity: UUID
    let witnessPublicKey: Data
    var destinationFolder: String? = nil
}

struct GuardedWriteReceipt: Codable {
    let session: UUID
    let planSHA256: String
    let observed: Int64
    let expires: Int64
    let disconnected: Bool
    let passed: Bool
}

struct GuardedCommandRecord: Codable {
    let session: UUID
    let plan: String
    let receipt: String
    let ledger: UUID
    let witness: UUID
    let index: Int
    let previous: String
    let stage: String
    let opcode: UInt16?
    let transaction: UInt32?
    let parameters: [UInt32]
}

func guardedSHA(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}

final class GuardedHardwareHost {
    enum Step: String, CaseIterable {
        case bootstrap, hello, mkdir, mkdirDestination, put, move, read, eof, deleteFile, deleteDestination, deleteFolder, close
    }

    let plan: GuardedWritePlan
    let receiptSHA: String
    let planSHA: String
    private let ledger: GuardedRecordFile
    private let witness: (Data) throws -> Data
    private let key: Curve25519.Signing.PublicKey
    private let now: () -> Int64
    private let deadline: UInt64
    private var step = Step.bootstrap
    private var attached = false
    private var failed = false
    private var admissionFailure: GuardedHostFailure?
    private var index = 0
    private var used: [UInt16: Int] = [:]
    private var previous: String
    private var folderHandle: UInt32?
    private var destinationHandle: UInt32?
    private var fileHandle: UInt32?
    private var allocatedHandle: UInt32?
    private var pending = false
    private var verifiedFixture = false
    private let cleanupReserve: [UInt16: Int]
    static let normalCleanupReserve: [UInt16: Int] = [0x1008: 22, 0x1007: 9, 0x1005: 2, 0x100B: 2, 0x1003: 1]

    static func hasCleanupCapacity(limits: [UInt16: Int], total: Int, spent: [UInt16: Int],
                                   reserve: [UInt16: Int]) -> Bool {
        reserve.values.reduce(0,+) <= total - spent.values.reduce(0,+) &&
            reserve.allSatisfy { op, required in limits[op,default:0] - spent[op,default:0] >= required }
    }

    init(plan bytes: Data, approvedPlanSHA: String, receipt receiptBytes: Data, approvedReceiptSHA: String,
         ledgerDirectory: URL, witness: @escaping (Data) throws -> Data,
         cleanupReserve: [UInt16: Int] = [:],
         now: @escaping () -> Int64 = { Int64(Date().timeIntervalSince1970) }) throws {
        guard bytes.count <= 16384, receiptBytes.count <= 4096, guardedSHA(bytes) == approvedPlanSHA,
              guardedSHA(receiptBytes) == approvedReceiptSHA else { throw GuardedHostFailure.approval }
        let plan = try JSONDecoder().decode(GuardedWritePlan.self, from: bytes)
        let receipt = try JSONDecoder().decode(GuardedWriteReceipt.self, from: receiptBytes)
        let current = now()
        let names = [plan.parentName, plan.folder, plan.original] + [plan.destinationFolder ?? plan.renamed]
        guard plan.destinationFolder == nil || plan.original == plan.renamed else { throw GuardedHostFailure.scope }
        let validLimits = plan.limits.values.allSatisfy { $0 > 0 && $0 <= plan.commandBudget }
        guard receipt.passed, receipt.disconnected, receipt.session == plan.session, receipt.planSHA256 == approvedPlanSHA,
              receipt.observed <= current, current < receipt.expires, plan.expires == receipt.expires,
              receipt.expires <= current + 3600, receipt.observed >= current - 3600,
              plan.device != 0, plan.interface != 0, (0...255).contains(plan.interfaceNumber),
              plan.storage != 0, plan.storage != .max, plan.parent != 0, plan.parent != .max,
              plan.commandBudget > 0, plan.commandBudget <= 65535, !plan.limits.isEmpty, validLimits,
              plan.fixtureSize > 0, plan.fixtureSize <= NativeWrites.chunk, plan.ledgerIdentity != plan.witnessIdentity,
              Self.digest(plan.fixtureSHA256), Self.digest(plan.serialSHA256), Self.digest(plan.workerImageSHA256),
              names.allSatisfy(Self.filename), Set(names.map { $0.lowercased() }).count == names.count
        else { throw GuardedHostFailure.approval }
        guard Self.hasCleanupCapacity(limits: plan.limits, total: plan.commandBudget, spent: [:], reserve: cleanupReserve)
        else { throw GuardedHostFailure.cleanupReserve }
        self.cleanupReserve = cleanupReserve
        self.plan = plan
        self.receiptSHA = approvedReceiptSHA
        self.planSHA = approvedPlanSHA
        self.key = try Curve25519.Signing.PublicKey(rawRepresentation: plan.witnessPublicKey)
        self.now = now
        self.deadline = DispatchTime.now().uptimeNanoseconds + UInt64(receipt.expires - current) * 1_000_000_000
        self.previous = approvedReceiptSHA
        self.witness = witness
        self.ledger = try GuardedRecordFile(directory: ledgerDirectory, identity: plan.ledgerIdentity)
    }

    private static func digest(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    private static func filename(_ value: String) -> Bool {
        !value.isEmpty && value != "." && value != ".." && value.utf8.count <= 120 &&
            !value.lowercased().hasPrefix(".macdroidbridge-write-") &&
            value.rangeOfCharacter(from: CharacterSet.controlCharacters.union(CharacterSet(charactersIn: "/\\"))) == nil
    }

    func checkDeadline() throws {
        if let admissionFailure { throw admissionFailure }
        guard !failed, now() < plan.expires, DispatchTime.now().uptimeNanoseconds < deadline else {
            throw GuardedHostFailure.deadline
        }
    }

    func ioTimeout() throws -> TimeInterval {
        try checkDeadline()
        let tick = DispatchTime.now().uptimeNanoseconds
        let wallRemaining = plan.expires - now()
        guard tick < deadline, wallRemaining > 0 else { throw GuardedHostFailure.deadline }
        return min(5, Double(deadline - tick) / 1_000_000_000, Double(wallRemaining))
    }

    func pollTimeout() throws -> Int32 {
        try checkDeadline()
        let left = try ioTimeout() * 1000
        return Int32(max(1, min(left, 1000)))
    }

    func verifyExecutable(_ executable: URL) throws {
        try checkDeadline()
        let source = try FileHandle(forReadingFrom: executable)
        defer { try? source.close() }
        var hash = SHA256()
        var bytes = 0
        while let data = try source.read(upToCount: 65536), !data.isEmpty {
            try checkDeadline()
            bytes += data.count
            guard bytes <= 64 * 1024 * 1024 else { throw GuardedHostFailure.approval }
            hash.update(data: data)
        }
        guard bytes > 0, hash.finalize().map({ String(format: "%02x", $0) }).joined() == plan.workerImageSHA256
        else { throw GuardedHostFailure.approval }
    }

    func attach(selection: USBTargetSelection.Selection) throws {
        try checkDeadline()
        guard !attached, selection.deviceID == plan.device, selection.interfaceID == plan.interface,
              selection.interfaceNumber == plan.interfaceNumber else { throw GuardedHostFailure.scope }
        try reserve(opcode: nil, transaction: nil, parameters: [])
        attached = true
    }

    func begin(_ method: String, parent: UInt32?, handle: UInt32?, destination: UInt32?,
               name: String?, size: UInt64?, offset: UInt64?, count: Int?, replacing: UInt32?) throws {
        try checkDeadline()
        guard attached, !pending, replacing == nil else { throw GuardedHostFailure.scope }
        let noRange = offset == nil && count == nil
        let noName = name == nil && size == nil
        let nameMatches: (String) -> Bool = { expected in name?.utf8.elementsEqual(expected.utf8) == true }
        let allowed: Bool
        switch step {
        case .bootstrap:
            allowed = method == "hello" && parent == nil && handle == nil && destination == nil && noName && noRange
            if allowed { step = .hello }
        case .mkdir:
            allowed = method == "mkdir" && parent == plan.parent && handle == nil && destination == nil &&
                nameMatches(plan.folder) && size == nil && noRange
        case .mkdirDestination:
            allowed = method == "mkdir" && parent == folderHandle && folderHandle != nil && handle == nil &&
                destination == nil && plan.destinationFolder.map(nameMatches) == true && size == nil && noRange
        case .put:
            allowed = method == "put" && parent == folderHandle && folderHandle != nil && handle == nil &&
                destination == nil && nameMatches(plan.original) && size == UInt64(plan.fixtureSize) && noRange
        case .move:
            allowed = method == "move" && parent == folderHandle && destination == (destinationHandle ?? folderHandle) &&
                fileHandle != nil && handle == fileHandle && nameMatches(plan.renamed) && size == nil && noRange
        case .read, .eof:
            allowed = method == "read" && fileHandle != nil && handle == fileHandle && parent == nil &&
                destination == nil && noName && (step == .read ? offset == 0 && count == plan.fixtureSize :
                                                   offset == UInt64(plan.fixtureSize) && count == 1)
        case .deleteFile, .deleteDestination, .deleteFolder:
            let target = step == .deleteFile ? fileHandle : step == .deleteDestination ? destinationHandle : folderHandle
            let container = step == .deleteFile ? (destinationHandle ?? folderHandle) :
                step == .deleteDestination ? folderHandle : plan.parent
            allowed = method == "delete" && target != nil && handle == target && parent == container &&
                destination == nil && noName && noRange
        default: allowed = false
        }
        guard allowed else { failed = true; throw GuardedHostFailure.scope }
        pending = true
    }

    func verifyFixture(_ bytes: Data) throws {
        try checkDeadline()
        guard pending, step == .put, bytes.count == plan.fixtureSize, guardedSHA(bytes) == plan.fixtureSHA256 else {
            failed = true
            throw GuardedHostFailure.scope
        }
        verifiedFixture = true
    }

    func recordAllocation(_ handle: UInt32) throws {
        try checkDeadline()
        guard pending, step == .put, verifiedFixture, allocatedHandle == nil, handle != plan.parent,
              handle != folderHandle, handle != destinationHandle, handle != 0, handle != UInt32.max else { throw GuardedHostFailure.scope }
        allocatedHandle = handle
    }

    func finish(status: Int, objects: [[String: Any]]?, data: Data?) throws {
        try checkDeadline()
        guard pending, status == 200 else { failed = true; throw GuardedHostFailure.scope }
        func object(_ name: String, parent: UInt32, folder: Bool, count: Int) throws -> UInt32 {
            guard let objects, objects.count == count,
                  let match = objects.first(where: { ($0["name"] as? String)?.utf8.elementsEqual(name.utf8) == true &&
                      $0["parent"] as? UInt32 == parent && (($0["format"] as? UInt16 == 0x3001) == folder) }),
                  let handle = match["handle"] as? UInt32, handle != 0, handle != plan.parent else {
                throw GuardedHostFailure.scope
            }
            return handle
        }
        switch step {
        case .hello:
            guard objects?.isEmpty == true else { throw GuardedHostFailure.scope }
            step = .mkdir
        case .mkdir:
            folderHandle = try object(plan.folder, parent: plan.parent, folder: true, count: 1)
            step = plan.destinationFolder == nil ? .put : .mkdirDestination
        case .mkdirDestination:
            guard let folderHandle, let name = plan.destinationFolder,
                  try object(plan.folder, parent: plan.parent, folder: true, count: 2) == folderHandle else {
                throw GuardedHostFailure.scope
            }
            let handle = try object(name, parent: folderHandle, folder: true, count: 2)
            guard handle != folderHandle else { throw GuardedHostFailure.scope }
            destinationHandle = handle
            step = .put
        case .put, .move:
            guard let folderHandle else { throw GuardedHostFailure.scope }
            let cross = destinationHandle != nil
            if let destinationHandle, let name = plan.destinationFolder {
                guard try object(plan.folder, parent: plan.parent, folder: true, count: 3) == folderHandle,
                      try object(name, parent: folderHandle, folder: true, count: 3) == destinationHandle else {
                    throw GuardedHostFailure.scope
                }
            }
            let parent = step == .put ? folderHandle : destinationHandle ?? folderHandle
            let handle = try object(step == .put ? plan.original : plan.renamed, parent: parent,
                                    folder: false, count: cross ? 3 : 2)
            guard handle == (step == .put ? allocatedHandle : fileHandle),
                  objects?.first(where: { $0["handle"] as? UInt32 == handle })?["size"] as? UInt64 == UInt64(plan.fixtureSize) else {
                throw GuardedHostFailure.scope
            }
            fileHandle = handle
            step = step == .put ? .move : .read
        case .read:
            guard let data, data.count == plan.fixtureSize, guardedSHA(data) == plan.fixtureSHA256 else {
                throw GuardedHostFailure.scope
            }
            step = .eof
        case .eof:
            guard data?.isEmpty == true else { throw GuardedHostFailure.scope }
            step = .deleteFile
        case .deleteFile:
            if let destinationHandle, let name = plan.destinationFolder, let folderHandle {
                guard try object(plan.folder, parent: plan.parent, folder: true, count: 2) == folderHandle,
                      try object(name, parent: folderHandle, folder: true, count: 2) == destinationHandle else {
                    throw GuardedHostFailure.scope
                }
                step = .deleteDestination
                break
            }
            fallthrough
        case .deleteDestination:
            guard try object(plan.folder, parent: plan.parent, folder: true, count: 1) == folderHandle else {
                throw GuardedHostFailure.scope
            }
            step = .deleteFolder
        case .deleteFolder:
            guard objects?.isEmpty == true else { throw GuardedHostFailure.scope }
            step = .close
        default: throw GuardedHostFailure.scope
        }
        pending = false
    }

    var mayClose: Bool { !failed && !pending && step == .close }

    func admit(_ opcode: UInt16, _ id: UInt32, _ parameters: [UInt32]) throws {
        try checkDeadline()
        guard attached else { throw GuardedHostFailure.scope }
        let allowed: Bool
        switch opcode {
        case 0x1002: allowed = step == .bootstrap && id == 0 && parameters == [1] && used[opcode] == nil
        case 0x1001: allowed = step == .bootstrap && parameters.isEmpty
        case 0x1003: allowed = mayClose && parameters.isEmpty && used[opcode] == nil
        case 0x1005: allowed = step != .close && parameters == [plan.storage]
        case 0x1007:
            allowed = pending && parameters.count == 3 && parameters[0] == plan.storage && parameters[1] == 0
        case 0x1008: allowed = step != .close && parameters.count == 1
        case 0x9803:
            allowed = pending && parameters.count == 2 && parameters[1] == 0xDC04
        case 0x100C:
            let parent = step == .mkdir ? plan.parent : folderHandle
            allowed = pending && (step == .mkdir || step == .mkdirDestination || (step == .put && verifiedFixture)) &&
                parent.map { parameters == [plan.storage, $0] } == true
        case 0x100D: allowed = pending && step == .put && allocatedHandle != nil && parameters.isEmpty
        case 0x9802:
            allowed = pending && step == .move && destinationHandle == nil && parameters.count == 2 && parameters[0] == 0xDC07
        case 0x9804:
            allowed = pending && step == .move && destinationHandle == nil && fileHandle.map { parameters == [$0, 0xDC07] } == true
        case 0x1019:
            if let fileHandle, let destinationHandle {
                allowed = pending && step == .move && parameters == [fileHandle, plan.storage, destinationHandle]
            } else { allowed = false }
        case 0x101B, 0x95C1:
            allowed = pending && step == .read && fileHandle.map {
                parameters == (opcode == 0x101B ? [$0, 0, UInt32(plan.fixtureSize)] : [$0, 0, 0, UInt32(plan.fixtureSize)])
            } == true
        case 0x100B:
            let target: UInt32? = step == .deleteFile ? fileHandle : step == .deleteFolder ? folderHandle :
                step == .deleteDestination ? destinationHandle : step == .put ? allocatedHandle : nil
            allowed = pending && target.map { parameters == [$0, 0] } == true
        default: allowed = false
        }
        guard allowed else { admissionFailure = .scope; failed = true; throw GuardedHostFailure.scope }
        guard index - 1 < plan.commandBudget, let limit = plan.limits[opcode], used[opcode, default: 0] < limit else {
            admissionFailure = .budget
            failed = true
            throw GuardedHostFailure.budget
        }
        var charged = used
        charged[opcode, default: 0] += 1
        if !cleanupReserve.isEmpty && step != .deleteFile && step != .deleteDestination && step != .deleteFolder && step != .close {
            guard Self.hasCleanupCapacity(limits: plan.limits, total: plan.commandBudget,
                                          spent: charged, reserve: cleanupReserve) else {
                admissionFailure = .cleanupReserve
                failed = true
                throw GuardedHostFailure.cleanupReserve
            }
        }
        try reserve(opcode: opcode, transaction: id, parameters: parameters)
        used = charged
    }

    private func reserve(opcode: UInt16?, transaction: UInt32?, parameters: [UInt32]) throws {
        do {
            let record = GuardedCommandRecord(session: plan.session, plan: planSHA, receipt: receiptSHA,
                ledger: plan.ledgerIdentity, witness: plan.witnessIdentity, index: index,
                previous: previous, stage: step.rawValue, opcode: opcode, transaction: transaction, parameters: parameters)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let bytes = try encoder.encode(record)
            try ledger.append(bytes)
            let signature = try witness(bytes)
            guard key.isValidSignature(signature, for: bytes) else { throw GuardedHostFailure.witness }
            try ledger.append(signature)
            try checkDeadline()
            previous = guardedSHA(bytes)
            index += 1
        } catch {
            failed = true
            throw error
        }
    }
}


extension GuardedHardwareHost {
    /// Assembles the physical host with separate pipe endpoints to a witness
    /// process. It neither starts that process nor opens a device.
    static func withWitnessPipes(plan: Data, approvedPlanSHA: String,
                                 receipt: Data, approvedReceiptSHA: String, ledgerDirectory: URL,
                                 witnessReplies: FileHandle, witnessRequests: FileHandle) throws -> GuardedHardwareHost {
        guard receipt.count <= 4096, guardedSHA(receipt) == approvedReceiptSHA,
              witnessReplies.fileDescriptor > 2, witnessRequests.fileDescriptor > 2,
              witnessReplies.fileDescriptor != witnessRequests.fileDescriptor else { throw GuardedHostFailure.approval }
        let preflight = try JSONDecoder().decode(GuardedWriteReceipt.self, from: receipt)
        let wall = Int64(Date().timeIntervalSince1970)
        guard wall < preflight.expires, preflight.expires <= wall + 3600 else { throw GuardedHostFailure.deadline }
        let end = DispatchTime.now().uptimeNanoseconds + UInt64(preflight.expires - wall) * 1_000_000_000
        let milliseconds: () throws -> Int32 = {
            let now = DispatchTime.now().uptimeNanoseconds
            let remaining = preflight.expires - Int64(Date().timeIntervalSince1970)
            guard now < end, remaining > 0 else { throw GuardedHostFailure.deadline }
            return Int32(max(1, min(1000, UInt64(remaining) * 1000, (end - now) / 1_000_000)))
        }
        let replies = try GuardedPipe(witnessReplies, timeout: milliseconds)
        let requests = try GuardedPipe(witnessRequests, timeout: milliseconds)
        return try GuardedHardwareHost(plan: plan, approvedPlanSHA: approvedPlanSHA, receipt: receipt,
                                       approvedReceiptSHA: approvedReceiptSHA, ledgerDirectory: ledgerDirectory) {
            _ = (witnessReplies, witnessRequests) // Keep both inherited endpoints owned for this session.
            return try GuardedWitnessProtocol.request($0, input: replies, output: requests)
        }
    }
}
