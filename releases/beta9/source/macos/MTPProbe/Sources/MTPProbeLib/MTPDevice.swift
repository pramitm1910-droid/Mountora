import Foundation
import IOKit
#if canImport(IOUSBHost)
import IOUSBHost
#endif

public enum MTPDeviceError: Error, CustomStringConvertible, Equatable {
    case protocolRejected(UInt16)
    case transportTimedOut
    case failedToCreateInterface
    case pipesNotFound
    case sendCommandFailed(String)
    case receiveDataFailed(String)
    case deviceDisconnected(String)
    case transferAborted(String)
    case mtpTransferFailed(
        operationCode: UInt16,
        containerType: UInt16,
        transactionID: UInt32,
        responseCode: UInt16,
        declaredLength: UInt32,
        actualBytes: Int,
        headerHex: String
    )

    public var description: String {
        switch self {
        case .protocolRejected(let code): return "MTP protocol rejection: \(code)"
        case .transportTimedOut: return "USB transfer timeout"
        case .failedToCreateInterface:
            return "Failed to create IOUSBHostInterface"
        case .pipesNotFound:
            return "Bulk IN/OUT pipes not found"
        case .sendCommandFailed(let message):
            return message
        case .receiveDataFailed(let message):
            return message
        case .deviceDisconnected(let message):
            return "MTP device disconnected: \(message)"
        case .transferAborted(let message):
            return "MTP transfer aborted: \(message)"
        case .mtpTransferFailed(let operationCode, let containerType, let transactionID, let responseCode, let declaredLength, let actualBytes, let headerHex):
            return """
            MTP transfer failed
            1. MTP Operation Code: 0x\(String(operationCode, radix: 16, uppercase: true))
            2. Container Type: 0x\(String(containerType, radix: 16, uppercase: true))
            3. Transaction ID: \(transactionID)
            4. MTP Response Code: 0x\(String(responseCode, radix: 16, uppercase: true))
            5. Declared Container Length: \(declaredLength) vs Actual Bytes Received: \(actualBytes)
            6. Raw Packet Header: \(headerHex)
            """
        }
    }
}

public class MTPDevice {
    private let transport: MTPTransport
    private let logsDiagnostics: Bool
    private var advertisedOperations: Set<UInt16>?
    public var supportsPartial64: Bool { advertisedOperations?.contains(MTPOperationCode.getPartialObject64.rawValue) == true }
    public var supportsPartial32: Bool { advertisedOperations?.contains(MTPOperationCode.getPartialObject.rawValue) == true }
    public var peakReceiveBufferBytes: Int { receiveDecoder.peakBufferedByteCount }
    private let receiveDecoder = MTPReceiveDecoder(maximumReadSize: MTPBulkMaxPacketSize)
    private let coordinator = MTPSessionCoordinator()
    private let shutdownLock = NSLock()
    private var isShutdown = false

    /// The session ID established by openSession(), or nil if no session is open.
    public var sessionID: UInt32? { coordinator.sessionID }

    /// The current lifecycle state of the MTP session.
    public var sessionState: MTPSessionState { coordinator.sessionState }

    /// Whether the device has been disconnected or shut down.
    public var isDisconnected: Bool {
        shutdownLock.lock()
        defer { shutdownLock.unlock() }
        return isShutdown || coordinator.isFailed
    }

#if canImport(IOUSBHost)
    /// Whether the owned IOUSBHost user client has finished its destroy call.
    public var usbResourceCleanupCompleted: Bool? {
        (transport as? IOUSBHostMTPTransport)?.resourceCleanupCompleted
    }
#endif

    /// Initialize with an injected MTPTransport (useful for unit tests and mocks).
    public init(transport: MTPTransport, logsDiagnostics: Bool = true) {
        self.transport = transport
        self.logsDiagnostics = logsDiagnostics
    }

#if canImport(IOUSBHost)
    /// Probe precisely the same initializer inputs as the production transport,
    /// then release the interface without discovering pipes or sending MTP data.
    public static func acquireInterfaceOnly(service: io_service_t) throws {
        let lease = try FinderUSBLease.retain()
        defer { withExtendedLifetime(lease) {} }
        let termination = MTPUSBTerminationBridge()
        try USBInterfaceAcquisitionDiagnostics.acquireInterfaceOnly(
            createInterface: {
                try IOUSBHostInterface(__ioService: service, options: [], queue: nil,
                                       interestHandler: termination.interestHandler)
            }, destroyInterface: { $0.destroy() })
        if termination.isTerminated {
            throw USBInterfaceAcquisitionFailure(.terminationDuringAcquisition, nativeCode: nil,
                classification: .disconnected, userClientCreated: true,
                endpointSetupReached: false, resourceCleanup: .complete)
        }
    }

    /// Initialize with an active IOKit USB interface service.
    public convenience init(service: io_service_t, onDisconnect: (() -> Void)? = nil) throws {
        let termination = MTPUSBTerminationBridge()
        let usbTransport = try IOUSBHostMTPTransport(service: service, interestHandler: termination.interestHandler)
        self.init(transport: usbTransport)
        termination.bind(stopAdmission: {}, invalidate: { [weak self] in
            self?.disconnect(reason: "USB interface terminated")
            onDisconnect?()
        })
        if termination.isTerminated {
            shutdown()
            throw USBInterfaceAcquisitionFailure(.terminationDuringAcquisition, nativeCode: nil,
                classification: .disconnected, userClientCreated: true,
                endpointSetupReached: true,
                resourceCleanup: usbResourceCleanupCompleted == true ? .complete : .pending)
        }
    }
#endif

    deinit {
        disconnect(reason: "MTPDevice deallocated")
    }

    /// Idempotently disconnect and shut down the device, aborting in-flight I/O,
    /// waking queued operations with deviceDisconnected, and releasing USB handles.
    public func shutdown() {
        disconnect(reason: "Explicit device shutdown requested")
    }

