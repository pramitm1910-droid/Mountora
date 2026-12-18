import Security
import AppKit
import Darwin
import Foundation

struct FinderBetaStatus: Decodable {
    enum State: String, Decodable {
        case ready, sleep, closed
        case uncertainWrite = "uncertain-write"
        case phoneLocked = "phone-locked"
        case modeChanged = "usb-mode-changed"
        case usbLost = "usb-lost"
        case workerExited = "worker-exited"
    }

    let state: State
    let sentToFinder: UInt64
    let uploadForwarded: UInt64?
    let uploadSize: UInt64?
    let pendingEmpty: Bool?
    let deviceName: String?
    let deviceModel: String?
    let usbBitsPerSecond: UInt64?
    let writable: Bool?
    let readBackend: String?
    let uploadTrialOutcome: String?
    let uploadAllocatedHandle: UInt32?
    let uploadAllocatedName: String?
    let uploadDeviceBytes: UInt64?
    let uploadTrialError: String?
    let deleteTrialOutcome: String?
    struct PendingDelete: Decodable {
        let ticket: String
        let name: String
        let path: String
        let size: UInt64
        let seconds: Double
    }
    let deleteTrialPending: PendingDelete?
    var deleteRetryHelp: String? {
        guard state == .ready, deleteTrialOutcome == "expired" else { return nil }
        return "This request expired before removal. Dismiss any Finder error, check that the file is still present, wait three seconds and choose Delete again in Finder. Mountora will ask for a new confirmation."
    }
    let refreshDirectory: [String]?
    struct Storage: Decodable, Equatable {
        let name: String
        let primary: Bool
        let total: UInt64?
        let free: UInt64?

        var detail: String {
            guard let total, let free, free <= total else { return "Capacity unknown" }
            return "\(FinderBetaStatus.bytes(total - free)) used · \(FinderBetaStatus.bytes(free)) available of \(FinderBetaStatus.bytes(total))"
        }
    }
    let volumes: [Storage]?

    init(state: State) {
        self.state = state
        sentToFinder = 0
        uploadForwarded = nil
        uploadSize = nil
        pendingEmpty = nil
        deviceName = nil
        deviceModel = nil
        usbBitsPerSecond = nil
        writable = nil
        readBackend = nil
        uploadTrialOutcome = nil
        uploadAllocatedHandle = nil
        uploadAllocatedName = nil
        uploadDeviceBytes = nil
        uploadTrialError = nil
        deleteTrialOutcome = nil
        deleteTrialPending = nil
        refreshDirectory = nil
        volumes = nil
    }

    var title: String {
        switch state {
        case .ready:
            let mode = writable == false ? "Read-only" : "Read–write"
            let name = deviceName ?? "Finder volume"
            let label = deviceModel.map { name.localizedCaseInsensitiveContains($0) ? name : "\(name) (\($0))" } ?? name
            let title = "\(label) · \(mode)"
            guard let rate = usbBitsPerSecond, rate >= 1_000_000 else { return title }
            return title + " · USB \(rate / 1_000_000) Mb/s"
        case .uncertainWrite: return "Transfer outcome uncertain"
        case .sleep: return "Session stopped for sleep"
        case .phoneLocked: return "Phone locked · Connection stopped"
        case .modeChanged: return "USB mode changed · Connection stopped"
        case .usbLost: return "USB disconnected"
        case .workerExited: return "Transfer service unavailable"
        case .closed: return "Session ended"
        }
    }

    var transfer: String? {
        guard state == .ready else { return nil }
        if let uploadTrialOutcome {
            if uploadTrialOutcome == "receiving", let received = uploadForwarded,
               let total = uploadSize, total > 0 {
                return "Received from Finder: \(Self.bytes(received)) of \(Self.bytes(total))"
            }
            return nil
        }
        if let sent = uploadForwarded, let total = uploadSize, total > 0, sent <= total {
            if sent == total { return "Upload data forwarded · Verifying" }
            return "Forwarded to worker: \(Self.bytes(sent)) of \(Self.bytes(total))"
        }
        if pendingEmpty == true { return "Empty Finder file pending · Keep the original on your Mac" }
        return sentToFinder == 0 ? nil : "Sent to Finder this session: \(Self.bytes(sentToFinder))"
    }

