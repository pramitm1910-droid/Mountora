import CryptoKit
import OSLog
import Darwin
import Foundation

// MTP handles are session scoped and can be reused after external changes.
struct PersonalObjectIdentity: Decodable {
    let parent: UInt32
    let storage: UInt32
    let name: String
    let format: UInt16
    let size: UInt64?

    func require(_ object: WriteObject, length: UInt64?) throws {
        guard object.location == WriteLocation(storage: storage, parent: parent),
              object.format == format, object.name.utf8.elementsEqual(name.utf8),
              size == length, (format == 0x3001) == (size == nil) else { throw WriteFailure.conflict }
    }
}

private struct Request: Decodable {
    var identity: PersonalObjectIdentity?
    var parentIdentity: PersonalObjectIdentity?
    var destinationIdentity: PersonalObjectIdentity?
    let method: String
    var parent: UInt32?
    var handle: UInt32?
    var expected: UInt32?
    var destination: UInt32?
    var name: String?
    var size: UInt64?
    var offset: UInt64?
    var count: Int?
    var stream: Bool?
    var approveLargeUpload: Bool?

    func location(_ handle: UInt32?, on session: CandidateWorkerSession) throws -> WriteLocation {
        guard let handle, try handle == session.rootHandle || session.object(handle).format == 0x3001 else {
            throw WriteFailure.invalidInput
        }
        return WriteLocation(storage: session.storageID, parent: handle)
    }
}

protocol CandidateWorkerSession: WriteSession {
    var rootHandle: UInt32 { get }
    var storageID: UInt32 { get }
    var revision: UInt64 { get }
    func capabilities() -> [String: Any]
    func snapshot() throws -> [[String: Any]]
    func object(_ handle: UInt32) throws -> WriteObject
    func bytes(_ handle: UInt32, offset: UInt64, count: Int) throws -> Data
}

protocol PersonalListingProvider {
    var personalDeviceName: String { get }
    var personalWritable: Bool { get }
    func requireIdentity(_ identity: PersonalObjectIdentity?, for object: WriteObject) throws
    func takeVerifiedPersonalUpload(_ handle: UInt32) throws -> [String: Any]
    func listPersonal(_ parent: UInt32) throws -> [[String: Any]]
    func streamPersonal(_ parent: UInt32, batch: ([[String: Any]]) throws -> Void) throws -> Int
    func personalStorageStatus(refresh: Bool) throws -> [[String: Any]]
}

protocol PersonalLargeUploadProvider {
    var verifiedLargeBytes: UInt64? { get }
    func uploadPersonal(_ native: NativeWrites, name: String, location: WriteLocation,
                        size: UInt64, approved: Bool, checkClient: () throws -> Void,
                        onAllocated: (UInt32) throws -> Void, read: (Int) throws -> Data) throws -> UInt32
}

protocol OrdinaryReadWindowProvider {
    var personalReadBatchWindows: Int { get }
    func ordinaryReadWindow(_ handle: UInt32, offset: UInt64, count: Int, identity: PersonalObjectIdentity?) throws -> Data
}

enum OrdinaryReadWindow {
    static let size = 512 * 1024
    static let personalBatchWindows = 4
}

enum BoundedTransferInput {
    static func read(_ descriptor: Int32, maximum: Int, exact: Bool = false) throws -> Data {
        guard maximum > 0, maximum <= NativeWrites.chunk else { throw WriteFailure.invalidInput }
        var bytes = Data(count: maximum)
        var count = 0
        // A pipe can split a single upload frame across many reads. Fill the
        // final packet directly, without consuming the next frame or command.
        try bytes.withUnsafeMutableBytes { (buffer: UnsafeMutableRawBufferPointer) in
            while count < maximum {
                let n = Darwin.read(descriptor, buffer.baseAddress!.advanced(by: count), maximum - count)
                if n < 0 && errno == EINTR { continue }
                guard n >= 0, n > 0 || !exact else { throw WriteFailure.incomplete }
                count += n
                if !exact { break }
            }
        }
        if count < maximum { bytes.count = count }
        return bytes
    }
}

// The worker owns at most one outstanding pipe request. Issue it before
// writing the previous packet to USB, so Finder and USB need not alternate
// waits. Never speculate about the last packet or read beyond the object.
struct PersonalUploadInput {
    private var remaining: UInt64
    private var pending = false
    private let prefetch: Bool
    let request: (Int) throws -> Void
    let receive: (Int) throws -> Data