    /// Explicitly mark the device as disconnected.
    public func disconnect(reason: String = "Device disconnected") {
        shutdownLock.lock()
        if isShutdown {
            shutdownLock.unlock()
            return
        }
        isShutdown = true
        shutdownLock.unlock()

        transport.abort()
        coordinator.disconnect(reason: reason)
        transport.close()
    }
    
    public func openSession(timeout: TimeInterval? = nil) throws {
        try coordinator.openSession(timeout: timeout) { openTxID in
            let sessionID: UInt32 = 1
            let command = MTPCommandContainer(
                code: .openSession,
                transactionID: openTxID,
                parameters: [sessionID]
            )
            if logsDiagnostics { print("OpenSession command hex: \(hexDump(command.serialise()))") }
            try writeUSBData(command.serialise())
            let response = try readResponse(logLabel: "OpenSession")
            try validate(response: response, transactionID: openTxID)
            if response.isOK {
                if logsDiagnostics { print("MTP Session Opened Successfully!") }
                return sessionID
            }
            if response.responseCode == MTPResponseCode.sessionAlreadyOpen.rawValue {
                guard response.parameters.count == 1,
                      let existingSessionID = response.parameters.first,
                      existingSessionID != 0 else {
                    throw MTPDeviceError.receiveDataFailed(
                        "SessionAlreadyOpen response must contain one non-zero session ID parameter"
                    )
                }
                throw MTPDeviceError.protocolRejected(response.responseCode)
            }
            throw MTPDeviceError.protocolRejected(response.responseCode)
        }
    }
    
    public func closeSession(timeout: TimeInterval? = nil) throws {
        try coordinator.closeSession(timeout: timeout) { scope in
            let transactionID = try scope.allocateTransactionID()
            let container = MTPCommandContainer(code: .closeSession, transactionID: transactionID)
            try writeUSBData(container.serialise())
            let response = try readResponse(logLabel: "CloseSession")
            try validate(response: response, transactionID: transactionID)
            guard response.isOK else {
                throw MTPDeviceError.sendCommandFailed("CloseSession failed: 0x\(String(response.responseCode, radix: 16))")
            }
            try scope.completeTransaction(transactionID)
            if logsDiagnostics { print("MTP Session Closed Successfully!") }
        }
    }

    public func getDeviceInfo(timeout: TimeInterval? = nil) throws -> MTPDeviceInfo {
        try coordinator.perform(timeout: timeout) { scope in
            let data = try executeCommand(.getDeviceInfo, scope: scope)
            let info = try MTPDeviceInfo.parse(from: data.payload)
            advertisedOperations = Set(info.operationsSupported)
            return info
        }
    }

    public func contentCapabilities() throws -> (partial64: Bool, partial32: Bool) {
        if advertisedOperations == nil { _ = try getDeviceInfo() }
        return (supportsPartial64, supportsPartial32)
    }

    /// Read the optional MTP DeviceFriendlyName property (0xD402) only when
    /// both the operation and property were advertised by GetDeviceInfo.
    /// The value is user metadata and must not be included in diagnostics.
    public func getDeviceFriendlyName(deviceInfo: MTPDeviceInfo,
                                      timeout: TimeInterval? = nil) throws -> String? {
        guard deviceInfo.supportsDeviceFriendlyName else { return nil }
        return try coordinator.perform(timeout: timeout) { scope in
            let data = try executeCommand(.getDevicePropValue,
                                          parameters: [UInt32(MTPDevicePropertyCode.deviceFriendlyName.rawValue)],
                                          scope: scope)
            var reader = MTPDataReader(data: data.payload)
            let value = try reader.readMTPString(strict: true)
            guard reader.bytesRemaining == 0 else { throw MTPParseError.malformed("Trailing device property data") }
            return value.isEmpty ? nil : value
        }
    }
    
    public func getStorageIDs(timeout: TimeInterval? = nil,
                              onDiagnostic: ((MTPStorageIDsDiagnostic) -> Void)? = nil) throws -> [UInt32] {
        try coordinator.perform(timeout: timeout) { scope in
            let txID = try scope.allocateTransactionID()
            let command = MTPCommandContainer(code: .getStorageIDs, transactionID: txID).serialise()
            let recorder = onDiagnostic.map { _ in MTPStorageIDsDiagnosticRecorder(command: command) }
            defer {
                if let recorder { onDiagnostic?(recorder.snapshot) }
            }
            print("MTP command opcode: 0x\(String(MTPOperationCode.getStorageIDs.rawValue, radix: 16)), transaction ID: \(txID)")
            try writeUSBData(command)
            let data = try readData(operationCode: MTPOperationCode.getStorageIDs.rawValue,
                                    transactionID: txID, diagnostic: recorder)
            try scope.completeTransaction(txID)
            var reader = MTPDataReader(data: data.payload)
            let ids = try reader.readUInt32Array()
            recorder?.decodedStorageCount = UInt32(ids.count)
            print("GetStorageIDs parsed storage IDs: \(ids.isEmpty ? "(empty)" : ids.map { "0x\(String($0, radix: 16, uppercase: true))" }.joined(separator: ", "))")
            return ids
        }
    }

    public func getStorageInfo(storageID: UInt32, timeout: TimeInterval? = nil) throws -> MTPStorageInfo {
        try coordinator.perform(timeout: timeout) { scope in
            let data = try executeCommand(.getStorageInfo, parameters: [storageID], scope: scope)
            return try MTPStorageInfo.parse(storageID: storageID, from: data.payload)
        }
    }
    
    /// Explicit investigation only: accepts a caller-supplied historical ID and records response-only errors.
    public func diagnoseStorageInfo(storageID: UInt32, timeout: TimeInterval? = nil) throws -> MTPStorageInfo {
        try coordinator.perform(timeout: timeout) { scope in
            print("GetStorageInfo diagnostic storage ID: 0x\(String(storageID, radix: 16))")
            let data = try executeCommand(.getStorageInfo, parameters: [storageID], scope: scope)
            return try MTPStorageInfo.parse(storageID: storageID, from: data.payload)
        }
    }

