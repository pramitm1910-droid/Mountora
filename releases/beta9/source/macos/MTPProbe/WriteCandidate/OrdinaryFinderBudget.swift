import Foundation

/// Caps native commands before dispatch and leaves a separate cleanup bucket.
final class OrdinaryFinderBudget {
    struct Limits: Decodable {
        let transfer: [UInt16: Int]
        let cleanup: [UInt16: Int]

        private enum CodingKeys: String, CodingKey { case transfer, cleanup }

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            func opcodes(_ key: CodingKeys) throws -> [UInt16: Int] {
                let raw = try values.decode([String: Int].self, forKey: key)
                var parsed: [UInt16: Int] = [:]
                for (name, count) in raw {
                    guard let opcode = UInt16(name), String(opcode) == name else { throw GuardedHostFailure.budget }
                    parsed[opcode] = count
                }
                return parsed
            }
            transfer = try opcodes(.transfer)
            cleanup = try opcodes(.cleanup)
        }
    }

    private static let setupOps: Set<UInt16> = [0x1001, 0x1002, 0x1005, 0x1007, 0x1008, 0x100C,
                                                0x100D, 0x101B, 0x9802, 0x9804]
    private static let cleanupOps: Set<UInt16> = [0x1003, 0x1005, 0x1007, 0x1008, 0x100B]
    private let limits: Limits
    private let record: (UInt16, UInt32, [UInt32], Bool) throws -> Void
    private var transfer: [UInt16: Int] = [:]
    private var cleanup: [UInt16: Int] = [:]
    private var cleaning = false
    private var failed = false

    init(limits: Limits, record: @escaping (UInt16, UInt32, [UInt32], Bool) throws -> Void) throws {
        guard Set(limits.transfer.keys).isSubset(of: Self.setupOps),
              Set(limits.cleanup.keys) == Self.cleanupOps,
              limits.transfer[0x1001] == 1, limits.transfer[0x1002] == 1,
              limits.transfer[0x100C] == 5, limits.transfer[0x100D] == 3,
              limits.cleanup[0x100B] == 5, limits.cleanup[0x1003] == 1,
              (Array(limits.transfer.values) + Array(limits.cleanup.values)).allSatisfy({ (1...65535).contains($0) })
        else { throw GuardedHostFailure.budget }
        self.limits = limits
        self.record = record
    }

    func admit(_ op: UInt16, _ transaction: UInt32, _ args: [UInt32], cleaning: Bool) throws {
        do {
            guard !failed, !self.cleaning || cleaning, args.count <= 5 else { throw GuardedHostFailure.budget }
            let used = cleaning ? cleanup[op, default: 0] : transfer[op, default: 0]
            let cap = cleaning ? limits.cleanup[op, default: 0] : limits.transfer[op, default: 0]
            guard used < cap else { throw GuardedHostFailure.budget }
            try record(op, transaction, args, cleaning)
            self.cleaning = cleaning
            if cleaning { cleanup[op, default: 0] += 1 }
            else { transfer[op, default: 0] += 1 }
        } catch {
            failed = true
            throw error
        }
    }
}

final class OrdinaryFinderLedger {
    private let journal: GuardedRecordFile
    private let retained: GuardedRecordFile
    private var previous: String
    private var counter = 0

    init(directory: URL, retainedDirectory: URL, identity: UUID, binding: String) throws {
        guard directory.standardizedFileURL != retainedDirectory.standardizedFileURL,
              binding.range(of: "^[0-9a-f]{64}$", options: .regularExpression) != nil else {
            throw GuardedHostFailure.approval
        }
        journal = try GuardedRecordFile(directory: directory, identity: identity)
        retained = try GuardedRecordFile(directory: retainedDirectory, identity: identity)
        previous = binding
        try retained.append(Data("GENESIS \(binding)".utf8))
    }

    func reserve(_ op: UInt16, _ tx: UInt32, _ args: [UInt32], cleaning: Bool) throws {
        let record = try JSONSerialization.data(withJSONObject: [
            "sequence": counter, "previous": previous, "opcode": op, "transaction": tx,
            "parameters": args, "cleanup": cleaning
        ], options: [.sortedKeys])
        try journal.append(record)
        let tip = guardedSHA(record)
        try retained.append(Data(tip.utf8))
        previous = tip
        counter += 1
    }
}
