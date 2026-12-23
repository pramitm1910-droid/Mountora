import CryptoKit
import Darwin
import Foundation
import OSLog
#if canImport(IOUSBHost)
import IOUSBHost
#endif

@main
enum PersonalUSBMain {
    private static let log = Logger(subsystem: "org.macdroidbridge.personal", category: "usb-agent")

    #if PERSONAL_METADATA_VALIDATION
    private static let metadataOnly = true
    #else
    private static let metadataOnly = false
    #endif
    private static let metadataOperations: Set<UInt16> = [
        0x1001, 0x1002, 0x1003, 0x1004, 0x1005, 0x1007, 0x1008, 0x9803, 0x9805,
    ]
    #if PERSONAL_READ_ONLY
    private static let downloadOperations = metadataOperations.union([0x101B, 0x95C1])
    #endif

    static func main() {
        signal(SIGPIPE, SIG_IGN)
        do { try run(Array(CommandLine.arguments.dropFirst())) }
        catch USBMutationFence.Failure.reconnect { log.error("stage=storage outcome=reconnect_required"); exit(47) }
        catch PersonalOpenFailure.sendTimeout { log.error("stage=open_session outcome=send_timeout"); exit(49) }
        catch PersonalOpenFailure.responseTimeout { log.error("stage=open_session outcome=response_timeout"); exit(50) }
        catch PersonalOpenFailure.sessionInUse { log.error("stage=open_session outcome=session_in_use"); exit(51) }
        catch PersonalStorageFailure.notReady { log.error("stage=storage outcome=not_ready"); exit(41) }
        catch PersonalStorageFailure.descriptorsUnavailable { log.error("stage=storage outcome=descriptors_unavailable"); exit(48) }
        catch PersonalStorageFailure.ambiguous { log.error("stage=storage outcome=ambiguous"); exit(42) }
        catch PersonalStorageFailure.interrupted { log.error("stage=storage outcome=retry_interrupted"); exit(46) }
        catch USBTargetSelection.Rejection.noTarget { log.error("stage=discovery outcome=no_target"); exit(43) }
        catch USBTargetSelection.Rejection.noInterface { log.error("stage=discovery outcome=interface_not_ready"); exit(43) }
        catch {
            log.error("stage=agent outcome=failed type=\(String(describing: type(of: error)), privacy: .public)")
            FileHandle.standardError.write(Data("Personal USB session stopped\n".utf8))
            exit(2)
        }
    }

