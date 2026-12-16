import Foundation

/// Closed, privacy-safe details for the one USB interface acquisition attempt.
public struct USBInterfaceAcquisitionFailure: Error, Equatable {
    public enum NativeOperation: String, Codable {
        case targetRescan, ioServiceGetMatchingServices, ioIteratorNext
        case ioRegistryEntryCreateCFProperties, ioRegistryEntryGetRegistryEntryID
        case ioRegistryEntryGetParentEntry, ioObjectConformsTo, ioObjectRetain
        case ioUSBHostInterfaceInit, terminationDuringAcquisition, endpointDescriptorTraversal
        case copyBulkInPipe, copyBulkOutPipe, bulkInEndpointMissing
        case bulkOutEndpointMissing, bulkOutPacketSize
    }
    public enum Classification: String, Codable {
        case busy, accessDenied, disconnected, interfaceUnavailable, endpointUnavailable
        case internalError, transportFailure, unknown
    }
    public enum Cleanup: String, Codable {
        case notAcquired, destroyCalled, pending, complete
    }

    public let nativeOperation: NativeOperation
    public let nativeCode: UInt32?
    public let classification: Classification
    public let userClientCreated: Bool
    public let endpointSetupReached: Bool
    public let resourceCleanup: Cleanup

    public init(_ operation: NativeOperation, nativeCode: UInt32?, classification: Classification,
                userClientCreated: Bool, endpointSetupReached: Bool, resourceCleanup: Cleanup) {
        self.nativeOperation = operation
        self.nativeCode = nativeCode
        self.classification = classification
        self.userClientCreated = userClientCreated
        self.endpointSetupReached = endpointSetupReached
        self.resourceCleanup = resourceCleanup
    }

    public static func native(_ operation: NativeOperation, error: Error,
                              userClientCreated: Bool, endpointSetupReached: Bool) -> Self {
        let ns = error as NSError
        let bits = UInt32(truncatingIfNeeded: ns.code)
        // IOUSBHost reports IOReturn values through NSError. Never label an
        // arbitrary Swift error's bridged integer as a native kernel code.
        let code: UInt32? = ns.domain == NSMachErrorDomain || (bits & 0xffff0000) == 0xe0000000
            ? bits : nil
        let classification: Classification
        switch code {
        case 0xe00002c5, 0xe00002d5: classification = .busy
        case 0xe00002c1, 0xe00002e2: classification = .accessDenied
        case 0xe00002c0, 0xe00002d7, 0xe00002d9: classification = .disconnected
        case 0xe00002f0: classification = .interfaceUnavailable
        case 0xe00002c9: classification = .internalError
        case 0xe00002bf, 0xe00002ca, 0xe00002d6, 0xe00002ed: classification = .transportFailure
        default:
            if ns.domain == NSPOSIXErrorDomain {
                switch ns.code {
                case 1, 13: classification = .accessDenied
                case 16: classification = .busy
                case 6, 19: classification = .disconnected
                default: classification = .unknown
                }
            } else { classification = .unknown }
        }
        return Self(operation, nativeCode: code, classification: classification,
                    userClientCreated: userClientCreated, endpointSetupReached: endpointSetupReached,
                    resourceCleanup: userClientCreated ? .pending : .notAcquired)
    }

    public static func missing(_ operation: NativeOperation) -> Self {
        Self(operation, nativeCode: nil, classification: .endpointUnavailable,
             userClientCreated: true, endpointSetupReached: true, resourceCleanup: .pending)
    }

    public func afterDestroy() -> Self {
        Self(nativeOperation, nativeCode: nativeCode, classification: classification,
             userClientCreated: userClientCreated, endpointSetupReached: endpointSetupReached,
             resourceCleanup: .destroyCalled)
    }
}

/// Owns a created interface until both bulk pipes are ready. The caller takes
/// ownership only on success; every setup failure calls destroy exactly once.
public enum USBInterfaceAcquisitionDiagnostics {
    /// One user-client construction and release, with no descriptor, pipe, or
    /// MTP operation. Used only by the bounded acquisition verification.
    public static func acquireInterfaceOnly<Interface>(
        createInterface: () throws -> Interface,
        destroyInterface: (Interface) -> Void
    ) throws {
        let interface: Interface
        do { interface = try createInterface() }
        catch {
            throw USBInterfaceAcquisitionFailure.native(.ioUSBHostInterfaceInit, error: error,
                userClientCreated: false, endpointSetupReached: false)
        }
        destroyInterface(interface)
    }

    public static func acquire<Interface, InPipe, OutPipe>(
        createInterface: () throws -> Interface,
        prepareEndpoints: (Interface) throws -> (InPipe, OutPipe, Int),
        destroyInterface: (Interface) -> Void
    ) throws -> (Interface, InPipe, OutPipe, Int) {
        let interface: Interface
        do { interface = try createInterface() }
        catch {
            throw USBInterfaceAcquisitionFailure.native(.ioUSBHostInterfaceInit, error: error,
                userClientCreated: false, endpointSetupReached: false)
        }
        do {
            let (input, output, packetSize) = try prepareEndpoints(interface)
            return (interface, input, output, packetSize)
        } catch {
            destroyInterface(interface)
            if let failure = error as? USBInterfaceAcquisitionFailure { throw failure.afterDestroy() }
            throw USBInterfaceAcquisitionFailure.native(.endpointDescriptorTraversal, error: error,
                userClientCreated: true, endpointSetupReached: true).afterDestroy()
        }
    }
}
