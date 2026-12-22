import Foundation

/// Interrupt event-source boundary, independent of bulk traffic.
/// submit/cancel must return promptly and are invoked on one serial control queue.
/// A missing completion intentionally leaves the lease pending. A throwing
/// submit owns no pending I/O. Completion may be inline; after invoking it the
/// source must no longer touch the buffer and must discard its completion closure.
/// cancel must not wait for completion.
protocol MTPEventSource: AnyObject {
    var hasEndpoint: Bool { get }
    var transferBufferSize: Int { get }
    func submit(into buffer: NSMutableData, completion: @escaping (Result<Int, Error>) -> Void) throws
    func cancel()
}

extension MTPEventSource {
    var transferBufferSize: Int { MTPEventDecoder.maximumContainerBytes }
}

struct MTPEventRecord {
    let event: MTPEvent
    let timestamp: Date
    let elapsed: TimeInterval
    let uptime: TimeInterval
}

/// All state and callbacks are serialized by schedule, which MUST enqueue work
/// serially (never inline). stop/terminate latch immediately and enqueue cancellation.
/// A read claimed before the latch may finish submission, then gets cancelled on
/// the same queue. Nothing claimed after the latch can submit or rearm. No
/// MTPDevice, coordinator or command sender is referenced.
final class MTPEventObserver {
    enum State: Equatable {
        case idle, observing, unavailable, stopped, terminated, failed
    }
    private final class Request {
        let buffer: NSMutableData
        init(size: Int) { buffer = NSMutableData(length: size)! }
        var lease: MTPAsyncResourceLease?
    }

    private let source: MTPEventSource
    private let lifetime: MTPTransportResourceLifetime
    private let enabled: Bool
    private let schedule: (@escaping () -> Void) -> Void
    private let clock: MTPDiagnosticClock
    private let record: (MTPEventRecord) -> Void
    private let validate: (MTPEvent) -> Bool
    private let status: (State) -> Void
    private let failure: (Error) -> Void
    private var state: State = .idle
    private var request: Request?
    private let drain = DispatchGroup()
    private var hasDrained = false
    private var decoder = MTPEventDecoder()
    private var startTime: TimeInterval = 0
    private let stopLock = NSLock()
    private var stopRequested = false

    private var isStopRequested: Bool {
        stopLock.lock()
        defer { stopLock.unlock() }
        return stopRequested
    }

    init(source: MTPEventSource, lifetime: MTPTransportResourceLifetime, enabled: Bool,
         clock: MTPDiagnosticClock = MTPDiagnosticClock(),
         schedule: ((@escaping () -> Void) -> Void)? = nil,
         record: @escaping (MTPEventRecord) -> Void,
         validate: @escaping (MTPEvent) -> Bool = { _ in true },
         status: @escaping (State) -> Void = { _ in },
         failure: @escaping (Error) -> Void = { _ in }) {
        drain.enter()
        self.source = source
        self.lifetime = lifetime
        self.enabled = enabled
        self.clock = clock
        self.record = record
        self.validate = validate
        self.status = status
        self.failure = failure
        if let schedule {
            self.schedule = schedule
        } else {
            let queue = DispatchQueue(label: "MacdroidBridge.MTPEventObserver")
            self.schedule = { queue.async(execute: $0) }
        }
    }

    func start(armed: @escaping () -> Void = {}) {
        schedule { [self] in
            defer { armed() }
            guard enabled, state == .idle, !isStopRequested else { return }
            guard source.hasEndpoint else { transition(.unavailable); return }
            startTime = clock.monotonicNow()
            transition(.observing)
            submit()
        }
    }

    func stop() { end(.stopped) }
    func terminate() { end(.terminated) }

    private func end(_ finalState: State) {
        stopLock.lock()
        let firstRequest = !stopRequested
        stopRequested = true
        stopLock.unlock()
        guard firstRequest else { return }
        schedule { [self] in
            defer { signalDrainIfFinished() }
            guard state == .idle || state == .observing else { return }
            transition(finalState)
            // The pending lease protects both cancel and any inline callback.
            // Completion processing is queued behind this cancellation call.
            if request != nil { source.cancel() }
        }
    }

