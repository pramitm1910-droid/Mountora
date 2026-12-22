import Foundation
import IOKit
#if canImport(IOUSBHost)
import IOUSBHost
import os
#endif

struct MTPBulkEndpoint: Equatable {
    let address: UInt8
    let type: UInt8
    let packetSize: Int

    static func select(_ descriptors: [Self], input: Bool) -> Self? {
        let matches = descriptors.filter { $0.type == 2 && ($0.address & 0x80 != 0) == input }
        guard matches.count == 1, let endpoint = matches.first, endpoint.address & 0x70 == 0,
              endpoint.address & 0x0f != 0, (1...1024).contains(endpoint.packetSize) else { return nil }
        return endpoint
    }
}

/// Abstraction over raw USB bulk endpoints, supporting dependency injection for tests
/// and deterministic disconnect/cancellation behaviors.
public protocol MTPTransport: AnyObject {
    /// Maximum packet size of the bulk OUT endpoint (typically 512 for USB 2.0 High-Speed).
    var bulkOutMaxPacketSize: Int { get }

    /// Send raw bytes to the bulk OUT endpoint.
    func write(data: Data, timeout: TimeInterval) throws

    /// Read raw bytes from the bulk IN endpoint up to `maxSize`.
    func read(maxSize: Int, timeout: TimeInterval) throws -> Data

    /// Abort any in-flight I/O requests on the endpoints asynchronously.
    func abort()

    /// Idempotently close and release underlying interface and pipe handles.
    func close()

    /// Determine if an error is a terminal transport failure (e.g. device unplugged, pipe destroyed).
    func isTerminalError(_ error: Error) -> Bool
}

/// Classifies transport errors to identify terminal disconnection events.
public struct MTPTransportErrorClassifier {
    // Standard IOKit / Mach / IOUSBHost 32-bit return codes (bit pattern)
    public static let codeIOReturnNoDevice: UInt32         = 0xe00002c0 // Device not present / removed
    public static let codeIOReturnNotResponding: UInt32     = 0xe00002ed // Device not responding
    public static let codeIOReturnAborted: UInt32           = 0xe00002eb // I/O aborted
    public static let codeIOReturnNotOpen: UInt32           = 0xe00002cd // Device/pipe not open
    public static let codeIOReturnOffline: UInt32           = 0xe00002d7 // Device offline
    public static let codeIOReturnNotAttached: UInt32       = 0xe00002d9 // Device not attached
    public static let codeIOReturnDeviceError: UInt32       = 0xe00002e9 // Device error
    public static let codeIOReturnNoPower: UInt32           = 0xe00002e3 // No power to device
    public static let codeIOUSBHostReturnPipeStalled: UInt32 = 0xe0005000 // IOUSBHost pipe stalled
    public static let codeIOUSBPipeStalled: UInt32          = 0xe000404f // IOUSB pipe stalled
    public static let codeIOUSBTransactionReturned: UInt32  = 0xe0004050 // IOUSB transaction returned
    public static let codeIOUSBTransactionTimeout: UInt32   = 0xe0004051 // IOUSB transaction timed out

    // Signed Int representations for convenient matching against NSError.code
    public static let kIOReturnNoDevice: Int = Int(Int32(bitPattern: codeIOReturnNoDevice))
    public static let kIOReturnNotResponding: Int = Int(Int32(bitPattern: codeIOReturnNotResponding))
    public static let kIOReturnAborted: Int = Int(Int32(bitPattern: codeIOReturnAborted))
    public static let kIOReturnNotOpen: Int = Int(Int32(bitPattern: codeIOReturnNotOpen))
    public static let kIOReturnOffline: Int = Int(Int32(bitPattern: codeIOReturnOffline))
    public static let kIOReturnNotAttached: Int = Int(Int32(bitPattern: codeIOReturnNotAttached))
    public static let kIOReturnDeviceError: Int = Int(Int32(bitPattern: codeIOReturnDeviceError))
    public static let kIOReturnNoPower: Int = Int(Int32(bitPattern: codeIOReturnNoPower))
    public static let kIOUSBHostReturnPipeStalled: Int = Int(Int32(bitPattern: codeIOUSBHostReturnPipeStalled))
    public static let kIOUSBPipeStalled: Int = Int(Int32(bitPattern: codeIOUSBPipeStalled))
    public static let kIOUSBTransactionReturned: Int = Int(Int32(bitPattern: codeIOUSBTransactionReturned))
    public static let kIOUSBTransactionTimeout: Int = Int(Int32(bitPattern: codeIOUSBTransactionTimeout))

