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
        catch PersonalSessionOpenFailure.sendTimedOut {
            log.error("stage=mtp_open_session outcome=bulk_out_timeout")
            exit(51)
        }
        catch PersonalSessionOpenFailure.responseTimedOut {
            log.error("stage=mtp_open_session outcome=response_timeout")
            exit(49)
        }
        catch PersonalSessionOpenFailure.rejected(let code) {
            log.error("stage=mtp_open_session outcome=rejected code=\(code, format: .hex, privacy: .public)")
            exit(50)
        }
        catch StartupStorageFailure.empty { log.info("stage=storage outcome=empty_waiting_for_manual_retry"); exit(41) }
        catch StartupStorageFailure.emptyCloseUnconfirmed { log.error("stage=storage outcome=empty_close_unconfirmed"); exit(55) }
        catch CandidateWriteWorker.Termination.readSessionLost {
            log.info("stage=usb_interface outcome=read_session_lost")
            exit(44)
        }
        catch StartupStorageFailure.terminated { log.info("stage=storage outcome=attachment_ended"); exit(44) }
        catch StartupStorageFailure.transport { log.error("stage=storage outcome=transport_failed"); exit(46) }
        catch StartupStorageFailure.invalidReply { log.error("stage=storage outcome=invalid_reply"); exit(53) }
        catch StartupStorageFailure.rejected(let code) {
            log.error("stage=storage outcome=rejected code=\(code, format: .hex, privacy: .public)")
            exit(54)
        }
        catch PersonalStorageFailure.descriptorsUnavailable { log.error("stage=storage outcome=descriptors_unavailable"); exit(48) }
        catch PersonalStorageFailure.ambiguous { log.error("stage=storage outcome=ambiguous"); exit(42) }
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
            let version: MTPMutation.Version
            switch args[2] {
            case "original": version = .original
            case "proposed": version = .proposed
            case "quarantined": version = .quarantined
            default: exit(64)
            }
            do {
                try MTPMutation.exportLocal(from: URL(fileURLWithPath: args[1], isDirectory: true),
                    version: version, to: URL(fileURLWithPath: args[3], isDirectory: true), name: args[4])
            } catch MTPMutation.Failure.conflict { exit(65) }
            catch MTPMutation.Failure.busy { exit(66) }
            catch { exit(67) }
            return
        }
        #if MTP_STARTUP_DIAGNOSTIC
        if args.count == 2, args[0] == "--observe-storage-events", let expected = UInt64(args[1]), expected != 0 {
            try requireExclusiveAgent()
            try CandidateUSBInterface.withPersonalTarget { service, selection in
                guard selection.deviceID == expected, let path = FinderUSBLease.path() else {
                    throw USBTargetSelection.Rejection.identityChanged
                }
                let lease = try FinderUSBLease.retain()
                _ = try USBMutationFence(leasePath: path, registryID: selection.deviceID)
                let termination = MTPUSBTerminationBridge()
                let transport = try IOUSBHostMTPTransport(service: service, interestHandler: termination.interestHandler,
                                                         finderLease: lease.fileDescriptor)
                let source = try transport.passiveEventSource()
                let window = MTPPassiveStorageWindow(source: source)
                func record(_ event: String) {
                    log.notice("stage=passive_storage uptime_s=\(ProcessInfo.processInfo.systemUptime, privacy: .public) event=\(event, privacy: .public)")
                }
                termination.bind(stopAdmission: { source.cancel() }, invalidate: { record("usb_terminated") })
                record("usb_attachment_claimed")
                do {
                    try USBWriteSession.inspectStorageEvents(transport, registryID: selection.deviceID,
                                                             window: window, terminated: { termination.isTerminated },
                                                             report: record)
                } catch MTPPassiveStorageWindow.Failure.callbackPending {
                    record("cancel_deadline_exceeded_resources_retained")
                    window.retainUntilCallback()
                    record("delayed_callback_arrived")
                    throw MTPPassiveStorageWindow.Failure.callbackPending
                }
            }
            return
        }
        if args.count == 2, args[0] == "--inspect-startup", let expected = UInt64(args[1]), expected != 0 {
            try requireExclusiveAgent()
            try CandidateUSBInterface.withPersonalTarget { service, selection in
                guard selection.deviceID == expected, let path = FinderUSBLease.path() else {
                    throw USBTargetSelection.Rejection.identityChanged
                }
                let lease = try FinderUSBLease.retain()
                _ = try USBMutationFence(leasePath: path, registryID: selection.deviceID)
                log.info("stage=discovery outcome=interface_verified")
                let transport = try IOUSBHostMTPTransport(service: service,
                    finderLease: lease.fileDescriptor, startupDiagnostics: true)
                log.info("stage=usb_interface outcome=opened")
                try USBWriteSession.inspectStartup(transport, registryID: selection.deviceID) {
                    log.info("stage=mtp event=\($0, privacy: .public)")
                }
            }
            return
        }
        #endif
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
        if args == ["--verify-storage-readiness"] {
            for empty in [false, true] {
                let fixture = OrdinaryMockTransport(storageRoot: true, emptyStorageReplies: empty ? 1 : 0)
                do {
                    let session = try USBWriteSession(personalTransport: fixture, deviceRegistryID: 77,
                                                     sessionToken: "offline") { _, _, _ in }
                    guard !empty else { throw WriteFailure.conflict }
                    try session.closeNormally()
                } catch StartupStorageFailure.empty {
                    guard empty else { throw WriteFailure.conflict }
                }
                guard fixture.storageQueries == 1, fixture.requests[0x1002] == 1,
                      fixture.requests[0x1003] == 1,
                      fixture.requests[0x1005, default: 0] == (empty ? 0 : 1)
                else { throw WriteFailure.conflict }
            }
            print("PASS one storage inventory and one owned CloseSession for valid empty storage")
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
        try serve(fixture, registryID: 77, token: args[1], output: output, largeUpload: profile)
        #else
        let environment = ProcessInfo.processInfo.environment
        let catalogCount = Int(environment["MACDROIDBRIDGE_MOCK_DIRECTORY_COUNT"] ?? "") ?? 0
        guard (0...1_000_000).contains(catalogCount) else { throw WriteFailure.invalidInput }
        let downloadExtraFiles = Int(environment["MOUNTORA_MOCK_DOWNLOAD_EXTRA_FILES"] ?? "") ?? 0
        guard (0...2_000).contains(downloadExtraFiles) else { throw WriteFailure.invalidInput }
        let fixture = OrdinaryMockTransport(storageRoot: true,
                                            capacity: 128_000_000_000, catalogCount: catalogCount,
                                            catalogBulk: catalogCount > 0, secondStorage: true,
                                            downloadFixture: disposableMTPUpload,
                                            collision: environment["MOUNTORA_MOCK_COLLISION"],
                                            downloadExtraFiles: downloadExtraFiles)
        if disposableMTPUpload && environment["MOUNTORA_MOCK_CORRUPT"] == "1" { fixture.corruptReadback = true }
        defer {
            if disposableMTPUpload {
                let operations: [UInt16] = [0x100C, 0x100D, 0x100B]
                let counts = operations.map { fixture.requests[$0, default: 0] }
                FileHandle.standardError.write(Data("mtp_fixture_send_info_data_delete=\(counts)\n".utf8))
                FileHandle.standardError.write(Data("mtp_fixture_received_bytes=\(fixture.receivedUploadBytes)\n".utf8))
            }
        }
        try serve(fixture, registryID: 77, token: args[1], output: output)
        #endif
        #elseif canImport(IOUSBHost)
        guard !disposableMTPUpload else { throw WriteFailure.readOnly }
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
            let events = try transport.storageEvents { event in
                log.info("stage=mtp event=\(event, privacy: .public)")
            }
            let serving = OSAllocatedUnfairLock(initialState: false)
            termination.bind(stopAdmission: { [weak events] in
                events?.readiness.terminate()
                events?.observer.terminate()
            }, invalidate: { [weak events, weak transport] in
                guard serving.withLock({ $0 }) else { return }
                // Signal the host before waiting for USB cancellation. The
                // reply pipe is independent of the retained interface lease.
                try? output.close()
                events?.stopAndDrain()
                transport?.closeAfterTermination()
                log.info("stage=usb_interface outcome=detached")
                exit(44)
            })
            do {
                try serve(transport, registryID: selection.deviceID, token: args[1], output: output,
                          termination: termination, storageEvents: events, localQualification: true, fence: fence,
                          linkRate: CandidateUSBInterface.linkRate(service, deviceID: selection.deviceID),
                          workerReady: { serving.withLock { $0 = true } })
            } catch where termination.isTerminated {
                events.stopAndDrain()
                transport.closeAfterTermination()
                throw StartupStorageFailure.terminated
            }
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
                              storageEvents: MTPStorageEvents? = nil,
                              largeUpload: VerifiedLargeUploadProfile? = nil,
                              localQualification: Bool = false, fence: USBMutationFence? = nil, linkRate: UInt64? = nil,
                              workerReady: () -> Void = {}) throws {
        #if PERSONAL_METADATA_VALIDATION
        let admittedCommands = OSAllocatedUnfairLock(initialState: 0)
        defer {
            let count = admittedCommands.withLock { $0 }
            log.notice("stage=metadata_acceptance_native admitted_commands=\(count, privacy: .public)")
        }
        #endif
        let disposable = disposableMTPUpload
        let session = try USBWriteSession(personalTransport: transport, deviceRegistryID: registryID,
                                          sessionToken: token,
                                          milestone: { event in log.info("stage=mtp event=\(event, privacy: .public)") },
                                          verifiedLargeUpload: largeUpload, localQualification: localQualification,
                                          metadataOnly: metadataOnly, disposableMTPUpload: disposable, storageEvents: storageEvents) { operation, _, _ in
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
        defer {
            storageEvents?.stopAndDrain()
            session.disconnect()
        }
        workerReady()
        guard termination?.isTerminated != true else { throw StartupStorageFailure.terminated }
        try CandidateWriteWorker.run(session, output: output, personal: true, linkRate: linkRate,
                                     disposableMTPUpload: disposable, endLostReadSession: termination != nil,
                                     mutationSettled: {
            guard session.canRecover(generation: session.generation) else { throw WriteFailure.unavailable }
            try fence?.settled()
        })
        storageEvents?.stopAndDrain()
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
