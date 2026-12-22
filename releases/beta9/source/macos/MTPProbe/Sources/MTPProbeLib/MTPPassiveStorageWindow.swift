#if MTP_STARTUP_DIAGNOSTIC
import Foundation
import IOKit

/// One interrupt read owned by the existing USB resource gate.
final class MTPPassiveStorageWindow {
    enum Failure: Error { case invalidEvent, terminated, callbackPending }

    private let source: MTPEventSource
    private let completion = DispatchGroup()
    private var reply: Result<Data, Error>?

    init(source: MTPEventSource) { self.source = source }

    func observe(seconds: TimeInterval, drainSeconds: TimeInterval,
                 terminated: () -> Bool, report: (String) -> Void) throws -> Bool {
        guard !terminated() else { throw Failure.terminated }
        guard source.hasEndpoint, let buffer = NSMutableData(length: source.transferBufferSize) else {
            throw MTPInterruptError.invalidEndpoint
        }
        completion.enter()
        do {
            try source.submit(into: buffer) { [self] result in
                reply = result.flatMap { count in
                    guard (0...buffer.length).contains(count) else { return .failure(Failure.invalidEvent) }
                    return .success(Data(bytes: buffer.bytes, count: count))
                }
                completion.leave()
            }
        } catch {
            completion.leave()
            throw error
        }
        report("interrupt_read_submitted")
        let expired = completion.wait(timeout: .now() + seconds) == .timedOut
        source.cancel()
        if expired {
            report("interrupt_cancel_requested")
            guard completion.wait(timeout: .now() + drainSeconds) == .success else {
                throw Failure.callbackPending
            }
        }
        guard !terminated() else { throw Failure.terminated }
        guard let reply else { throw Failure.invalidEvent }
        switch reply {
        case .failure(let error):
            if expired {
                let code = UInt32(truncatingIfNeeded: (error as NSError).code)
                if code == UInt32(bitPattern: kIOReturnAborted) || (error as? MTPInterruptError) == .stopped {
                    report("interrupt_cancel_completed")
                    return false
                }
            }
            throw error
        case .success(let data):
            report("interrupt_bytes=" + data.prefix(24).map { String(format: "%02x", $0) }.joined()
                   + " count=\(data.count)")
            var decoder = MTPEventDecoder()
            let events = try decoder.feed(data)
            guard events.count == 1, decoder.bufferedByteCount == 0, let event = events.first,
                  event.code != 0x4004 || (event.parameters.count == 1 && event.parameters[0] != 0 &&
                                           event.parameters[0] != UInt32.max) else { throw Failure.invalidEvent }
            return !expired && event.code == 0x4004
        }
    }

    /// Only the diagnostic process calls this after reporting a missed drain
    /// deadline. It remains alive so process teardown cannot release live I/O.
    func retainUntilCallback() { completion.wait() }
}
#endif