    public static func isTimeout(_ error: Error) -> Bool {
        if case MTPDeviceError.transportTimedOut = error { return true }
        let value = error as NSError
        let code = UInt32(truncatingIfNeeded: value.code)
        return code == 0xe00002d6 || code == codeIOUSBTransactionTimeout ||
            (value.domain == NSPOSIXErrorDomain && value.code == 60)
    }

    static func allowsEndpointStatusProbe(_ error: Error) -> Bool {
        let code = UInt32(truncatingIfNeeded: (error as NSError).code)
        return isTimeout(error) || code == codeIOUSBHostReturnPipeStalled ||
               code == codeIOUSBPipeStalled || !isTerminal(error)
    }

    /// Returns true if the error indicates a physical disconnect, interface termination, or fatal stall.
    public static func isTerminal(_ error: Error) -> Bool {
        if let serializationError = error as? MTPSerializationError {
            switch serializationError {
            case .deviceDisconnected, .sessionPoisoned:
                return true
            default:
                break
            }
        }

        if let deviceError = error as? MTPDeviceError {
            switch deviceError {
            case .deviceDisconnected:
                return true
            default:
                break
            }
        }

        let nsError = error as NSError
        let uintCode = UInt32(bitPattern: Int32(truncatingIfNeeded: nsError.code))

        // Check exact 32-bit IOKit / IOUSBHost bit patterns
        if uintCode == codeIOReturnNoDevice ||
           uintCode == codeIOReturnNotResponding ||
           uintCode == codeIOReturnAborted ||
           uintCode == codeIOReturnNotOpen ||
           uintCode == codeIOReturnOffline ||
           uintCode == codeIOReturnNotAttached ||
           uintCode == codeIOReturnDeviceError ||
           uintCode == codeIOReturnNoPower ||
           uintCode == codeIOUSBHostReturnPipeStalled ||
           uintCode == codeIOUSBPipeStalled ||
           uintCode == codeIOUSBTransactionReturned {
            return true
        }

        // Check POSIX error domain
        if nsError.domain == NSPOSIXErrorDomain {
            let posixCode = nsError.code
            if posixCode == 19 /* ENODEV */ ||
               posixCode == 54 /* ECONNRESET */ ||
               posixCode == 6  /* ENXIO */ ||
               posixCode == 58 /* ESHUTDOWN */ ||
               posixCode == 89 /* ECANCELED */ ||
               posixCode == 32 /* EPIPE */ {
                return true
            }
        }

        // Secondary fallback: check localized string for non-standard error wrappers
        let desc = nsError.localizedDescription.lowercased()
        if desc.contains("no device") ||
           desc.contains("not responding") ||
           desc.contains("device detached") ||
           desc.contains("offline") ||
           desc.contains("pipe stalled") ||
           desc.contains("aborted") {
            return true
        }

        return false
    }
}

#if canImport(IOUSBHost)
/// Concrete MTPTransport backed by macOS IOUSBHost framework.
public final class IOUSBHostMTPTransport: MTPTransport {
    private let interface: IOUSBHostInterface
    #if MTP_STARTUP_DIAGNOSTIC
    private let startupDiagnostics: Bool
    #endif
    private let inAddress: UInt8
    private let outAddress: UInt8
    private let bulkInPipe: IOUSBHostPipe
    private let bulkOutPipe: IOUSBHostPipe
    public let bulkOutMaxPacketSize: Int

    private let lifetime: MTPTransportResourceLifetime
    private static let log = Logger(subsystem: "org.macdroidbridge.personal", category: "usb-transport")
    public var resourceCleanupCompleted: Bool { lifetime.cleanupState == .destroyed }