    public func getObjectHandles(storageID: UInt32, format: UInt16 = 0, parent: UInt32 = 0xFFFFFFFF, timeout: TimeInterval? = nil) throws -> [UInt32] {
        try coordinator.perform(timeout: timeout) { scope in
            let data = try executeCommand(.getObjectHandles, parameters: [storageID, UInt32(format), parent], scope: scope)
            var reader = MTPDataReader(data: data.payload)
            return try reader.readUInt32Array()
        }
    }
    
    /// Root-only diagnostic: cap includes the data-container header, enforced before spooling.
    public func getRootObjectHandles(storageID: UInt32) throws -> [UInt32] {
        let payload = try rootMetadataCommand(.getObjectHandles, parameters: [storageID, 0, 0xFFFFFFFF])
        var reader = MTPDataReader(data: payload)
        let handles = try reader.readUInt32Array()
        guard reader.bytesRemaining == 0, Set(handles).count == handles.count,
              handles.allSatisfy({ $0 != 0 && $0 != 0xFFFFFFFF }) else {
            throw MTPParseError.malformed("Malformed root handle list")
        }
        return handles
    }

    public func getRootObjectInfo(objectHandle: UInt32) throws -> MTPObjectInfo {
        let payload = try rootMetadataCommand(.getObjectInfo, parameters: [objectHandle])
        return try MTPObjectInfo.parse(objectHandle: objectHandle, from: payload)
    }

    public func getBrowserStorageIDs() throws -> [UInt32] {
        try boundedHandles(rootMetadataCommand(.getStorageIDs, parameters: []), maximum: 16)
    }
    public func getBrowserStorageInfo(_ id: UInt32) throws -> MTPStorageInfo {
        try MTPStorageInfo.parse(storageID: id, from: rootMetadataCommand(.getStorageInfo, parameters: [id]))
    }
    public func getBrowserHandles(storage: UInt32, parent: UInt32?) throws -> [UInt32] {
        if let parent, parent == 0 || parent == 0xFFFFFFFF { throw MTPParseError.malformed("Invalid directory handle") }
        return try boundedHandles(rootMetadataCommand(.getObjectHandles, parameters: [storage, 0, parent ?? 0xFFFFFFFF]), maximum: 4096)
    }
    public func getBrowserInfo(_ handle: UInt32) throws -> MTPObjectInfo {
        var info = try MTPObjectInfo.parse(objectHandle: handle, from: rootMetadataCommand(.getObjectInfo, parameters: [handle]), strict: true)
        if !info.isDirectory && info.objectCompressedSize == UInt32.max {
            info.objectSize64 = try getObjectSize64(handle: handle)
        }
        return info
    }

    /// Metadata only. An unsupported ObjectSize stays unknown, never zero.
    public func getObjectSize64(handle: UInt32) throws -> UInt64? {
        if advertisedOperations == nil { _ = try getDeviceInfo() }
        guard advertisedOperations?.contains(MTPOperationCode.getObjectPropValue.rawValue) == true else { return nil }
        return try coordinator.perform { scope in
            let tx = try scope.allocateTransactionID()
            try writeUSBData(MTPCommandContainer(code: .getObjectPropValue, transactionID: tx,
                                                parameters: [handle, 0xDC04]).serialise())
            let value = try receiveContainer(operationCode: MTPOperationCode.getObjectPropValue.rawValue,
                                             transactionID: tx, maximumContainerLength: 32)
            if value.header.containerType == MTPContainerType.response.rawValue {
                let response = try value.responseContainer()
                try validate(response: response, transactionID: tx)
                try scope.completeTransaction(tx)
                guard !response.isOK else { throw MTPParseError.malformed("ObjectSize missing data") }
                return nil
            }
            let response = try readResponse(transactionID: tx)
            try validate(response: response, transactionID: tx)
            try scope.completeTransaction(tx)
            guard response.isOK else { return nil }
            return try MTPLargeObject.parseObjectSize(value.payload)
        }
    }

    /// Advertised 32/64-bit partial operation. Bounded count, exact framing,
    /// exact response byte-count parameter, synchronous sink/backpressure.
    public func getPartialObject(handle: UInt32, offset: UInt64, count: UInt32,
                                 onChunk: (Data) throws -> Void) throws -> UInt64 {
        let extended = supportsPartial64
        guard extended || (supportsPartial32 && offset <= UInt64(UInt32.max)) else {
            throw MTPDeviceError.protocolRejected(MTPResponseCode.operationNotSupported.rawValue)
        }
        let parameters = try MTPLargeObject.partialParameters(handle: handle, offset: offset, count: count, extended: extended)
        let operation: MTPOperationCode = extended ? .getPartialObject64 : .getPartialObject
        return try coordinator.perform { scope in
            let tx = try scope.allocateTransactionID()
            try writeUSBData(MTPCommandContainer(code: operation, transactionID: tx, parameters: parameters).serialise())
            var received: UInt64 = 0
            var dataPhase = false
            var responsePayload = Data()
            let header = try receiveDecoder.receive(read: { try self.readBulkInTransfer() }, expectedDataLength: UInt64(count),
                onHeader: { h in
                    guard h.transactionID == tx,
                          h.containerType == MTPContainerType.response.rawValue ||
                          (h.containerType == MTPContainerType.data.rawValue && h.code == operation.rawValue) else {
                        throw MTPParseError.malformed("Partial data identity")
                    }
                    dataPhase = h.containerType == MTPContainerType.data.rawValue
                }, onPayload: { chunk in
                    if dataPhase {
                        guard UInt64(chunk.count) <= UInt64(count)-received else { throw MTPParseError.malformed("Partial count") }
                        received += UInt64(chunk.count)
                        try onChunk(chunk)
                    } else { responsePayload.append(chunk) }
                })
            if !dataPhase {
                let response = try MTPReceivedContainer(header: header, payload: responsePayload).responseContainer()
                try validate(response: response, transactionID: tx)
                try scope.completeTransaction(tx)
                guard !response.isOK else { throw MTPParseError.malformed("Partial response missing data") }
                throw MTPDeviceError.protocolRejected(response.responseCode)
            }
            guard header.containerLength == count + 12 else { throw MTPParseError.malformed("Partial container length") }
            let response = try readResponse(transactionID: tx)
            try validate(response: response, transactionID: tx)
            try scope.completeTransaction(tx)
            guard response.isOK else { throw MTPDeviceError.protocolRejected(response.responseCode) }
            guard received == UInt64(count), response.parameters == [count] else {
                throw MTPParseError.malformed("Partial response count")
            }
            return received
        }
    }
    private func boundedHandles(_ data: Data, maximum: Int) throws -> [UInt32] {
        var reader = MTPDataReader(data: data)
        let count = try reader.readUInt32()
        guard count <= maximum, reader.bytesRemaining == Int(count) * 4 else {
            throw MTPParseError.malformed("Handle limit or malformed count")
        }
        var values: [UInt32] = []
        for _ in 0..<count { values.append(try reader.readUInt32()) }
        guard Set(values).count == values.count, values.allSatisfy({ $0 != 0 && $0 != 0xFFFFFFFF }) else {
            throw MTPParseError.malformed("Invalid or duplicate handle")
        }
        return values
    }

