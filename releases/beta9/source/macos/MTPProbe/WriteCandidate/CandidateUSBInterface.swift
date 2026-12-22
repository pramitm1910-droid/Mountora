import Foundation
import IOKit
#if canImport(IOUSBHost)
import IOUSBHost

enum CandidateUSBInterface {
    // Use only the negotiated link on this exact interface's USB parent.
    static func linkRate(_ service: io_service_t, deviceID: UInt64) -> UInt64? {
        var parent: io_registry_entry_t = 0
        guard IORegistryEntryGetParentEntry(service, kIOServicePlane, &parent) == KERN_SUCCESS,
              parent != 0 else { return nil }
        defer { IOObjectRelease(parent) }
        guard (try? registryID(parent)) == deviceID,
              let rate = IORegistryEntryCreateCFProperty(parent, "UsbLinkSpeed" as CFString,
                  kCFAllocatorDefault, 0)?.takeRetainedValue() as? NSNumber,
              rate.int64Value > 0 else { return nil }
        return rate.uint64Value
    }

    // A guarded caller supplies an already approved host and private pipe ends.
    // There is no executable entry point or path through the installed Agent.
    static func serve(host: GuardedHardwareHost, sessionToken: String, usbRegistrySerial: String,
                      controlInput: FileHandle, controlOutput: FileHandle) throws {
        let plan = host.plan
        guard let executable = Bundle.main.executableURL else { throw GuardedHostFailure.approval }
        try host.verifyExecutable(executable)
        guard sessionToken.utf8.count >= 32, controlInput.fileDescriptor > 2, controlOutput.fileDescriptor > 2,
              controlInput.fileDescriptor != controlOutput.fileDescriptor else { throw GuardedHostFailure.approval }
        let input = try GuardedPipe(controlInput, timeout: host.pollTimeout)
        let output = try GuardedPipe(controlOutput, timeout: host.pollTimeout)
        try withVerifiedRegistrySerial(expected: usbRegistrySerial) { service, selected, _ in
            guard selected.deviceID == plan.device, selected.interfaceID == plan.interface,
                  selected.interfaceNumber == plan.interfaceNumber else { throw GuardedHostFailure.scope }
            try host.attach(selection: selected)
            try withVerifiedRegistrySerial(expected: usbRegistrySerial) { freshService, fresh, _ in
                guard fresh == selected, try registryID(service) == registryID(freshService) else {
                    throw GuardedHostFailure.scope
                }
                let scope = CandidateWriteScope(deviceRegistryID: plan.device, storage: plan.storage,
                    parent: plan.parent, parentOfRoot: plan.parentOfRoot, folderName: plan.parentName)
                try run(service: freshService, scope: scope, sessionToken: sessionToken, host: host,
                        input: input, output: output, controlOutput: controlOutput)
            }
        }
    }

    struct VerifiedOrdinaryTarget {
        let selection: USBTargetSelection.Selection
        let usbSerial: String
        let mtpSerialSHA256: String
        let storage: UInt32
        let parent: UInt32
        let parentOfRoot: UInt32
        let operations: Set<UInt16>
    }