    public init(service: io_service_t, interestHandler: IOUSBHostInterestHandler? = nil,
                finderLease: Int32? = nil, startupDiagnostics: Bool = false) throws {
        let lease = try FinderUSBLease.retain(finderLease)
        // Log allowlisted interface properties
        var properties: Unmanaged<CFMutableDictionary>?
        let propertiesResult = IORegistryEntryCreateCFProperties(service, &properties, kCFAllocatorDefault, 0)
        if propertiesResult == kIOReturnSuccess,
           let registryProperties = properties?.takeRetainedValue() as? [String: Any] {
            let safeKeys = [
                "idVendor", "idProduct", "bInterfaceNumber", "bInterfaceClass",
                "bInterfaceSubClass", "bInterfaceProtocol", "USB Interface Number",
                "USB Interface Class", "USB Interface Subclass", "USB Interface Protocol"
            ]
            let summary = safeKeys.compactMap { key in
                registryProperties[key].map { "\(key)=\($0)" }
            }.joined(separator: ", ")
            Self.log.debug("MTP interface service properties: \(summary, privacy: .public)")
        } else {
            Self.log.debug("MTP interface service properties unavailable (IORegistry result: \(propertiesResult, privacy: .public))")
        }

        var addresses: (input: UInt8, output: UInt8)?
        let (intf, bulkIn, bulkOut, outPacketSize) = try USBInterfaceAcquisitionDiagnostics.acquire(
            createInterface: {
                try IOUSBHostInterface(__ioService: service, options: [], queue: nil,
                                       interestHandler: interestHandler)
            },
            prepareEndpoints: { intf -> (IOUSBHostPipe, IOUSBHostPipe, Int) in
                let confDesc = intf.configurationDescriptor
                let intfDesc = intf.interfaceDescriptor
                var epDesc = IOUSBGetNextEndpointDescriptor(confDesc, intfDesc, nil)
                var descriptors: [MTPBulkEndpoint] = []
                while let desc = epDesc {
                    descriptors.append(MTPBulkEndpoint(address: IOUSBGetEndpointAddress(desc),
                        type: IOUSBGetEndpointType(desc),
                        packetSize: Int(UInt16(littleEndian: desc.pointee.wMaxPacketSize) & 0x07ff)))
                    epDesc = IOUSBGetNextEndpointDescriptor(confDesc, intfDesc,
                        UnsafeRawPointer(desc).assumingMemoryBound(to: IOUSBDescriptorHeader.self))
                }
                guard let input = MTPBulkEndpoint.select(descriptors, input: true) else {
                    throw USBInterfaceAcquisitionFailure.missing(.bulkInEndpointMissing)
                }
                guard let output = MTPBulkEndpoint.select(descriptors, input: false) else {
                    throw USBInterfaceAcquisitionFailure.missing(.bulkOutEndpointMissing)
                }
                let bulkIn: IOUSBHostPipe, bulkOut: IOUSBHostPipe
                do { bulkIn = try intf.copyPipe(withAddress: Int(input.address)) }
                catch {
                    throw USBInterfaceAcquisitionFailure.native(.copyBulkInPipe, error: error,
                        userClientCreated: true, endpointSetupReached: true)
                }
                do { bulkOut = try intf.copyPipe(withAddress: Int(output.address)) }
                catch {
                    throw USBInterfaceAcquisitionFailure.native(.copyBulkOutPipe, error: error,
                        userClientCreated: true, endpointSetupReached: true)
                }
                addresses = (input.address, output.address)
                Self.log.info("stage=usb_endpoints config=\(confDesc.pointee.bConfigurationValue, privacy: .public) interface=\(intfDesc.pointee.bInterfaceNumber, privacy: .public) alt=\(intfDesc.pointee.bAlternateSetting, privacy: .public) bulk_in=\(input.address, format: .hex, privacy: .public) bulk_out=\(output.address, format: .hex, privacy: .public) out_max_packet=\(output.packetSize, privacy: .public)")
                return (bulkIn, bulkOut, output.packetSize)
            },
            destroyInterface: { $0.destroy() }
        )
        guard let addresses else {
            intf.destroy()
            throw MTPDeviceError.sendCommandFailed("Bulk endpoints unavailable")
        }

        self.interface = intf
        #if MTP_STARTUP_DIAGNOSTIC
        self.startupDiagnostics = startupDiagnostics
        #endif
        self.inAddress = addresses.input
        self.outAddress = addresses.output
        self.bulkInPipe = bulkIn
        self.bulkOutPipe = bulkOut
        self.bulkOutMaxPacketSize = outPacketSize
        self.lifetime = MTPTransportResourceLifetime(
            abort: {
                let requests = DispatchGroup()
                requests.enter()
                DispatchQueue.global(qos: .userInitiated).async {
                    _ = try? bulkOut.__abort(with: .asynchronous)
                    requests.leave()
                }
                requests.enter()
                DispatchQueue.global(qos: .userInitiated).async {
                    _ = try? bulkIn.__abort(with: .asynchronous)
                    requests.leave()
                }
                requests.wait()
            },
            destroy: {
                intf.destroy()
                try? lease.close()
            }
        )
        Self.log.debug("Opened MTP bulk pipes with OUT packet size \(outPacketSize, privacy: .public)")
    }