    private func rootMetadataCommand(_ code: MTPOperationCode, parameters: [UInt32],
                                     maximumContainerLength: UInt32 = 1_048_576,
                                     diagnosticCap: Bool = false) throws -> Data {
        try coordinator.perform { scope in
            let tx = try scope.allocateTransactionID()
            let command = MTPCommandContainer(code: code, transactionID: tx, parameters: parameters)
            if logsDiagnostics { print("MTP root metadata command: " + hexDump(command.serialise())) }
            try writeUSBData(command.serialise())
            let data = try readData(operationCode: code.rawValue, transactionID: tx,
                                    maximumContainerLength: maximumContainerLength, diagnosticCap: diagnosticCap)
            try scope.completeTransaction(tx)
            if logsDiagnostics {
                print(String(format: "Root metadata response: opcode 0x%04X, transaction %u, 0x2001 OK", code.rawValue, tx))
            }
            return data.payload
        }
    }

    public func getObjectInfo(objectHandle: UInt32, timeout: TimeInterval? = nil) throws -> MTPObjectInfo {
        try coordinator.perform(timeout: timeout) { scope in
            let data = try executeCommand(.getObjectInfo, parameters: [objectHandle], scope: scope)
            return try MTPObjectInfo.parse(objectHandle: objectHandle, from: data.payload)
        }
    }

    private func requireAdvertisedGetObject() throws {
        if let operations = advertisedOperations, !operations.contains(MTPOperationCode.getObject.rawValue) {
            throw MTPDeviceError.protocolRejected(MTPResponseCode.operationNotSupported.rawValue)
        }
    }

    /// Stream the GetObject data phase into temporary storage, then require OK.
    /// The existing Data API returns a read-only file mapping, not a heap copy.
    public func getObject(handle: UInt32, timeout: TimeInterval? = nil) throws -> Data {
        try requireAdvertisedGetObject()
        return try coordinator.perform(timeout: timeout) { scope in
            let txID = try scope.allocateTransactionID()
            let command = MTPCommandContainer(code: .getObject, transactionID: txID, parameters: [handle])
            try writeUSBData(command.serialise())
            let data = try readData(operationCode: MTPOperationCode.getObject.rawValue, transactionID: txID)
            try scope.completeTransaction(txID)
            return data.payload
        }
    }

    /// Receive a complete GetObject directly into a private file, validating
    /// both MTP containers before returning success. No whole-file Data value
    /// is created on this path.
    public func getObject(handle: UInt32, to destination: URL, timeout: TimeInterval? = nil,
                          expectedSize: UInt64? = nil, onProgress: (UInt64) -> Void = { _ in }) throws {
        try requireAdvertisedGetObject()
        if let expectedSize {
            guard expectedSize <= UInt64(Int64.max) else { throw MTPDeviceError.protocolRejected(0x2006) }
            let capacity = try destination.deletingLastPathComponent().resourceValues(forKeys: [.volumeAvailableCapacityKey])
            guard let available = capacity.volumeAvailableCapacity, available >= 0 else {
                throw MTPDeviceError.receiveDataFailed("Staging capacity unavailable")
            }
            guard UInt64(available) >= expectedSize + 64 * 1024 * 1024 else {
                throw CocoaError(.fileWriteOutOfSpace)
            }
        }
        try coordinator.perform(timeout: timeout) { scope in
            let txID = try scope.allocateTransactionID()
            let command = MTPCommandContainer(code: .getObject, transactionID: txID, parameters: [handle])
            do {
                try writeUSBData(command.serialise())
                let header = try receiveDecoder.receiveToFile(read: { try self.readBulkInTransfer() },
                    destination: destination, expectedDataLength: expectedSize, onHeader: { header in
                        guard header.transactionID == txID,
                              header.containerType == MTPContainerType.response.rawValue ||
                              header.code == MTPOperationCode.getObject.rawValue else {
                            throw MTPDeviceError.receiveDataFailed("GetObject data identity mismatch")
                        }
                    }, onProgress: onProgress)
                if header.containerType == MTPContainerType.response.rawValue {
                    let responseData = try Data(contentsOf: destination)
                    var writer = MTPDataWriter()
                    writer.writeUInt32(header.containerLength); writer.writeUInt16(header.containerType)
                    writer.writeUInt16(header.code); writer.writeUInt32(header.transactionID)
                    var bytes = writer.bytes; bytes.append(responseData)
                    let response = try MTPResponseContainer.parse(from: bytes).get()
                    try validate(response: response, transactionID: txID)
                    throw MTPDeviceError.mtpTransferFailed(operationCode: MTPOperationCode.getObject.rawValue,
                        containerType: header.containerType, transactionID: txID,
                        responseCode: response.responseCode, declaredLength: header.containerLength,
                        actualBytes: Int(header.containerLength), headerHex: header.headerHex)
                }
                guard header.containerType == MTPContainerType.data.rawValue else {
                    throw MTPParseError.invalidContainerType(header.containerType)
                }
                let response = try readResponse(transactionID: txID)
                try validate(response: response, transactionID: txID)
                guard response.isOK else {
                    throw MTPDeviceError.mtpTransferFailed(operationCode: MTPOperationCode.getObject.rawValue,
                        containerType: MTPContainerType.response.rawValue, transactionID: txID,
                        responseCode: response.responseCode, declaredLength: 12, actualBytes: 12,
                        headerHex: "response_code=0x\(String(response.responseCode, radix: 16, uppercase: true))")
                }
                try scope.completeTransaction(txID)
            } catch {
                try? FileManager.default.removeItem(at: destination)
                if receiveDecoder.isFailed { coordinator.fail(reason: "MTP receive framing failed") }
                throw error
            }
        }
    }