    init(size: UInt64, prefetch: Bool = true, request: @escaping (Int) throws -> Void,
         receive: @escaping (Int) throws -> Data) {
        remaining = size
        self.prefetch = prefetch
        self.request = request
        self.receive = receive
    }

    mutating func next(_ limit: Int) throws -> Data {
        guard limit > 0, limit <= NativeWrites.chunk, UInt64(limit) <= remaining else {
            throw WriteFailure.invalidInput
        }
        if pending {
            guard limit == NativeWrites.chunk else { throw WriteFailure.invalidInput }
            pending = false
        } else {
            try request(limit)
        }
        let bytes = try receive(limit)
        guard !bytes.isEmpty, bytes.count <= limit else { throw WriteFailure.incomplete }
        remaining -= UInt64(bytes.count)
        // Only a full source response fills the current packet. A short
        // response needs the actual next capacity from UploadDataPhase.
        if prefetch && bytes.count == limit && remaining > UInt64(NativeWrites.chunk) {
            try request(NativeWrites.chunk)
            pending = true
        }
        return bytes
    }

    mutating func drain() throws {
        // A failed USB write can race one pipe reply. Consume just that
        // frame before the worker emits its error or accepts another line.
        if pending {
            pending = false
            _ = try receive(NativeWrites.chunk)
        }
    }
}

enum CandidateWriteWorker {
    enum Termination: Error { case readSessionLost }