    public func write(data: Data, timeout: TimeInterval) throws {
        try lifetime.performIO {
            let mutableData: NSMutableData? = data.isEmpty ? nil : NSMutableData(data: data)
            var transferred: Int = 0

            do {
                try bulkOutPipe.__sendIORequest(
                    with: mutableData,
                    bytesTransferred: &transferred,
                    completionTimeout: timeout
                )
            } catch {
                Self.logFailure(stage: "usb_bulk_out", error: error, requested: data.count,
                                transferred: transferred, timeout: timeout,
                                endpoint: outAddress, maxPacket: bulkOutMaxPacketSize)
                #if MTP_STARTUP_DIAGNOSTIC
                if startupDiagnostics, MTPTransportErrorClassifier.allowsEndpointStatusProbe(error) {
                    reportFailedOutputStatus()
                }
                #endif
                if MTPTransportErrorClassifier.isTimeout(error) {
                    throw MTPDeviceError.transportTimedOut
                }
                if isTerminalError(error) {
                    throw MTPDeviceError.deviceDisconnected(error.localizedDescription)
                }
                throw MTPDeviceError.sendCommandFailed(error.localizedDescription)
            }
            guard transferred == data.count else {
                Self.log.error("stage=usb_bulk_out address=\(self.outAddress, format: .hex, privacy: .public) direction=out max_packet=\(self.bulkOutMaxPacketSize, privacy: .public) native_status=0 outcome=short_write timer=none requested=\(data.count, privacy: .public) transferred=\(transferred, privacy: .public)")
                #if MTP_STARTUP_DIAGNOSTIC
                if startupDiagnostics { reportFailedOutputStatus() }
                #endif
                throw MTPDeviceError.sendCommandFailed(
                    "Short USB write: expected \(data.count) bytes, transferred \(transferred)"
                )
            }
        }
    }

    public func read(maxSize: Int, timeout: TimeInterval) throws -> Data {
        try lifetime.performIO { try autoreleasepool {
            guard maxSize > 0, maxSize <= MTPBulkMaxPacketSize,
                  let receiveBuffer = NSMutableData(length: maxSize) else {
                throw MTPDeviceError.receiveDataFailed("Invalid bounded USB read size")
            }
            var receivedBytes: Int = 0

            do {
                try bulkInPipe.__sendIORequest(
                    with: receiveBuffer,
                    bytesTransferred: &receivedBytes,
                    completionTimeout: timeout
                )
            } catch {
                Self.logFailure(stage: "usb_bulk_in", error: error, requested: maxSize,
                                transferred: receivedBytes, timeout: timeout, endpoint: inAddress)
                if MTPTransportErrorClassifier.isTimeout(error) {
                    throw MTPDeviceError.transportTimedOut
                }
                if isTerminalError(error) {
                    throw MTPDeviceError.deviceDisconnected(error.localizedDescription)
                }
                throw MTPDeviceError.receiveDataFailed(error.localizedDescription)
            }

            guard receivedBytes >= 0, receivedBytes <= maxSize else {
                throw MTPDeviceError.receiveDataFailed("USB returned invalid byte count")
            }
            return Data(bytes: receiveBuffer.bytes, count: receivedBytes)
        } }
    }

    internal func storageEvents(report: @escaping (String) -> Void) throws -> MTPStorageEvents {
        try MTPStorageEvents(source: passiveEventSource(report: report), lifetime: lifetime, report: report)
    }

    internal func passiveEventSource(report: @escaping (String) -> Void = { _ in }) throws -> MTPInterruptEventSource {
        try MTPInterruptEventSource.make(interface: interface, lifetime: lifetime, reportAbortError: { error in
            Self.logFailure(stage: "usb_interrupt_cancel", error: error, requested: 0, transferred: 0, timeout: 0)
        }, report: report)
    }

