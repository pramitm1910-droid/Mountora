import Foundation
import IOKit

/// Bounded registry evidence only; no task PID or private device properties.
/// A zero busy count or child count is not
/// proof that another process cannot own the interface.
public struct MTPUSBRegistrySnapshot: Codable, Equatable {
    public enum KnownClientCreator: String, Codable { case ptpcamerad }
    /// Only a verified interface user client and allowlisted creator are recorded.
    public static func knownCreator(isHostInterfaceClient: Bool, registryCreator: String?) -> KnownClientCreator? {
        guard isHostInterfaceClient, let registryCreator,
              registryCreator.range(of: #"^pid [0-9]{1,8}, ptpcamerad$"#, options: .regularExpression) != nil else {
            return nil
        }
        return .ptpcamerad
    }
    public let interfaceRegistryID: UInt64?
    public let parentRegistryID: UInt64?
    public let parentVendorID: UInt16?
    public let parentProductID: UInt16?
    public let servicePresent: Bool?
    public let serviceQueryCode: UInt32?
    public let busyState: UInt32?
    public let busyQueryCode: UInt32?
    public let directChildren: UInt32?
    public let userClientChildren: UInt32?
    public let knownClientCreator: KnownClientCreator?
    public let childCountTruncated: Bool?
    public let childQueryCode: UInt32?
    public init(interfaceRegistryID: UInt64?, parentRegistryID: UInt64?,
                parentVendorID: UInt16?, parentProductID: UInt16?, servicePresent: Bool?,
                serviceQueryCode: UInt32? = nil,
                busyState: UInt32?, busyQueryCode: UInt32?, directChildren: UInt32?,
                userClientChildren: UInt32?, childCountTruncated: Bool?, childQueryCode: UInt32?,
                knownClientCreator: KnownClientCreator? = nil) {
        self.interfaceRegistryID = interfaceRegistryID
        self.parentRegistryID = parentRegistryID
        self.parentVendorID = parentVendorID
        self.parentProductID = parentProductID
        self.servicePresent = servicePresent
        self.serviceQueryCode = serviceQueryCode
        self.busyState = busyState
        self.busyQueryCode = busyQueryCode
        self.directChildren = directChildren
        self.userClientChildren = userClientChildren
        self.knownClientCreator = knownClientCreator
        self.childCountTruncated = childCountTruncated
        self.childQueryCode = childQueryCode
    }
}

