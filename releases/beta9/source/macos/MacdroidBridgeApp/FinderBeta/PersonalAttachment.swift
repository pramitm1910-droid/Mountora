import Foundation
import IOKit
import CryptoKit

enum PersonalAttachmentObservation: Equatable {
    case absent
    case unavailable
    case competingInterfaces
    case present(key: String, interface: UInt64?)
}

struct PersonalAttachmentAdmission {
    private static let detachConfirmation: TimeInterval = 1.5

    private(set) var key: String?
    private(set) var interface: UInt64?
    var attempted: Bool { attemptedInterface != nil || requiresManualRetry }
    private var attemptedInterface: UInt64?
    private(set) var requiresManualRetry = false
    private var absentSince: TimeInterval?
    private let singleAttempt: Bool
    private var consumedSingleAttempt = false

    init(singleAttempt: Bool = false) {
        self.singleAttempt = singleAttempt
    }

    mutating func observe(_ sample: PersonalAttachmentObservation, at now: TimeInterval) {
        switch sample {
        case .unavailable, .competingInterfaces:
            interface = nil
            absentSince = nil
        case .absent:
            interface = nil
            if let absentSince, now - absentSince >= Self.detachConfirmation {
                key = nil
                attemptedInterface = nil
            } else if absentSince == nil {
                absentSince = now
            }
        case let .present(id, available):
            // A verified replacement can arrive on the poll that would have
            // confirmed detachment. Short mode changes still consume the attempt.
            let returnedAfterDetach = absentSince.map { now - $0 >= Self.detachConfirmation } == true
                && available != nil && available != attemptedInterface
            absentSince = nil
            if key != id || returnedAfterDetach {
                key = id
                attemptedInterface = nil
            }
            interface = available
        }
    }

    mutating func requireStorageRetryByUser() {
        requiresManualRetry = true
    }

    mutating func startupTerminated(on previousInterface: UInt64) {
        requireStorageRetryByUser()
        if interface == previousInterface { interface = nil }
    }

    mutating func admit(automatic: Bool, notifiedInterface: UInt64? = nil) -> UInt64? {
        guard let interface else { return nil }
        if automatic && attempted && notifiedInterface != interface { return nil }
        if singleAttempt {
            guard automatic, !consumedSingleAttempt else { return nil }
            consumedSingleAttempt = true
        }
        requiresManualRetry = false
        attemptedInterface = interface
        return interface
    }
}

/// A USB arrival can authorize one read-only startup after a terminated startup.
/// Snapshot polling and repeated delivery of the same interface cannot grant it.
struct PersonalMTPReattachment {
    static let setting = "mountoraMTPReconnectOnArrival"
    static let waitingTitle = "Phone reconnected · Waiting for it to finish connecting"

    struct Target: Equatable {
        let identity: String
        let key: String
        let interface: UInt64
    }

    private var original: Target?
    private var candidate: Target?
    private var awaitingArrival = false

    mutating func begin(_ target: Target?) {
        original = target
        candidate = nil
        awaitingArrival = false
    }

    mutating func terminated() -> Target? {
        awaitingArrival = original != nil
        return takeArrival()
    }

    mutating func arrived(_ target: Target) -> Target? {
        guard let original, target.interface != original.interface,
              target.identity == original.identity, candidate == nil else { return nil }
        candidate = target
        return takeArrival()
    }

    private mutating func takeArrival() -> Target? {
        guard awaitingArrival, let candidate else { return nil }
        begin(nil)
        return candidate
    }
}

final class PersonalMTPArrivalMonitor {
    private let port: IONotificationPortRef
    private let source: CFRunLoopSource
    private let receive: (UInt64) -> Void
    private var iterator: io_iterator_t = 0

    init?(receive: @escaping (UInt64) -> Void) {
        guard let query = IOServiceMatching("IOUSBHostInterface"),
              let port = IONotificationPortCreate(kIOMainPortDefault) else { return nil }
        guard let source = IONotificationPortGetRunLoopSource(port)?.takeUnretainedValue() else {
            IONotificationPortDestroy(port)
            return nil
        }
        self.port = port
        self.source = source
        self.receive = receive
        (query as NSMutableDictionary)[kIOPropertyMatchKey] = USBTargetSelection.personalInterfaceMatch
        let code = IOServiceAddMatchingNotification(port, kIOFirstMatchNotification, query, { context, iterator in
            guard let context else { return }
            let monitor = Unmanaged<PersonalMTPArrivalMonitor>.fromOpaque(context).takeUnretainedValue()
            PersonalMTPArrivalMonitor.drain(iterator, receive: monitor.receive)
        }, Unmanaged.passUnretained(self).toOpaque(), &iterator)
        guard code == KERN_SUCCESS else { return nil }
        // Arm the notification without treating the initial inventory as arrivals.
        Self.drain(iterator, receive: { _ in })
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
    }

    private static func drain(_ iterator: io_iterator_t, receive: (UInt64) -> Void) {
        while true {
            let service = IOIteratorNext(iterator)
            guard service != 0 else { return }
            var id: UInt64 = 0
            let result = IORegistryEntryGetRegistryEntryID(service, &id)
            IOObjectRelease(service)
            if result == KERN_SUCCESS, id != 0 { receive(id) }
        }
    }

    deinit {
        CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
        if iterator != 0 { IOObjectRelease(iterator) }
        IONotificationPortDestroy(port)
    }
}

enum PersonalAttachmentRegistry {
    private enum ProbeFailure: Error { case invalidInventory }
    private struct Entry {
        let id: UInt64
        let properties: [String: Any]
        let parent: UInt64?
    }