    func waitForDrain(until deadline: DispatchTime) -> Bool {
        drain.wait(timeout: deadline) == .success
    }

    private func signalDrainIfFinished() {
        guard state != .observing, state != .idle, request == nil, !hasDrained else { return }
        hasDrained = true
        drain.leave()
    }

    private func transition(_ next: State) {
        state = next
        status(next)
        signalDrainIfFinished()
    }

    private func submit() {
        // The locked stop check claims submission. No lock is held during source I/O.
        guard state == .observing, request == nil, !isStopRequested else { return }
        guard (MTPEventDecoder.maximumContainerBytes...4096).contains(source.transferBufferSize) else {
            transition(.failed); return
        }
        let pending = Request(size: source.transferBufferSize)
        do {
            pending.lease = try lifetime.acquireAsyncLease(retaining: [pending.buffer, source])
            request = pending
            try source.submit(into: pending.buffer) { [self, pending] result in
                // Keep source ownership, buffer and lease alive through processing.
                let timestamp = clock.wallNow()
                let uptime = clock.monotonicNow()
                schedule { [self, pending] in complete(pending, result: result, timestamp: timestamp, uptime: uptime) }
            }
        } catch {
            request = nil
            pending.lease?.release()
            failure(error)
            transition(.failed)
        }
    }

    private func complete(_ pending: Request, result: Result<Int, Error>, timestamp: Date, uptime: TimeInterval) {
        guard request === pending else { return } // Duplicate/stale completion.
        defer {
            request = nil
            pending.lease?.release()
            signalDrainIfFinished()
            // Queue rearm separately so an already queued stop wins.
            if state == .observing, !isStopRequested { schedule { [self] in submit() } }
        }
        guard state == .observing, !isStopRequested else { return }
        do {
            let count = try result.get()
            guard count > 0, count <= pending.buffer.length else {
                throw MTPEventDecoder.Failure.invalidLength
            }
            let events = try decoder.feed(Data(bytes: pending.buffer.bytes, count: count))
            guard events.allSatisfy(validate) else { throw MTPEventDecoder.Failure.invalidParameter }
            for event in events {
                record(MTPEventRecord(event: event, timestamp: timestamp, elapsed: uptime - startTime, uptime: uptime))
            }
        } catch {
            failure(error)
            transition(.failed)
        }
    }
}


/// Latches interrupt evidence independently of the bulk command thread. Only
/// the caller of followUp may issue a command, and it gets at most one trigger.
final class MTPStorageReadiness {
    // Provisional: ~12 ms and 8.651 ms baseline-to-event in unlocked A/A2.
    // 250 ms allows roughly 20x the slower observed delivery for transport and
    // scheduling variation. This is not a measured bound or an unlock timer.
    static let observationSeconds: TimeInterval = 0.25
    static let drainSeconds: TimeInterval = 2

    enum FollowUp: Equatable { case storeAdded(UInt32), empty, failed, terminated }
    private let lock = NSLock()
    private let wake = DispatchSemaphore(value: 0)
    private let now: () -> TimeInterval
    private let seconds: TimeInterval
    private let report: (String) -> Void
    private var added: (id: UInt32, time: TimeInterval)?
    private var outcome: FollowUp?
    private var consumed = false
    private var invalidated = Set<UInt32>()
    private var removed = Set<UInt32>()

    init(seconds: TimeInterval = observationSeconds, now: @escaping () -> TimeInterval = {
        ProcessInfo.processInfo.systemUptime
    }, report: @escaping (String) -> Void) {
        self.seconds = seconds
        self.now = now
        self.report = report
    }

    static func validStorageEvent(_ event: MTPEvent) -> Bool {
        guard [0x4004, 0x4005, 0x400C].contains(event.code) else { return true }
        return event.parameters.count == 1 && event.parameters[0] != 0 && event.parameters[0] != UInt32.max
    }