    #if MTP_STARTUP_DIAGNOSTIC
    private func reportFailedOutputStatus() {
        // Each endpoint GET_STATUS is a standard EP0 read. A completed control
        // transfer proves EP0 liveness only at that instant.
        for address in [outAddress, inAddress] {
            let request = IOUSBDeviceRequest(bmRequestType: 0x82, bRequest: 0, wValue: 0,
                                             wIndex: UInt16(address).littleEndian,
                                             wLength: UInt16(2).littleEndian)
            let reply = probe(request, stage: "usb_endpoint_status", endpoint: address)
            if let reply, reply.count == 2 {
                Self.log.info("stage=usb_endpoint_status endpoint=\(address, format: .hex, privacy: .public) ep0_live=true halted=\(reply[0] & 1 != 0, privacy: .public)")
            }
        }
        // USB Still Image Capture Device Definition 1.0 §5.2.4.1.
        let request = IOUSBDeviceRequest(bmRequestType: 0xa1, bRequest: 0x67, wValue: 0,
                                         wIndex: 0, wLength: UInt16(8).littleEndian)
        if let reply = probe(request, stage: "ptp_get_device_status", endpoint: 0),
           reply.count >= 4, Int(reply[0]) + Int(reply[1]) * 256 == reply.count {
            let status = UInt16(reply[2]) | UInt16(reply[3]) << 8
            Self.log.info("stage=ptp_get_device_status ep0_live=true code=\(status, format: .hex, privacy: .public)")
        }
    }

    private func probe(_ request: IOUSBDeviceRequest, stage: String, endpoint: UInt8) -> Data? {
        let length = Int(UInt16(littleEndian: request.wLength))
        guard let buffer = NSMutableData(length: length) else { return nil }
        var count = 0
        do {
            try interface.__send(request, data: buffer, bytesTransferred: &count, completionTimeout: 1)
        } catch {
            // A STALL or any failed request leaves the requested state unknown.
            Self.logFailure(stage: stage, error: error, requested: length, transferred: count, timeout: 1,
                            endpoint: endpoint)
            return nil
        }
        guard (0...length).contains(count) else { return nil }
        return Data(bytes: buffer.bytes, count: count)
    }
    #endif

    private static func logFailure(stage: String, error: Error, requested: Int,
                                   transferred: Int, timeout: TimeInterval, endpoint: UInt8 = 0, maxPacket: Int = 0) {
        let host = error as NSError
        let domain: String
        switch host.domain {
        case NSMachErrorDomain: domain = "mach"
        case NSOSStatusErrorDomain: domain = "osstatus"
        case NSPOSIXErrorDomain: domain = "posix"
        default: domain = "other"
        }
        let code = UInt32(truncatingIfNeeded: host.code)
        Self.log.error("stage=\(stage, privacy: .public) outcome=failed domain=\(domain, privacy: .public) code=\(code, format: .hex, privacy: .public) requested=\(requested, privacy: .public) transferred=\(transferred, privacy: .public) timeout_s=\(timeout, privacy: .public) endpoint=\(endpoint, format: .hex, privacy: .public) direction=\(endpoint == 0 ? "control" : (endpoint & 0x80 == 0 ? "out" : "in"), privacy: .public) max_packet=\(maxPacket, privacy: .public) timer=\(MTPTransportErrorClassifier.isTimeout(error) ? "usb-request" : "none", privacy: .public)")
    }

    internal func closeAfterTermination() {
        if !lifetime.close() {
            Self.log.error("stage=usb_close outcome=resources_retained")
            lifetime.waitUntilDestroyed()
        }
    }

    public func abort() {
        lifetime.requestAbort()
    }

    public func close() {
        _ = lifetime.close()
    }

    public func isTerminalError(_ error: Error) -> Bool {
        return MTPTransportErrorClassifier.isTerminal(error)
    }
}
#endif


// Legacy raw mutation exercises are confined to in-memory fixtures. A USB
// transport must instead use the per-operation MTPMutation contract.
protocol MTPOfflineFixture: MTPTransport {
    var simulatedOnly: Bool { get }
}

extension MTPOfflineFixture {
    var simulatedOnly: Bool { true }
}

extension MTPTransport {
    var isOfflineFixture: Bool { (self as? MTPOfflineFixture)?.simulatedOnly == true }
}