    /// Stream GetObject payload chunks to a synchronous consumer. A blocked
    /// consumer stops the next USB read, bounding memory and propagating
    /// backpressure through the receive path.
    public func getObject(handle: UInt32, timeout: TimeInterval? = nil,
                          expectedSize: UInt64? = nil, onChunk: (Data) throws -> Void) throws -> UInt64 {
        try requireAdvertisedGetObject()
        return try coordinator.perform(timeout: timeout) { scope in
            let txID = try scope.allocateTransactionID()
            let command = MTPCommandContainer(code: .getObject, transactionID: txID, parameters: [handle])
            var dataPhase = false
            var responsePayload = Data()
            var received: UInt64 = 0
            do {
                try writeUSBData(command.serialise())
                let header = try receiveDecoder.receive(read: { try self.readBulkInTransfer() },
                    expectedDataLength: expectedSize, onHeader: { header in
                        guard header.transactionID == txID,
                              header.containerType == MTPContainerType.response.rawValue ||
                              (header.containerType == MTPContainerType.data.rawValue &&
                               header.code == MTPOperationCode.getObject.rawValue) else {
                            throw MTPDeviceError.receiveDataFailed("GetObject stream identity mismatch")
                        }
                        dataPhase = header.containerType == MTPContainerType.data.rawValue
                    }, onPayload: { chunk in
                        if dataPhase {
                            received += UInt64(chunk.count)
                            try onChunk(chunk)
                        } else {
                            responsePayload.append(chunk) // MTP response parameters are capped at 20 bytes.
                        }
                    })
                if header.containerType == MTPContainerType.response.rawValue {
                    var writer = MTPDataWriter()
                    writer.writeUInt32(header.containerLength); writer.writeUInt16(header.containerType)
                    writer.writeUInt16(header.code); writer.writeUInt32(header.transactionID)
                    var bytes = writer.bytes; bytes.append(responsePayload)
                    let response = try MTPResponseContainer.parse(from: bytes).get()
                    try validate(response: response, transactionID: txID)
                    throw MTPDeviceError.mtpTransferFailed(operationCode: MTPOperationCode.getObject.rawValue,
                        containerType: header.containerType, transactionID: txID,
                        responseCode: response.responseCode, declaredLength: header.containerLength,
                        actualBytes: Int(header.containerLength), headerHex: header.headerHex)
                }
                let response = try readResponse(transactionID: txID)
                try validate(response: response, transactionID: txID)
                guard response.isOK else {
                    throw MTPDeviceError.mtpTransferFailed(operationCode: MTPOperationCode.getObject.rawValue,
                        containerType: MTPContainerType.response.rawValue, transactionID: txID,
                        responseCode: response.responseCode, declaredLength: 12, actualBytes: 12,
                        headerHex: "response_code=0x\(String(response.responseCode, radix: 16, uppercase: true))")
                }
                try scope.completeTransaction(txID)
                return received
            } catch {
                if receiveDecoder.isFailed { coordinator.fail(reason: "MTP receive framing failed") }
                throw error
            }
        }
    }

    #if !MACDROID_READ_ONLY_RELEASE
    /// Send a file's metadata to Android, receive the assigned object handle, then upload raw bytes and verify the resulting metadata.
    public func uploadFile(
        at fileURL: URL,
        storageID: UInt32,
        parentHandle: UInt32 = 0xFFFFFFFF,
        filename: String? = nil,
        format: UInt16 = 0x3000,
        timeout: TimeInterval? = nil
    ) throws -> MTPObjectInfo {
        guard transport.isOfflineFixture else {
            throw MTPDeviceError.sendCommandFailed("Unqualified native MTP publication")
        }
        let fileData = try Data(contentsOf: fileURL)
        let targetName = filename ?? fileURL.lastPathComponent

        return try coordinator.perform(timeout: timeout) { scope in
            let objectHandle = try sendObjectInfoInternal(
                storageID: storageID,
                parentHandle: parentHandle,
                filename: targetName,
                fileSize: UInt64(fileData.count),
                format: format,
                scope: scope
            )

            print("SendObjectInfo: OK")
            print("Object Handle: 0x\(String(objectHandle, radix: 16, uppercase: true))")

            _ = try sendObjectInternal(fileData: fileData, objectHandle: objectHandle, scope: scope)
            print("SendObject: OK")

            let data = try executeCommand(.getObjectInfo, parameters: [objectHandle], scope: scope)
            let objectInfo = try MTPObjectInfo.parse(objectHandle: objectHandle, from: data.payload)
            print("GetObjectInfo: OK")
            guard UInt64(objectInfo.objectCompressedSize) == UInt64(fileData.count) else {
                throw MTPDeviceError.receiveDataFailed("Uploaded object size mismatch: expected \(fileData.count), got \(objectInfo.objectCompressedSize)")
            }
            print("Upload metadata size verified; content verification requires download and SHA-256 comparison")
            return objectInfo
        }
    }