    func record(_ record: MTPEventRecord) {
        let event = record.event
        guard [0x4004, 0x4005, 0x400C].contains(event.code) else { return }
        guard Self.validStorageEvent(event), let id = event.parameters.first else {
            update(.failed)
            report("storage_event_malformed code=\(event.code) uptime=\(record.uptime)")
            return
        }
        lock.lock()
        if event.code != 0x4004, invalidated.count >= 32, !invalidated.contains(id) {
            outcome = .failed
            wake.signal()
            lock.unlock()
            report("storage_event_invalidation_limit")
            return
        }
        switch event.code {
        case 0x4004:
            if added == nil, !consumed, outcome == nil { added = (id, record.uptime); wake.signal() }
        case 0x4005:
            if added?.id == id { added = nil }
            removed.insert(id)
            invalidated.insert(id)
        case 0x400C:
            invalidated.insert(id)
        default: break
        }
        lock.unlock()
        report("storage_event code=\(event.code) id=\(id) uptime=\(record.uptime)")
    }

    func status(_ state: MTPEventObserver.State) {
        switch state {
        case .failed: update(.failed); report("storage_event_stream_failed uptime=\(now())")
        case .terminated: update(.terminated)
        case .unavailable: update(.empty); report("storage_event_endpoint_unavailable")
        case .idle, .observing, .stopped: break
        }
    }

    func terminate() { update(.terminated) }

    private func update(_ result: FollowUp) {
        lock.lock()
        outcome = result
        wake.signal()
        lock.unlock()
    }

    func followUp(baselineAt: TimeInterval) -> FollowUp {
        let expires = baselineAt + seconds
        let deadline = DispatchTime.now() + max(0, expires - now())
        while true {
            lock.lock()
            if consumed { lock.unlock(); return .empty }
            if let outcome { consumed = true; lock.unlock(); return outcome }
            if let added, added.time <= expires {
                consumed = true
                lock.unlock()
                return .storeAdded(added.id)
            }
            if now() >= expires {
                consumed = true
                lock.unlock()
                return .empty
            }
            lock.unlock()
            if wake.wait(timeout: deadline) == .timedOut {
                // The event's receipt time, not the scheduler's wake time,
                // determines which side of expiry it belongs to.
                lock.lock()
                defer { lock.unlock() }
                if consumed { return .empty }
                consumed = true
                if let outcome { return outcome }
                if let added, added.time <= expires { return .storeAdded(added.id) }
                return .empty
            }
        }
    }

    func finishBaseline() {
        lock.lock()
        consumed = true
        lock.unlock()
    }

    func isInvalidated(_ id: UInt32) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return invalidated.contains(id) || outcome == .failed || outcome == .terminated
    }

    func isRemoved(_ id: UInt32) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return removed.contains(id) || outcome == .failed || outcome == .terminated
    }
}

final class MTPStorageEvents {
    let readiness: MTPStorageReadiness
    let observer: MTPEventObserver
    private let report: (String) -> Void

    init(source: MTPEventSource, lifetime: MTPTransportResourceLifetime,
         seconds: TimeInterval = MTPStorageReadiness.observationSeconds,
         report: @escaping (String) -> Void) {
        self.report = report
        let readiness = MTPStorageReadiness(seconds: seconds, report: report)
        self.readiness = readiness
        observer = MTPEventObserver(source: source, lifetime: lifetime, enabled: true,
                                    record: readiness.record, validate: MTPStorageReadiness.validStorageEvent,
                                    status: readiness.status, failure: { error in
            let host = error as NSError
            let domain = host.domain == NSMachErrorDomain ? "mach" : "observer"
            if let framing = error as? MTPEventDecoder.Failure {
                report("interrupt_framing_error reason=\(framing)")
            } else {
                let code = UInt32(truncatingIfNeeded: host.code)
                report("interrupt_error domain=\(domain) code=0x\(String(code, radix: 16))")
            }
        })
    }

    func startAndArm() {
        let armed = DispatchSemaphore(value: 0)
        observer.start { armed.signal() }
        armed.wait()
    }

    func stopAndDrain() {
        observer.stop()
        if !observer.waitForDrain(until: .now() + MTPStorageReadiness.drainSeconds) {
            report("interrupt_completion_unresolved resources=retained")
            _ = observer.waitForDrain(until: .distantFuture)
            report("interrupt_completion_late_drained")
        }
    }
}
