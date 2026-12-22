#if !MACDROID_READ_ONLY_RELEASE
import Foundation

/// No production entries. A scope is invalidated by any identity change.
/// Neither USB operation advertisement nor a successful readback is evidence.
public enum MTPProtection {
    public enum Capability: String, Codable { case unestablished, established }
    public enum Operation: String, Codable, CaseIterable {
        case create, save, overwrite, rename, move, quarantine, stage, restore, purge
    }
    public struct Scope: Hashable, Codable {
        let transport, device, model, deviceVersion, androidVersion, firmware: String
        let storage: UInt32
        let storageIdentity: String

        var complete: Bool {
            storage != 0 && storage != .max &&
            [transport, device, model, deviceVersion, androidVersion, firmware, storageIdentity].allSatisfy {
                let value = $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                return !["", "unknown", "unavailable", "n/a"].contains(value)
            }
        }
    }
    struct Key: Hashable {
        let scope: Scope
        let operation: Operation
    }
    enum Cell: CaseIterable { case file, directory, caseVariant, normalizationVariant }
    enum Classification: String {
        case rejectedCleanly = "rejected cleanly"
        case replaced, duplicated, ambiguous
        case autoRenamed = "auto-renamed"
    }
    struct Evidence {
        // One complete, independently reviewed matrix per repetition.
        let rounds: [[Cell: Classification]]
        let documentedContract: String?
        let ownerApproved: Bool
        let endToEnd: Bool

        var repeated: Bool {
            rounds.count >= 2 && rounds.allSatisfy { round in
                Cell.allCases.allSatisfy { round[$0] == .rejectedCleanly }
            }
        }
    }
    struct Registry {
        let entries: [Key: Evidence]
        init(_ entries: [Key: Evidence] = [:]) { self.entries = entries }

        func noClobberCapability(_ scope: Scope?, _ op: Operation) -> Capability {
            guard let scope, scope.complete,
                  let evidence = entries[Key(scope: scope, operation: op)],
                  evidence.repeated, evidence.endToEnd, evidence.ownerApproved,
                  let contract = evidence.documentedContract,
                  !contract.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            else { return .unestablished }
            return .established
        }
        func permits(_ scope: Scope?, _ operations: [Operation]) -> Bool {
            !operations.isEmpty && operations.allSatisfy { noClobberCapability(scope, $0) == .established }
        }
    }

    static let release = Registry()
    public static func noClobberCapability(_ scope: Scope?, _ op: Operation) -> Capability {
        release.noClobberCapability(scope, op)
    }
    public static func protectionLabel(_ scope: Scope?, _ op: Operation) -> String? {
        release.permits(scope, requirements(op)) ? "protected under tested conditions" : nil
    }
    static func requirements(_ op: Operation) -> [Operation] {
        switch op {
        case .create, .save, .overwrite, .restore: return [.stage, op]
        case .quarantine: return [.move, .quarantine]
        case .purge: return [.move, .quarantine, .purge]
        default: return [op]
        }
    }
}
#endif