    /// Announce a file's metadata to Android and request a new object handle.
    public func sendObjectInfo(
        storageID: UInt32,
        parentHandle: UInt32,
        filename: String,
        fileSize: UInt64,
        format: UInt16 = 0x3000,
        protectionStatus: UInt16 = 0,
        timeout: TimeInterval? = nil
    ) throws -> UInt32 {
        guard transport.isOfflineFixture else {
            throw MTPDeviceError.sendCommandFailed("Unqualified native MTP publication")
        }
        // The Samsung accepts a read-only request but creates a writable file.
        // Never let a successful allocation imply protection was established.
        guard protectionStatus == 0 else {
            throw MTPDeviceError.sendCommandFailed("Unverified object protection")
        }
        return try coordinator.perform(timeout: timeout) { scope in
            try sendObjectInfoInternal(
                storageID: storageID,
                parentHandle: parentHandle,
                filename: filename,
                fileSize: fileSize,
                format: format,
                protectionStatus: protectionStatus,
                scope: scope
            )
        }
    }

    // The Samsung responder can allocate a second handle for a case alias
    // while writing through to the first file. Fail closed on incomplete
    // listings. This host check cannot exclude an independent phone writer.
    private func checkUploadName(storage: UInt32, parent: UInt32, name: String,
                                 scope: MTPTransactionScope) throws {
        guard storage != 0, storage != .max, parent != 0,
              !name.isEmpty, name != ".", name != "..", name.utf16.count < 255,
              !name.contains("/"), !name.contains("\\"), !name.contains("\0") else {
            throw MTPDeviceError.sendCommandFailed("Invalid upload destination")
        }
        func snapshot() throws -> Set<UInt32> {
            let data = try executeCommand(.getObjectHandles, parameters: [storage, 0, parent], scope: scope)
            return Set(try boundedHandles(data.payload, maximum: 16384))
        }
        func checkedName(_ handle: UInt32) throws -> String {
            let data = try executeCommand(.getObjectInfo, parameters: [handle], scope: scope)
            let item = try MTPObjectInfo.parse(objectHandle: handle, from: data.payload, strict: true)
            guard item.storageID == storage, !item.filename.isEmpty,
                  item.parentObject == parent || (parent == .max && item.parentObject == 0) else {
                throw MTPDeviceError.receiveDataFailed("Unverified upload directory")
            }
            if item.filename.compare(name, options: [.caseInsensitive],
                                     locale: Locale(identifier: "en_US_POSIX")) == .orderedSame {
                throw MTPDeviceError.sendCommandFailed("Destination already exists")
            }
            return item.filename
        }
        let initial = try snapshot()
        var names: [UInt32: String] = [:]
        // Two handles can resolve to the same bytes after a case-only
        // collision. The directory is unreliable even for a third name.
        var seen = Set<String>()
        for handle in initial {
            let filename = try checkedName(handle)
            let folded = filename.folding(options: .caseInsensitive, locale: Locale(identifier: "en_US_POSIX"))
            guard seen.insert(folded).inserted else {
                throw MTPDeviceError.receiveDataFailed("Ambiguous upload directory")
            }
            names[handle] = filename
        }
        guard try snapshot() == initial else {
            throw MTPDeviceError.receiveDataFailed("Upload directory changed")
        }
        // A rename can preserve the entire handle set. Check the names
        // again and reject any change, including a case-only rename.
        for (handle, original) in names {
            guard try checkedName(handle).utf8.elementsEqual(original.utf8) else {
                throw MTPDeviceError.receiveDataFailed("Upload directory changed")
            }
        }
        if !initial.isEmpty, try snapshot() != initial {
            throw MTPDeviceError.receiveDataFailed("Upload directory changed")
        }
    }

    private func sendObjectInfoInternal(
        storageID: UInt32,
        parentHandle: UInt32,
        filename: String,
        fileSize: UInt64,
        format: UInt16 = 0x3000,
        protectionStatus: UInt16 = 0,
        scope: MTPTransactionScope
    ) throws -> UInt32 {
        try checkUploadName(storage: storageID, parent: parentHandle, name: filename, scope: scope)
        let txID = try scope.allocateTransactionID()
        let dataSet = MTPObjectInfoDataset.serialise(
            storageID: storageID,
            parentObject: parentHandle,
            objectFormat: format,
            filename: filename,
            fileSize: fileSize,
            protectionStatus: protectionStatus
        )

        let command = MTPCommandContainer(
            code: .sendObjectInfo,
            transactionID: txID,
            parameters: [storageID, parentHandle]
        )

        try writeUSBData(command.serialise())
        try writeUSBData(MTPDataPacket.serialise(code: MTPOperationCode.sendObjectInfo.rawValue, transactionID: txID, payload: dataSet))

        let response = try readResponse()
        try validate(response: response, transactionID: txID)
        if !response.isOK {
            // A matched GeneralError ends this command. Keep the session usable
            // for inspection and CloseSession without retrying the upload.
            if response.responseCode == MTPResponseCode.generalError.rawValue && response.parameters.isEmpty {
                try scope.completeTransaction(txID)
                throw MTPDeviceError.protocolRejected(response.responseCode)
            }
            throw MTPDeviceError.sendCommandFailed("SendObjectInfo failed. Code: 0x\(String(response.responseCode, radix: 16))")
        }

        // SendObjectInfo Response (container type 0x0003) parameters, MTP spec:
        //   [0] StorageID
        //   [1] ParentObjectHandle
        //   [2] ObjectHandle
        // Parameter count is derived from ContainerLength in MTPResponseContainer.parse.
        guard response.parameters.count == 3, response.parameters[2] != 0 else {
            throw MTPDeviceError.receiveDataFailed("SendObjectInfo returned no valid object handle")
        }
        try scope.completeTransaction(txID)
        return response.parameters[2]
    }