    private static func run(_ args: [String]) throws {
        // Local recovery must exit before any USB lease, discovery or session.
        if args.first == "--export-retained" {
            guard args.count == 5 else { exit(64) }
            let version: RetainedCopyExport.Version
            switch args[2] {
            case "original": version = .original
            case "proposed": version = .proposed
            case "quarantined": version = .quarantined
            default: exit(64)
            }
            do {
                try RetainedCopyExport.exportLocal(from: URL(fileURLWithPath: args[1], isDirectory: true),
                    version: version, to: URL(fileURLWithPath: args[3], isDirectory: true), name: args[4])
            } catch RetainedCopyExport.Failure.conflict { exit(65) }
            catch RetainedCopyExport.Failure.busy { exit(66) }
            catch { exit(67) }
            return
        }

        if args == ["--offline-check"] {
            #if PERSONAL_AGENT_TEST
            print("Mock USB test executable")
            #else
            print("Personal Android USB Agent; no synthetic mode")
            #endif
            return
        }
        if args == ["--mode-check"] {
            #if PERSONAL_READ_ONLY
            print("downloads-only")
            #else
            print(metadataOnly ? "metadata-only" : "ordinary")
            #endif
            return
        }
        #if PERSONAL_AGENT_TEST
        if args == ["--verify-open-session"] {
            let faults: [(OrdinaryMockTransport.OpenFault, PersonalOpenFailure, Int)] = [
                (.sendTimeout, .sendTimeout, 0), (.responseTimeout, .responseTimeout, 1),
                (.sessionInUse, .sessionInUse, 1)
            ]
            for (fault, expected, reads) in faults {
                let fixture = OrdinaryMockTransport(storageRoot: true)
                fixture.openFault = fault
                var admitted: [UInt16] = []
                do {
                    _ = try USBWriteSession(personalTransport: fixture, deviceRegistryID: 77,
                        sessionToken: "offline") { operation, _, _ in admitted.append(operation) }
                    throw WriteFailure.conflict
                } catch let failure as PersonalOpenFailure {
                    guard failure == expected, admitted == [0x1002],
                          fixture.requests == [0x1002: 1], fixture.readAttempts == reads
                    else { throw WriteFailure.conflict }
                }
            }
            print("PASS OpenSession failure phases, no retries or unowned CloseSession")
            return
        }
        if args == ["--verify-storage-readiness"] {
            let delays: [TimeInterval] = [0.8, 1.2, 2.0]
            for emptyReplies in 0...4 {
                let fixture = OrdinaryMockTransport(storageRoot: true, emptyStorageReplies: emptyReplies)
                var waits: [TimeInterval] = []
                do {
                    let session = try USBWriteSession(personalTransport: fixture, deviceRegistryID: 77,
                        sessionToken: "offline", readinessWait: { waits.append($0) }) { _, _, _ in }
                    guard emptyReplies < 4 else { throw WriteFailure.conflict }
                    try session.closeNormally()
                } catch PersonalStorageFailure.notReady {
                    guard emptyReplies == 4 else { throw WriteFailure.conflict }
                }
                guard waits == Array(delays.prefix(emptyReplies)),
                      fixture.storageQueries == waits.count + 1,
                      fixture.requests[0x1002] == 1, fixture.requests[0x1003] == 1,
                      fixture.requests[0x1005, default: 0] == (emptyReplies < 4 ? 1 : 0)
                else { throw WriteFailure.conflict }
            }
            let fixture = OrdinaryMockTransport(storageRoot: true, emptyStorageReplies: 1)
            var storageAdmissions = 0
            var waits = 0
            do {
                _ = try USBWriteSession(personalTransport: fixture, deviceRegistryID: 77,
                    sessionToken: "offline", readinessWait: { _ in waits += 1 }) { operation, _, _ in
                    if operation == 0x1004 {
                        storageAdmissions += 1
                        if storageAdmissions == 2 { throw WriteFailure.unavailable }
                    }
                }
                throw WriteFailure.conflict
            } catch PersonalStorageFailure.interrupted {
                guard storageAdmissions == 2, waits == 1, fixture.storageQueries == 1,
                      fixture.requests[0x1002] == 1, fixture.requests[0x1003] == nil
                else { throw WriteFailure.conflict }
            }
            print("PASS initially ready, all three recovery attempts, and exhausted empty storage in one session")
            print("PASS interrupted storage retry ended the lost session without cleanup commands")
            return
        }
        #endif
        guard (3...5).contains(args.count), args[0] == "--serve", args[1].count == 48,
              args[1].utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
              let fd = Int32(args[2]), fd > 2 else { throw WriteFailure.invalidInput }
        let output = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        _ = try GuardedPipe(output, timeout: { 5_000 })  // Reject substituted regular files and sockets.
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) & ~O_NONBLOCK)
        #if PERSONAL_AGENT_TEST
        #if EXPERIMENTAL_LARGE_UPLOAD_REHEARSAL
        let fixture = OrdinaryMockTransport(storageRoot: true, experimentalLarge: true,
                                            capacity: 100_000_000_000)
        let profile = VerifiedLargeUploadProfile(deviceInfoSHA256: SHA256.hash(data: fixture.deviceInfo),
            storage: MockUSBWriteSession.storage, storageVolume: "Fixture", maximumBytes: 100_000_000_000)
        try serve(fixture, registryID: 77, token: args[1], output: output, readinessWait: { _ in }, largeUpload: profile)
        #else
        let environment = ProcessInfo.processInfo.environment
        let catalogCount = Int(environment["MACDROIDBRIDGE_MOCK_DIRECTORY_COUNT"] ?? "") ?? 0
        guard (0...1_000_000).contains(catalogCount) else { throw WriteFailure.invalidInput }
        let fixture = OrdinaryMockTransport(storageRoot: true, emptyStorageReplies: 1,
                                            capacity: 128_000_000_000, catalogCount: catalogCount,
                                            catalogBulk: catalogCount > 0, secondStorage: true)
        if environment["MOUNTORA_OFFLINE_EDIT_COPY"] == "1" { fixture.seedEditCopies() }
        try serve(fixture, registryID: 77, token: args[1], output: output, readinessWait: { _ in })
        #endif
        #elseif canImport(IOUSBHost)
        guard args.count == 5, let expected = UInt64(args[3]), expected != 0,
              let lease = Int32(args[4]), lease > 2, lease != fd,
              let lockPath = FinderUSBLease.path(), FinderUSBLease.claim(lease, at: lockPath)
        else { throw WriteFailure.invalidInput }
        defer { close(lease) }
        try requireExclusiveAgent()
        log.info("stage=discovery outcome=started")
        try CandidateUSBInterface.withPersonalTarget { service, selection in
            guard selection.interfaceID == expected else { throw USBTargetSelection.Rejection.identityChanged }
            log.info("stage=discovery outcome=interface_verified")
            let fence = try USBMutationFence(leasePath: lockPath, registryID: selection.deviceID)
            let termination = MTPUSBTerminationBridge()
            let transport = try IOUSBHostMTPTransport(service: service, interestHandler: termination.interestHandler, finderLease: lease)
            log.info("stage=usb_interface outcome=opened")
            try serve(transport, registryID: selection.deviceID, token: args[1], output: output,
                      termination: termination, localQualification: true, fence: fence,
                      linkRate: CandidateUSBInterface.linkRate(service, deviceID: selection.deviceID))
        }
        #else
        throw WriteFailure.unsupported
        #endif
    }

    private static var disposableMTPUpload: Bool {
        #if MOUNTORA_MTP_UPLOAD_TRIAL
        ProcessInfo.processInfo.environment["MOUNTORA_MTP_UPLOAD_TRIAL"] == "1"
        #else
        false
        #endif
    }

    private static func serve(_ transport: MTPTransport, registryID: UInt64, token: String,
                              output: FileHandle, termination: MTPUSBTerminationBridge? = nil,
                              readinessWait: (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) },
                              largeUpload: VerifiedLargeUploadProfile? = nil,
                              localQualification: Bool = false, fence: USBMutationFence? = nil, linkRate: UInt64? = nil) throws {
        #if PERSONAL_METADATA_VALIDATION
        let admittedCommands = OSAllocatedUnfairLock(initialState: 0)
        defer {
            let count = admittedCommands.withLock { $0 }
            log.notice("stage=metadata_acceptance_native admitted_commands=\(count, privacy: .public)")
        }
        #endif
        let disposable = disposableMTPUpload
        let session = try USBWriteSession(personalTransport: transport, deviceRegistryID: registryID,
                                          sessionToken: token, readinessWait: readinessWait,
                                          milestone: { event in log.info("stage=mtp event=\(event, privacy: .public)") },
                                          verifiedLargeUpload: largeUpload, localQualification: localQualification,
                                          metadataOnly: metadataOnly, disposableMTPUpload: disposable) { operation, _, _ in
            guard termination?.isTerminated != true else { throw WriteFailure.unavailable }
            guard !metadataOnly || metadataOperations.contains(operation) else { throw WriteFailure.readOnly }
            #if PERSONAL_READ_ONLY
            guard downloadOperations.contains(operation) ||
                (disposable && (operation == 0x100C || operation == 0x100D)) else { throw WriteFailure.readOnly }
            #endif
            if let mutation = WriteCommand(rawValue: operation), mutation != .propertyDescriptor {
                try fence?.begin()
            }
            #if PERSONAL_METADATA_VALIDATION
            admittedCommands.withLock { $0 = min($0 + 1, 1_000_000) }
            #endif
        }
        defer { session.disconnect() }
        termination?.bind(stopAdmission: { [weak session] in session?.stopAdmission() },
                          invalidate: { log.info("stage=usb_interface outcome=detached"); exit(44) })
        try CandidateWriteWorker.run(session, output: output, personal: true, linkRate: linkRate, disposableMTPUpload: disposable, mutationSettled: {
            guard session.canRecover(generation: session.generation) else { throw WriteFailure.unavailable }
            try fence?.settled()
        })
        guard session.canRecover(generation: session.generation) else { throw WriteFailure.unavailable }
        try session.closeNormally()
        #if PERSONAL_AGENT_TEST
        if let mock = transport as? OrdinaryMockTransport,
           ProcessInfo.processInfo.environment["MACDROIDBRIDGE_MOCK_DIRECTORY_COUNT"] != nil {
            // GetObjectHandles, GetObjectInfo, GetObjectPropList, GetObjectPropValue.
            let counts = [UInt16(0x1007), 0x1008, 0x9805, 0x9803].map { mock.requests[$0, default: 0] }
            FileHandle.standardError.write(Data("nav=\(counts)\n".utf8))
        }
        #endif
    }

    private static func requireExclusiveAgent() throws {
        for label in ["org.macdroidbridge.agent", "org.macdroidbridge.agent.retryvalidation"] {
            let command = Process(), errors = Pipe()
            command.executableURL = URL(fileURLWithPath: "/bin/launchctl")
            command.arguments = ["print", "gui/\(getuid())/\(label)"]
            command.standardOutput = FileHandle.nullDevice
            command.standardError = errors
            try command.run()
            command.waitUntilExit()
            let report = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            guard command.terminationStatus != 0 && report.contains("Could not find service") else {
                log.error("stage=discovery outcome=competing_agent")
                exit(45)
            }
        }
    }
}