    func recovery(guarded: Bool) -> String {
        if !guarded { return "Eject the synthetic volume. Manual Retry starts a new local session after cleanup." }
        switch state {
        case .uncertainWrite:
            return "Eject the Finder volume if present. Unplug the Android device and wait for clearance before reconnecting. Check the source and destination files before copying again."
        case .phoneLocked, .modeChanged, .usbLost:
            return "Eject the previous Finder volume. Reconnect only after clearance, unlock the Android device, select File Transfer, and allow data access if prompted."
        default:
            return "Eject the Finder volume and wait for the previous session to close. A new guarded connection requires separate authorization."
        }
    }

    private static func bytes(_ count: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(clamping: count), countStyle: .file)
    }
}

enum FinderBetaAppearance: String, CaseIterable {
    case system = "System"
    case light = "Light"
    case dark = "Dark"

    var appearance: NSAppearance? {
        switch self {
        case .system: return nil
        case .light: return NSAppearance(named: .aqua)
        case .dark: return NSAppearance(named: .darkAqua)
        }
    }
}

final class FinderBetaExclusiveLease {
    static var root: URL {
        let system = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        #if PERSONAL_AGENT_TEST
        if let sandbox = ProcessInfo.processInfo.environment["MACDROIDBRIDGE_OFFLINE_MOUNT_ROOT"] {
            let directory = URL(fileURLWithPath: sandbox, isDirectory: true).resolvingSymlinksInPath()
            var info = stat()
            if directory.deletingLastPathComponent().path == system.path,
               directory.lastPathComponent.hasPrefix("m14-finder-"),
               lstat(directory.path, &info) == 0, info.st_uid == geteuid(),
               info.st_mode & S_IFMT == S_IFDIR, info.st_mode & 0o777 == 0o700 {
                return directory
            }
        }
        #endif
        return system
    }
    static func lockURL() throws -> URL {
        guard let path = FinderUSBLease.path() else { throw FinderBetaError.invalidSession }
        return URL(fileURLWithPath: path, isDirectory: false)
    }

    private let fd: Int32

    // The personal Python service receives the read-only lease as its unused
    // stderr descriptor and passes a duplicate to the native USB worker.
    var workerLease: FileHandle { FileHandle(fileDescriptor: fd, closeOnDealloc: false) }

    init() throws {
        let path = try Self.lockURL().path
        guard let opened = FinderUSBLease.acquire(at: path) else { throw FinderBetaError.sessionBusy }
        fd = opened
    }

    deinit { close(fd) }
}

struct FinderBetaMountRecord: Codable, Equatable {
    static let name = ".finder-beta-owner"
    let port: Int
    var host: String? = nil
    let directoryDevice: Int32
    let directoryInode: UInt64
    let firstID: Int32
    let secondID: Int32
    let mountpointDevice: Int32
    let mountpointInode: UInt64

    static func read(from directory: URL) -> Self? {
        let path = directory.appendingPathComponent(name).path
        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == geteuid(), info.st_nlink == 1,
              info.st_mode & S_IFMT == S_IFREG, info.st_mode & 0o777 == 0o600,
              (1...1024).contains(info.st_size),
              let raw = try? file.read(upToCount: 1025), raw.count == info.st_size
        else { return nil }
        return try? JSONDecoder().decode(Self.self, from: raw)
    }

    func write(to directory: URL) throws {
        let path = directory.appendingPathComponent(Self.name).path
        let fd = open(path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw FinderBetaError.invalidSession }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        do {
            try file.write(contentsOf: JSONEncoder().encode(self))
            try file.synchronize()
            let dir = open(directory.path, O_RDONLY | O_NOFOLLOW | O_DIRECTORY | O_CLOEXEC)
            guard dir >= 0 else { throw FinderBetaError.invalidSession }
            defer { close(dir) }
            guard fsync(dir) == 0 else { throw FinderBetaError.invalidSession }
        } catch {
            _ = unlink(path)
            throw error
        }
    }
}

