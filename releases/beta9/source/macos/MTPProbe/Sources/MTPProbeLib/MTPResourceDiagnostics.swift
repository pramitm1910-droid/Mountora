import Foundation
import Darwin

/// Numeric and closed-enum observations only. No paths, handles or device identity.
public struct MTPResourceSample: Encodable, Equatable {
    public enum Phase: String, Codable { case baseline, metadata, content, progress, complete, failed, cleanup }
    public enum Retrieval: String, Codable { case none, fullObject, partial32, partial64, diskSpool }
    public let operation = "resourceUsage"
    public let status: String
    public let phase: Phase
    public let retrieval: Retrieval
    public let residentBytes: UInt64?
    public let residentSampled: Bool
    public let peakChunkBytes: UInt64
    public let peakReceiveBufferBytes: UInt64
    public let activeDownloads: Int
    public let bytesTransferred: UInt64
    public let spoolBytes: UInt64
    public let spoolRemoved: Bool?
}

/// Request-thread owned; Mach memory sampling at most once per two seconds.
/// Content boundaries are always emitted so even short unexpected reads are visible.
/// Sampling is observational: failure never changes USB ownership or transfer flow.
public final class MTPResourceDiagnostics {
    private let emit: (MTPResourceSample) -> Void
    private let memory: () -> UInt64?
    private let clock: () -> TimeInterval
    public var receivePeak: () -> Int = { 0 }
    private var lastRequest: TimeInterval = -.infinity
    private var lastMemory: TimeInterval = -.infinity
    private var firstMetadata = true
    private var retrieval: MTPResourceSample.Retrieval = .none
    private var transferred: UInt64 = 0
    private var peakChunk: UInt64 = 0
    private var spool: UInt64 = 0
    private var lastProgress: TimeInterval = 0
    public init(memory: @escaping () -> UInt64? = MTPResourceDiagnostics.residentBytes,
                clock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
                emit: @escaping (MTPResourceSample) -> Void) {
        self.memory = memory; self.clock = clock; self.emit = emit
    }
    /// Supported Mach task_info for this process; nil if unavailable, never fake zero.
    public static func residentBytes() -> UInt64? {
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? UInt64(info.resident_size) : nil
    }
    private func sample(_ phase: MTPResourceSample.Phase, active: Int, removed: Bool? = nil) {
        let sampled = phase == .baseline || phase == .cleanup || clock() - lastMemory >= 2
        let resident = sampled ? memory() : nil
        if sampled { lastMemory = clock() }
        emit(MTPResourceSample(status: phase == .failed ? "unknownFailure" : "success",
            phase: phase, retrieval: retrieval, residentBytes: resident, residentSampled: sampled, peakChunkBytes: peakChunk,
            peakReceiveBufferBytes: UInt64(max(0, receivePeak())), activeDownloads: active,
            bytesTransferred: transferred, spoolBytes: spool, spoolRemoved: removed))
    }
    public static func retrieval(expectedSize: UInt64, offset: UInt64, count: UInt64?,
                                 partial64: Bool, partial32: Bool) -> MTPResourceSample.Retrieval {
        let ranged = offset != 0 || (count ?? expectedSize) != expectedSize
        let partial = partial64 || (partial32 && expectedSize <= UInt64(UInt32.max))
        guard partial && (ranged || expectedSize > MTPLargeObject.ordinaryPayloadMaximum) else { return .fullObject }
        return partial64 ? .partial64 : .partial32
    }
    public func baseline() { sample(.baseline, active: 0) }
    public func metadata() {
        guard firstMetadata || clock() - lastRequest >= 2 else { return }
        firstMetadata = false; lastRequest = clock(); retrieval = .none
        transferred = 0; spool = 0; sample(.metadata, active: 0)
    }
    public func begin(_ mode: MTPResourceSample.Retrieval) {
        retrieval = mode; transferred = 0; spool = 0; peakChunk = 0
        lastProgress = clock(); sample(.content, active: 1)
    }
    public func progress(bytes: UInt64, chunk: Int = 0) {
        transferred = bytes; peakChunk = max(peakChunk, UInt64(max(0, chunk)))
        if retrieval == .diskSpool { spool = bytes }
        if clock() - lastProgress >= 2 {
            lastProgress = clock(); sample(.progress, active: 1)
        }
    }
    public func finish(success: Bool, remainingSpool: UInt64 = 0, spoolRemoved: Bool? = nil) {
        spool = remainingSpool
        sample(success ? .complete : .failed, active: 0, removed: spoolRemoved)
    }
    // Native exit cannot certify deletion of a successful spool handed to Python.
    public func cleanup() { retrieval = .none; sample(.cleanup, active: 0) }
}