    static func run(_ session: CandidateWorkerSession, output: FileHandle = .standardOutput,
                    host: GuardedHardwareHost? = nil, ordinary: OrdinaryFinderBoundary? = nil, personal: Bool = false, guardedInput: GuardedPipe? = nil,
                    guardedOutput: GuardedPipe? = nil,
                    linkRate: UInt64? = nil, disposableMTPUpload: Bool = false, endLostReadSession: Bool = false,
                    mutationSettled: (() throws -> Void)? = nil) throws {
        guard host == nil || ordinary == nil,
              (guardedInput == nil) == (guardedOutput == nil),
              host == nil || guardedInput != nil else {
            throw GuardedHostFailure.scope
        }
        let listing = personal ? session as? PersonalListingProvider : nil
        guard !personal || (listing != nil && host == nil && ordinary == nil) else { throw GuardedHostFailure.scope }
        let transport = FramedWriteTransport(session: session)
        let native = NativeWrites(transport: transport)
        let log = Logger(subsystem: "org.macdroidbridge.personal", category: "transfer")
        var logged = 0
        let connectedGeneration = session.generation
        var quarantined = false
        var reconnectRequired = false
        var disposableAttempted = false
        func respond(to line: Data) throws {
            let request = try JSONDecoder().decode(Request.self, from: line)
            try host?.begin(request.method, parent: request.parent, handle: request.handle,
                            destination: request.destination, name: request.name, size: request.size,
                            offset: request.offset, count: request.count, replacing: request.expected)
            try ordinary?.begin(request.method, parent: request.parent, handle: request.handle,
                                destination: request.destination, name: request.name, size: request.size,
                                offset: request.offset, count: request.count, replacing: request.expected)
            var readback: Data?
            var snapshot: [[String: Any]]?
            var result: [String: Any] = [:]
            var status = 200
            if personal && request.method == "put" { transport.resetUploadResponses() }
            do {
                switch request.method {
                case "hello", "stats":
                    result = session.capabilities()
                    result["rootHandle"] = session.rootHandle
                    result["storage"] = session.storageID
                    if (ordinary != nil || personal), let usb = session as? OrdinaryReadWindowProvider {
                        result["ordinaryReadWindow"] = OrdinaryReadWindow.size
                        if personal && usb.personalReadBatchWindows > 1 {
                            result["readBatchWindows"] = usb.personalReadBatchWindows
                        }
                    }
                    if let listing {
                        result["personalStorage"] = true
                        result["directoryStream"] = true
                        result["binaryRead"] = true
                        if let linkRate { result["usbBitsPerSecond"] = linkRate }
                        result["deviceName"] = listing.personalDeviceName
                        result["writable"] = listing.personalWritable
                        result["volumes"] = try listing.personalStorageStatus(refresh: false)
                    }
                case "storage":
                    guard !quarantined, let listing else { throw WriteFailure.unavailable }
                    result["volumes"] = try listing.personalStorageStatus(refresh: true)
                case "list":
                    guard !quarantined, let listing, let parent = request.parent else { throw WriteFailure.invalidInput }
                    result["directory"] = parent
                    if request.stream == true {
                        var sequence = 0
                        result["streamCount"] = try listing.streamPersonal(parent) { rows in
                            try autoreleasepool {
                                try emit(["directory": parent, "sequence": sequence, "rows": rows,
                                          "generation": connectedGeneration.uuidString], output: output,
                                         guardedOutput: guardedOutput)
                            }
                            var ready = pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0)
                            guard poll(&ready, 1, 5_000) == 1,
                                  let ack = try nextLine(nil), ack == Data("continue".utf8) else {
                                throw WriteFailure.incomplete
                            }
                            sequence += 1
                        }
                    } else {
                        result["objects"] = try listing.listPersonal(parent)
                    }
                case "read":
                    guard !quarantined, let handle = request.handle, let offset = request.offset,
                          let count = request.count else { throw WriteFailure.unavailable }
                    if ordinary != nil || personal, let usb = session as? OrdinaryReadWindowProvider {
                        guard !personal || request.identity != nil else { throw WriteFailure.conflict }
                        readback = try usb.ordinaryReadWindow(handle, offset: offset, count: count,
                                                             identity: personal ? request.identity : nil)
                    } else {
                        readback = try session.bytes(handle, offset: offset, count: count)
                    }
                    if personal {
                        result["binaryCount"] = readback?.count
                    } else {
                        result["data"] = readback?.base64EncodedString()
                    }
                default:
                    guard !quarantined else { throw WriteFailure.unavailable }
                    if personal {
                        guard listing?.personalWritable == true else { throw WriteFailure.readOnly }
                        guard request.expected == nil else { throw WriteFailure.unsupported }
                    }
                    if disposableMTPUpload {
                        guard request.method == "put" else { throw WriteFailure.readOnly }
                        guard !disposableAttempted else { throw WriteFailure.conflict }
                        disposableAttempted = true
                    }
                    try mutate(request, session: session, native: native, transport: transport, output: output, host: host, ordinary: ordinary,
                               guardedInput: guardedInput, guardedOutput: guardedOutput, listing: listing,
                               disposableMTPUpload: disposableMTPUpload, result: &result)
                }
            } catch let error as WriteFailure {
                switch error {
                case .unavailable: status = 503
                case .unsupported: status = 501
                case .largeUploadApproval: status = 428
                case .readOnly: status = 403
                case .busy, .conflict: status = 409
                case .invalidInput, .incomplete: status = 400
                case .invalidResponse: status = 502
                case .directoryLimit:
                    status = 507
                    result["directoryLimit"] = true
                case .rejected(0xA809) where personal && request.method == "put":
                    status = 413
                case .rejected(let code): status = code == 0x200C ? 507 : 409
                case .recoveryRequired:
                    status = 503
                    quarantined = true
                    reconnectRequired = true
                }
            } catch {
                status = 502
                quarantined = true
            }
            if session.generation != connectedGeneration {
                quarantined = true
                reconnectRequired = true
            }
            if !personal && request.method != "read" && !quarantined {
                do {
                    snapshot = try session.snapshot()
                    result["objects"] = snapshot
                } catch {
                    quarantined = true
                    reconnectRequired = true
                    status = 503
                }
            }
            if personal, !quarantined, ["put", "mkdir", "move", "delete"].contains(request.method) {
                do { try mutationSettled?() }
                catch {
                    status = 503
                    quarantined = true
                    reconnectRequired = true
                }
            }
            if personal && (request.method == "put" || status != 200) && logged < 256 {
                logged += 1
                let method = ["put", "delete", "move", "mkdir", "list", "storage", "read"].contains(request.method)
                    ? request.method : "other"
                let info = method == "put" ? UInt(transport.uploadResponses[0x100C] ?? 0) : 0
                let data = method == "put" ? UInt(transport.uploadResponses[0x100D] ?? 0) : 0
                let size = request.size ?? 0
                log.notice("stage=worker op=\(method, privacy: .public) status=\(status, privacy: .public) bytes=\(size, privacy: .public) sendInfo=\(info, format: .hex, privacy: .public) sendObject=\(data, format: .hex, privacy: .public) quarantined=\(quarantined, privacy: .public)")
            }
            if personal, request.method == "put",
               let qualified = (session as? PersonalLargeUploadProvider)?.verifiedLargeBytes {
                result["largeUploadQualifiedBytes"] = qualified
            }
            result["status"] = status
            result["generation"] = session.generation.uuidString
            result["revision"] = session.revision
            result["quarantined"] = quarantined
            result["reconnectRequired"] = reconnectRequired
            if quarantined { result["objects"] = [] }
            try host?.finish(status: status, objects: snapshot, data: readback)
            try ordinary?.finish(status: status, objects: snapshot)
            try emit(result, output: output, guardedOutput: guardedOutput)
            if personal, let readback { try output.write(contentsOf: readback) }
            // The bulk error can invalidate and release the USB interface
            // before an IOKit termination notification reaches the worker.
            if endLostReadSession, personal, status == 503,
               ["read", "list", "storage"].contains(request.method),
               session.generation != connectedGeneration {
                throw Termination.readSessionLost
            }
        }
        while let line = try nextLine(guardedInput) {
            try autoreleasepool { try respond(to: line) }
            if host?.mayClose == true { return }
        }
    }

    private static func mutate(_ request: Request, session: CandidateWorkerSession, native: NativeWrites,
                               transport: FramedWriteTransport, output: FileHandle, host: GuardedHardwareHost?, ordinary: OrdinaryFinderBoundary?, guardedInput: GuardedPipe?,
                               guardedOutput: GuardedPipe?, listing: PersonalListingProvider?, disposableMTPUpload: Bool,
                               result: inout [String: Any]) throws {
        func location(_ handle: UInt32?, _ identity: PersonalObjectIdentity?) throws -> WriteLocation {
            if let listing, let handle, handle != session.rootHandle {
                let folder = try session.object(handle)
                guard folder.format == 0x3001 else { throw WriteFailure.conflict }
                try listing.requireIdentity(identity, for: folder)
                return WriteLocation(storage: session.storageID, parent: handle)
            }
            return try request.location(handle, on: session)
        }
        let parent = try location(request.parent, request.parentIdentity)
        let expected = try request.expected.map { try session.object($0) }
        switch request.method {
        case "mkdir":
            guard let name = request.name, !reserved(name) else { throw WriteFailure.invalidInput }
            _ = try native.createFolder(name, in: parent)
        case "put":
            guard let name = request.name, !reserved(name), let size = request.size else { throw WriteFailure.invalidInput }
            if let host {
                var fixture = Data()
                // Authenticate the full sacrificial fixture before issuing any write.
                // The host limits it to one native chunk.
                fixture.reserveCapacity(host.plan.fixtureSize)
                while fixture.count < host.plan.fixtureSize {
                    try host.checkDeadline()
                    let remaining = host.plan.fixtureSize - fixture.count
                    fixture.append(try pull(remaining, output: output, guardedInput: guardedInput, guardedOutput: guardedOutput))
                }
                try host.verifyFixture(fixture)
                var sent = 0
                _ = try native.upload(name, to: parent, size: size, onAllocated: host.recordAllocation,
                                      cancelled: host.checkDeadline) { capacity in
                    let next = min(capacity, fixture.count - sent)
                    let bytes = fixture.subdata(in: sent..<(sent + next))
                    sent += next
                    return bytes
                }
            } else if let ordinary {
                let fixture = try ordinary.uploadFixture()
                var hashed: UInt64 = 0
                var digest = SHA256()
                _ = try native.upload(name, to: parent, size: size, cancelled: {}) { capacity in
                    let bytes = try pull(capacity, output: output, guardedInput: guardedInput,
                                         guardedOutput: guardedOutput)
                    hashed += UInt64(bytes.count)
                    digest.update(data: bytes)
                    if hashed == fixture.bytes {
                        guard digest.finalize().map({ String(format: "%02x", $0) }).joined() == fixture.sha256 else {
                            throw WriteFailure.conflict
                        }
                    }
                    return bytes
                }
            } else {
                if let listing {
                    // The MTP trial checks cancellation on this same pipe between
                    // packets. A prefetched payload would precede the check reply.
                    var input = PersonalUploadInput(size: size, prefetch: !disposableMTPUpload, request: {
                        try requestPull($0, output: output, guardedOutput: nil)
                    }, receive: { try receivePull($0, guardedInput: nil) })
                    let handle: UInt32
                    defer { transport.didSendUploadPayload = nil }
                    do {
                        if let qualified = session as? PersonalLargeUploadProvider {
                            handle = try qualified.uploadPersonal(native, name: name, location: parent, size: size,
                                approved: request.approveLargeUpload == true, checkClient: {
                                    try emit(["checkUpload": true], output: output, guardedOutput: nil)
                                    guard try read(1) == Data([1]) else { throw WriteFailure.incomplete }
                                }, onAllocated: { handle in
                                    #if MOUNTORA_MTP_UPLOAD_TRIAL
                                    try emit(["uploadAllocated": handle], output: output, guardedOutput: nil)
                                    // Report the first completed payload write. A control
                                    // message from Finder can stop the following input check.
                                    transport.didSendUploadPayload = { sent in
                                        transport.didSendUploadPayload = nil
                                        try emit(["uploadDataSent": sent, "handle": handle], output: output, guardedOutput: nil)
                                    }
                                    #endif
                                }) { try input.next($0) }
                        } else {
                            handle = try native.upload(name, to: parent, size: size, replacing: expected,
                                                       cancelled: {}) { try input.next($0) }
                        }
                    } catch {
                        // Losing the outstanding reply leaves control framing
                        // uncertain even if the USB failure was recoverable.
                        do { try input.drain() }
                        catch { throw WriteFailure.recoveryRequired(nil) }
                        throw error
                    }
                    result["uploaded"] = try listing.takeVerifiedPersonalUpload(handle)
                } else {
                    _ = try native.upload(name, to: parent, size: size, replacing: expected, cancelled: {}) {
                        try pull($0, output: output, guardedInput: nil, guardedOutput: nil)
                    }
                }
            }
        case "delete", "move":
            guard let handle = request.handle else { throw WriteFailure.invalidInput }
            let source = try session.object(handle)
            try listing?.requireIdentity(request.identity, for: source)
            guard source.location == parent else { throw WriteFailure.conflict }
            if request.method == "delete" {
                try native.delete(source)
                return
            }
            guard let name = request.name, !reserved(name) else { throw WriteFailure.invalidInput }
            let destination = try location(request.destination, request.destinationIdentity)
            if let expected {
                guard expected.location == destination else { throw WriteFailure.conflict }
                if expected == source {
                    if source.name != name { try native.rename(source, to: name) }
                } else {
                    guard expected.name == name else { throw WriteFailure.conflict }
                    try native.replaceByMove(source, expected: expected)
                }
            } else if destination == parent {
                try native.rename(source, to: name)
            } else {
                // Standard MTP cannot move and rename in one transaction.
                guard source.name == name else { throw WriteFailure.unsupported }
                try native.move(source, to: destination)
            }
        default: throw WriteFailure.invalidInput
        }
    }

    private static func reserved(_ name: String) -> Bool {
        name.lowercased().hasPrefix(".macdroidbridge-write-")
    }

    private static let fullPacketPull = Data("{\"pull\":\(NativeWrites.chunk)}\n".utf8)

    private static func pull(_ maximum: Int, output: FileHandle, guardedInput: GuardedPipe?,
                             guardedOutput: GuardedPipe?) throws -> Data {
        try requestPull(maximum, output: output, guardedOutput: guardedOutput)
        return try receivePull(maximum, guardedInput: guardedInput)
    }

    private static func requestPull(_ maximum: Int, output: FileHandle, guardedOutput: GuardedPipe?) throws {
        try autoreleasepool {
            if maximum == NativeWrites.chunk, guardedOutput == nil {
                try output.write(contentsOf: fullPacketPull)
            } else {
                try emit(["pull": maximum], output: output, guardedOutput: guardedOutput)
            }
        }
    }

    private static func receivePull(_ maximum: Int, guardedInput: GuardedPipe?) throws -> Data {
        try autoreleasepool {
            let prefix = try guardedInput?.read(4) ?? read(4)
            var length = MTPDataReader(data: prefix)
            let count = try length.readUInt32()
            guard count > 0, count <= maximum else { throw WriteFailure.incomplete }
            return try guardedInput?.read(Int(count)) ?? read(Int(count))
        }
    }

    private static func read(_ count: Int) throws -> Data {
        try BoundedTransferInput.read(STDIN_FILENO, maximum: count, exact: true)
    }

    private static func nextLine(_ guardedInput: GuardedPipe?) throws -> Data? {
        if let guardedInput { return try guardedInput.line() }

        var buffer = Data()
        while buffer.count < 4096 {
            let bytes = try BoundedTransferInput.read(STDIN_FILENO, maximum: 1)
            guard let byte = bytes.first else {
                if buffer.isEmpty { return nil }
                break
            }
            if byte == 10 { return buffer }
            buffer.append(UInt8(byte))
        }
        throw WriteFailure.invalidInput
    }

    private static func emit(_ value: [String: Any], output: FileHandle,
                             guardedOutput: GuardedPipe?) throws {
        var data = try JSONSerialization.data(withJSONObject: value)
        data.append(10)
        if let guardedOutput { try guardedOutput.write(data) }
        else { try output.write(contentsOf: data) }
    }
}