/// Only closed enums and protocol response codes cross the diagnostic boundary.
public struct MTPOperationDiagnostic: Codable, Equatable {
    public enum Operation: String, Codable {
        case usbDiscovery, interfaceAcquisition, openSession, getStorageIDs, getStorageInfo
        case rootHandles, childHandles, objectInfo, getObject, startupValidation, closeSession, shutdown, termination, metadataService
    }
    public enum Status: String, Codable {
        case started, success, emptySuccess, protocolFailure, timeout, transportFailure
        case disconnected, cancelled, invalidMetadata, invalidState, identityChanged, unknownFailure, insufficientSpace
    }
    public let operation: Operation
    public let status: Status
    public let responseCode: UInt16?
    public let elapsedMilliseconds: Int?
    public let bytesTransferred: UInt64?
    public let nativeOperation: USBInterfaceAcquisitionFailure.NativeOperation?
    public let nativeCode: UInt32?
    public let classification: USBInterfaceAcquisitionFailure.Classification?
    public let devicePresent: Bool?
    public let userClientCreated: Bool?
    public let endpointSetupReached: Bool?
    public let resourceCleanup: USBInterfaceAcquisitionFailure.Cleanup?
    public let registryBefore: MTPUSBRegistrySnapshot?
    public let registryAfter: MTPUSBRegistrySnapshot?
    public init(_ operation: Operation, _ status: Status, responseCode: UInt16? = nil,
                elapsedMilliseconds: Int? = nil,
                bytesTransferred: UInt64? = nil,
                nativeOperation: USBInterfaceAcquisitionFailure.NativeOperation? = nil,
                nativeCode: UInt32? = nil,
                classification: USBInterfaceAcquisitionFailure.Classification? = nil,
                devicePresent: Bool? = nil, userClientCreated: Bool? = nil,
                endpointSetupReached: Bool? = nil,
                resourceCleanup: USBInterfaceAcquisitionFailure.Cleanup? = nil,
                registryBefore: MTPUSBRegistrySnapshot? = nil,
                registryAfter: MTPUSBRegistrySnapshot? = nil) {
        self.operation = operation; self.status = status; self.responseCode = responseCode
        self.elapsedMilliseconds = elapsedMilliseconds
        self.bytesTransferred = bytesTransferred
        self.nativeOperation = nativeOperation; self.nativeCode = nativeCode
        self.classification = classification; self.devicePresent = devicePresent
        self.userClientCreated = userClientCreated; self.endpointSetupReached = endpointSetupReached
        self.resourceCleanup = resourceCleanup
        self.registryBefore = registryBefore; self.registryAfter = registryAfter
    }
    public static func failure(_ operation: Operation, _ error: Error,
                               devicePresent: Bool? = nil,
                               registryBefore: MTPUSBRegistrySnapshot? = nil,
                               registryAfter: MTPUSBRegistrySnapshot? = nil) -> Self {
        if let failure = error as? USBInterfaceAcquisitionFailure {
            return Self(operation, failure.classification == .disconnected ? .disconnected : .transportFailure,
                nativeOperation: failure.nativeOperation, nativeCode: failure.nativeCode,
                classification: failure.classification, devicePresent: devicePresent,
                userClientCreated: failure.userClientCreated,
                endpointSetupReached: failure.endpointSetupReached,
                resourceCleanup: failure.resourceCleanup,
                registryBefore: registryBefore, registryAfter: registryAfter)
        }
        if operation == .interfaceAcquisition, let failure = error as? USBDiscoveryFailure {
            let nativeOperation: USBInterfaceAcquisitionFailure.NativeOperation
            switch failure.operation {
            case let name where name.hasSuffix("/IOServiceGetMatchingServices"):
                nativeOperation = .ioServiceGetMatchingServices
            case let name where name.hasSuffix("/IOIteratorNext+IOIteratorIsValid"):
                nativeOperation = .ioIteratorNext
            case "IORegistryEntryCreateCFProperties": nativeOperation = .ioRegistryEntryCreateCFProperties
            case "IORegistryEntryGetRegistryEntryID": nativeOperation = .ioRegistryEntryGetRegistryEntryID
            case "IORegistryEntryGetParentEntry": nativeOperation = .ioRegistryEntryGetParentEntry
            case "IOObjectConformsTo": nativeOperation = .ioObjectConformsTo
            case "IOObjectRetain": nativeOperation = .ioObjectRetain
            default: nativeOperation = .targetRescan
            }
            let native = failure.code.flatMap { $0 == 0 ? nil : $0 }.map {
                USBInterfaceAcquisitionFailure.native(nativeOperation,
                    error: NSError(domain: NSMachErrorDomain, code: Int($0)),
                    userClientCreated: false, endpointSetupReached: false)
            }
            return Self(operation, native?.classification == .disconnected ? .disconnected : .transportFailure,
                nativeOperation: nativeOperation, nativeCode: native?.nativeCode,
                classification: native?.classification ?? .unknown, devicePresent: devicePresent,
                userClientCreated: false, endpointSetupReached: false, resourceCleanup: .notAcquired,
                registryBefore: registryBefore, registryAfter: registryAfter)
        }
        var status: Status = .unknownFailure
        var code: UInt16?
        switch error {
        case MTPDeviceError.protocolRejected(let response): status = .protocolFailure; code = response
        case MTPDeviceError.transportTimedOut: status = .timeout
        case MTPDeviceError.mtpTransferFailed(_, _, _, let response, _, _, _): status = .protocolFailure; code = response
        case MTPDeviceError.deviceDisconnected: status = .disconnected
        case MTPDeviceError.transferAborted: status = .cancelled
        case is MTPDeviceError: status = .transportFailure
        case MTPSerializationError.timedOut: status = .timeout
        case MTPSerializationError.deviceDisconnected: status = .disconnected
        case MTPSerializationError.cancelled, MTPSerializationError.transferCancelled: status = .cancelled
        case is MTPSerializationError: status = .invalidState
        case MTPFolderBrowser.Failure.interrupted: status = .cancelled
        case is MTPFolderBrowser.Failure, is MTPParseError, is MTPFramingError: status = .invalidMetadata
        default: break
        }
        let native = error as NSError
        if (native.domain == NSPOSIXErrorDomain && native.code == Int(ENOSPC)) ||
            (native.domain == NSCocoaErrorDomain && native.code == CocoaError.fileWriteOutOfSpace.rawValue) {
            status = .insufficientSpace
        }
        if MTPTransportErrorClassifier.isTimeout(error) { status = .timeout }
        return Self(operation, status, responseCode: code)
    }