    // Only the ordinary validation controller may call this after a fresh
    // discovery and receipt claim. The installed Agent has no such entry point.
    static func serveOrdinary(target: VerifiedOrdinaryTarget, manifest: Data, manifestSHA256: String,
                              budget: OrdinaryFinderBudget, sessionToken: String,
                              controlInput: FileHandle, controlOutput: FileHandle,
                              remaining: @escaping () throws -> TimeInterval) throws {
        guard guardedSHA(manifest) == manifestSHA256, sessionToken.utf8.count >= 32,
              !target.usbSerial.isEmpty, !target.mtpSerialSHA256.isEmpty,
              [UInt16(0x100B), 0x100C, 0x100D, 0x101B, 0x9802, 0x9804].allSatisfy(target.operations.contains),
              controlInput.fileDescriptor > 2, controlOutput.fileDescriptor > 2,
              controlInput.fileDescriptor != controlOutput.fileDescriptor else { throw GuardedHostFailure.approval }
        let poll: () throws -> Int32 = {
            let interval = try remaining()
            guard interval.isFinite, interval >= 0.001 else { throw GuardedHostFailure.deadline }
            return Int32(min(interval, 300) * 1000)
        }
        let deadline: () throws -> TimeInterval = { min(5, Double(try poll()) / 1000) }
        let input = try GuardedPipe(controlInput, timeout: poll)
        let output = try GuardedPipe(controlOutput, timeout: poll)
        let boundary = try OrdinaryFinderBoundary(manifest, root: target.parent)
        try withVerifiedRegistrySerial(expected: target.usbSerial) { service, selected, _ in
            guard selected == target.selection else { throw GuardedHostFailure.scope }
            let scope = CandidateWriteScope(deviceRegistryID: selected.deviceID, storage: target.storage,
                parent: target.parent, parentOfRoot: target.parentOfRoot, folderName: "MacdroidBridge-Test")
            let termination = MTPUSBTerminationBridge()
            _ = try deadline()
            let transport = try IOUSBHostMTPTransport(service: service, interestHandler: termination.interestHandler)
            guard !termination.isTerminated else {
                transport.abort()
                transport.close()
                throw WriteFailure.unavailable
            }
            let session = try USBWriteSession(transport: transport, scope: scope, sessionToken: sessionToken,
                expectedSerialSHA256: target.mtpSerialSHA256, operationTimeout: deadline) { opcode, tx, args in
                    guard !termination.isTerminated else { throw WriteFailure.unavailable }
                    _ = try deadline()
                    try budget.admit(opcode, tx, args, cleaning: boundary.isCleaning)
                }
            defer { session.disconnect() }
            termination.bind(stopAdmission: { [weak session] in session?.stopAdmission() },
                             invalidate: { [weak session] in session?.disconnect() })
            guard !termination.isTerminated, target.operations == session.operations else {
                throw GuardedHostFailure.scope
            }
            try CandidateWriteWorker.run(session, output: controlOutput, ordinary: boundary,
                                         guardedInput: input, guardedOutput: output)
            guard boundary.canClose, session.canRecover(generation: session.generation),
                  try session.snapshot().isEmpty else { throw GuardedHostFailure.scope }
            try session.closeNormally()
        }
    }

    private static func run(service: io_service_t, scope: CandidateWriteScope, sessionToken: String,
                            host: GuardedHardwareHost, input: GuardedPipe, output: GuardedPipe,
                            controlOutput: FileHandle) throws {
        try host.checkDeadline()
        let termination = MTPUSBTerminationBridge()
        let transport = try IOUSBHostMTPTransport(service: service, interestHandler: termination.interestHandler)
        var session: USBWriteSession?
        defer {
            if let session { session.disconnect() }
            else { transport.abort(); transport.close() }
        }
        guard !termination.isTerminated else { throw WriteFailure.unavailable }
        let opened = try USBWriteSession(transport: transport, scope: scope, sessionToken: sessionToken,
                                         expectedSerialSHA256: host.plan.serialSHA256, operationTimeout: host.ioTimeout) { opcode, id, parameters in
            guard !termination.isTerminated else { throw WriteFailure.unavailable }
            try host.admit(opcode, id, parameters)
        }
        session = opened
        termination.bind(stopAdmission: { [weak opened] in opened?.stopAdmission() },
                         invalidate: { [weak opened] in opened?.disconnect() })
        guard !termination.isTerminated else { throw WriteFailure.unavailable }
        try CandidateWriteWorker.run(opened, output: controlOutput, host: host, guardedInput: input,
                                     guardedOutput: output)
        guard host.mayClose, opened.canRecover(generation: opened.generation) else { throw GuardedHostFailure.scope }
        try opened.closeNormally()
    }

    private static func registryID(_ entry: io_registry_entry_t) throws -> UInt64 {
        var identifier: UInt64 = 0
        guard IORegistryEntryGetRegistryEntryID(entry, &identifier) == KERN_SUCCESS else {
            throw WriteFailure.unavailable
        }
        return identifier
    }

    private static func properties(_ entry: io_registry_entry_t) throws -> [String: Any] {
        var values: Unmanaged<CFMutableDictionary>?
        guard IORegistryEntryCreateCFProperties(entry, &values, kCFAllocatorDefault, 0) == KERN_SUCCESS,
              let values, let result = values.takeRetainedValue() as? [String: Any] else {
            throw WriteFailure.unavailable
        }
        return result
    }