#if PERSONAL_READ_ONLY
enum ADBExecutable {
    private static let rule = #"anchor apple generic and certificate leaf[subject.OU] = "EQHXZ8M8AV" and identifier "adb""#

    static func discover(saved: String?, home: URL) -> URL? {
        let explicit = saved.flatMap { $0.hasPrefix("/") ? URL(fileURLWithPath: $0) : nil }
        let candidates = [explicit, home.appendingPathComponent("Library/Android/sdk/platform-tools/adb"),
            URL(fileURLWithPath: "/opt/homebrew/bin/adb"), URL(fileURLWithPath: "/usr/local/bin/adb")]
        for case let candidate? in candidates {
            if let checked = verified(candidate) { return checked }
        }
        return nil
    }

    static func hasTrustedSignature(_ url: URL) -> Bool {
        var code: SecStaticCode?
        var requirement: SecRequirement?
        guard url.lastPathComponent == "adb",
              (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
              FileManager.default.isExecutableFile(atPath: url.path),
              SecRequirementCreateWithString(rule as CFString, [], &requirement) == errSecSuccess,
              let requirement,
              SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code
        else { return false }
        return SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSStrictValidate), requirement) == errSecSuccess
    }

    static func verified(_ location: URL) -> URL? {
        let url = location.resolvingSymlinksInPath()
        guard hasTrustedSignature(url),
              let result = run(url, ["version"], timeout: 2), result.status == 0,
              result.output.hasPrefix("Android Debug Bridge version ")
        else { return nil }
        return url
    }

    static func run(_ executable: URL, _ arguments: [String], timeout: TimeInterval) -> (status: Int32, output: String)? {
        let task = Process()
        let pipe = Pipe()
        let finished = DispatchSemaphore(value: 0)
        task.executableURL = executable
        task.arguments = arguments
        task.environment = ["PATH": "/usr/bin:/bin", "HOME": NSHomeDirectory(), "LANG": "C"]
        task.standardInput = FileHandle.nullDevice
        task.standardOutput = pipe
        task.standardError = FileHandle.nullDevice
        task.terminationHandler = { _ in finished.signal() }
        do { try task.run() } catch { return nil }
        guard finished.wait(timeout: .now() + timeout) == .success else {
            if task.isRunning { task.terminate() }
            return nil
        }
        guard task.terminationReason == .exit else { return nil }
        let output = (try? pipe.fileHandleForReading.read(upToCount: 4096)) ?? Data()
        return (task.terminationStatus, String(decoding: output, as: UTF8.self))
    }
}

enum DownloadFeedback {
    static func fileLabel(_ path: String) -> String {
        let name = (path as NSString).lastPathComponent
        let clean = name.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0)
            && !CharacterSet.newlines.contains($0) }
        let text = String(String.UnicodeScalarView(clean)).prefix(40)
        return text.isEmpty ? "Selected file" : String(text)
    }

    static func progress(_ value: UInt8) -> String? {
        switch value {
        case 0...99: return "Staging on Mac · \(value)%"
        case 100: return "Checking SHA-256 and saving on Mac…"
        default: return nil
        }
    }

    static func result(_ code: Int32, exited: Bool) -> String {
        guard exited else { return "Interrupted · Check the Mac folder before retrying" }
        switch code {
        case 0: return "Saved on Mac · SHA-256 verified"
        case 3: return "File exists · Choose another Mac folder"
        case 4: return "Cancelled · Check the Mac folder before retrying"
        case 5: return "Check the Android file path, access and USB connection"
        case 6: return "Incomplete or changed · Keep the original and retry"
        case 7: return "Free space on the Mac or choose another folder"
        case 8: return "Check permissions or choose a writable Mac folder"
        case 10: return "ADB unauthorized · Unlock Android and approve the USB debugging prompt"
        case 11: return "ADB offline · Reconnect the USB cable and retry"
        case 12: return "ADB disconnected · Connect an Android device with USB debugging enabled"
        case 13: return "Multiple ADB devices · Connect only the intended Android device"
        case 14: return "ADB unavailable · Check Google’s Platform-Tools installation and USB connection"
        default: return "Check USB authorization and the Mac folder before retrying"
        }
    }
}
#endif
