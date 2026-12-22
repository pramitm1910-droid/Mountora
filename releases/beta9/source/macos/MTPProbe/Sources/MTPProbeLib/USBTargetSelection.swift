import Foundation
import CoreFoundation

/// Pure registry-descriptor policy. Never opens USB or issues protocol commands.
public enum USBTargetSelection {
    // Only the observed Edge 60 Fusion file-transfer personality. Match
    // ordinary cameras too so a competing interface still blocks selection.
    private static let edgeVendor = 0x22B8
    private static let edgeProduct = 0x2E82
    private static let edgeModel = "motorola edge 60 fusion"
    public static var personalInterfaceMatch: [[String: Any]] {
        [
            ["bInterfaceClass": 6],
            ["idVendor": edgeVendor, "idProduct": edgeProduct, "USB Product Name": edgeModel,
             "bInterfaceClass": 255, "bInterfaceSubClass": 255, "bInterfaceProtocol": 0,
             "bInterfaceNumber": 0, "bAlternateSetting": 0, "bNumEndpoints": 3, "kUSBString": "MTP"]
        ]
    }

    public enum Rejection: Error, Equatable {
        case malformedDescriptor, noTarget, multipleTargets, noInterface
        case competingInterface, unexpectedDescriptor, identityChanged
    }
    public struct Device {
        public let id: UInt64
        public let vendor: Int
        public let product: Int
        fileprivate let productName: String?
        public init(id: UInt64, properties: [String: Any]) throws {
            guard id != 0 else { throw Rejection.malformedDescriptor }
            self.id = id
            productName = properties["USB Product Name"] as? String
            vendor = try integer(properties, "idVendor", maximum: 65535)
            product = try integer(properties, "idProduct", maximum: 65535)
        }
    }
    public struct Interface {
        public let id: UInt64
        public let deviceID: UInt64
        public let number: Int
        public let interfaceClass: Int
        public let subclass: Int
        public let protocolCode: Int
        public let advertisedVendor: Int?
        public let advertisedProduct: Int?
        fileprivate let edgeMTP: Bool
        public init(id: UInt64, deviceID: UInt64, properties: [String: Any]) throws {
            guard id != 0, deviceID != 0 else { throw Rejection.malformedDescriptor }
            self.id = id; self.deviceID = deviceID
            number = try integer(properties, "bInterfaceNumber", maximum: 255)
            interfaceClass = try integer(properties, "bInterfaceClass", maximum: 255)
            subclass = try integer(properties, "bInterfaceSubClass", maximum: 255)
            protocolCode = try integer(properties, "bInterfaceProtocol", maximum: 255)
            advertisedVendor = try properties["idVendor"].map { _ in try integer(properties, "idVendor", maximum: 65535) }
            advertisedProduct = try properties["idProduct"].map { _ in try integer(properties, "idProduct", maximum: 65535) }
            if interfaceClass == 255 && subclass == 255 && protocolCode == 0 && number == 0 &&
                advertisedVendor == edgeVendor && advertisedProduct == edgeProduct &&
                properties["USB Product Name"] as? String == edgeModel && properties["kUSBString"] as? String == "MTP" {
                let alternate = try integer(properties, "bAlternateSetting", maximum: 255)
                let endpoints = try integer(properties, "bNumEndpoints", maximum: 255)
                edgeMTP = alternate == 0 && endpoints == 3
            } else {
                edgeMTP = false
            }
        }
    }
    public struct Selection: Equatable {
        public let deviceID: UInt64
        public let interfaceID: UInt64
        public let interfaceNumber: Int
    }
    private static func integer(_ properties: [String: Any], _ key: String, maximum: Int) throws -> Int {
        guard let n = properties[key] as? NSNumber,
              CFGetTypeID(n) != CFBooleanGetTypeID(),
              n.doubleValue.isFinite, n.doubleValue >= 0,
              n.doubleValue <= Double(maximum), n.doubleValue.rounded() == n.doubleValue else {
            throw Rejection.malformedDescriptor
        }
        return n.intValue
    }
    public static func select(devices: [Device], interfaces: [Interface]) throws -> Selection {
        try validateInventory(devices, interfaces)
        let targets = devices.filter { $0.vendor == 0x04E8 && $0.product == 0x6860 }
        guard !targets.isEmpty else { throw Rejection.noTarget }
        guard targets.count == 1 else { throw Rejection.multipleTargets }
        let interface = try uniqueImageInterface(interfaces)
        guard interface.deviceID == targets[0].id else { throw Rejection.competingInterface }
        return try validate(interface, parent: targets[0])
    }

    /// Production discovers one eligible MTP candidate and binds it to its
    /// actual registry parent. The worker still verifies MTP before mounting.
    public static func selectPersonal(devices: [Device], interfaces: [Interface]) throws -> Selection {
        try validateInventory(devices, interfaces)
        let interface = try uniqueImageInterface(interfaces)
        guard let parent = devices.first(where: { $0.id == interface.deviceID }) else { throw Rejection.noTarget }
        return try validate(interface, parent: parent, personal: true)
    }

    private static func validateInventory(_ devices: [Device], _ interfaces: [Interface]) throws {
        guard Set(devices.map(\.id)).count == devices.count,
              Set(interfaces.map(\.id)).count == interfaces.count else { throw Rejection.malformedDescriptor }
    }

    private static func uniqueImageInterface(_ interfaces: [Interface]) throws -> Interface {
        // The registry adapter supplies all image-class interfaces, including
        // competing PTP devices. No enumeration order or fallback is accepted.
        guard !interfaces.isEmpty else { throw Rejection.noInterface }
        guard interfaces.count == 1 else { throw Rejection.competingInterface }
        return interfaces[0]
    }

    private static func validate(_ interface: Interface, parent target: Device, personal: Bool = false) throws -> Selection {
        let standard = interface.interfaceClass == 6 && interface.subclass == 1 && interface.protocolCode == 1
        let edge = personal && interface.edgeMTP && target.vendor == edgeVendor &&
            target.product == edgeProduct && target.productName == edgeModel
        guard standard || edge else {
            throw Rejection.unexpectedDescriptor
        }
        guard interface.advertisedVendor.map({ $0 == target.vendor }) ?? true,
              interface.advertisedProduct.map({ $0 == target.product }) ?? true else {
            throw Rejection.identityChanged
        }
        return Selection(deviceID: target.id, interfaceID: interface.id, interfaceNumber: interface.number)
    }
    /// An agent-owned worker may only open the device instance that triggered its launch.
    public static func requireDeviceID(_ actual: UInt64, expected: UInt64) throws {
        guard actual != 0, expected != 0, actual == expected else { throw Rejection.identityChanged }
    }
    /// The opening callback is never reached for missing, changed or ambiguous identity.
    public static func withSelection<T>(devices: [Device], interfaces: [Interface],
                                        expected: Selection? = nil,
                                        open: (Selection) throws -> T) throws -> T {
        let selected = try select(devices: devices, interfaces: interfaces)
        guard expected == nil || expected == selected else { throw Rejection.identityChanged }
        return try open(selected)
    }
}