    /// Sends a file payload to the phone over the MTP bulk OUT pipe.
    public func sendObject(fileData: Data, objectHandle: UInt32 = 0, timeout: TimeInterval? = nil) throws -> UInt32 {
        guard transport.isOfflineFixture else {
            throw MTPDeviceError.sendCommandFailed("Unqualified native MTP publication")
        }
        return try coordinator.perform(timeout: timeout) { scope in
            try sendObjectInternal(fileData: fileData, objectHandle: objectHandle, scope: scope)
        }
    }

    private func sendObjectInternal(fileData: Data, objectHandle: UInt32 = 0, scope: MTPTransactionScope) throws -> UInt32 {
        let txID = try scope.allocateTransactionID()
        let command = MTPCommandContainer(code: .sendObject, transactionID: txID)
        do {
            try writeUSBData(command.serialise())
            print("SendObject command transfer: OK (12 bytes), transaction ID: \(txID)")
        } catch {
            print("SendObject command transfer failed: \(error)")
            throw error
        }

        var offset = 0
        try MTPDataPacket.write(code: MTPOperationCode.sendObject.rawValue,
                                transactionID: txID, payload: fileData,
                                maxTransferSize: MTPBulkMaxPacketSize,
                                endpointPacketSize: transport.bulkOutMaxPacketSize) { packet in
            do {
                try writeUSBData(packet)
                if packet.isEmpty { print("SendObject USB zero-length terminator sent") }
            } catch {
                print("SendObject data transfer failed at container offset \(offset), write \(packet.count) bytes: \(error)")
                throw error
            }
            offset += packet.count
        }
        print("SendObject data container: \(offset) bytes; payload: \(fileData.count) bytes; transaction ID: \(txID)")

        let response: MTPResponseContainer
        do {
            response = try readResponse()
        } catch {
            print("SendObject response read failed after \(offset) container bytes: \(error)")
            throw error
        }
        try validate(response: response, transactionID: txID)
        if !response.isOK {
            throw MTPDeviceError.sendCommandFailed("SendObject failed. Code: 0x\(String(response.responseCode, radix: 16))")
        }

        try scope.completeTransaction(txID)
        return response.parameters.first ?? 0
    }
    #endif
    
    // MARK: - Private Helpers
    
    private func executeCommand(_ code: MTPOperationCode, parameters: [UInt32] = [], scope: MTPTransactionScope) throws -> MTPDataContainer {
        let txID = try scope.allocateTransactionID()
        let container = MTPCommandContainer(code: code, transactionID: txID, parameters: parameters)
        print("MTP command opcode: 0x\(String(code.rawValue, radix: 16)), transaction ID: \(txID)")
        try writeUSBData(container.serialise())
        let data = try readData(operationCode: code.rawValue, transactionID: txID,
                                maximumContainerLength: 1_048_576)
        try scope.completeTransaction(txID)
        return data
    }

    private func validate(dataContainer: MTPDataContainer, operationCode: UInt16, transactionID: UInt32) throws {
        guard dataContainer.operationCode == operationCode else {
            throw MTPDeviceError.receiveDataFailed(
                "Data container opcode mismatch: expected 0x\(String(operationCode, radix: 16, uppercase: true)), got 0x\(String(dataContainer.operationCode, radix: 16, uppercase: true))"
            )
        }
        guard dataContainer.transactionID == transactionID else {
            throw MTPDeviceError.receiveDataFailed(
                "Data container transaction ID mismatch: expected \(transactionID), got \(dataContainer.transactionID)"
            )
        }
    }

    private func validate(response: MTPResponseContainer, transactionID: UInt32) throws {
        guard response.transactionID == transactionID else {
            throw MTPDeviceError.receiveDataFailed(
                "Response transaction ID mismatch: expected \(transactionID), got \(response.transactionID)"
            )
        }
    }

    private func writeUSBData(_ data: Data, timeout: TimeInterval = 5.0) throws {
        do {
            try transport.write(data: data, timeout: timeout)
        } catch {
            if transport.isTerminalError(error) {
                disconnect(reason: error.localizedDescription)
                throw MTPDeviceError.deviceDisconnected(error.localizedDescription)
            }
            throw error
        }
    }
    
    private func readBulkInTransfer(timeout: TimeInterval = 5.0) throws -> Data {
        do {
            return try transport.read(maxSize: MTPBulkMaxPacketSize, timeout: timeout)
        } catch {
            if transport.isTerminalError(error) {
                disconnect(reason: error.localizedDescription)
                throw MTPDeviceError.deviceDisconnected(error.localizedDescription)
            }
            throw error
        }
    }

    private func hexDump(_ data: Data, limit: Int = 256) -> String {
        if data.isEmpty { return "(empty)" }
        let prefix = data.prefix(limit)
        let hex = prefix.map { String(format: "%02X", $0) }.joined(separator: " ")
        if data.count > limit {
            return hex + " ... (\(data.count - limit) more bytes)"
        }
        return hex
    }