    public func withElapsedMilliseconds(_ elapsed: Int) -> Self {
        Self(operation, status, responseCode: responseCode, elapsedMilliseconds: elapsed,
             bytesTransferred: bytesTransferred, nativeOperation: nativeOperation,
             nativeCode: nativeCode, classification: classification,
             devicePresent: devicePresent, userClientCreated: userClientCreated,
             endpointSetupReached: endpointSetupReached, resourceCleanup: resourceCleanup,
             registryBefore: registryBefore, registryAfter: registryAfter)
    }
}

/// Decorates the existing session; never allocates transactions or retries calls.
public final class MTPDiagnosticSession: MTPBrowserSession {
    private let base: MTPBrowserSession
    private let emit: (MTPOperationDiagnostic) -> Void
    public init(_ base: MTPBrowserSession, emit: @escaping (MTPOperationDiagnostic) -> Void) {
        self.base = base; self.emit = emit
    }
    public var disconnected: Bool { base.disconnected }
    private func timed(_ value: MTPOperationDiagnostic, from start: TimeInterval) -> MTPOperationDiagnostic {
        MTPOperationDiagnostic(value.operation, value.status, responseCode: value.responseCode,
            elapsedMilliseconds: Int(max(0, (ProcessInfo.processInfo.systemUptime - start) * 1000)),
            bytesTransferred: value.bytesTransferred,
            nativeOperation: value.nativeOperation, nativeCode: value.nativeCode,
            classification: value.classification, devicePresent: value.devicePresent,
            userClientCreated: value.userClientCreated, endpointSetupReached: value.endpointSetupReached,
            resourceCleanup: value.resourceCleanup, registryBefore: value.registryBefore,
            registryAfter: value.registryAfter)
    }
    private func call<T>(_ operation: MTPOperationDiagnostic.Operation, empty: (T) -> Bool = { _ in false }, _ body: () throws -> T) throws -> T {
        emit(.init(operation, .started))
        let start = ProcessInfo.processInfo.systemUptime
        do {
            let result = try body()
            emit(timed(.init(operation, empty(result) ? .emptySuccess : .success), from: start))
            return result
        } catch {
            emit(timed(.failure(operation, error), from: start)); throw error
        }
    }
    public func open() throws { try call(.openSession) { try base.open() } }
    public func close() throws { try call(.closeSession) { try base.close() } }
    public func shutdown() {
        base.shutdown()
        let released = base.usbResourceCleanupCompleted
        emit(.init(.shutdown, released == false ? .transportFailure : .success,
                   resourceCleanup: released.map { $0 ? .complete : .pending }))
    }
    public func storageIDs() throws -> [UInt32] { try call(.getStorageIDs, empty: { $0.isEmpty }) {
        let ids = try base.storageIDs()
        guard ids.count <= 16, Set(ids).count == ids.count, ids.allSatisfy({ $0 != 0 && $0 != 0xFFFFFFFF }) else { throw MTPFolderBrowser.Failure.invalidStorage }
        return ids
    } }
    public func storageInfo(_ id: UInt32) throws -> MTPStorageInfo { try call(.getStorageInfo) {
        let info = try base.storageInfo(id)
        guard info.storageID == id else { throw MTPFolderBrowser.Failure.invalidStorage }
        return info
    } }
    public func handles(storage: UInt32, parent: UInt32?) throws -> [UInt32] {
        try call(parent == nil ? .rootHandles : .childHandles, empty: { $0.isEmpty }) { try base.handles(storage: storage, parent: parent) }
    }
    public func object(_ handle: UInt32, expectedSize: UInt64, to destination: URL, onProgress: (UInt64) -> Void) throws {
        try base.object(handle, expectedSize: expectedSize, to: destination, onProgress: onProgress)
    }
    public var supportsPartial64: Bool { base.supportsPartial64 }
    public var supportsPartial32: Bool { base.supportsPartial32 }
    public func partialObject(_ handle: UInt32, offset: UInt64, count: UInt32, onChunk: (Data) throws -> Void) throws -> UInt64 {
        try base.partialObject(handle, offset: offset, count: count, onChunk: onChunk)
    }
    public func object(_ handle: UInt32, expectedSize: UInt64, onChunk: (Data) throws -> Void) throws -> UInt64 {
        emit(.init(.getObject, .started))
        let start = ProcessInfo.processInfo.systemUptime
        var nextProgress: UInt64 = 16 * 1024 * 1024
        var transferred: UInt64 = 0
        do {
            let received = try base.object(handle, expectedSize: expectedSize) { chunk in
                try onChunk(chunk)
                transferred += UInt64(chunk.count)
                if transferred >= nextProgress {
                    nextProgress = transferred > UInt64.max - 16 * 1024 * 1024 ? UInt64.max : transferred + 16 * 1024 * 1024
                    emit(.init(.getObject, .started, bytesTransferred: transferred))
                }
            }
            guard received == transferred else { throw MTPFolderBrowser.Failure.invalidMetadata }
            let elapsed = Int(max(0, (ProcessInfo.processInfo.systemUptime - start) * 1000))
            emit(.init(.getObject, .success, elapsedMilliseconds: elapsed, bytesTransferred: received))
            return received
        } catch {
            let failed = MTPOperationDiagnostic.failure(.getObject, error)
            let elapsed = Int(max(0, (ProcessInfo.processInfo.systemUptime - start) * 1000))
            emit(.init(.getObject, failed.status, responseCode: failed.responseCode,
                elapsedMilliseconds: elapsed, bytesTransferred: transferred,
                nativeOperation: failed.nativeOperation, nativeCode: failed.nativeCode,
                classification: failed.classification, devicePresent: failed.devicePresent,
                userClientCreated: failed.userClientCreated, endpointSetupReached: failed.endpointSetupReached,
                resourceCleanup: failed.resourceCleanup, registryBefore: failed.registryBefore,
                registryAfter: failed.registryAfter))
            throw error
        }
    }
    public func info(_ handle: UInt32) throws -> MTPObjectInfo { try call(.objectInfo) { try base.info(handle) } }
    public func object(_ handle: UInt32) throws -> Data { try base.object(handle) }
    public func object(_ handle: UInt32, to destination: URL) throws {
        try object(handle, to: destination, onProgress: { _ in })
    }
    public func object(_ handle: UInt32, to destination: URL, onProgress: (UInt64) -> Void) throws {
        emit(.init(.getObject, .started))
        let start = ProcessInfo.processInfo.systemUptime
        do {
            try base.object(handle, to: destination, onProgress: { bytes in
                onProgress(bytes)
            })
            let attributes = try FileManager.default.attributesOfItem(atPath: destination.path)
            let size = (attributes[.size] as? NSNumber)?.uint64Value ?? 0
            let elapsed = Int(max(0, (ProcessInfo.processInfo.systemUptime - start) * 1000))
            emit(.init(.getObject, .success, elapsedMilliseconds: elapsed, bytesTransferred: size))
        } catch {
            let failed = MTPOperationDiagnostic.failure(.getObject, error)
            let elapsed = Int(max(0, (ProcessInfo.processInfo.systemUptime - start) * 1000))
            emit(.init(.getObject, failed.status, responseCode: failed.responseCode,
                elapsedMilliseconds: elapsed, nativeOperation: failed.nativeOperation,
                nativeCode: failed.nativeCode, classification: failed.classification,
                devicePresent: failed.devicePresent, userClientCreated: failed.userClientCreated,
                endpointSetupReached: failed.endpointSetupReached,
                resourceCleanup: failed.resourceCleanup, registryBefore: failed.registryBefore,
                registryAfter: failed.registryAfter))
            throw error
        }
    }
    public func object(_ handle: UInt32, onChunk: (Data) throws -> Void) throws -> UInt64 {
        emit(.init(.getObject, .started))
        let start = ProcessInfo.processInfo.systemUptime
        var nextProgress: UInt64 = 16 * 1024 * 1024
        var transferred: UInt64 = 0
        do {
            let received = try base.object(handle) { chunk in
                try onChunk(chunk)
                transferred += UInt64(chunk.count)
                if transferred >= nextProgress {
                    nextProgress = transferred > UInt64.max - 16 * 1024 * 1024 ? UInt64.max : transferred + 16 * 1024 * 1024
                    emit(.init(.getObject, .started, bytesTransferred: transferred))
                }
            }
            guard received == transferred else { throw MTPFolderBrowser.Failure.invalidMetadata }
            let elapsed = Int(max(0, (ProcessInfo.processInfo.systemUptime - start) * 1000))
            emit(.init(.getObject, .success, elapsedMilliseconds: elapsed, bytesTransferred: received))
            return received
        } catch {
            let failed = MTPOperationDiagnostic.failure(.getObject, error)
            let elapsed = Int(max(0, (ProcessInfo.processInfo.systemUptime - start) * 1000))
            emit(.init(.getObject, failed.status, responseCode: failed.responseCode,
                elapsedMilliseconds: elapsed, bytesTransferred: transferred,
                nativeOperation: failed.nativeOperation, nativeCode: failed.nativeCode,
                classification: failed.classification, devicePresent: failed.devicePresent,
                userClientCreated: failed.userClientCreated, endpointSetupReached: failed.endpointSetupReached,
                resourceCleanup: failed.resourceCleanup, registryBefore: failed.registryBefore,
                registryAfter: failed.registryAfter))
            throw error
        }
    }
}