    private static func id(_ service: io_registry_entry_t) -> UInt64? {
        var value: UInt64 = 0
        return IORegistryEntryGetRegistryEntryID(service, &value) == KERN_SUCCESS && value != 0 ? value : nil
    }

    private static func inventory(_ kind: String, imageInterfaces: Bool = false,
                                  adbInterfaces: Bool = false) throws -> [Entry] {
        guard let query = IOServiceMatching(kind) else { throw ProbeFailure.invalidInventory }
        if imageInterfaces { (query as NSMutableDictionary)[kIOPropertyMatchKey] = USBTargetSelection.personalInterfaceMatch }
        if adbInterfaces {
            (query as NSMutableDictionary)[kIOPropertyMatchKey] = [
                "bInterfaceClass": 255, "bInterfaceSubClass": 66, "bInterfaceProtocol": 1]
        }
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, query, &iterator) == KERN_SUCCESS else {
            throw ProbeFailure.invalidInventory
        }
        // IOKit can report a successful match with a null iterator when there
        // are no services. A verified empty inventory must reset detachment.
        guard iterator != 0 else { return [] }
        defer { IOObjectRelease(iterator) }
        var result: [Entry] = []
        while true {
            let service = IOIteratorNext(iterator)
            if service == 0 { break }
            defer { IOObjectRelease(service) }
            var raw: Unmanaged<CFMutableDictionary>?
            guard result.count < 128, let identifier = id(service),
                  IORegistryEntryCreateCFProperties(service, &raw, kCFAllocatorDefault, 0) == KERN_SUCCESS,
                  let properties = raw?.takeRetainedValue() as? [String: Any] else { throw ProbeFailure.invalidInventory }
            var parentID: UInt64?
            if imageInterfaces || adbInterfaces {
                var parent: io_registry_entry_t = 0
                guard IORegistryEntryGetParentEntry(service, kIOServicePlane, &parent) == KERN_SUCCESS,
                      parent != 0 else { throw ProbeFailure.invalidInventory }
                defer { IOObjectRelease(parent) }
                guard IOObjectConformsTo(parent, "IOUSBHostDevice") != 0,
                      let identifier = id(parent) else { throw ProbeFailure.invalidInventory }
                parentID = identifier
            }
            result.append(Entry(id: identifier, properties: properties, parent: parentID))
        }
        guard IOIteratorIsValid(iterator) != 0 else { throw ProbeFailure.invalidInventory }
        return result
    }

    #if PERSONAL_READ_ONLY
    // Bind the selected MTP interface to an ADB sibling on this attachment.
    // Never persist a serial or accept a model name as proof of identity.
    static func compositeIdentity(_ interface: UInt64) -> String? {
        do {
            let images = try inventory("IOUSBHostInterface", imageInterfaces: true)
            let debug = try inventory("IOUSBHostInterface", adbInterfaces: true)
            guard let parent = images.first(where: { $0.id == interface })?.parent,
                  debug.filter({ $0.parent == parent }).count == 1,
                  let phone = try inventory("IOUSBHostDevice").first(where: { $0.id == parent }),
                  let port = phone.properties["locationID"] as? NSNumber, port.uint64Value != 0,
                  let serial = phone.properties["USB Serial Number"] as? String, !serial.isEmpty else { return nil }
            let identity = Data("\(port.stringValue):\(serial)".utf8)
            return SHA256.hash(data: identity).map { String(format: "%02x", $0) }.joined()
        } catch { return nil }
    }
    #endif

    static func reconnectTarget(interface: UInt64) -> PersonalMTPReattachment.Target? {
        guard case let .present(key, selected) = observe(previousKey: nil), selected == interface,
              let images = try? inventory("IOUSBHostInterface", imageInterfaces: true),
              let parent = images.first(where: { $0.id == interface })?.parent,
              let phone = try? inventory("IOUSBHostDevice").first(where: { $0.id == parent }),
              let serial = phone.properties["USB Serial Number"] as? String, !serial.isEmpty else { return nil }
        let digest = SHA256.hash(data: Data("\(key):\(serial)".utf8))
        return PersonalMTPReattachment.Target(identity: digest.map { String(format: "%02x", $0) }.joined(),
                                              key: key, interface: interface)
    }

    /// Read registry descriptors only. This never claims a USB interface.
    static func observe(previousKey: String?) -> PersonalAttachmentObservation {
        do {
            let devices = try inventory("IOUSBHostDevice")
            // The location and vendor remain stable across USB modes. The key
            // is used only for retry fencing and never authorizes USB access.
            func key(_ entry: Entry) -> String? {
                guard let location = entry.properties["locationID"] as? NSNumber, location.uint64Value != 0,
                      let vendor = entry.properties["idVendor"] as? NSNumber else { return nil }
                return "\(location.stringValue):\(vendor.stringValue)"
            }
            let interfaces = try inventory("IOUSBHostInterface", imageInterfaces: true)
            if interfaces.isEmpty {
                if let previousKey, devices.contains(where: { key($0) == previousKey }) {
                    return .present(key: previousKey, interface: nil)
                }
                return .absent
            }
            let selection = try USBTargetSelection.selectPersonal(
                devices: devices.map { try USBTargetSelection.Device(id: $0.id, properties: $0.properties) },
                interfaces: interfaces.map {
                    try USBTargetSelection.Interface(id: $0.id, deviceID: $0.parent ?? 0, properties: $0.properties)
                })
            guard let phone = devices.first(where: { $0.id == selection.deviceID }), let port = key(phone) else {
                return .unavailable
            }
            return .present(key: port, interface: selection.interfaceID)
        } catch USBTargetSelection.Rejection.competingInterface {
            return .competingInterfaces
        } catch { return .unavailable }
    }
}