    /// All consumers share one decoder, including metadata and response reads.
    /// No command/session boundary clears unread bytes. A framing/I/O failure
    /// poisons this decoder; recovery requires a new MTPDevice/USB connection.
    private func receiveContainer(operationCode: UInt16? = nil,
                                  transactionID: UInt32? = nil,
                                  responseOnly: Bool = false,
                                  maximumContainerLength: UInt32? = nil,
                                  diagnostic: MTPStorageIDsDiagnosticRecorder? = nil,
                                  diagnosticCap: Bool = false) throws -> MTPReceivedContainer {
        if receiveDecoder.isFailed {
            coordinator.fail(reason: "MTP receive framing failed")
            throw MTPFramingError.failed
        }
        do {
            return try receiveDecoder.receiveStored(read: {
                let bytes = try self.readBulkInTransfer()
                diagnostic?.bulkInTransferLengths.append(bytes.count)
                return bytes
            }, onHeader: { header in
                if let maximumContainerLength, header.containerLength > maximumContainerLength {
                    if diagnosticCap { throw MTPDiscoveryContainerLimit.exceeded }
                    throw MTPParseError.malformed("Diagnostic response exceeds container byte cap")
                }
                if let transactionID, header.transactionID != transactionID {
                    throw MTPDeviceError.receiveDataFailed("Container transaction ID mismatch: expected \(transactionID), got \(header.transactionID)")
                }
                if responseOnly && header.containerType != MTPContainerType.response.rawValue {
                    throw MTPParseError.invalidContainerType(header.containerType)
                }
                if header.containerType == MTPContainerType.data.rawValue,
                   let operationCode, header.code != operationCode {
                    throw MTPDeviceError.receiveDataFailed("Data opcode mismatch: expected \(operationCode), got \(header.code)")
                }
            })
        } catch {
            if transport.isTerminalError(error) {
                disconnect(reason: error.localizedDescription)
            } else if receiveDecoder.isFailed {
                coordinator.fail(reason: error.localizedDescription)
            }
            throw error
        }
    }

    private func readResponse(logLabel: String? = nil, transactionID: UInt32? = nil,
                              diagnostic: MTPStorageIDsDiagnosticRecorder? = nil) throws -> MTPResponseContainer {
        let received = try receiveContainer(transactionID: transactionID, responseOnly: true,
                                            diagnostic: diagnostic)
        diagnostic?.record(received)
        if logsDiagnostics, let label = logLabel {
            print("\(label) response header: \(received.header.headerHex)")
        }
        return try received.responseContainer()
    }

    private func readData(operationCode: UInt16, transactionID: UInt32,
                          maximumContainerLength: UInt32? = nil,
                          diagnostic: MTPStorageIDsDiagnosticRecorder? = nil,
                          diagnosticCap: Bool = false) throws -> MTPDataContainer {
        let received = try receiveContainer(operationCode: operationCode, transactionID: transactionID,
                                            maximumContainerLength: maximumContainerLength,
                                            diagnostic: diagnostic, diagnosticCap: diagnosticCap)
        diagnostic?.record(received)
        if logsDiagnostics { print("MTP received container header: \(received.header.headerHex); payload bytes: \(received.payload.count)") }
        if received.header.containerType == MTPContainerType.response.rawValue {
            let response = try received.responseContainer()
            try validate(response: response, transactionID: transactionID)
            throw MTPDeviceError.mtpTransferFailed(
                operationCode: operationCode, containerType: received.header.containerType,
                transactionID: transactionID, responseCode: response.responseCode,
                declaredLength: received.header.containerLength,
                actualBytes: Int(received.header.containerLength), headerHex: received.header.headerHex)
        }
        let data = try received.dataContainer()
        try validate(dataContainer: data, operationCode: operationCode, transactionID: transactionID)
        let response = try readResponse(transactionID: transactionID, diagnostic: diagnostic)
        try validate(response: response, transactionID: transactionID)
        guard response.isOK else {
            throw MTPDeviceError.mtpTransferFailed(
                operationCode: operationCode, containerType: MTPContainerType.response.rawValue,
                transactionID: transactionID, responseCode: response.responseCode,
                declaredLength: received.header.containerLength,
                actualBytes: Int(received.header.containerLength), headerHex: received.header.headerHex)
        }
        return data
    }
}


enum MTPDiscoveryContainerLimit: Error {
    case exceeded
}

extension MTPDevice {
    // Use the browser's existing transaction coordinator and receive decoder.
    func discoveryMetadata(_ operation: MTPOperationCode, _ parameters: [UInt32] = []) throws -> Data {
        let cap: UInt32
        switch operation {
        case .getStorageIDs: cap = 80
        case .getStorageInfo, .getObjectInfo: cap = 4096
        case .getDeviceInfo: cap = 16384
        case .getObjectHandles: cap = 1040
        default: throw MTPParseError.malformed("Not a discovery metadata operation")
        }
        return try rootMetadataCommand(operation, parameters: parameters, maximumContainerLength: cap,
                                       diagnosticCap: true)
    }

    func discoveryDeviceInfo() throws -> MTPDeviceInfo {
        let info = try MTPDeviceInfo.parse(from: discoveryMetadata(.getDeviceInfo))
        advertisedOperations = Set(info.operationsSupported)
        return info
    }

    func reconcileDelete(handle: UInt32) throws {
        guard transport.isOfflineFixture else { throw MTPDeviceError.sendCommandFailed("Quarantine required") }
        guard handle != 0, handle != .max else { throw MTPParseError.malformed("invalid cleanup handle") }
        try coordinator.perform { scope in
            let id = try scope.allocateTransactionID()
            try writeUSBData(MTPCommandContainer(code: .deleteObject, transactionID: id, parameters: [handle, 0]).serialise())
            let response = try readResponse(transactionID: id)
            try validate(response: response, transactionID: id)
            try scope.completeTransaction(id)
            guard response.isOK else { throw MTPDeviceError.protocolRejected(response.responseCode) }
        }
    }

}

#if !MACDROID_READ_ONLY_RELEASE
extension MTPDevice {
    func mutationUID(_ handle: UInt32) throws -> Data {
        guard handle != 0, handle != .max else { throw MTPMutation.Failure.invalid }
        return try coordinator.perform { scope in
            let uid = try executeCommand(.getObjectPropValue, parameters: [handle, 0xDC41], scope: scope).payload
            guard uid.count == 16, uid.contains(where: { $0 != 0 }) else { throw MTPMutation.Failure.invalid }
            return uid
        }
    }
}
#endif