    private static func withEntries<T>(_ query: CFDictionary, _ action: ([io_service_t]) throws -> T) throws -> T {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, query, &iterator) == KERN_SUCCESS else {
            throw WriteFailure.unavailable
        }
        guard iterator != 0 else { return try action([]) }
        defer { IOObjectRelease(iterator) }
        var services: [io_service_t] = []
        defer { for service in services { IOObjectRelease(service) } }
        while true {
            let entry = IOIteratorNext(iterator)
            if entry == 0 { break }
            services.append(entry)
            guard services.count <= 128 else { throw GuardedHostFailure.scope }
        }
        guard IOIteratorIsValid(iterator) != 0 else { throw WriteFailure.unavailable }
        return try action(services)
    }

    static func withVerifiedRegistrySerial<T>(expected: String,
        _ action: (io_service_t, USBTargetSelection.Selection, String) throws -> T) throws -> T {
        try withSelected { initialService, initial in
            try verifyParent(of: initialService, selection: initial, serial: expected)
            return try withSelected { service, selected in
                guard selected == initial else { throw GuardedHostFailure.scope }
                try verifyParent(of: service, selection: selected, serial: expected)
                return try action(service, selected, expected)
            }
        }
    }

    static func withPersonalTarget<T>(_ action: (io_service_t, USBTargetSelection.Selection) throws -> T) throws -> T {
        try withSelected(personal: true) { service, initial in
            var parent: io_registry_entry_t = 0
            guard IORegistryEntryGetParentEntry(service, kIOServicePlane, &parent) == KERN_SUCCESS,
                  parent != 0 else { throw WriteFailure.unavailable }
            defer { IOObjectRelease(parent) }
            let properties = try properties(parent)
            guard let serial = (properties["USB Serial Number"] ?? properties["SerialNumber"]) as? String,
                  !serial.isEmpty else { throw WriteFailure.conflict }
            let fingerprint = guardedSHA(Data(serial.utf8))
            try verifyParent(of: service, selection: initial, serial: fingerprint)
            return try withSelected(personal: true) { selected, match in
                guard match == initial else { throw WriteFailure.conflict }
                try verifyParent(of: selected, selection: match, serial: fingerprint)
                return try action(selected, match)
            }
        }
    }

    private static func verifyParent(of service: io_service_t, selection: USBTargetSelection.Selection,
                                     serial: String) throws {
        var parent: io_registry_entry_t = 0
        guard IORegistryEntryGetParentEntry(service, kIOServicePlane, &parent) == KERN_SUCCESS, parent != 0 else {
            throw GuardedHostFailure.scope
        }
        defer { IOObjectRelease(parent) }
        guard try registryID(parent) == selection.deviceID, try registryID(service) == selection.interfaceID else {
            throw GuardedHostFailure.scope
        }
        try USBWriteSession.verifyRegistrySerial(properties(parent), expected: serial)
    }

    static func withSelected<T>(personal: Bool = false,
                                _ action: (io_service_t, USBTargetSelection.Selection) throws -> T) throws -> T {
        try withEntries(USBMatchingQueries.devices()) { devices in
            try withEntries(USBMatchingQueries.imageInterfaces(personal: personal)) { interfaces in
                let candidates = try devices.map { try USBTargetSelection.Device(id: registryID($0), properties: properties($0)) }
                let endpoints = try interfaces.map { entry in
                    var parent: io_registry_entry_t = 0
                    guard IORegistryEntryGetParentEntry(entry, kIOServicePlane, &parent) == KERN_SUCCESS else {
                        throw WriteFailure.unavailable
                    }
                    defer { IOObjectRelease(parent) }
                    guard IOObjectConformsTo(parent, "IOUSBHostDevice") != 0 else { throw GuardedHostFailure.scope }
                    return try USBTargetSelection.Interface(id: registryID(entry), deviceID: registryID(parent),
                                                            properties: properties(entry))
                }
                let select = personal ? USBTargetSelection.selectPersonal : USBTargetSelection.select
                let selected = try select(candidates, endpoints)
                guard let position = endpoints.firstIndex(where: { $0.id == selected.interfaceID }) else {
                    throw GuardedHostFailure.scope
                }
                return try action(interfaces[position], selected)
            }
        }
    }
}
#endif
