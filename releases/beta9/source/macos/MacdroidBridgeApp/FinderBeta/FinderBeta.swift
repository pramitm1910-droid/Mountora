import AppKit
import Darwin
import Foundation
import OSLog
import os
import NetFS
#if PERSONAL_READ_ONLY
import Security
#endif

private let mountLog = Logger(subsystem: "org.macdroidbridge.personal", category: "finder")

enum FinderBetaError: Error {
    case invalidSession, mountDenied, mountTimedOut, unexpectedVolume, ejectFailed, volumeBusy, serviceUnavailable, sessionBusy
}

private final class FinderMountAttempt: Sendable {
    private struct State {
        var status: Int32?
        var cancelled = false
    }
    private let state = OSAllocatedUnfairLock(initialState: State())
    private let settledSignal = DispatchSemaphore(value: 0)

    var settled: Bool { state.withLock { $0.cancelled || $0.status != nil } }
    var status: Int32? { state.withLock { $0.status } }

    func complete(_ status: Int32) {
        state.withLock { $0.status = status }
        settledSignal.signal()
    }

    func wait(seconds: Int) {
        if !settled { _ = settledSignal.wait(timeout: .now() + .seconds(seconds)) }
    }

    func cancel(_ request: AsyncRequestID) {
        // NetFS owns the opaque token. Passing its value to the cancellation
        // queue lets the app bound the wait even if cancellation itself stalls.
        let address = UInt(bitPattern: request)
        DispatchQueue.global(qos: .userInitiated).async {
            guard let request = AsyncRequestID(bitPattern: address), NetFSMountURLCancel(request) == 0 else { return }
            self.state.withLock { $0.cancelled = true }
            self.settledSignal.signal()
        }
    }
}

private struct PendingFinderMount: Error {
    let volume: FinderVolume
}

struct FinderEndpoint: Codable {
    let port: Int
    let password: String
    let host: String?

    static func loopbackHost(_ host: String?) -> String? {
        guard let host else { return "127.0.0.1" }
        if host == "127.0.0.1" { return host }
        return host.range(of: #"\A[a-z0-9](?:[a-z0-9-]{0,46}[a-z0-9])?\.localhost\z"#,
                          options: .regularExpression) == nil ? nil : host
    }

    var url: URL? {
        guard (1024...65535).contains(port), password.utf8.count == 48,
              password.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
              let host = Self.loopbackHost(host) else { return nil }
        return URL(string: "http://\(host):\(port)/")
    }
}

struct FinderVolume {
    private static let mountTableLock = NSLock()
    private static let prefix = "macdroid-finder-beta-"
    let endpoint: FinderEndpoint
    let directory: URL
    let mountpoint: URL
    let deleteTrial: Bool
    let uploadTrial: Bool
    let renameTrial: Bool
    let mkdirTrial: Bool
    private let originalDevice: dev_t
    private let originalInode: ino_t
    private let directoryDevice: dev_t
    private let directoryInode: ino_t
    private var opening: FinderMountAttempt?
    private var mountedID: fsid_t?
    private var receipt: FinderBetaMountRecord?
    var isReadOnly: Bool {
        // The recovery-only service advertises DAV class 1. Finder Duplicate
        // needs a writable mount only in the separate copy-enabled build.
        #if MOUNTORA_RENAME_TRIAL && MOUNTORA_LARGE_ADB_UPLOAD
        if renameTrial { return false }
        #endif
        return !(uploadTrial || mkdirTrial)
    }

    init(_ endpoint: FinderEndpoint, deleteTrial: Bool = false, uploadTrial: Bool = false, renameTrial: Bool = false, mkdirTrial: Bool = false) throws {
        guard endpoint.url != nil else { throw FinderBetaError.invalidSession }
        self.deleteTrial = deleteTrial
        self.uploadTrial = uploadTrial
        self.renameTrial = renameTrial
        self.mkdirTrial = mkdirTrial
        let temp = FinderBetaExclusiveLease.root
        var template = Array(temp.appendingPathComponent(Self.prefix + "XXXXXX").path.utf8CString)
        guard let text = template.withUnsafeMutableBufferPointer({ buffer in
            mkdtemp(buffer.baseAddress!).flatMap { String(validatingCString: $0) }
        }) else { throw FinderBetaError.invalidSession }
        directory = URL(fileURLWithPath: text, isDirectory: true)
        mountpoint = directory.appendingPathComponent("Android", isDirectory: true)
        do {
            var parent = stat()
            guard lstat(directory.path, &parent) == 0, Self.isPrivate(parent) else {
                throw FinderBetaError.invalidSession
            }
            directoryDevice = parent.st_dev
            directoryInode = parent.st_ino
            try FileManager.default.createDirectory(at: mountpoint, withIntermediateDirectories: false,
                                                     attributes: [.posixPermissions: 0o700])
            var info = stat()
            guard lstat(mountpoint.path, &info) == 0, info.st_uid == geteuid(),
                  info.st_mode & S_IFMT == S_IFDIR, info.st_mode & 0o777 == 0o700
            else { throw FinderBetaError.invalidSession }
            originalDevice = info.st_dev
            originalInode = info.st_ino
            self.endpoint = endpoint
        } catch {
            _ = rmdir(mountpoint.path)
            _ = rmdir(directory.path)
            throw error
        }
    }

    mutating func mount() throws {
        var info = stat()
        guard let endpointURL = endpoint.url, mountedID == nil, opening == nil,
              lstat(mountpoint.path, &info) == 0, info.st_dev == originalDevice,
              info.st_ino == originalInode, (try FileManager.default.contentsOfDirectory(atPath: mountpoint.path)).isEmpty
        else { throw FinderBetaError.invalidSession }
        let open = CFDictionaryCreateMutableCopy(nil, 0, [
            kNetFSAllowLoopbackKey as String: true,
            kNAUIOptionKey as String: kNAUIOptionNoUI as String,
        ] as CFDictionary)!
        #if MOUNTORA_DELETE_TRIAL || MOUNTORA_MKDIR_TRIAL
        let flags = MNT_NODEV | MNT_NOSUID | MNT_NOEXEC | (isReadOnly ? MNT_RDONLY : 0)
        #elseif PERSONAL_METADATA_VALIDATION || PERSONAL_READ_ONLY
        let flags = MNT_NODEV | MNT_NOSUID | MNT_NOEXEC | MNT_RDONLY
        #else
        let flags = MNT_NODEV | MNT_NOSUID | MNT_NOEXEC
        #endif
        let options = CFDictionaryCreateMutableCopy(nil, 0, [
            kNetFSMountAtMountDirKey as String: true,
            kNetFSMountFlagsKey as String: NSNumber(value: flags),
        ] as CFDictionary)!
        #if M14_MOUNT_HELPER
        // The separately pinned guarded helper retains its existing
        // supervisor-controlled mount and lease lifecycle.
        var paths: Unmanaged<CFArray>?
        mountLog.info("stage=netfs outcome=request")
        let result = NetFSMountURLSync(endpointURL as CFURL, mountpoint as CFURL,
                                       "finder" as CFString, endpoint.password as CFString, open, options, &paths)
        if let paths { _ = paths.takeRetainedValue() }
        #else
        let attempt = FinderMountAttempt()
        var request: AsyncRequestID?
        mountLog.info("stage=netfs outcome=request")
        let submitted = NetFSMountURLAsync(endpointURL as CFURL, mountpoint as CFURL,
                                          "finder" as CFString, endpoint.password as CFString,
                                          open, options, &request, DispatchQueue.global(qos: .userInitiated)) {
            status, _, _ in attempt.complete(status)
        }
        guard submitted == 0 else {
            mountLog.error("stage=netfs outcome=rejected status=\(submitted, privacy: .public)")
            throw FinderBetaError.mountDenied
        }
        opening = attempt
        attempt.wait(seconds: 20)
        guard let result = attempt.status else {
            mountLog.error("stage=netfs outcome=opening_timeout")
            if let request {
                attempt.cancel(request)
                attempt.wait(seconds: 2)
            }
            throw FinderBetaError.mountTimedOut
        }
        #endif
        guard result == 0 else {
            mountLog.error("stage=netfs outcome=rejected status=\(result, privacy: .public)")
            throw FinderBetaError.mountDenied
        }
        let deadline = ProcessInfo.processInfo.systemUptime + 3
        var verified = matchingMount()
        while verified == nil && ProcessInfo.processInfo.systemUptime < deadline {
            Thread.sleep(forTimeInterval: 0.05)
            verified = matchingMount()
        }
        guard let mounted = verified else { throw FinderBetaError.unexpectedVolume }
        try adopt(mounted)
        guard mounted.f_flags & UInt32(MNT_RDONLY) == UInt32(flags & MNT_RDONLY),
              mounted.f_flags & UInt32(flags) == UInt32(flags) else {
            throw FinderBetaError.mountDenied
        }
        opening = nil
        mountLog.info("stage=netfs outcome=owned_mount_verified")
    }

    private mutating func adopt(_ mounted: statfs) throws {
        var parent = stat()
        guard lstat(directory.path, &parent) == 0, Self.isPrivate(parent),
              parent.st_dev == directoryDevice, parent.st_ino == directoryInode else {
            throw FinderBetaError.invalidSession
        }
        let record = FinderBetaMountRecord(port: endpoint.port, host: endpoint.host, directoryDevice: parent.st_dev,
            directoryInode: parent.st_ino, firstID: mounted.f_fsid.val.0, secondID: mounted.f_fsid.val.1,
            mountpointDevice: originalDevice, mountpointInode: originalInode)
        try record.write(to: directory)
        receipt = record
        mountedID = mounted.f_fsid
    }

    private struct Mount {
        let path: URL
        let source: String
        let fs: statfs
    }

    private static func mounts(webDAVOnly: Bool = true) -> [Mount]? {
        mountTableLock.lock()
        defer { mountTableLock.unlock() }
        var table: UnsafeMutablePointer<statfs>?
        let count = getmntinfo(&table, MNT_NOWAIT)
        guard count > 0, let table else { return nil }
        return (0..<Int(count)).compactMap { index in
            var fs = table[index]
            let type = withUnsafeBytes(of: &fs.f_fstypename) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
            guard !webDAVOnly || type == "webdav" else { return nil }
            let source = withUnsafeBytes(of: &fs.f_mntfromname) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
            let location = withUnsafeBytes(of: &fs.f_mntonname) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
            // Keep the kernel path. Standardizing an offline WebDAV path can
            // resolve /private/var and /var differently after the service exits.
            return Mount(path: URL(fileURLWithPath: location, isDirectory: true),
                         source: source, fs: fs)
        }
    }

    static func allowsExportDestination(_ path: String) -> Bool {
        guard let mounts = mounts(webDAVOnly: false) else { return false }
        func normalized(_ path: String) -> String {
            var result = path
            for (alias, target) in [("/System/Volumes/Data", ""), ("/var", "/private/var"),
                                    ("/tmp", "/private/tmp"), ("/etc", "/private/etc")] {
                if result == alias || result.hasPrefix(alias + "/") {
                    result = target + result.dropFirst(alias.count)
                }
            }
            return (result.isEmpty ? "/" : result).lowercased()
        }
        let candidate = normalized(path)
        return !mounts.contains { mount in
            let boundary = normalized(mount.path.path)
            return candidate == boundary || (boundary != "/" && candidate.hasPrefix(boundary + "/"))
        }
    }

    private static func matchesOrigin(_ source: String, port: Int, host: String?) -> Bool {
        guard let host = FinderEndpoint.loopbackHost(host) else { return false }
        let address = "\(host):\(port)"
        return [address, "http://" + address, "http://finder@" + address, "finder@" + address]
            .contains { source == $0 || source == $0 + "/" }
    }

    func hasMountpointPath(_ path: URL) -> Bool {
        path.lastPathComponent == mountpoint.lastPathComponent &&
            path.deletingLastPathComponent().standardizedFileURL.path == directory.standardizedFileURL.path
    }

    private func targetsMountpoint(_ path: URL) -> Bool {
        // Compare only the private local directory and the leaf name. A dead
        // WebDAV endpoint must never be consulted to prove mount ownership.
        guard hasMountpointPath(path) else { return false }
        let parent = path.deletingLastPathComponent()
        var info = stat()
        return lstat(parent.path, &info) == 0 && Self.isPrivate(info)
            && info.st_dev == directoryDevice && info.st_ino == directoryInode
    }

    private func matchingMount() -> statfs? {
        Self.mounts()?.first {
            targetsMountpoint($0.path) && Self.matchesOrigin($0.source, port: endpoint.port, host: endpoint.host)
        }?.fs
    }

    private static func isPrivate(_ info: stat) -> Bool {
        info.st_uid == geteuid() && info.st_mode & S_IFMT == S_IFDIR && info.st_mode & 0o777 == 0o700
    }

    static func recoverStaleMounts(holding _: FinderBetaExclusiveLease) throws {
        let root = FinderBetaExclusiveLease.root.standardizedFileURL
        guard let mounts = mounts() else { throw FinderBetaError.unexpectedVolume }
        for mount in mounts {
            let directory = mount.path.deletingLastPathComponent()
            guard mount.path.lastPathComponent == "Android",
                  directory.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL.path == root.path,
                  directory.lastPathComponent.hasPrefix(prefix) else { continue }
            var info = stat()
            guard lstat(directory.path, &info) == 0, isPrivate(info),
                  let record = FinderBetaMountRecord.read(from: directory),
                  info.st_dev == record.directoryDevice, info.st_ino == record.directoryInode,
                  matchesOrigin(mount.source, port: record.port, host: record.host),
                  mount.fs.f_fsid.val.0 == record.firstID, mount.fs.f_fsid.val.1 == record.secondID
            else { throw FinderBetaError.unexpectedVolume }
            guard unmount(mount.path.path, 0) == 0 else { throw FinderBetaError.ejectFailed }
            try removeMountDirectory(mount.path, directory: directory, record: record)
        }
    }

    private static func removeMountDirectory(_ path: URL, directory: URL,
                                             record: FinderBetaMountRecord) throws {
        var base = stat(), mount = stat()
        guard lstat(directory.path, &base) == 0, isPrivate(base), base.st_dev == record.directoryDevice,
              base.st_ino == record.directoryInode, lstat(path.path, &mount) == 0, isPrivate(mount),
              mount.st_dev == record.mountpointDevice, mount.st_ino == record.mountpointInode,
              FinderBetaMountRecord.read(from: directory) == record,
              rmdir(path.path) == 0, unlink(directory.appendingPathComponent(FinderBetaMountRecord.name).path) == 0,
              rmdir(directory.path) == 0
        else { throw FinderBetaError.ejectFailed }
    }

    var awaitingOpeningCleanup: Bool { opening != nil }

    var isMounted: Bool {
        guard var first = mountedID, let fs = matchingMount() else { return false }
        var second = fs.f_fsid
        return withUnsafeBytes(of: &first) { left in withUnsafeBytes(of: &second) { left.elementsEqual($0) } }
    }

    @discardableResult
    func refreshDirectory(_ parts: [String], matching expectedName: String? = nil) -> Int? {
        if let expectedName {
            guard !expectedName.isEmpty, expectedName != ".", expectedName != "..",
                  !expectedName.contains("/"), !expectedName.contains("\\"),
                  expectedName.utf8.count <= 255, !expectedName.utf8.contains(0) else { return nil }
        }
        guard parts.first == "Phone", parts.count <= 18,
              parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." &&
                  $0.utf8.count <= 255 && !$0.utf8.contains(0) && !$0.contains("/") && !$0.contains("\\") }),
              var expected = mountedID, isMounted else { return nil }
        let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        var fd = open(mountpoint.path, flags)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        for part in parts {
            let child = openat(fd, part, flags)
            guard child >= 0 else { return nil }
            close(fd)
            fd = child
        }
        var fs = statfs()
        guard fstatfs(fd, &fs) == 0 else { return nil }
        let matches = withUnsafeBytes(of: &expected) { left in
            withUnsafeBytes(of: &fs.f_fsid) { left.elementsEqual($0) }
        }
        guard matches, let stream = opendirFromDuplicate(fd) else { return nil }
        defer { closedir(stream) }
        // Enumerating this owned DAV directory refreshes webdavfs attributes.
        var count = 0
        var found = expectedName == nil
        while count < 4096 {
            errno = 0
            guard let entry = readdir(stream) else { return errno == 0 && found && count > 0 ? count : nil }
            if let expectedName {
                let name = withUnsafePointer(to: &entry.pointee.d_name) {
                    $0.withMemoryRebound(to: CChar.self, capacity: 1024) { String(validatingCString: $0) }
                }
                if name == expectedName {
                    var info = stat()
                    found = fstatat(fd, expectedName, &info, AT_SYMLINK_NOFOLLOW) == 0 &&
                        info.st_mode & S_IFMT == S_IFREG
                }
            }
            count += 1
        }
        return nil
    }

    private func opendirFromDuplicate(_ fd: Int32) -> UnsafeMutablePointer<DIR>? {
        let copy = dup(fd)
        guard copy >= 0 else { return nil }
        guard let stream = fdopendir(copy) else {
            close(copy)
            return nil
        }
        return stream
    }

    mutating func eject() throws {
        if let opening {
            // A failed cancellation must not release the lease or let a
            // second attempt race the original kernel mount.
            guard opening.settled, let table = Self.mounts() else { throw FinderBetaError.ejectFailed }
            let atTarget = table.filter { targetsMountpoint($0.path) }
            guard atTarget.count <= 1 else { throw FinderBetaError.ejectFailed }
            if let visible = atTarget.first {
                guard Self.matchesOrigin(visible.source, port: endpoint.port, host: endpoint.host) else {
                    throw FinderBetaError.ejectFailed
                }
                if mountedID == nil { try adopt(visible.fs) }
                guard isMounted else { throw FinderBetaError.ejectFailed }
            }
        }
        if isMounted {
            if unmount(mountpoint.path, 0) != 0 {
                if errno == EBUSY { throw FinderBetaError.volumeBusy }
                throw FinderBetaError.ejectFailed
            }
        }
        try finishUnmounted()
    }

    mutating func finishUnmounted() throws {
        // A workspace event is advisory. Require an empty kernel mount-table
        // slot, including other filesystem types, before touching the path.
        guard let table = Self.mounts(webDAVOnly: false),
              !table.contains(where: { hasMountpointPath($0.path) })
        else { throw FinderBetaError.ejectFailed }
        if let receipt {
            try Self.removeMountDirectory(mountpoint, directory: directory, record: receipt)
        } else {
            var info = stat()
            guard lstat(mountpoint.path, &info) == 0, Self.isPrivate(info), info.st_dev == originalDevice,
                  info.st_ino == originalInode, rmdir(mountpoint.path) == 0, rmdir(directory.path) == 0
            else { throw FinderBetaError.ejectFailed }
        }
        receipt = nil
        mountedID = nil
        opening = nil
    }
}

final class FinderBetaMenu: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var item: NSStatusItem?
    private let status = NSMenuItem(title: "Synthetic session stopped", action: nil, keyEquivalent: "")
    private var storageMenuItems: [NSMenuItem] = []
    private var displayedStorage: [FinderBetaStatus.Storage]?
    private let transfer = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private var guardedEjectRequested = false
    private let downloadWarning = NSMenuItem(title: "Transfer incomplete · Check the saved file", action: nil, keyEquivalent: "")
    private var downloadVerification: FinderBetaStatus.DownloadVerification?
    private var verifiedDownloadItem: NSMenuItem?
    private var verifiedDownloadJob: VerifiedDownloadJob?

    private var volume: FinderVolume?
    private var process: Process?
    private var commands: FileHandle?
    private var replies: FileHandle?
    private var busy = false
    private var monitor: Timer?
    private var startItem: NSMenuItem!
    private var retryItem: NSMenuItem!
    private var appearanceItems: [NSMenuItem] = []
    // A status refresh holds directory descriptors and uses the worker pipes.
    // Drain it before unmounting or closing those pipes.
    private let volumeQueue = DispatchQueue(label: "org.mountora.finder.volume", qos: .utility)
    private var sampling = false
    #if PERSONAL_READ_ONLY
    private enum ConnectionMode: String, CaseIterable {
        case standard = "Standard (MTP)"
        case advanced = "Advanced (ADB)"
        case hybrid = "Hybrid (MTP + ADB)"
    }
    private static let modeKey = "mountoraConnectionMode"
    private static let adbKey = "mountoraADBExecutable"
    private var connectionMode = ConnectionMode(rawValue:
        UserDefaults.standard.string(forKey: FinderBetaMenu.modeKey) ?? "") ?? .standard
    private var connectionItem: NSMenuItem!
    private var configureADBItem: NSMenuItem!
    private var modeItems = [NSMenuItem]()
    private var adbDownloadItem: NSMenuItem!
    #if MOUNTORA_LOCAL_EDIT
    private var localEditItem: NSMenuItem!
    private var localEditRecoveryItem: NSMenuItem!
    #endif
    private var adbTask: Process?
    private var advancedTarget: (URL, String)?
    private var advancedAttempt: String?
    private var lastADBProbe: Double = 0
    #endif
    private var menuVisible = false
    #if MOUNTORA_MKDIR_TRIAL
    private var mkdirTrialItem: NSMenuItem!
    #if MOUNTORA_TREE_TRIAL
    private var cancelTreeItem: NSMenuItem!
    #endif
    #endif
    #if MOUNTORA_UPLOAD_TRIAL
    private var uploadTrialItem: NSMenuItem!
    #endif
    #if MOUNTORA_DELETE_TRIAL
    private var deleteTrialItem: NSMenuItem!
    #if MOUNTORA_RENAME_TRIAL
    private var renameTrialItem: NSMenuItem!
    #if MOUNTORA_LARGE_ADB_UPLOAD
    private var copyAndroidItem: NSMenuItem!
    private var copyAndroidTask: URLSessionDataTask?
    #endif
    #endif
    private var lastFileOperationTicket: String?
    #endif
    private var retryAvailable = false
    private var sleeping = false
    private var quitPending = false
    #if MOUNTORA_UPDATER
    private var checkingUpdates = false
    private var updateHandoff = false
    private var unsettledUpdateSession = false
    private var checkUpdatesItem: NSMenuItem?
    #endif
    private var openItem: NSMenuItem!
    private var ejectItem: NSMenuItem!
    private var deferredEjectItem: NSMenuItem!
    private var ejectDeadline: TimeInterval?
    private var ejectRetryTimer: Timer?
    private var ejectSawBusyVolume = false
    private var disconnectedMountpoint: URL?
    private var observedExternalUnmount = false
    #if PERSONAL_AGENT_TEST
    private var simulateBusyEject = false
    #endif
    private var recoveryItem: NSMenuItem!
    #if MOUNTORA_RENAME_TRIAL
    private var renameRecoveryItem: NSMenuItem!
    #endif
    private var largeUploadItem: NSMenuItem?
    private var largeUploadTask: URLSessionUploadTask?
    private var sessionStatus = FinderBetaStatus(state: .closed)
    private var sessionFailed = false
    private let guardedEndpoint: FinderEndpoint?
    private let lease: FinderBetaExclusiveLease
    private var control = Data()
    #if PERSONAL_USE
    private static let safetyVersion = 2
    private static let safetyKey = "finderBetaSafetyNoticeVersion"
    #if PERSONAL_METADATA_VALIDATION || PERSONAL_READ_ONLY
    private var safetyReviewed = true
    #else
    private var safetyReviewed = UserDefaults.standard.integer(forKey: FinderBetaMenu.safetyKey) == FinderBetaMenu.safetyVersion
    #endif
    private var safetyItem: NSMenuItem!
    #if PERSONAL_METADATA_VALIDATION || MOUNTORA_ONE_MTP_ATTEMPT
    private var attachment = PersonalAttachmentAdmission(singleAttempt: true)
    #else
    private var attachment = PersonalAttachmentAdmission()
    #endif
    private var attachmentTimer: Timer?
    private var mtpArrivalMonitor: PersonalMTPArrivalMonitor?
    private var mtpReattachment = PersonalMTPReattachment()
    private var scanningAttachment = false
    private var mountedInterface: UInt64?
    private var lastAttachment: PersonalAttachmentObservation?
    #if PERSONAL_AGENT_TEST
    private var simulatedAttachment: PersonalAttachmentObservation?
    private var failNextTestMount = false
    private var testMountAttempts = 0
    #endif
    #endif
    #if PERSONAL_USE
    private static let personal = true
    #else
    private static let personal = false
    #endif

    init(lease: FinderBetaExclusiveLease, guardedEndpoint: FinderEndpoint? = nil) {
        self.lease = lease
        self.guardedEndpoint = guardedEndpoint
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let bar = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        let menuIcon = Bundle.main.url(forResource: "MenuBarTemplate", withExtension: "png")
            .flatMap { NSImage(contentsOf: $0) }
        menuIcon?.size = NSSize(width: 18, height: 18)
        menuIcon?.isTemplate = true
        bar.button?.image = menuIcon ?? NSImage(systemSymbolName: "externaldrive.connected.to.line.below",
                                                accessibilityDescription: "Mountora")
        bar.button?.setAccessibilityLabel("Mountora")
        let menu = NSMenu()
        menu.autoenablesItems = false
        #if PERSONAL_USE
        if Self.recoveryOnly {
            _ = add("Export Retained MTP Copy…", #selector(exportRetainedCopy), to: menu)
            _ = add("Quit Mountora", #selector(quit), to: menu)
            bar.menu = menu
            item = bar
            return
        }
        #endif
        menu.delegate = self
        status.isEnabled = false
        menu.addItem(status)
        transfer.isEnabled = false
        transfer.isHidden = true
        menu.addItem(transfer)
        menu.addItem(.separator())
        startItem = add(Self.personal ? "Connect Android" : "Start Synthetic Session", #selector(start), to: menu)
        startItem.isHidden = guardedEndpoint != nil
        retryItem = add("Manual Retry", #selector(start), to: menu)
        #if PERSONAL_READ_ONLY
        let connection = NSMenuItem(title: "Connection Mode", action: nil, keyEquivalent: "")
        connectionItem = connection
        let modes = NSMenu()
        modes.autoenablesItems = false
        modes.addItem(withTitle: "Connection Help…", action: #selector(connectionHelp), keyEquivalent: "").target = self
        modes.addItem(.separator())
        for mode in ConnectionMode.allCases {
            modeItems.append(add(mode.rawValue, #selector(selectConnectionMode(_:)), to: modes))
        }
        connection.submenu = modes
        menu.addItem(connection)
        configureADBItem = add("Choose ADB Executable…", #selector(configureADB), to: menu)
        adbDownloadItem = add("Download by Android Path…", #selector(adbDownload), to: menu)
        #if MOUNTORA_LOCAL_EDIT
        localEditItem = add("Prepare Local Edit Copy…", #selector(prepareLocalEdit), to: menu)
        localEditRecoveryItem = add("Recover Local Edit…", #selector(recoverLocalEdit), to: menu)
        #endif
        #endif
        openItem = add("Open in Finder", #selector(openFinder), to: menu)
        if Self.personal {
            downloadWarning.isHidden = true
            menu.addItem(downloadWarning)
            menu.addItem(NSMenuItem(title: "Files over 16 MiB stream directly · Verify saved copies",
                                   action: nil, keyEquivalent: ""))
            verifiedDownloadItem = add("Download a Verified Copy…", #selector(downloadVerifiedCopy), to: menu)
            _ = add("Verify Saved Finder Copy…", #selector(verifySavedFinderCopy), to: menu)
        }
        ejectItem = add("Eject", #selector(eject), to: menu)
        deferredEjectItem = add("Eject When Idle", #selector(toggleDeferredEject), to: menu)
        #if MOUNTORA_DELETE_TRIAL
        deleteTrialItem = add("Why is Finder deletion unavailable?", #selector(confirmDeleteTrial), to: menu)
        #endif
        #if MOUNTORA_UPLOAD_TRIAL
        uploadTrialItem = add("Enable Disposable Finder Uploads…", #selector(confirmUploadTrial), to: menu)
        #endif
        #if MOUNTORA_RENAME_TRIAL
        #if MOUNTORA_LARGE_ADB_UPLOAD
        renameTrialItem = add("Finder Copy and Recovery…", #selector(confirmRenameTrial), to: menu)
        copyAndroidItem = add("Copy Android Item…", #selector(copyAndroidFile), to: menu)
        #else
        renameTrialItem = add("Inspect Previous Rename or Move…", #selector(confirmRenameTrial), to: menu)
        #endif
        #endif
        #if MOUNTORA_MKDIR_TRIAL
        #if MOUNTORA_TREE_TRIAL
        mkdirTrialItem = add("Prepare One Finder Folder Copy…", #selector(confirmMkdirTrial), to: menu)
        cancelTreeItem = add("Cancel Folder Copy", #selector(cancelTree), to: menu)
        #else
        mkdirTrialItem = add("Enable Finder Folder Creation…", #selector(confirmMkdirTrial), to: menu)
        #endif
        #endif
        #if PERSONAL_USE
        _ = add("Export Retained MTP Copy…", #selector(exportRetainedCopy), to: menu)
        #endif
        recoveryItem = add("Recovery Steps", #selector(showRecovery), to: menu)
        #if MOUNTORA_RENAME_TRIAL
        renameRecoveryItem = add("Inspect Android Rename or Move…", #selector(showRenameRecovery), to: menu)
        #endif
        let appearance = NSMenuItem(title: "Appearance", action: nil, keyEquivalent: "")
        let options = NSMenu()
        for choice in FinderBetaAppearance.allCases {
            appearanceItems.append(add(choice.rawValue, #selector(changeAppearance(_:)), to: options))
        }
        appearance.submenu = options
        menu.addItem(appearance)
        #if MOUNTORA_UPDATER && (!PERSONAL_READ_ONLY || MOUNTORA_BETA4)
        if guardedEndpoint == nil {
            checkUpdatesItem = add("Check for Updates…", #selector(checkForUpdates), to: menu)
        }
        #endif
        _ = add("About and Legal Information", #selector(showLegal), to: menu)
        #if PERSONAL_USE
        #if !PERSONAL_METADATA_VALIDATION && !PERSONAL_READ_ONLY
        largeUploadItem = add("Upload a Verified Copy…", #selector(uploadLargeFile), to: menu)
        #endif
        safetyItem = add("Review Write Safety", #selector(reviewWriteSafety), to: menu)
        #endif
        _ = add("Quit Mountora", #selector(quit), to: menu)
        let workspace = NSWorkspace.shared.notificationCenter
        workspace.addObserver(self, selector: #selector(willSleep(_:)), name: NSWorkspace.willSleepNotification, object: nil)
        workspace.addObserver(self, selector: #selector(didWake(_:)), name: NSWorkspace.didWakeNotification, object: nil)
        workspace.addObserver(self, selector: #selector(volumeDidUnmount(_:)),
                              name: NSWorkspace.didUnmountNotification, object: nil)
        applyAppearance(FinderBetaAppearance(rawValue: UserDefaults.standard.string(forKey: "finderBetaAppearance") ?? "") ?? .system)
        bar.menu = menu
        item = bar
        refreshActions()
        if let endpoint = guardedEndpoint { mountGuarded(endpoint) }
        #if PERSONAL_USE
        if guardedEndpoint == nil {
            status.title = safetyReviewed ? "Waiting for Android File Transfer" : "Review write safety to connect"
            #if PERSONAL_READ_ONLY
            if connectionMode == .advanced { status.title = "Checking Android USB authorization…" }
            #endif
            beginAttachmentMonitoring()
        }
        #endif
    }

    @objc private func showLegal() {
        guard let page = Bundle.main.url(forResource: "index", withExtension: "html", subdirectory: "Legal") else {
            notice("Legal information is missing from this copy.")
            return
        }
        NSWorkspace.shared.open(page)
    }

    #if PERSONAL_READ_ONLY
    private var modeSwitchAllowed: Bool {
        #if MOUNTORA_UPDATER
        guard !updateHandoff else { return false }
        #endif
        return guardedEndpoint == nil && volume == nil && process == nil && !busy && !sleeping &&
            !quitPending && !sampling && adbTask == nil && sessionStatus.state != .uncertainWrite
    }

    @objc private func selectConnectionMode(_ sender: NSMenuItem) {
        guard let next = ConnectionMode(rawValue: sender.title), next != connectionMode else { return }
        guard modeSwitchAllowed else {
            notice("Finish any transfer and eject the Finder volume before changing connection mode.")
            return
        }
        transfer.isHidden = true
        transfer.title = ""
        connectionMode = next
        UserDefaults.standard.set(next.rawValue, forKey: Self.modeKey)
        sessionFailed = false
        advancedTarget = nil
        advancedAttempt = nil
        lastADBProbe = 0
        status.title = next == .advanced ? "Checking Android USB authorization…" : "Waiting for Android File Transfer"
        beginAttachmentMonitoring()
        refreshActions()
        observeAttachment()
    }

    @objc private func connectionHelp() {
        #if MOUNTORA_DELETE_TRIAL
        let scope = "Rename, move and deletion are unavailable on shared storage. Make those changes on the phone."
        #else
        let scope = "Downloads only."
        #endif
        notice("""
        Standard · Unlock Android, use a data cable, select File Transfer and allow access. Open in Finder. USB debugging is unnecessary.

        Advanced · Authorize this Mac for USB debugging, then open Android shared storage in Finder. Mountora looks for Google’s adb in standard installation locations.

        Hybrid · Connect as in Standard. Authorized ADB can assist eligible reads. Finder still works over MTP when ADB is unavailable.

        \(scope) Cancel Finder copies in Finder. Mountora stages files up to 16 MiB before sending them to Finder. Larger files stream directly. A larger copy may appear complete after a connection failure even if the saved bytes are incomplete or incorrect. Use Verify Saved Finder Copy to compare a local file with the last complete single-response download. For automatic verification of a file or folder, use Download a Verified Copy. Keep the Android original until verification succeeds.

        Hardware qualification covers Samsung Galaxy S24 FE (SM-S721B) and the development Apple silicon Mac. Other devices and Macs remain unqualified. Android shared storage writes remain unqualified. Use a local edit copy.
        """)
    }

    @objc private func configureADB() {
        guard modeSwitchAllowed else {
            notice("Finish the current transfer and eject before choosing ADB.")
            return
        }
        busy = true
        defer { busy = false; refreshActions() }
        let picker = NSOpenPanel()
        picker.message = "Choose Google’s adb from Android SDK Platform-Tools."
        picker.prompt = "Use ADB"
        guard picker.runModal() == .OK, let selection = picker.url else { return }
        guard let verified = ADBExecutable.verified(selection) else {
            notice("Choose an intact, executable Google-signed copy of adb.")
            return
        }
        UserDefaults.standard.set(verified.path, forKey: Self.adbKey)
        advancedAttempt = nil
        lastADBProbe = 0
    }

    private func verifiedADB() -> URL? {
        let saved = UserDefaults.standard.string(forKey: Self.adbKey)
        let verified = ADBExecutable.discover(saved: saved, home: FileManager.default.homeDirectoryForCurrentUser)
        return verified
    }

    private func showMissingADB() {
        let alert = NSAlert()
        alert.messageText = "Android Platform-Tools required"
        alert.informativeText = "Download the free SDK Platform-Tools for Mac from Google. Extract the platform-tools folder into ~/Library/Android/sdk, or use Choose ADB Executable in Mountora to select its adb."
        alert.addButton(withTitle: "Open Google’s Platform-Tools Page")
        alert.addButton(withTitle: "Close")
        if alert.runModal() == .alertFirstButtonReturn,
           let page = URL(string: "https://developer.android.com/tools/releases/platform-tools") {
            NSWorkspace.shared.open(page)
        }
    }

    @objc private func adbDownload() {
        if let adbTask {
            if adbTask.isRunning { adbTask.terminate() }
            return
        }
        guard connectionMode == .advanced, modeSwitchAllowed, let resources = Bundle.main.resourceURL else { return }
        busy = true
        refreshActions()
        defer {
            if adbTask == nil { busy = false; refreshActions() }
        }
        guard let adb = verifiedADB() else { showMissingADB(); return }
        let python = resources.appendingPathComponent("PythonRuntime/bin/python3")
        let script = resources.appendingPathComponent("adb_download.py")
        let state = ADBExecutable.run(python, ["-I", "-S", "-B", script.path, adb.path, "--device-state"], timeout: 5)
        guard let state, state.status == 0 else {
            notice(DownloadFeedback.result(state?.status ?? 14, exited: true))
            return
        }
        let prompt = NSAlert()
        prompt.messageText = "Download from Android"
        prompt.informativeText = "Enter the full path in shared storage. Mountora checks SHA-256 and keeps existing Mac files."
        let field = NSTextField(string: "/storage/emulated/0/Download/")
        field.frame.size = NSSize(width: 380, height: 24)
        prompt.accessoryView = field
        prompt.window.initialFirstResponder = field
        prompt.addButton(withTitle: "Choose Destination…")
        prompt.addButton(withTitle: "Cancel")
        guard prompt.runModal() == .alertFirstButtonReturn else { return }
        let folder = NSOpenPanel()
        folder.canChooseFiles = false
        folder.canChooseDirectories = true
        folder.prompt = "Download"
        guard folder.runModal() == .OK, let destination = folder.url,
              ADBExecutable.hasTrustedSignature(adb), !sleeping, !quitPending else { return }
        let task = Process()
        task.executableURL = resources.appendingPathComponent("PythonRuntime/bin/python3")
        task.arguments = ["-I", "-S", "-B", resources.appendingPathComponent("adb_download.py").path,
                          adb.path, destination.path, "--progress"]
        task.environment = ["PATH": "/usr/bin:/bin", "HOME": NSHomeDirectory(), "LANG": "en_US.UTF-8"]
        let events = Pipe()
        task.standardOutput = events
        task.standardError = FileHandle.nullDevice
        let file = DownloadFeedback.fileLabel(field.stringValue)
        do {
            let input = try Self.commandPipe()
            let path = Data(field.stringValue.utf8)
            guard path.count < Int(PATH_MAX), !path.contains(10), !path.contains(13) else {
                notice("Enter a single valid Android file path.")
                return
            }
            try input.fileHandleForWriting.write(contentsOf: path)
            try input.fileHandleForWriting.close()
            task.standardInput = input
            let output = events.fileHandleForReading
            output.readabilityHandler = { [weak self, weak task] handle in
                // One byte per changed percentage, at most 101 per file.
                guard let last = handle.availableData.last else {
                    handle.readabilityHandler = nil
                    return
                }
                guard let title = DownloadFeedback.progress(last) else { return }
                DispatchQueue.main.async { [weak self, weak task] in
                    guard let self, let task, self.adbTask === task else { return }
                    self.status.title = title
                }
            }
            task.terminationHandler = { [weak self] process in
                output.readabilityHandler = nil
                DispatchQueue.main.async {
                    guard let self, self.adbTask === process else { return }
                    self.adbTask = nil
                    self.busy = false
                    self.status.title = DownloadFeedback.result(process.terminationStatus,
                                                                exited: process.terminationReason == .exit)
                    self.refreshActions()
                }
            }
            try task.run()
            adbTask = task
            transfer.title = file
            transfer.isHidden = false
            status.title = "Checking Android source and SHA-256…"
            refreshActions()
        } catch {
            events.fileHandleForReading.readabilityHandler = nil
            notice("Could not start ADB. Check your Platform Tools installation.")
        }
    }
    #if MOUNTORA_LOCAL_EDIT
    @objc private func prepareLocalEdit() {
        guard connectionMode == .advanced, modeSwitchAllowed, let target = advancedTarget else { return }
        busy = true
        refreshActions()
        let prompt = NSAlert()
        prompt.messageText = "Prepare a local edit copy"
        prompt.informativeText = "Enter the Finder path to one Android document up to 16 MiB. Mountora verifies the bytes and keeps a separate original. Atomic save to this Android storage is not supported. Your editor changes stay on this Mac."
        let path = NSTextField(string: "Phone/Download/")
        path.frame.size = NSSize(width: 380, height: 24)
        prompt.accessoryView = path
        prompt.window.initialFirstResponder = path
        prompt.addButton(withTitle: "Choose Mac Folder…")
        prompt.addButton(withTitle: "Cancel")
        guard prompt.runModal() == .alertFirstButtonReturn else { finishLocalEdit(); return }
        let document = path.stringValue
        let parts = document.split(separator: "/", omittingEmptySubsequences: false)
        guard document.utf8.count < Int(PATH_MAX), parts.first == "Phone", parts.count >= 2,
              parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }),
              !document.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              let filename = parts.last else {
            finishLocalEdit()
            notice("Enter a file path such as Phone/Download/report.txt.")
            return
        }
        let folder = NSOpenPanel()
        folder.canChooseFiles = false
        folder.canChooseDirectories = true
        folder.canCreateDirectories = true
        folder.prompt = "Prepare Copy"
        guard folder.runModal() == .OK, let parent = folder.url?.resolvingSymlinksInPath(),
              !sleeping, !quitPending else { finishLocalEdit(); return }
        runLocalEdit(.prepare(adb: target.0, generation: target.1, document: document, parent: parent),
                     activity: "Verifying the Android document…") { [weak self] output in
            guard let self, let file = LocalEditCommand.workingCopy(output, inside: parent, named: String(filename))
            else { return false }
            self.status.title = "Verified local edit copy prepared"
            NSWorkspace.shared.activateFileViewerSelecting([file])
            return true
        }
    }

    @objc private func recoverLocalEdit() {
        guard modeSwitchAllowed else { return }
        busy = true
        refreshActions()
        let folder = NSOpenPanel()
        folder.message = "Choose the Mountora edit session folder that contains the working folder and retained original."
        folder.canChooseFiles = false
        folder.canChooseDirectories = true
        folder.prompt = "Choose Session"
        guard folder.runModal() == .OK, let session = folder.url?.resolvingSymlinksInPath(),
              !sleeping, !quitPending else { finishLocalEdit(); return }
        let options = NSAlert()
        options.messageText = "Recover local edit"
        options.informativeText = "Export a separate Mac file or compare the local edit with its original Android version. The session keeps its original and working files."
        options.addButton(withTitle: "Export Working Copy…")
        options.addButton(withTitle: "Export Original…")
        let inspect = options.addButton(withTitle: "Check Android Version")
        inspect.isEnabled = connectionMode == .advanced && advancedTarget != nil
        let cancel = options.addButton(withTitle: "Cancel")
        cancel.keyEquivalent = "\u{1b}"
        let choice = options.runModal()
        if choice == .alertThirdButtonReturn, let target = advancedTarget, !sleeping, !quitPending {
            runLocalEdit(.inspect(adb: target.0, session: session), activity: "Checking the Android version…") { [weak self] output in
                guard let self, let result = try? JSONDecoder().decode(LocalEditCommand.Inspection.self, from: Data(output.utf8)),
                      let summary = result.summary else { return false }
                self.status.title = "Edit recovery inspection complete"
                self.notice(summary)
                return true
            }
            return
        }
        guard choice == .alertFirstButtonReturn || choice == .alertSecondButtonReturn else { finishLocalEdit(); return }
        let save = NSSavePanel()
        save.prompt = "Export New Copy"
        save.message = "Choose a new filename. Mountora preserves any existing destination."
        guard save.runModal() == .OK, let destination = save.url,
              !sleeping, !quitPending else { finishLocalEdit(); return }
        // A Save panel may allow choosing an existing name. The helper uses
        // exclusive publication even if the name is created after selection.
        runLocalEdit(.export(session: session, destination: destination,
                            baseline: choice == .alertSecondButtonReturn),
                     activity: "Verifying the retained revision…") { [weak self] _ in
            self?.status.title = "Retained revision exported on Mac"
            NSWorkspace.shared.activateFileViewerSelecting([destination])
            return true
        }
    }

    #if PERSONAL_AGENT_TEST
    static func runOfflineLocalEditMenu(lease: FinderBetaExclusiveLease, folder: URL) throws {
        let fixture = folder.appendingPathComponent("offline-adb")
        guard try Data(contentsOf: fixture) == Data("fixture".utf8) else {
            throw FinderBetaError.invalidSession
        }
        let menu = FinderBetaMenu(lease: lease)
        menu.simulatedAttachment = .absent
        menu.safetyReviewed = false
        menu.connectionMode = .advanced
        menu.advancedTarget = (fixture, String(repeating: "a", count: 64))
        let app = NSApplication.shared
        app.delegate = menu
        app.setActivationPolicy(.regular)
        app.activate(ignoringOtherApps: true)
        withExtendedLifetime(menu) { app.run() }
    }

    static func verifyLocalEditWorkflow(lease: FinderBetaExclusiveLease, folder: URL) throws {
        guard let resources = Bundle.main.resourceURL else { throw FinderBetaError.invalidSession }
        let menu = FinderBetaMenu(lease: lease)
        menu.simulatedAttachment = .absent
        menu.safetyReviewed = false
        menu.connectionMode = .standard
        menu.applicationDidFinishLaunching(Notification(name: NSApplication.didFinishLaunchingNotification))
        guard menu.localEditItem.action == #selector(prepareLocalEdit),
              menu.localEditItem.isHidden, menu.localEditRecoveryItem.action == #selector(recoverLocalEdit),
              menu.localEditRecoveryItem.isEnabled else { throw FinderBetaError.invalidSession }
        let fixture = folder.appendingPathComponent("offline-adb")
        let generation = String(repeating: "a", count: 64)
        menu.connectionMode = .advanced
        menu.advancedTarget = (fixture, generation)
        menu.refreshActions()
        guard !menu.localEditItem.isHidden, menu.localEditItem.isEnabled else { throw FinderBetaError.invalidSession }

        func result(_ command: LocalEditCommand, expected: Int32 = 0) throws -> String {
            guard let result = command.run(resources: resources), result.status == expected
            else { throw FinderBetaError.serviceUnavailable }
            return result.output
        }

        _ = try result(.prepare(adb: fixture, generation: String(repeating: "c", count: 64),
                                document: "Phone/Download/report.txt", parent: folder), expected: 1)
        guard try !FileManager.default.contentsOfDirectory(atPath: folder.path)
            .contains(where: { $0.hasPrefix("mountora-edit-") }) else { throw FinderBetaError.invalidSession }
        let command = LocalEditCommand.prepare(adb: fixture, generation: generation,
                                               document: "Phone/Download/report.txt", parent: folder)
        let prepared = try result(command)
        guard let working = LocalEditCommand.workingCopy(prepared, inside: folder, named: "report.txt"),
              LocalEditCommand.workingCopy(prepared, inside: folder, named: "wrong.txt") == nil,
              try Data(contentsOf: working) == Data("before".utf8)
        else { throw FinderBetaError.invalidSession }
        let session = working.deletingLastPathComponent().deletingLastPathComponent()
        // AppKit document editors can replace the working path during a local save.
        try Data("edited".utf8).write(to: working, options: .atomic)
        try Data("remote".utf8).write(to: folder.appendingPathComponent("device-revision"), options: .atomic)
        let inspection = try result(.inspect(adb: fixture, session: session))
        let state = try JSONDecoder().decode(LocalEditCommand.Inspection.self, from: Data(inspection.utf8))
        guard state.local == "edited", state.android == "conflict", state.summary != nil
        else { throw FinderBetaError.invalidSession }
        let edited = folder.appendingPathComponent("exported-edit.txt")
        let original = folder.appendingPathComponent("exported-original.txt")
        _ = try result(.export(session: session, destination: edited, baseline: false))
        _ = try result(.export(session: session, destination: original, baseline: true))
        _ = try result(.export(session: session, destination: original, baseline: false), expected: 3)
        guard try Data(contentsOf: edited) == Data("edited".utf8),
              try Data(contentsOf: original) == Data("before".utf8),
              try Data(contentsOf: session.appendingPathComponent("baseline")) == Data("before".utf8),
              try Data(contentsOf: folder.appendingPathComponent("device-revision")) == Data("remote".utf8)
        else { throw FinderBetaError.invalidSession }
        print("PASS AppKit edit menu, verified local copy, atomic Mac save, conflict inspection, separate exports and collision refusal")
    }
    #endif

    private func finishLocalEdit() {
        busy = false
        refreshActions()
    }

    private func runLocalEdit(_ command: LocalEditCommand, activity: String,
                              completion: @escaping (String) -> Bool) {
        guard let resources = Bundle.main.resourceURL else { finishLocalEdit(); return }
        status.title = activity
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = command.run(resources: resources)
            DispatchQueue.main.async {
                guard let self else { return }
                self.finishLocalEdit()
                guard !self.sleeping, !self.quitPending else { return }
                if let result, result.status == 0, completion(result.output) { return }
                self.status.title = "Local edit needs attention"
                self.notice(result?.status == 3 ? "That filename already exists. Choose a new Mac filename."
                    : "Mountora could not verify the requested revision. Check the selected path, permissions and Android connection as applicable. Keep the session files for inspection.")
            }
        }
    }
    #endif

    #endif

    #if PERSONAL_USE
    #if !PERSONAL_READ_ONLY
    @objc private func uploadLargeFile() {
        if let largeUploadTask {
            largeUploadTask.cancel()
            return
        }
        guard let volume, volume.isMounted, let endpoint = volume.endpoint.url,
              !busy, !sleeping, !sessionFailed, largeUploadTask == nil else { return }
        let picker = NSOpenPanel()
        picker.message = "Choose a file to copy to Android under a new unique name. Mountora checks its SHA-256 before reporting success."
        picker.prompt = "Upload and Verify"
        guard picker.runModal() == .OK, let source = picker.url,
              self.volume?.endpoint.password == volume.endpoint.password,
              self.volume?.isMounted == true, !busy, !sleeping, !sessionFailed else { return }
        let ext = source.pathExtension
        let suffix = ext.range(of: #"\A[A-Za-z0-9]{1,16}\z"#, options: .regularExpression) != nil ? "." + ext : ""
        guard let properties = try? source.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              properties.isRegularFile == true, let size = properties.fileSize, size > 0 else {
            notice("Choose a nonempty regular file.")
            return
        }
        var request = URLRequest(url: endpoint.appendingPathComponent("Phone").appendingPathComponent("Mountora-upload" + suffix))
        request.httpMethod = "PUT"
        request.setValue(String(size), forHTTPHeaderField: "Content-Length")
        request.setValue("*", forHTTPHeaderField: "If-None-Match")
        let ticket = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        request.setValue(ticket, forHTTPHeaderField: "X-Mountora-Unique-Upload")
        let auth = Data("finder:\(volume.endpoint.password)".utf8).base64EncodedString()
        request.setValue("Basic " + auth, forHTTPHeaderField: "Authorization")
        let configuration = URLSessionConfiguration.ephemeral
        configuration.connectionProxyDictionary = [:]
        configuration.timeoutIntervalForRequest = 24 * 60 * 60
        let session = URLSession(configuration: configuration)
        largeUploadTask = session.uploadTask(with: request, fromFile: source) { [weak self] _, response, error in
            session.finishTasksAndInvalidate()
            DispatchQueue.main.async {
                guard let self else { return }
                self.largeUploadTask = nil
                self.refreshActions()
                let reply = response as? HTTPURLResponse
                let name = reply?.value(forHTTPHeaderField: "Location")?.split(separator: "/").last.map(String.init)
                if error == nil, reply?.statusCode == 201, let name,
                   name.range(of: #"\AMountora-[0-9a-f]{32}(?:\.[A-Za-z0-9]{1,16})?\z"#,
                              options: .regularExpression) != nil {
                    self.notice("The copy is ready in Android storage as \(name).")
                } else if reply?.statusCode == 412 {
                    self.notice("That upload name is already in use. Check Android storage before retrying.")
                } else if reply?.statusCode == 413 {
                    self.notice("Android storage cannot accept a verified copy of this size.")
                } else if reply?.statusCode == 507 {
                    self.notice("Android storage reported insufficient or unverified free space.")
                } else if reply?.statusCode == 503 {
                    self.notice("Mountora could not confirm the copy. Keep the original, unplug and reconnect Android in File Transfer mode, then check for a new Mountora file before retrying.")
                } else if (error as? URLError)?.code == .cancelled {
                    self.notice("Upload cancelled. Keep the original. If Mountora asks you to reconnect, check Android storage for a new Mountora file before retrying.")
                } else {
                    self.notice("The upload did not complete. Keep the original and check Android storage for a new Mountora file before retrying.")
                }
            }
        }
        largeUploadTask?.resume()
        refreshActions()
    }
    #endif

    @objc private func reviewWriteSafety() {
        let alert = NSAlert()
        alert.messageText = "Back up your Android files before connecting"
        alert.informativeText = "An upload can create files on your phone. A phone app creating a file with the same name during a USB upload can cause data loss. An interrupted upload can leave a partial copy. Keep a verified backup, start with disposable files, and eject before unplugging."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Enable Beta Connection")
        NSApplication.shared.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertSecondButtonReturn else { return }
        UserDefaults.standard.set(Self.safetyVersion, forKey: Self.safetyKey)
        safetyReviewed = true
        status.title = "Waiting for Android File Transfer"
        refreshActions()
        beginAttachmentMonitoring()
    }

    private func beginAttachmentMonitoring() {
        guard safetyReviewed, guardedEndpoint == nil, !sleeping, attachmentTimer == nil else { return }
        if UserDefaults.standard.bool(forKey: PersonalMTPReattachment.setting) {
            mtpArrivalMonitor = PersonalMTPArrivalMonitor { [weak self] id in
                guard let self, let target = PersonalAttachmentRegistry.reconnectTarget(interface: id) else { return }
                if let ready = self.mtpReattachment.arrived(target) { self.resumeAfterMTPArrival(ready) }
            }
        }
        let timer = Timer(timeInterval: 0.75, repeats: true) { [weak self] _ in self?.observeAttachment() }
        timer.tolerance = 0.1
        RunLoop.main.add(timer, forMode: .common)
        attachmentTimer = timer
        observeAttachment()
    }
    private func resumeAfterMTPArrival(_ target: PersonalMTPReattachment.Target) {
        guard !busy, !sleeping, !quitPending, volume == nil,
              PersonalAttachmentRegistry.reconnectTarget(interface: target.interface) == target else { return }
        #if PERSONAL_READ_ONLY
        guard connectionMode != .advanced else { return }
        #endif
        attachment.observe(.present(key: target.key, interface: target.interface), at: ProcessInfo.processInfo.systemUptime)
        startConnection(automatic: true, notifiedInterface: target.interface)
    }
    #endif

    private func add(_ label: String, _ action: Selector, to menu: NSMenu) -> NSMenuItem {
        let entry = NSMenuItem(title: label, action: action, keyEquivalent: "")
        entry.target = self
        menu.addItem(entry)
        return entry
    }

    func menuWillOpen(_ menu: NSMenu) {
        menuVisible = true
        if volume != nil { monitorMount() }
        refreshActions()
        sample()
    }

    func menuDidClose(_ menu: NSMenu) {
        menuVisible = false
        if volume != nil { monitorMount() }
    }

    @objc private func changeAppearance(_ item: NSMenuItem) {
        guard let appearance = FinderBetaAppearance(rawValue: item.title) else { return }
        UserDefaults.standard.set(appearance.rawValue, forKey: "finderBetaAppearance")
        applyAppearance(appearance)
    }

    private func applyAppearance(_ appearance: FinderBetaAppearance) {
        NSApplication.shared.appearance = appearance.appearance
        for item in appearanceItems { item.state = item.title == appearance.rawValue ? .on : .off }
    }

    #if MOUNTORA_MTP_UPLOAD_TRIAL || MOUNTORA_FILE_MANAGEMENT_PREVIEW || MOUNTORA_TREE_TRIAL
    private var relayedFinderStop: UInt32?

    private func relayFinderStop(_ value: FinderBetaStatus) {
        guard value.state == .ready,
              value.treePhase == "running" || ["receiving", "sending", "verifying"].contains(value.uploadTrialOutcome ?? ""),
              let handle = value.uploadAllocatedHandle, let name = value.uploadAllocatedName else {
            relayedFinderStop = nil
            return
        }
        guard relayedFinderStop != handle, let commands,
              FinderStopObserver.isStopping(filename: name) else { return }
        do {
            try commands.write(contentsOf: Data("FINDER_STOP \(handle)\n".utf8))
            relayedFinderStop = handle
        } catch {
            mountLog.error("stage=upload outcome=finder_stop_relay_failed")
        }
    }

    #endif

    private final class VerifiedDownloadJob {
        let process = Process()
        let control = Pipe()
        let output = Pipe()
        let parent: FileHandle
        let directory: FileHandle
        let parentURL: URL
        let stageName: String
        let name: String
        let parentID: [UInt64]
        let stageID: [UInt64]
        var cancelled = false

        private static func info(_ fd: Int32) throws -> stat {
            var attributes = stat()
            guard fstat(fd, &attributes) == 0 else { throw FinderBetaError.invalidSession }
            return attributes
        }

        private static func identity(_ info: stat) -> [UInt64] {
            [UInt64(UInt32(bitPattern: info.st_dev)), UInt64(info.st_ino)]
        }

        init(parentURL: URL, name: String) throws {
            self.parentURL = parentURL
            self.name = name
            let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
            guard FinderVolume.allowsExportDestination(parentURL.path) else { throw FinderBetaError.invalidSession }
            // Walk each component through an already opened directory. Never
            // follow a symlink to a different destination or mounted source.
            let components = parentURL.pathComponents.dropFirst()
            guard let first = components.first else { throw FinderBetaError.invalidSession }
            var directoryFD = open("/" + first, flags)
            guard directoryFD >= 0 else { throw FinderBetaError.invalidSession }
            for component in components.dropFirst() {
                let child = openat(directoryFD, component, flags)
                close(directoryFD)
                guard child >= 0 else { throw FinderBetaError.invalidSession }
                directoryFD = child
            }
            parent = FileHandle(fileDescriptor: directoryFD, closeOnDealloc: true)
            parentID = Self.identity(try Self.info(directoryFD))
            var existing = stat()
            guard fstatat(directoryFD, name, &existing, AT_SYMLINK_NOFOLLOW) == -1, errno == ENOENT else {
                throw FinderBetaError.invalidSession
            }
            stageName = ".mountora-download-" + UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
            guard mkdirat(directoryFD, stageName, 0o700) == 0 else { throw FinderBetaError.invalidSession }
            let descriptor = openat(directoryFD, stageName, flags)
            guard descriptor >= 0 else { throw FinderBetaError.invalidSession }
            directory = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
            stageID = Self.identity(try Self.info(descriptor))
        }

        func cancel() {
            cancelled = true
            try? control.fileHandleForWriting.close()
        }

        private func matches(_ name: String, in fd: Int32, expected: [UInt64]) -> Bool {
            var attributes = stat()
            return fstatat(fd, name, &attributes, AT_SYMLINK_NOFOLLOW) == 0 && Self.identity(attributes) == expected
        }

        func publish() -> Bool {
            let parentFD = parent.fileDescriptor, stageFD = directory.fileDescriptor
            var payload = stat()
            guard !cancelled, FinderVolume.allowsExportDestination(parentURL.path),
                  matches(parentURL.path, in: AT_FDCWD, expected: parentID),
                  matches(stageName, in: parentFD, expected: stageID),
                  fstatat(stageFD, "payload", &payload, AT_SYMLINK_NOFOLLOW) == 0,
                  [S_IFREG, S_IFDIR].contains(payload.st_mode & S_IFMT),
                  renameatx_np(stageFD, "payload", parentFD, name, UInt32(RENAME_EXCL)) == 0,
                  matches(name, in: parentFD, expected: Self.identity(payload)),
                  matches(parentURL.path, in: AT_FDCWD, expected: parentID),
                  fsync(parentFD) == 0 else { return false }
            if matches(stageName, in: parentFD, expected: stageID) {
                _ = unlinkat(stageFD, "receipt.jsonl", 0)
                _ = unlinkat(parentFD, stageName, AT_REMOVEDIR)
            }
            return true
        }
    }

    #if PERSONAL_AGENT_TEST
    static func checkVerifiedPublication(in folder: URL) throws {
        let tree = try VerifiedDownloadJob(parentURL: folder, name: "tree")
        let stage = folder.appendingPathComponent(tree.stageName)
        let empty = stage.appendingPathComponent("payload/empty")
        try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
        guard tree.publish(), FileManager.default.fileExists(atPath: folder.appendingPathComponent("tree/empty").path)
        else { throw FinderBetaError.invalidSession }

        let collision = try VerifiedDownloadJob(parentURL: folder, name: "conflict")
        let original = folder.appendingPathComponent("conflict")
        let retained = folder.appendingPathComponent(collision.stageName).appendingPathComponent("payload")
        try Data("original".utf8).write(to: original)
        try Data("verified".utf8).write(to: retained)
        guard !collision.publish(), try Data(contentsOf: original) == Data("original".utf8),
              try Data(contentsOf: retained) == Data("verified".utf8) else { throw FinderBetaError.invalidSession }
        print("PASS verified folder publication and no-clobber collision recovery")
    }
    #endif

    @objc private func downloadVerifiedCopy() {
        if let job = verifiedDownloadJob {
            job.cancel()
            status.title = "Stopping verified download…"
            return
        }
        guard let source = volume, source.isReadOnly, !busy, !sleeping, !quitPending, !sessionFailed,
              source.endpoint.url != nil, let host = FinderEndpoint.loopbackHost(source.endpoint.host),
              let resources = Bundle.main.resourceURL else { return }
        let prompt = NSAlert()
        prompt.messageText = "Download a Verified Copy"
        prompt.informativeText = "Enter a file or folder path in the Android volume, starting with its storage name. Mountora verifies each saved file by SHA-256 before publishing the copy."
        let input = NSTextField(string: "Phone/Download/")
        input.frame.size.width = 380
        prompt.accessoryView = input
        prompt.window.initialFirstResponder = input
        prompt.addButton(withTitle: "Choose Destination…")
        prompt.addButton(withTitle: "Cancel")
        guard prompt.runModal() == .alertFirstButtonReturn else { return }
        var parts = input.stringValue.components(separatedBy: "/")
        if parts.last == "" { parts.removeLast() }
        guard let name = parts.last, parts.count <= 128, parts.allSatisfy({
            !$0.isEmpty && $0 != "." && $0 != ".." && $0.utf8.count <= 255 &&
            !$0.contains("\\") && $0.rangeOfCharacter(from: .controlCharacters) == nil
        }) else {
            notice("Enter a valid Android file or folder path.")
            return
        }
        let picker = NSOpenPanel()
        picker.canChooseFiles = false
        picker.canChooseDirectories = true
        picker.resolvesAliases = false
        picker.prompt = "Download"
        guard picker.runModal() == .OK, let destination = picker.url, !busy, !sleeping,
              !quitPending, !sessionFailed, volume?.mountpoint == source.mountpoint else { return }
        do {
            let job = try VerifiedDownloadJob(parentURL: destination, name: name)
            let config: [String: Any] = ["host": host, "port": source.endpoint.port,
                                         "password": source.endpoint.password, "parts": parts,
                                         "parent": destination.path, "parentId": job.parentID,
                                         "stage": job.stageName, "stageId": job.stageID]
            let request = try JSONSerialization.data(withJSONObject: config) + Data([10])
            guard request.count <= 32768 else { throw FinderBetaError.invalidSession }
            let task = job.process
            task.executableURL = resources.appendingPathComponent("PythonRuntime/bin/python3")
            task.arguments = ["-I", "-S", "-B", resources.appendingPathComponent("verified_download.py").path]
            task.environment = ["PATH": "/usr/bin:/bin", "LANG": "en_US.UTF-8"]
            task.standardInput = job.control
            task.standardOutput = job.output
            task.standardError = FileHandle.nullDevice
            let output = job.output.fileHandleForReading
            output.readabilityHandler = { handle in
                if handle.availableData.isEmpty { handle.readabilityHandler = nil }
            }
            task.terminationHandler = { [weak self, weak job] process in
                output.readabilityHandler = nil
                DispatchQueue.main.async {
                    guard let self, let job, self.verifiedDownloadJob === job else { return }
                    self.verifiedDownloadJob = nil
                    self.busy = false
                    let succeeded = process.terminationReason == .exit && process.terminationStatus == 0 &&
                        !self.sleeping && job.publish()
                    if succeeded {
                        self.status.title = "Verified copy saved"
                    } else {
                        self.status.title = "Verified download interrupted"
                        self.notice("The download could not be confirmed. Check the destination. Mountora preserved the private stage at \(job.parentURL.appendingPathComponent(job.stageName).path).")
                    }
                    self.refreshActions()
                }
            }
            try task.run()
            verifiedDownloadJob = job
            busy = true
            status.title = "Downloading and checking the saved copy…"
            refreshActions()
            do { try job.control.fileHandleForWriting.write(contentsOf: request) }
            catch { job.cancel() }
        } catch {
            notice("Choose a writable local destination with an unused name.")
        }
    }

    private func recordDownloadStatus(_ value: FinderBetaStatus) {
        if value.downloadIncomplete == true { downloadWarning.isHidden = false }
        if let verification = value.downloadVerification { downloadVerification = verification }
    }

    @objc private func verifySavedFinderCopy() {
        guard let verification = downloadVerification else {
            notice("No reference available. Mountora needs a complete download response to verify a saved copy. Keep the Android original.")
            return
        }
        let panel = NSOpenPanel()
        panel.message = "Choose a local Mac copy to compare with the last complete download response."
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.resolvesAliases = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let matches = verification.matches(url)
            DispatchQueue.main.async {
                self?.notice(matches ? "The selected file matches the last complete download by size and SHA-256."
                    : "Mountora could not verify the selected file against the last complete download. Keep the Android original.")
            }
        }
    }

    private func updateStatus(_ value: FinderBetaStatus) {
        recordDownloadStatus(value)
        #if MOUNTORA_MTP_UPLOAD_TRIAL || MOUNTORA_FILE_MANAGEMENT_PREVIEW || MOUNTORA_TREE_TRIAL
        relayFinderStop(value)
        #endif
        #if MOUNTORA_UPDATER
        if value.state == .uncertainWrite { unsettledUpdateSession = true }
        #endif
        #if PERSONAL_USE
        if mountedInterface != nil, [.usbLost, .modeChanged, .workerExited].contains(value.state) {
            attachment.requireStorageRetryByUser()
        }
        #endif
        sessionStatus = value
        sessionFailed = value.state != .ready
        if sessionFailed && guardedEndpoint == nil { retryAvailable = true }
        #if PERSONAL_READ_ONLY
        status.title = value.state == .ready && value.deviceName == nil ? "Android connected · Read-only" : value.title
        #else
        status.title = value.state == .ready && guardedEndpoint == nil && !Self.personal ? "Synthetic Finder volume · Read–write" : value.title
        #endif
        #if MOUNTORA_DELETE_TRIAL
        #if MOUNTORA_RENAME_TRIAL
        if volume?.renameTrial == true {
            switch value.renameTrialOutcome {
            case "awaiting-confirmation": status.title = "Confirm the Finder file operation"
            case "renamed": status.title = "File operation verified · Eject to end the session"
            case "unknown":
                switch value.renameRecovery?.inspection {
                case "running": status.title = "Inspecting both Android paths…"
                case "observed-at-destination": status.title = "File observed at destination · Replay blocked"
                default: status.title = "File operation outcome unknown · Check both paths"
                }
            default: status.title = "Rename and move unavailable · Source protection required"
            }
            refreshActions()
            return
        }
        #endif
        if volume?.deleteTrial == true {
            switch (value.state, value.deleteTrialOutcome) {
            case (.ready, "deleted"): status.title = "File removed · Finder deletion enabled"
            case (.ready, "rejected"): status.title = "Deletion refused · Check the file"
            case (.ready, "unknown"): status.title = "Deletion outcome unknown · Check the phone"
            case (.ready, "in-progress"): status.title = "Checking and removing the selected file…"
            case (.ready, "awaiting-confirmation"): status.title = "Review the pending Finder deletion"
            case (.ready, "expired"): status.title = "Confirmation expired · Retry Delete in Finder"
            case (.ready, "canceled"): status.title = "Finder deletion canceled"
            case (.ready, _): status.title = "Experimental Finder deletion enabled · One file at a time"
            default: status.title = "Deletion trial interrupted · Check the phone"
            }
        }
        #endif
        #if MOUNTORA_UPLOAD_TRIAL
        if volume?.uploadTrial == true {
            switch (value.state, value.uploadTrialOutcome) {
            case (.ready, "receiving"): status.title = "Receiving disposable file from Finder…"
            case (.ready, "sending"): status.title = "Sending disposable file to Android…"
            case (.ready, "verifying"): status.title = "Verifying Android copy by SHA-256…"
            case (.ready, "verified"): status.title = "Upload complete · SHA-256 verified"
            case (.ready, "refused"): status.title = "Upload refused · Destination already exists"
            case (.ready, "failed"): status.title = "Upload interrupted or refused"
            case (.ready, "inspect"): status.title = "Upload unconfirmed · Inspect Download for a partial file"
            case (.ready, _): status.title = "Experimental Finder uploads enabled · Disposable files only"
            default: status.title = "Upload session interrupted · Inspect the phone"
            }
        }
        #endif
        #if MOUNTORA_MKDIR_TRIAL
        if volume?.mkdirTrial == true {
            switch value.mkdirTrialOutcome {
            case "complete": status.title = "Folder created · Directory identity verified"
            case "creating", "verifying": status.title = "Checking directory creation…"
            case "interrupted": status.title = "Creation unconfirmed · Inspect the exact folder in Download"
            case "refused": status.title = "Folder creation refused"
            default: status.title = "Disposable Finder folder creation enabled"
            }
        }
        #endif
        #if MOUNTORA_TREE_TRIAL
        if volume?.mkdirTrial == true {
            switch value.treePhase {
            case "complete": status.title = "Folder copy complete · Every file verified"
            case "interrupted": status.title = "Folder copy interrupted · Inspect Download"
            case "running":
                let complete = value.treeCompleted ?? 0
                let planned = value.treeEntries ?? 0
                let verified = ByteCountFormatter.string(fromByteCount: Int64(value.treeVerified ?? 0), countStyle: .file)
                let total = ByteCountFormatter.string(fromByteCount: Int64(value.treeBytes ?? 0), countStyle: .file)
                status.title = "Folder copy · \(complete)/\(planned) items · \(verified)/\(total) verified"
            default: status.title = "Disposable Finder folder copy enabled"
            }
        }
        #endif
        let progress = value.transfer
        transfer.title = progress ?? ""
        transfer.isHidden = progress == nil
        if Self.personal { updateStorage(value.state == .ready ? (value.volumes ?? []) : nil) }
        refreshActions()
    }

    private func updateStorage(_ volumes: [FinderBetaStatus.Storage]?) {
        guard volumes != displayedStorage, let menu = transfer.menu else { return }
        displayedStorage = volumes
        for item in storageMenuItems { menu.removeItem(item) }
        storageMenuItems = []
        guard let volumes else { return }
        let index = menu.index(of: transfer) + 1
        if volumes.isEmpty {
            let item = NSMenuItem(title: "Storage capacity unknown", action: nil, keyEquivalent: "")
            storageMenuItems = [item]
            menu.insertItem(item, at: index)
            return
        }
        for (offset, volume) in volumes.enumerated() {
            let view = NSView(frame: NSRect(x: 0, y: 0, width: 360, height: 59))
            let title = NSTextField(labelWithString: volume.name.isEmpty ? "Android storage" : volume.name)
            title.font = .boldSystemFont(ofSize: NSFont.smallSystemFontSize)
            title.frame = NSRect(x: 16, y: 38, width: 328, height: 16)
            let detail = NSTextField(labelWithString: volume.detail)
            detail.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
            detail.textColor = .secondaryLabelColor
            detail.frame = NSRect(x: 16, y: 20, width: 328, height: 16)
            view.addSubview(title)
            view.addSubview(detail)
            if let total = volume.total, let free = volume.free, total > 0, free <= total {
                let bar = NSProgressIndicator(frame: NSRect(x: 16, y: 4, width: 328, height: 12))
                bar.style = .bar
                bar.isIndeterminate = false
                bar.maxValue = 1
                bar.doubleValue = Double(total - free) / Double(total)
                bar.setAccessibilityLabel(volume.detail)
                view.addSubview(bar)
            }
            let item = NSMenuItem()
            item.view = view
            storageMenuItems.append(item)
            menu.insertItem(item, at: index + offset)
        }
    }

    private func monitorMount() {
        monitor?.invalidate()
        guard disconnectedMountpoint == nil else { monitor = nil; return }
        // The personal service also delivers pending Finder refreshes while the menu is closed.
        let interval: TimeInterval = (volume?.deleteTrial == true || volume?.uploadTrial == true || volume?.renameTrial == true || volume?.mkdirTrial == true) ? 0.5 : (Self.personal || menuVisible ? 2 : 8)
        let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in self?.sample() }
        timer.tolerance = min(interval / 5, 0.2)
        RunLoop.main.add(timer, forMode: .common)
        monitor = timer
    }

    private func refreshActions() {
        verifiedDownloadItem?.title = verifiedDownloadJob == nil ? "Download a Verified Copy…" : "Cancel Verified Download"
        verifiedDownloadItem?.isEnabled = verifiedDownloadJob != nil ||
            (!busy && !sleeping && !quitPending && !sessionFailed && volume?.isReadOnly == true)

        var canStart = guardedEndpoint == nil && !busy && volume == nil && !sleeping
        #if MOUNTORA_UPDATER
        canStart = canStart && !updateHandoff
        checkUpdatesItem?.isEnabled = !checkingUpdates && !quitPending
        #endif
        #if PERSONAL_USE
        if volume == nil || (guardedEndpoint == nil && attachment.interface != mountedInterface) {
            updateStorage(nil)
        }
        startItem.isHidden = true
        safetyItem.isHidden = safetyReviewed || guardedEndpoint != nil
        largeUploadItem?.isHidden = guardedEndpoint != nil
        largeUploadItem?.title = largeUploadTask == nil ? "Upload a Verified Copy…" : "Cancel Upload"
        largeUploadItem?.isEnabled = largeUploadTask != nil || (!busy && !sleeping && !sessionFailed && volume?.isMounted == true)
        #if PERSONAL_METADATA_VALIDATION || MOUNTORA_ONE_MTP_ATTEMPT
        retryItem.isHidden = true
        retryItem.isEnabled = false
        #else
        retryItem.isHidden = !attachment.attempted
        retryItem.isEnabled = safetyReviewed && canStart && attachment.attempted && attachment.interface != nil
        #endif
        #else
        startItem.isHidden = guardedEndpoint != nil || retryAvailable
        startItem.isEnabled = canStart && !retryAvailable
        retryItem.isHidden = guardedEndpoint != nil || !retryAvailable
        retryItem.isEnabled = canStart && retryAvailable
        #endif
        openItem.isEnabled = !busy && !sleeping && !sessionFailed && volume?.isMounted == true
        ejectItem.isEnabled = !busy && volume != nil
        deferredEjectItem.isHidden = !allowsDeferredEject || !ejectSawBusyVolume
        deferredEjectItem.isEnabled = !busy && !sleeping && !quitPending
        deferredEjectItem.title = ejectDeadline == nil ? "Eject When Idle" : "Cancel Pending Eject"
        recoveryItem.isHidden = !sessionFailed
        #if MOUNTORA_RENAME_TRIAL
        renameRecoveryItem.isHidden = volume?.renameTrial != true || sessionStatus.renameRecovery == nil
        renameRecoveryItem.isEnabled = !busy && !sleeping && !quitPending
        #endif
        #if MOUNTORA_DELETE_TRIAL
        let deleteExpired = volume?.deleteTrial == true && sessionStatus.deleteRetryHelp != nil
        recoveryItem.title = deleteExpired ? "How to Retry Finder Delete…" : "Recovery Steps"
        recoveryItem.isHidden = !sessionFailed && !deleteExpired
        #if MOUNTORA_RENAME_TRIAL && MOUNTORA_LARGE_ADB_UPLOAD
        if volume?.renameTrial == true && sessionStatus.uploadRecovery != nil {
            recoveryItem.title = "Inspect Android Copy…"
            recoveryItem.isHidden = false
        }
        #endif
        #endif
        #if PERSONAL_READ_ONLY
        let active = connectionMode == .advanced ? "ADB" :
            (volume == nil ? connectionMode.rawValue :
                (connectionMode == .hybrid && sessionStatus.readBackend == "adb" ? "MTP + ADB" : "MTP"))
        connectionItem.title = "Connection Mode · \(active)"
        #if MOUNTORA_DELETE_TRIAL
        configureADBItem.isHidden = false
        #else
        configureADBItem.isHidden = connectionMode == .standard
        #endif
        #if MOUNTORA_MKDIR_TRIAL
        mkdirTrialItem.isHidden = connectionMode != .advanced
        mkdirTrialItem.isEnabled = modeSwitchAllowed && advancedTarget != nil
        #if MOUNTORA_TREE_TRIAL
        cancelTreeItem.isHidden = volume?.mkdirTrial != true
        cancelTreeItem.isEnabled = volume?.mkdirTrial == true && !busy &&
            sessionStatus.treePhase != "complete" && sessionStatus.treePhase != "interrupted"
        #endif
        #endif
        configureADBItem.isEnabled = modeSwitchAllowed
        for item in modeItems {
            item.state = item.title == connectionMode.rawValue ? .on : .off
            item.isEnabled = !busy && !sleeping && !quitPending
        }
        adbDownloadItem.isHidden = connectionMode != .advanced
        adbDownloadItem.title = adbTask == nil ? "Download from Android…" : "Cancel Download"
        adbDownloadItem.isEnabled = adbTask != nil || modeSwitchAllowed
        #if MOUNTORA_LOCAL_EDIT
        localEditItem.isHidden = connectionMode != .advanced
        localEditItem.isEnabled = modeSwitchAllowed && advancedTarget != nil
        localEditRecoveryItem.isEnabled = modeSwitchAllowed
        #endif
        if connectionMode == .advanced {
            retryItem.isHidden = volume != nil
            retryItem.isEnabled = canStart
        }
        #if MOUNTORA_UPLOAD_TRIAL
        #if MOUNTORA_MTP_UPLOAD_TRIAL
        uploadTrialItem.title = connectionMode == .standard ? "Standard MTP uploads unavailable" : "Enable Disposable Finder Uploads…"
        uploadTrialItem.isHidden = false
        uploadTrialItem.isEnabled = connectionMode != .standard && modeSwitchAllowed &&
            (connectionMode == .advanced ? advancedTarget != nil : attachment.interface != nil)
        #elseif MOUNTORA_LARGE_ADB_UPLOAD && !MOUNTORA_RENAME_TRIAL
        uploadTrialItem.isHidden = connectionMode != .advanced
        uploadTrialItem.isEnabled = modeSwitchAllowed && advancedTarget != nil
        #elseif MOUNTORA_FILE_MANAGEMENT_PREVIEW
        uploadTrialItem.isHidden = connectionMode == .standard
        uploadTrialItem.isEnabled = modeSwitchAllowed &&
            (connectionMode == .advanced ? advancedTarget != nil :
                connectionMode == .hybrid && attachment.interface != nil)
        #else
        uploadTrialItem.isHidden = connectionMode != .advanced
        uploadTrialItem.isEnabled = modeSwitchAllowed && advancedTarget != nil
        #endif
        #endif
        #if MOUNTORA_DELETE_TRIAL
        #if MOUNTORA_RENAME_TRIAL
        renameTrialItem.isHidden = connectionMode != .advanced
        renameTrialItem.isEnabled = modeSwitchAllowed && advancedTarget != nil
        #if MOUNTORA_LARGE_ADB_UPLOAD
        copyAndroidItem.isHidden = volume?.renameTrial != true
        copyAndroidItem.isEnabled = volume?.renameTrial == true && !busy && !sleeping && !sessionFailed
        copyAndroidItem.title = copyAndroidTask == nil ? "Copy Android Item…" : "Cancel Android File Copy"
        #endif
        #endif
        deleteTrialItem.isEnabled = !busy && !quitPending
        #endif
        #endif
    }

    #if PERSONAL_READ_ONLY
    private func observeAdvanced() {
        guard !busy, !sleeping, !scanningAttachment, !quitPending,
              ProcessInfo.processInfo.systemUptime - lastADBProbe >= 2 else { return }
        lastADBProbe = ProcessInfo.processInfo.systemUptime
        scanningAttachment = true
        let saved = UserDefaults.standard.string(forKey: Self.adbKey)
        let resources = Bundle.main.resourceURL
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let adb = ADBExecutable.discover(saved: saved, home: FileManager.default.homeDirectoryForCurrentUser)
            let answer = adb.flatMap { binary in
                resources.flatMap { folder in
                    ADBExecutable.run(folder.appendingPathComponent("PythonRuntime/bin/python3"),
                      ["-I", "-S", "-B", folder.appendingPathComponent("adb_download.py").path,
                       binary.path, "--mount-state"], timeout: 5)
                }
            }
            let key = answer?.output.trimmingCharacters(in: .whitespacesAndNewlines)
            DispatchQueue.main.async {
                guard let self else { return }
                self.scanningAttachment = false
                guard self.connectionMode == .advanced, !self.sleeping, !self.quitPending else { return }
                if let adb, answer?.status == 0, let key, key.count == 64 {
                    if self.volume != nil, self.advancedTarget?.1 != key {
                        self.updateStatus(FinderBetaStatus(state: .usbLost))
                        self.eject()
                    }
                    self.advancedTarget = (adb, key)
                    if self.volume == nil { self.startConnection(automatic: true) }
                } else {
                    self.advancedTarget = nil
                    self.advancedAttempt = nil
                    if self.volume != nil {
                        self.updateStatus(FinderBetaStatus(state: .usbLost))
                        self.eject()
                    } else {
                        self.status.title = adb == nil ? "ADB unavailable · Install Google’s Platform-Tools" :
                            DownloadFeedback.result(answer?.status ?? 14, exited: true)
                    }
                }
                self.refreshActions()
            }
        }
    }
    #endif

    #if PERSONAL_USE
    private func observeAttachment() {
        guard safetyReviewed else { return }
        #if PERSONAL_READ_ONLY
        if connectionMode == .advanced { observeAdvanced(); return }
        #endif
        guard !sleeping, !scanningAttachment, !quitPending else { return }
        scanningAttachment = true
        #if PERSONAL_AGENT_TEST
        let simulated = simulatedAttachment
        #else
        let simulated: PersonalAttachmentObservation? = nil
        #endif
        let previousKey = attachment.key
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let snapshot = simulated ?? PersonalAttachmentRegistry.observe(previousKey: previousKey)
            DispatchQueue.main.async {
                guard let self else { return }
                self.scanningAttachment = false
                #if PERSONAL_READ_ONLY
                guard self.connectionMode != .advanced else { return }
                #endif
                guard !self.sleeping, !self.quitPending else { return }
                if self.lastAttachment != snapshot {
                    switch snapshot {
                    case .absent: mountLog.info("stage=attachment outcome=absent")
                    case .unavailable: mountLog.info("stage=attachment outcome=unavailable")
                    case .competingInterfaces: mountLog.info("stage=attachment outcome=competing_interfaces")
                    case .present(_, nil): mountLog.info("stage=attachment outcome=waiting_for_file_transfer")
                    case .present: mountLog.info("stage=attachment outcome=file_transfer_ready")
                    }
                    self.lastAttachment = snapshot
                }
                self.attachment.observe(snapshot, at: ProcessInfo.processInfo.systemUptime)
                self.refreshActions()
                if !self.busy, self.volume != nil, let mounted = self.mountedInterface {
                    if case let .present(_, interface) = snapshot, interface != mounted {
                        self.ejectDisconnectedVolume(.modeChanged)
                        return
                    }
                    if snapshot == .absent, self.attachment.key == nil {
                        self.ejectDisconnectedVolume(.usbLost)
                        return
                    }
                }
                if !self.busy, self.volume == nil {
                    if snapshot == .competingInterfaces {
                        self.status.title = "Connect only one phone or camera to continue"
                    } else if !self.attachment.attempted, self.attachment.interface == nil, !self.sessionFailed {
                        self.status.title = "Waiting for Android File Transfer"
                    }
                }
                self.startConnection(automatic: true)
            }
        }
    }
    #endif

    @objc private func start() { startConnection(automatic: false) }

    #if MOUNTORA_DELETE_TRIAL
    private struct DeleteTrialReply: Decodable {
        let accepted: Bool?
        let expired: Bool?
        let error: String?
    }

    @objc private func confirmDeleteTrial() {
        notice("Android shared storage cannot guarantee that the file you confirmed is still the one being deleted. Delete directly on the phone instead.")
    }
    #endif

    #if MOUNTORA_UPLOAD_TRIAL
    fileprivate static var adbUploadAgentDigest: String? {
        #if MOUNTORA_MTP_UPLOAD_TRIAL || MOUNTORA_FILE_MANAGEMENT_PREVIEW || MOUNTORA_LARGE_ADB_UPLOAD
        return Bundle.main.object(forInfoDictionaryKey: "MountoraADBUploadAgentSHA256") as? String
        #else
        return ProcessInfo.processInfo.environment["MOUNTORA_UPLOAD_AGENT_SHA256"]
        #endif
    }

    @objc private func confirmUploadTrial() {
        #if MOUNTORA_MTP_UPLOAD_TRIAL
        if connectionMode == .standard {
            notice("Standard MTP publication is unavailable. Collision protection has not been established.")
            return
        }
        #endif
        #if MOUNTORA_LARGE_ADB_UPLOAD
        #if !MOUNTORA_RENAME_TRIAL
        guard connectionMode == .advanced else { return }
        #endif
        if connectionMode == .advanced && !FinderStopObserver.isAvailable {
            notice("Allow this private app in System Settings → Privacy & Security → Accessibility so it can observe Finder Stop.")
            return
        }
        #endif
        let mode = connectionMode
        let advancedKey = advancedTarget?.1
        let interface = attachment.interface
        guard modeSwitchAllowed else { return }
        if mode == .advanced {
            guard advancedKey != nil else { return }
        } else if mode == .hybrid {
            guard FinderStopObserver.isAvailable, let interface, verifiedADB() != nil,
                  PersonalAttachmentRegistry.compositeIdentity(interface) != nil else {
                notice("Hybrid uploads require Accessibility permission to observe Finder Stop and Google Platform-Tools with USB debugging authorized on the same phone.")
                return
            }
        } else { return }
        let alert = NSAlert()
        let digest = Self.adbUploadAgentDigest ?? ""
        guard digest.range(of: "^[a-f0-9]{64}$", options: .regularExpression) != nil else {
            alert.messageText = "The disposable upload test agent is unavailable"
            alert.informativeText = "This trial requires the approved Android test executable and its SHA-256 before uploads can be enabled."
            alert.runModal()
            return
        }
        alert.alertStyle = .critical
        alert.messageText = mode == .hybrid ? "Enable one experimental Hybrid Finder upload?" : "Enable experimental Finder uploads?"
        let hybridGuidance = mode == .hybrid
            ? " Finder browses over MTP. The same phone’s authorized ADB connection performs the upload. If Finder cannot verify the exact MTP destination afterward, inspect the phone."
            : ""
        alert.informativeText = """
        Use only disposable, nonempty .bin files up to 8 MiB named Mountora-Upload- followed by 16 to 32 lowercase hexadecimal characters. Copy directly into Phone → Download. Mountora creates a new filename exclusively and verifies the finished file by SHA-256. The file is visible while bytes arrive. Cancellation or disconnection can leave an incomplete file. Check the exact destination before taking any further action. The trial will not retry or remove that file. Deletion requires its own session.\(hybridGuidance)
        """
        #if MOUNTORA_LARGE_ADB_UPLOAD
        if mode == .advanced {
            alert.messageText = "Enable private Advanced ADB large uploads?"
            alert.informativeText = """
        Use only one fresh disposable Mountora-Upload- file in Phone → Download, with 16 to 32 lowercase hexadecimal digits and a .bin extension, up to 10 GiB. Install this build’s pinned upload helper first. Mountora reserves space on the Mac, creates a new filename exclusively and reads the result back for SHA-256 verification. Canceling can leave a partial file. Use Recovery Steps to inspect the result after reconnecting the same phone.
        """
        }
        #endif
        alert.addButton(withTitle: "Keep Read-Only")
        alert.addButton(withTitle: "Enable This Session")
        busy = true
        let consent = alert.runModal() == .alertSecondButtonReturn
        busy = false
        refreshActions()
        guard consent, modeSwitchAllowed, connectionMode == mode else { return }
        if mode == .advanced {
            guard advancedTarget?.1 == advancedKey else { return }
        } else {
            guard attachment.interface == interface else { return }
        }
        startConnection(automatic: false, uploadTrial: true)
    }
    #endif

    #if MOUNTORA_RENAME_TRIAL
    private static var renameAgentDigest: String? {
        Bundle.main.object(forInfoDictionaryKey: "MountoraADBRenameAgentSHA256") as? String
    }

    #if MOUNTORA_LARGE_ADB_UPLOAD
    @objc private func copyAndroidFile() {
        if let copyAndroidTask {
            copyAndroidTask.cancel()
            return
        }
        guard let origin = volume, origin.renameTrial, origin.isMounted,
              let endpoint = origin.endpoint.url, !busy, !sleeping, !sessionFailed else { return }
        let download = origin.mountpoint.appendingPathComponent("Phone/Download", isDirectory: true)
        let picker = NSOpenPanel()
        picker.title = "Choose an item from the mounted Android Download folder"
        let treePin = Bundle.main.object(forInfoDictionaryKey: "MountoraADBTreeAgentSHA256") as? String ?? ""
        picker.canChooseDirectories = treePin.range(of: "^[a-f0-9]{64}$", options: .regularExpression) != nil
        picker.directoryURL = download
        picker.allowsMultipleSelection = false
        picker.resolvesAliases = false
        guard picker.runModal() == .OK, let source = picker.url else { return }
        let relative = Array(source.pathComponents.dropFirst(download.pathComponents.count))
        func supported(_ name: String) -> Bool {
            name.range(of: #"\A[A-Za-z0-9](?:[A-Za-z0-9 ._-]{0,94}[A-Za-z0-9_-])?\z"#,
                       options: .regularExpression) != nil
        }
        let properties = try? source.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey])
        let folder = picker.canChooseDirectories && properties?.isDirectory == true
        guard source.pathComponents.starts(with: download.pathComponents),
              (1...6).contains(relative.count), relative.allSatisfy(supported),
              properties?.isSymbolicLink == false, folder || properties?.isRegularFile == true else {
            notice("Choose one supported Android item under Phone → Download.")
            return
        }
        let modePrompt = NSAlert()
        modePrompt.messageText = "How do you want to copy this file?"
        modePrompt.informativeText = "Finder Duplicate prepares one adjacent copy. Copy to Folder lets you choose the destination and name."
        modePrompt.addButton(withTitle: "Copy to Folder")
        modePrompt.addButton(withTitle: "Prepare Finder Duplicate")
        modePrompt.addButton(withTitle: "Cancel")
        let action = folder ? .alertFirstButtonReturn : modePrompt.runModal()
        guard action == .alertFirstButtonReturn || action == .alertSecondButtonReturn else { return }
        let duplicate = action == .alertSecondButtonReturn
        var destination = folder ? [] : Array(relative.dropLast())
        let target = NSOpenPanel()
        target.title = "Choose an Android destination folder"
        target.directoryURL = source.deletingLastPathComponent()
        target.canChooseFiles = false
        target.canChooseDirectories = true
        target.resolvesAliases = false
        if !duplicate && !folder {
            guard target.runModal() == .OK, let selected = target.url else { return }
            destination = Array(selected.pathComponents.dropFirst(download.pathComponents.count))
            guard selected.pathComponents.starts(with: download.pathComponents),
              destination.count <= 5, destination.allSatisfy(supported),
              (try? selected.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]))
                  .map({ $0.isDirectory == true && $0.isSymbolicLink == false }) == true else {
                notice("Choose Download or an existing supported folder inside it.")
                return
            }
        }
        let prompt = NSAlert()
        prompt.messageText = duplicate ? "Confirm Finder’s expected duplicate name" : "Name the Android copy"
        prompt.informativeText = (folder ? "The copied tree will be created directly in Download. " : "") +
            "Use a new name of up to 96 characters. Start with a letter or digit. Spaces, dots, underscores and hyphens are allowed, with no trailing space or dot."
        let name = NSTextField(frame: NSRect(x: 0, y: 0, width: 320, height: 24))
        name.stringValue = source.deletingPathExtension().lastPathComponent + " copy" +
            (source.pathExtension.isEmpty ? "" : "." + source.pathExtension)
        prompt.accessoryView = name
        prompt.window.initialFirstResponder = name
        prompt.addButton(withTitle: "Continue")
        prompt.addButton(withTitle: "Cancel")
        guard prompt.runModal() == .alertFirstButtonReturn,
              volume?.mountpoint == origin.mountpoint, origin.isMounted,
              !busy, !sleeping, !sessionFailed else { return }
        guard supported(name.stringValue) else {
            notice("The new filename is outside the supported naming rules.")
            return
        }
        let base = endpoint.appendingPathComponent("Phone").appendingPathComponent("Download")
        let sourceURL = relative.reduce(base) { $0.appendingPathComponent($1) }
        var request = URLRequest(url: sourceURL)
        request.httpMethod = "COPY"
        if duplicate { request.setValue("1", forHTTPHeaderField: "X-Mountora-Prepare-Duplicate") }
        let targetURL = destination.reduce(base) { $0.appendingPathComponent($1) }.appendingPathComponent(name.stringValue)
        request.setValue(targetURL.absoluteString, forHTTPHeaderField: "Destination")
        request.setValue("F", forHTTPHeaderField: "Overwrite")
        request.setValue("0", forHTTPHeaderField: "Depth")
        request.setValue("Basic " + Data("finder:\(origin.endpoint.password)".utf8).base64EncodedString(),
                         forHTTPHeaderField: "Authorization")
        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [:]
        config.timeoutIntervalForRequest = 2 * 60 * 60 + 90
        let session = URLSession(configuration: config)
        copyAndroidTask = session.dataTask(with: request) { [weak self] _, response, error in
            session.finishTasksAndInvalidate()
            DispatchQueue.main.async {
                guard let self else { return }
                self.copyAndroidTask = nil
                self.refreshActions()
                guard self.volume?.mountpoint == origin.mountpoint else { return }
                if (response as? HTTPURLResponse)?.statusCode == 201 {
                    self.status.title = "Copy verified · Eject to end the session"
                } else if duplicate && (response as? HTTPURLResponse)?.statusCode == 202 {
                    NSWorkspace.shared.activateFileViewerSelecting([source])
                    self.notice("In Finder, select Duplicate for the chosen file. Mountora will only accept the approved destination and bytes. This approval expires shortly.")
                } else if error != nil || (response as? HTTPURLResponse)?.statusCode == 503 {
                    self.notice("Copy completion is unconfirmed. Inspect the destination and journal before taking further action.")
                } else {
                    self.status.title = "Copy declined or refused · Check both names"
                }
            }
        }
        copyAndroidTask?.resume()
        refreshActions()
    }
    #endif

    @objc private func confirmRenameTrial() {
        guard connectionMode == .advanced, modeSwitchAllowed, let target = advancedTarget,
              let digest = Self.renameAgentDigest,
              digest.range(of: "^[a-f0-9]{64}$", options: .regularExpression) != nil else { return }
        let alert = NSAlert()
        alert.alertStyle = .critical
        alert.messageText = "Open a recovery session?"
        alert.informativeText = "Rename, move and deletion are disabled because Android cannot guarantee the identity of the selected file at commit. You can inspect an earlier uncertain operation."
        #if MOUNTORA_LARGE_ADB_UPLOAD
        alert.messageText = "Enable copy and recovery?"
        alert.informativeText += "\n\nUse Copy Android Item to copy to a new name under Download. The source stays in place."
        #endif
        alert.addButton(withTitle: "Keep Read-Only")
        alert.addButton(withTitle: "Enable This Session")
        busy = true
        let approved = alert.runModal() == .alertSecondButtonReturn
        busy = false
        refreshActions()
        guard approved, modeSwitchAllowed, connectionMode == .advanced,
              advancedTarget?.1 == target.1 else { return }
        startConnection(automatic: false, renameTrial: true)
    }
    #endif

    #if MOUNTORA_DELETE_TRIAL
    private func confirmFinderOperation(_ pending: FinderBetaStatus.PendingFileOperation, volume: FinderVolume,
                                        sampledAt: TimeInterval) {
        // Never approve an old worker's path-based destructive operation.
        guard volume.renameTrial, pending.copying == true, pending.proposed != nil,
              let destination = pending.destinationPath else { return }
        let expiry = "Finder confirmation expired"
        let remaining = pending.seconds - (ProcessInfo.processInfo.systemUptime - sampledAt)
        guard !busy, !sleeping, !quitPending, remaining.isFinite, remaining > 0,
              lastFileOperationTicket != pending.ticket, let commands, let replies else { return }
        lastFileOperationTicket = pending.ticket
        busy = true
        refreshActions()
        let alert = NSAlert()
        alert.alertStyle = .critical
        alert.messageText = "Copy “\(pending.name)”?"
        let count = pending.treeItems.map { "\($0) items, " } ?? ""
        alert.informativeText = "From \(pending.path)\nTo \(destination)\n\(count)\(pending.size) bytes\n\nThe destination must be new. An interrupted copy can leave a partial result."
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Copy Item")
        let timer = Timer(timeInterval: min(remaining, 22), repeats: false) { _ in
            if NSApplication.shared.modalWindow === alert.window {
                NSApplication.shared.stopModal(withCode: .abort)
            }
        }
        RunLoop.main.add(timer, forMode: .modalPanel)
        NSApplication.shared.activate(ignoringOtherApps: true)
        let response = alert.runModal()
        timer.invalidate()
        if response == .abort {
            // Do not send a denial for an expired prompt. The worker
            // owns expiry and will report it on the next status sample.
            busy = false
            status.title = expiry
            refreshActions()
            sample()
            return
        }
        let approved = response == .alertSecondButtonReturn && !sleeping &&
            !quitPending && self.volume?.mountpoint == volume.mountpoint
        let command = "\(approved ? "APPROVE" : "DENY") \(pending.ticket)\n"
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = Result {
                try commands.write(contentsOf: Data(command.utf8))
                return try JSONDecoder().decode(DeleteTrialReply.self, from: Self.line(replies, timeout: 3, limit: 8192))
            }
            DispatchQueue.main.async {
                guard let self else { return }
                self.busy = false
                guard self.volume?.mountpoint == volume.mountpoint else { return }
                switch result {
                case .success(let reply):
                    if reply.accepted == true {
                        self.status.title = approved ? "Checking approved file…" : "Finder copy canceled"
                    } else if reply.expired == true {
                        self.status.title = expiry
                    } else {
                        self.status.title = reply.error ?? "Finder copy decision refused"
                    }
                    self.refreshActions()
                    self.sample()
                case .failure:
                    self.status.title = "Copy outcome unknown · Check both paths"
                    self.eject()
                }
            }
        }
    }
    #endif

    #if MOUNTORA_TREE_TRIAL
    @objc private func cancelTree() {
        guard volume?.mkdirTrial == true, let commands else { return }
        try? commands.write(contentsOf: Data("CANCEL_TREE\n".utf8))
    }
    #endif

    #if MOUNTORA_MKDIR_TRIAL
    fileprivate static var mkdirAgentDigest: String? {
        #if MOUNTORA_TREE_TRIAL
        Bundle.main.object(forInfoDictionaryKey: "MountoraADBTreeAgentSHA256") as? String
        #else
        Bundle.main.object(forInfoDictionaryKey: "MountoraADBMkdirAgentSHA256") as? String
        #endif
    }

    @objc private func confirmMkdirTrial() {
        guard modeSwitchAllowed, connectionMode == .advanced, let target = advancedTarget else { return }
        guard let digest = Self.mkdirAgentDigest,
              digest.range(of: "^[a-f0-9]{64}$", options: .regularExpression) != nil else {
            notice("The checksum pin for this folder operation is missing or invalid.")
            return
        }
        #if MOUNTORA_TREE_TRIAL
        let panel = NSOpenPanel()
        panel.title = "Select one folder to copy"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.resolvesAliases = false
        guard panel.runModal() == .OK, let source = panel.url?.path else { return }
        #else
        let source: String? = nil
        #endif
        let alert = NSAlert()
        #if MOUNTORA_TREE_TRIAL
        alert.messageText = "Enable one private Finder folder copy?"
        alert.informativeText = "Copy the exact selected folder into Phone → Download after the mount opens. The destination must be new and all names must match the supported folder and file naming rules. This trial permits 32 items, four levels below the root, 32 MiB per file, and 128 MiB total. Use Cancel Folder Copy in Mountora to stop the selected tree. Finder may show only an item count, which leaves Finder Stop without an exact folder name. Mountora preserves incomplete folders for inspection."
        #else
        alert.messageText = "Enable one experimental Finder folder creation?"
        alert.informativeText = "Copy one empty Mac folder into Phone → Download. Use a new name made of letters, digits, spaces, dots, underscores or hyphens. Start with a letter or digit, use at most 96 characters and avoid trailing spaces or dots. You can create the folder directly in Download or under an existing supported subfolder. Install this build’s pinned Android helper first. If the outcome is uncertain, inspect the exact folder before proceeding."
        #endif
        alert.addButton(withTitle: "Keep Read-Only")
        alert.addButton(withTitle: "Enable This Session")
        busy = true
        let accepted = alert.runModal() == .alertSecondButtonReturn
        busy = false
        refreshActions()
        guard accepted, modeSwitchAllowed, connectionMode == .advanced, advancedTarget?.1 == target.1 else { return }
        startConnection(automatic: false, mkdirTrial: true, treeSource: source)
    }
    #endif

    private func startConnection(automatic: Bool, deleteTrial: Bool = false, uploadTrial: Bool = false, renameTrial: Bool = false, mkdirTrial: Bool = false, treeSource: String? = nil, notifiedInterface: UInt64? = nil) {
        let advanced: (URL, String)?
        #if PERSONAL_READ_ONLY
        advanced = connectionMode == .advanced ? advancedTarget : nil
        if connectionMode == .advanced, advanced == nil {
            if !automatic { lastADBProbe = 0; observeAdvanced() }
            return
        }
        #else
        advanced = nil
        #endif
        #if MOUNTORA_UPDATER
        guard !updateHandoff else { return }
        #endif
        guard guardedEndpoint == nil && !busy && !sleeping && volume == nil && !quitPending else { return }
        #if PERSONAL_USE
        guard safetyReviewed else { return }
        let expected: UInt64?
        if let advanced {
            #if PERSONAL_READ_ONLY
            guard !automatic || advancedAttempt != advanced.1 else { return }
            advancedAttempt = advanced.1
            #endif
            expected = nil
        } else {
            guard let selected = attachment.admit(automatic: automatic, notifiedInterface: notifiedInterface) else { return }
            expected = selected
            // Only a regular read-only startup can authorize re-attachment.
            let allow = mtpArrivalMonitor != nil && notifiedInterface == nil &&
                !deleteTrial && !uploadTrial && !renameTrial && !mkdirTrial
            mtpReattachment.begin(allow ? PersonalAttachmentRegistry.reconnectTarget(interface: selected) : nil)
        }
        mountLog.info("stage=mount_attempt automatic=\(automatic, privacy: .public)")
        #else
        let expected: UInt64? = nil
        #endif
        #if PERSONAL_USE && PERSONAL_AGENT_TEST
        testMountAttempts += 1
        let injectFailure = failNextTestMount
        failNextTestMount = false
        #else
        let injectFailure = false
        #endif
        busy = true
        sessionFailed = false
        status.title = Self.personal ? "Opening Android in Finder…" : "Opening synthetic Finder volume…"
        #if PERSONAL_READ_ONLY
        let hybridReads = connectionMode == .hybrid
        let mtpADB = (hybridReads || (deleteTrial && connectionMode == .standard)) ? verifiedADB() : nil
        #else
        let hybridReads = false
        let mtpADB: URL? = nil
        #endif
        refreshActions()
        DispatchQueue.global(qos: .userInitiated).async { [weak self, lease] in
            do {
                if injectFailure { throw FinderBetaError.mountDenied }
                if deleteTrial || (uploadTrial && hybridReads), advanced == nil, mtpADB == nil { throw PersonalLaunchFailure(status: 14) }
                let (worker, input, result, mounted) = try Self.startSession(
                    lease: lease, expectedInterface: expected, mtpADB: mtpADB, hybridReads: hybridReads,
                    advancedADB: advanced, deleteTrial: deleteTrial, uploadTrial: uploadTrial, renameTrial: renameTrial, mkdirTrial: mkdirTrial, treeSource: treeSource)
                DispatchQueue.main.async {
                    self?.process = worker
                    worker.terminationHandler = { [weak self] child in
                        DispatchQueue.main.async {
                            guard let self, self.process === child, !self.busy, !self.sleeping else { return }
                            if Self.personal { self.ejectDisconnectedVolume(.workerExited) }
                            else if !self.sessionFailed { self.updateStatus(FinderBetaStatus(state: .workerExited)) }
                        }
                    }
                    self?.commands = input
                    self?.replies = result
                    self?.volume = mounted
                    self?.busy = false
                    #if PERSONAL_USE
                    self?.mountedInterface = expected
                    self?.mtpReattachment.begin(nil)
                    if advanced == nil, self?.attachment.interface != expected {
                        self?.updateStatus(FinderBetaStatus(state: .modeChanged))
                        self?.eject()
                        return
                    }
                    #endif
                    if self?.sleeping == true {
                        self?.willSleep()
                        return
                    }
                    self?.retryAvailable = false
                    self?.updateStatus(FinderBetaStatus(state: .ready))
                    self?.monitorMount()
                }
            } catch {
                DispatchQueue.main.async {
                    self?.busy = false
                    if let pending = error as? PendingFinderMount {
                        self?.retainForMountCleanup(pending.volume)
                        return
                    }
                    #if PERSONAL_USE
                    if let self, let expected, (error as? PersonalLaunchFailure)?.status == 44 {
                        self.attachment.startupTerminated(on: expected)
                        self.status.title = PersonalMTPReattachment.waitingTitle
                        mountLog.info("stage=mount_attempt outcome=attachment_ended")
                        self.refreshActions()
                        if let target = self.mtpReattachment.terminated() {
                            self.resumeAfterMTPArrival(target)
                        }
                        return
                    }
                    self?.mtpReattachment.begin(nil)
                    #endif
                    self?.updateStatus(FinderBetaStatus(state: .workerExited))
                    #if MOUNTORA_TREE_TRIAL
                    if mkdirTrial {
                        self?.notice("The folder-copy session did not start. Check the selected source name, supported entries and size limits, then check the authorized USB connection.")
                    }
                    #endif
                    #if MOUNTORA_DELETE_TRIAL
                    if deleteTrial {
                        let detail = (error as? PersonalLaunchFailure)?.message ??
                            "Check File Transfer and authorize USB debugging for this Mac before trying again."
                        self?.notice("The deletion-enabled session did not start. \(detail)")
                    }
                    #endif
                    if Self.personal {
                        mountLog.error("stage=mount_attempt outcome=failed")
                        #if PERSONAL_USE
                        if expected != nil, let failure = error as? PersonalLaunchFailure,
                           failure.requiresManualStorageRetry {
                            self?.attachment.requireStorageRetryByUser()
                        }
                        #endif
                        if case FinderBetaError.mountTimedOut = error {
                            self?.status.title = "Android mount timed out"
                        } else {
                            self?.status.title = (error as? PersonalLaunchFailure)?.message ?? "Android could not be mounted"
                        }
                        self?.refreshActions()
                    } else {
                        self?.notice("The synthetic volume could not be verified. Check that Python 3.10 or later is available.")
                    }
                }
            }
        }
    }

    #if PERSONAL_USE && PERSONAL_AGENT_TEST
    static func verifyDisconnectedBusyEject(lease: FinderBetaExclusiveLease) throws {
        guard leaseRootIsIsolated else { throw FinderBetaError.invalidSession }
        let menu = FinderBetaMenu(lease: lease)
        menu.safetyReviewed = false
        menu.applicationDidFinishLaunching(Notification(name: NSApplication.didFinishLaunchingNotification))
        let volume = try FinderVolume(FinderEndpoint(port: 49152, password: String(repeating: "a", count: 48), host: nil))
        let pipe = try commandPipe()
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/bin/cat")
        child.standardInput = pipe
        child.standardOutput = FileHandle.nullDevice
        try child.run()
        defer { try? pipe.fileHandleForWriting.close(); child.waitUntilExit() }
        menu.volume = volume
        menu.commands = pipe.fileHandleForWriting
        menu.process = child
        menu.simulateBusyEject = true
        func wait(_ predicate: () -> Bool) throws {
            let limit = Date(timeIntervalSinceNow: 5)
            while !predicate() && Date() < limit {
                RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.02))
            }
            guard predicate() else { throw FinderBetaError.ejectFailed }
        }
        func unmounted(_ path: URL) {
            NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.didUnmountNotification, object: nil,
                userInfo: [NSWorkspace.volumeURLUserInfoKey: path])
        }

        #if MOUNTORA_TREE_TRIAL
        var tree = try FinderVolume(volume.endpoint, mkdirTrial: true)
        menu.volume = tree
        func report(_ phase: String, _ count: Int = 5, _ bytes: Int = 42) throws {
            let json = """
            {"state":"ready","sentToFinder":0,"readBackend":"adb","treePhase":"\(phase)",
             "treeEntries":5,"treeCompleted":\(count),"treeBytes":42,"treeVerified":\(bytes)}
            """
            menu.updateStatus(try JSONDecoder().decode(FinderBetaStatus.self, from: Data(json.utf8)))
        }
        for (phase, count, bytes) in [("running",5,42), ("interrupted",5,42),
                                     ("complete",4,42), ("complete",5,41)] {
            try report(phase, count, bytes)
            guard !menu.allowsDeferredEject else { throw FinderBetaError.ejectFailed }
        }
        try report("complete")
        menu.eject()
        try wait { menu.ejectRetryTimer != nil && !menu.busy }
        guard child.isRunning, !menu.deferredEjectItem.isHidden else { throw FinderBetaError.ejectFailed }
        menu.toggleDeferredEject()
        guard menu.ejectDeadline == nil, menu.ejectRetryTimer == nil, child.isRunning
        else { throw FinderBetaError.ejectFailed }
        menu.ejectDeadline = 0
        menu.retryDeferredEject(at: tree.mountpoint)
        guard menu.ejectDeadline == nil, !menu.busy, child.isRunning else { throw FinderBetaError.ejectFailed }
        try tree.finishUnmounted()
        menu.volume = volume
        print("PASS only verified folder copies allow cancellable busy eject retries")
        #endif
        menu.ejectDisconnectedVolume(.usbLost)
        try wait { menu.ejectSawBusyVolume && !menu.busy }
        guard child.isRunning, menu.volume != nil, menu.sessionFailed,
              menu.status.title == "Volume disconnected. Close windows using it, then eject"
        else { throw FinderBetaError.ejectFailed }
        unmounted(volume.directory.appendingPathComponent("unrelated"))
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        guard child.isRunning, menu.volume != nil else { throw FinderBetaError.ejectFailed }

        unmounted(volume.mountpoint)
        try wait { menu.volume == nil && !menu.busy }
        guard !child.isRunning, child.terminationStatus == 0, menu.process == nil, menu.commands == nil,
              !FileManager.default.fileExists(atPath: volume.directory.path)
        else { throw FinderBetaError.ejectFailed }
        print("PASS busy disconnect retains worker until confirmed external unmount")
    }

    private static var leaseRootIsIsolated: Bool {
        FinderBetaExclusiveLease.root.path != FileManager.default.temporaryDirectory.resolvingSymlinksInPath().path
    }

    static func verifyAutomaticLifecycle(lease: FinderBetaExclusiveLease) throws {
        // An exit can race a STATUS or SUSPEND command. The write must throw,
        // so the menu app survives to release the mount.
        let broken = try commandPipe()
        try broken.fileHandleForReading.close()
        do {
            try broken.fileHandleForWriting.write(contentsOf: Data("STATUS\n".utf8))
            throw FinderBetaError.unexpectedVolume
        } catch is CocoaError {}
        let menu = FinderBetaMenu(lease: lease)
        func wait(_ seconds: TimeInterval, until condition: () -> Bool) throws {
            let deadline = ProcessInfo.processInfo.systemUptime + seconds
            while !condition() && ProcessInfo.processInfo.systemUptime < deadline {
                RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.025))
            }
            guard condition() else { throw FinderBetaError.serviceUnavailable }
        }
        func observe(_ seconds: TimeInterval) {
            RunLoop.main.run(until: Date(timeIntervalSinceNow: seconds))
        }
        defer {
            menu.attachmentTimer?.invalidate()
            if menu.volume != nil { menu.eject(); try? wait(7) { menu.volume == nil } }
        }
        // The phone is already present when the app launches, but not yet in File Transfer mode.
        menu.safetyReviewed = false
        menu.simulatedAttachment = .present(key: "port-1", interface: 71)
        menu.applicationDidFinishLaunching(Notification(name: NSApplication.didFinishLaunchingNotification))
        observe(0.9)
        menu.start()
        guard menu.testMountAttempts == 0, menu.attachmentTimer == nil,
              menu.status.title == "Review write safety to connect" else {
            throw FinderBetaError.sessionBusy
        }
        menu.safetyReviewed = true
        menu.simulatedAttachment = .present(key: "port-1", interface: nil)
        menu.beginAttachmentMonitoring()
        menu.simulatedAttachment = .present(key: "port-1", interface: 71)
        try wait(12) { menu.volume != nil }
        guard menu.testMountAttempts == 1 else { throw FinderBetaError.sessionBusy }
        // A normal eject leaves that attachment consumed, even across a mode change.
        menu.updateStorage([FinderBetaStatus.Storage(name: "Fixture storage", primary: true, total: 100, free: 60)])
        guard !menu.storageMenuItems.isEmpty else { throw FinderBetaError.serviceUnavailable }
        // A descriptor held outside the volume queue reaches the kernel's busy
        // refusal rather than just waiting behind the refresh operation.
        func holdVolume() throws -> Int32 {
            guard let point = menu.volume?.mountpoint else { throw FinderBetaError.unexpectedVolume }
            let fd = open(point.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { throw FinderBetaError.serviceUnavailable }
            return fd
        }
        do {
            let held = try holdVolume()
            defer { close(held) }
            menu.eject()
            try wait(5) { menu.ejectSawBusyVolume && !menu.busy }
            guard menu.volume?.isMounted == true, menu.process?.isRunning == true,
                  !menu.deferredEjectItem.isHidden, menu.deferredEjectItem.isEnabled
            else { throw FinderBetaError.ejectFailed }
            menu.toggleDeferredEject()
            try wait(5) { menu.ejectRetryTimer != nil && !menu.busy }
            menu.toggleDeferredEject()
            guard menu.ejectDeadline == nil, menu.ejectRetryTimer == nil, menu.volume?.isMounted == true
            else { throw FinderBetaError.ejectFailed }
        }
        // Hold a refresh descriptor until Eject has been requested.
        guard let point = menu.volume?.mountpoint else { throw FinderBetaError.unexpectedVolume }
        let opened = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        menu.volumeQueue.async {
            let fd = open(point.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { return }
            defer { close(fd) }
            opened.signal()
            _ = release.wait(timeout: .now() + 3)
        }
        guard opened.wait(timeout: .now() + 2) == .success else { throw FinderBetaError.serviceUnavailable }
        menu.eject()
        observe(0.2)
        let draining = menu.busy && menu.volume?.isMounted == true
        release.signal()
        guard draining else { throw FinderBetaError.ejectFailed }
        try wait(8) { menu.volume == nil && !menu.busy }
        guard menu.storageMenuItems.isEmpty, menu.displayedStorage == nil else {
            throw FinderBetaError.unexpectedVolume
        }
        menu.simulatedAttachment = .present(key: "port-1", interface: nil)
        observe(0.9)
        menu.simulatedAttachment = .present(key: "port-1", interface: 72)
        observe(1)
        guard menu.testMountAttempts == 1 else { throw FinderBetaError.sessionBusy }
        // New physical attachment: one failed mount, then no automatic retries.
        menu.simulatedAttachment = .absent
        try wait(5) { menu.attachment.key == nil }
        menu.failNextTestMount = true
        menu.simulatedAttachment = .present(key: "port-1", interface: 73)
        try wait(5) { menu.testMountAttempts == 2 && !menu.busy }
        observe(1.6)
        guard menu.testMountAttempts == 2 && menu.volume == nil && menu.sessionFailed else {
            throw FinderBetaError.unexpectedVolume
        }
        menu.start()
        try wait(12) { menu.volume != nil }
        guard menu.testMountAttempts == 3 else { throw FinderBetaError.sessionBusy }
        do {
            let held = try holdVolume()
            defer { close(held) }
            menu.eject()
            try wait(5) { menu.ejectSawBusyVolume && !menu.busy }
            menu.toggleDeferredEject()
            try wait(5) { menu.ejectRetryTimer != nil && !menu.busy }
        }
        try wait(8) { menu.volume == nil && !menu.busy }
        guard menu.process == nil, menu.ejectDeadline == nil, menu.ejectRetryTimer == nil
        else { throw FinderBetaError.ejectFailed }
        menu.start()
        try wait(12) { menu.volume != nil }
        menu.simulatedAttachment = .absent
        try wait(10) { menu.volume == nil && !menu.busy && menu.attachment.key == nil }
        guard menu.testMountAttempts == 4, menu.status.title == FinderBetaStatus(state: .usbLost).title
        else { throw FinderBetaError.sessionBusy }
        menu.simulatedAttachment = .present(key: "port-2", interface: 74)
        try wait(12) { menu.volume != nil }
        menu.monitor?.invalidate() // ensure only termination notification can initiate cleanup
        try menu.commands?.write(contentsOf: Data("STOP\n".utf8))
        try wait(10) { menu.volume == nil && !menu.busy }
        guard menu.testMountAttempts == 5, menu.process == nil, menu.retryItem.isEnabled,
              menu.status.title == FinderBetaStatus(state: .workerExited).title
        else { throw FinderBetaError.unexpectedVolume }
        menu.start()
        try wait(12) { menu.volume != nil }
        menu.willSleep()
        guard menu.attachmentTimer == nil, !menu.openItem.isEnabled else { throw FinderBetaError.sessionBusy }
        menu.didWake()
        try wait(10) { menu.volume == nil && !menu.busy }
        guard menu.testMountAttempts == 6, menu.attachmentTimer != nil, menu.retryItem.isEnabled,
              menu.status.title == FinderBetaStatus(state: .sleep).title
        else { throw FinderBetaError.unexpectedVolume }
        print("PASS mock startup, delayed File Transfer, busy eject, deferred eject and cancellation, mode changes, mount failure, Retry, disconnect, service exit and sleep/wake")
    }
    #endif

    private func mountGuarded(_ endpoint: FinderEndpoint) {
        busy = true
        status.title = "Verifying guarded Finder volume…"
        refreshActions()
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            do {
                var owned = try FinderVolume(endpoint)
                do { try owned.mount() }
                catch {
                    do { try owned.eject() }
                    catch { throw PendingFinderMount(volume: owned) }
                    throw error
                }
                let mounted = owned
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.volume = mounted
                    self.busy = false
                    self.updateStatus(FinderBetaStatus(state: self.sleeping ? .sleep : .ready))
                    self.monitorMount()
                    self.publish(event: "mounted", path: mounted.mountpoint.path)
                    if self.sleeping { self.publish(event: "suspended") }
                    let input = FileHandle.standardInput
                    input.readabilityHandler = { [weak self] handle in
                        let bytes = handle.availableData
                        if bytes.isEmpty { handle.readabilityHandler = nil }
                        DispatchQueue.main.async { [weak self] in self?.handleGuardedControl(bytes) }
                    }
                }
            } catch {
                DispatchQueue.main.async {
                    self?.publish(event: "mount-failed")
                    if let pending = error as? PendingFinderMount {
                        self?.retainForMountCleanup(pending.volume)
                    } else {
                        NSApplication.shared.terminate(nil)
                    }
                }
            }
        }
    }

    private func retainForMountCleanup(_ pending: FinderVolume) {
        volume = pending
        busy = false
        sessionFailed = true
        status.title = "Mount opening interrupted · Eject to finish cleanup"
        refreshActions()
    }

    private func handleGuardedControl(_ bytes: Data) {
        guard guardedEndpoint != nil else { return }
        if bytes.isEmpty || bytes.count + control.count > 512 {
            if !guardedEjectRequested { eject() }
            return
        }
        control.append(bytes)
        while let delimiter = control.firstIndex(of: 10) {
            let command = String(decoding: control.prefix(upTo: delimiter), as: UTF8.self)
            control.removeSubrange(...delimiter)
            switch command {
            case "RECONNECT":
                updateStatus(FinderBetaStatus(state: .uncertainWrite))

            case "EJECT":
                guardedEjectRequested = true
                eject()
            default:
                let prefix = "STATUS "
                if command.hasPrefix(prefix),
                   let snapshot = try? JSONDecoder().decode(FinderBetaStatus.self,
                       from: Data(command.dropFirst(prefix.count).utf8)) {
                    if !sleeping && (!sessionFailed || snapshot.state != .ready) {
                        #if PERSONAL_AGENT_TEST
                        if [.usbLost, .workerExited, .modeChanged].contains(snapshot.state) {
                            ejectDisconnectedVolume(snapshot.state)
                        } else { updateStatus(snapshot) }
                        #else
                        updateStatus(snapshot)
                        #endif
                    }
                } else {
                    eject()
                }
            }
        }
    }

    private func publish(event: String, path: String? = nil) {
        var object = ["event": event]
        if let path { object["path"] = path }
        if let bytes = try? JSONSerialization.data(withJSONObject: object) {
            try? FileHandle.standardOutput.write(contentsOf: bytes + Data([10]))
        }
    }

    static func line(_ stream: FileHandle, timeout: Double = 5, limit: Int = 256,
                     onDeadline: () -> Void = {}) throws -> Data {
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        var bytes = Data()
        while bytes.count < limit, ProcessInfo.processInfo.systemUptime < deadline {
            var source = pollfd(fd: stream.fileDescriptor, events: Int16(POLLIN), revents: 0)
            guard poll(&source, 1, 100) >= 0 else { throw FinderBetaError.serviceUnavailable }
            if source.revents & Int16(POLLIN) != 0 {
                guard let byte = try stream.read(upToCount: 1)?.first else { throw FinderBetaError.serviceUnavailable }
                if byte == 10 { return bytes }
                bytes.append(byte)
            } else if source.revents & Int16(POLLHUP | POLLERR) != 0 { throw FinderBetaError.serviceUnavailable }
        }
        if bytes.count < limit { onDeadline() }
        throw FinderBetaError.serviceUnavailable
    }

    fileprivate struct PersonalLaunchFailure: Error {
        let status: Int32
        var requiresManualStorageRetry: Bool { [41, 46, 48, 53, 54, 55, 56].contains(status) }

        var message: String {
            switch status {
            #if PERSONAL_READ_ONLY
        case 10...14: return DownloadFeedback.result(status, exited: true)
        case 15: return "ADB does not match the mounted Android device · Reconnect only the intended phone"
        #endif
            case 41: return "Waiting for Android storage · Unlock the phone, select File Transfer, allow USB data access, then choose Manual Retry."
            case 42: return "Android presented multiple or unrecognized storage volumes"
            case 49: return "Android did not answer the MTP session request. Unlock it and check File Transfer."
            case 51: return "The MTP session request could not be sent over USB. Check the cable and File Transfer."
            case 50: return "Android rejected the MTP session. Close other Android transfer apps and check File Transfer."
            case 48: return "Android listed storage but could not open it. Check Android storage, then reconnect."
            case 43: return "Connect a compatible Android device in File Transfer mode"
            case 45: return "Android is in use by another Mountora session. Eject that session, then retry."
            case 46: return "USB transfer failed while checking storage. Check the cable and File Transfer, then choose Manual Retry."
            case 53: return "Android sent an invalid MTP storage reply. Reconnect in File Transfer and choose Manual Retry."
            case 54: return "Android rejected the MTP storage request. Unlock it, check USB data access, then choose Manual Retry."
            case 55: return "No Android storage yet · Session close unconfirmed. Reconnect the phone before choosing Manual Retry."
            case 56: return "Android USB session is still closing. Wait for USB I/O to finish before reconnecting."
            case 47: return "Interrupted write. Unplug and reconnect Android, then check the destination before retrying."
            default: return "Android USB Agent unavailable"
            }
        }
    }

    private static func commandPipe() throws -> Pipe {
        let pipe = Pipe()
        // Only suppress SIGPIPE on this control channel. A racing service
        // exit must surface as EPIPE to the caller instead of killing the app.
        guard fcntl(pipe.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) == 0 else {
            throw FinderBetaError.serviceUnavailable
        }
        return pipe
    }

    static func startSession(lease: FinderBetaExclusiveLease, expectedInterface: UInt64? = nil,
                             mtpADB: URL? = nil, hybridReads: Bool = false,
                             advancedADB: (URL, String)? = nil,
                             deleteTrial: Bool = false, uploadTrial: Bool = false, renameTrial: Bool = false, mkdirTrial: Bool = false, treeSource: String? = nil) throws -> (Process, FileHandle, FileHandle, FinderVolume) {
        guard let resources = Bundle.main.resourceURL else { throw FinderBetaError.invalidSession }
        #if MOUNTORA_TREE_TRIAL
        guard mkdirTrial == (treeSource != nil) else { throw FinderBetaError.invalidSession }
        #else
        guard treeSource == nil else { throw FinderBetaError.invalidSession }
        #endif
        #if MOUNTORA_MKDIR_TRIAL
        guard !mkdirTrial || (advancedADB != nil && expectedInterface == nil && mtpADB == nil
                              && !hybridReads && !deleteTrial && !uploadTrial && !renameTrial)
        else { throw FinderBetaError.invalidSession }
        #else
        guard !mkdirTrial else { throw FinderBetaError.invalidSession }
        #endif
        #if MOUNTORA_RENAME_TRIAL
        guard !renameTrial || (advancedADB != nil && expectedInterface == nil && mtpADB == nil
                               && !hybridReads && !deleteTrial && !uploadTrial)
        else { throw FinderBetaError.invalidSession }
        #else
        guard !renameTrial else { throw FinderBetaError.invalidSession }
        #endif
        #if MOUNTORA_UPLOAD_TRIAL
        #if MOUNTORA_MTP_UPLOAD_TRIAL
        let mtpUpload = uploadTrial && expectedInterface != nil && advancedADB == nil && !hybridReads
        #else
        let mtpUpload = false
        #endif
        let adbUpload = uploadTrial && advancedADB != nil && expectedInterface == nil
        #if MOUNTORA_LARGE_ADB_UPLOAD && !MOUNTORA_RENAME_TRIAL
        guard !uploadTrial || (adbUpload && mtpADB == nil && !hybridReads && !deleteTrial)
        else { throw FinderBetaError.invalidSession }
        #endif
        let hybridUpload = uploadTrial && hybridReads && expectedInterface != nil && advancedADB == nil && mtpADB != nil
        guard !uploadTrial || (!deleteTrial && (hybridUpload || ((mtpUpload || adbUpload) && mtpADB == nil && !hybridReads)))
        else { throw FinderBetaError.invalidSession }
        #else
        guard !uploadTrial else { throw FinderBetaError.invalidSession }
        #endif
        #if PERSONAL_READ_ONLY
        let composite = mtpADB == nil ? nil : expectedInterface.flatMap(PersonalAttachmentRegistry.compositeIdentity)
        #endif
        #if MOUNTORA_UPLOAD_TRIAL
        if hybridUpload && composite == nil { throw PersonalLaunchFailure(status: 12) }
        #endif
        #if MOUNTORA_DELETE_TRIAL
        if deleteTrial && advancedADB == nil && composite == nil { throw PersonalLaunchFailure(status: 12) }
        guard !deleteTrial || advancedADB == nil || (expectedInterface == nil && mtpADB == nil)
        else { throw FinderBetaError.invalidSession }
        #else
        guard !deleteTrial else { throw FinderBetaError.invalidSession }
        #endif
        let worker = Process(), commands = try commandPipe(), replies = Pipe()
        worker.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        #if PERSONAL_USE
        worker.arguments = ["python3", "-E", "-s", "-B",
                            resources.appendingPathComponent("finder_personal_service.py").path]
        if let expectedInterface { worker.arguments?.append(String(expectedInterface)) }
        #else
        worker.arguments = ["python3", "-E", "-s", "-B", resources.appendingPathComponent("finder_beta_service.py").path,
                            "--mock-control", resources.appendingPathComponent("mock-usb-worker").path]
        #endif
        #if BUNDLED_PYTHON
        let python = resources.appendingPathComponent("PythonRuntime/bin/python3")
        guard FileManager.default.isExecutableFile(atPath: python.path) else {
            throw FinderBetaError.serviceUnavailable
        }
        worker.executableURL = python
        worker.arguments = ["-S"] + Array((worker.arguments ?? []).dropFirst())
        worker.environment = ["PATH": "/usr/bin:/bin", "LANG": "en_US.UTF-8"]
        #else
        worker.environment = ["PATH": "/Library/Frameworks/Python.framework/Versions/Current/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin", "LANG": "en_US.UTF-8"]
        #endif
        #if PERSONAL_AGENT_TEST
        if let count = ProcessInfo.processInfo.environment["MACDROIDBRIDGE_MOCK_DIRECTORY_COUNT"] {
            worker.environment?["MACDROIDBRIDGE_MOCK_DIRECTORY_COUNT"] = count
        }
        #endif
        #if PERSONAL_METADATA_VALIDATION
        worker.environment?["MACDROIDBRIDGE_METADATA_EVIDENCE"] = "1"
        #elseif PERSONAL_READ_ONLY
        worker.environment?["MOUNTORA_DOWNLOADS_ONLY"] = "1"
        #if MOUNTORA_MTP_UPLOAD_TRIAL
        if mtpUpload { worker.environment?["MOUNTORA_MTP_UPLOAD_TRIAL"] = "1" }
        #endif
        if let advancedADB {
            worker.environment?["MOUNTORA_ADVANCED_ADB"] = advancedADB.0.path
            worker.environment?["MOUNTORA_ADVANCED_KEY"] = advancedADB.1
            #if MOUNTORA_RENAME_TRIAL
            if renameTrial {
                worker.environment?["MOUNTORA_ADB_RENAME_TRIAL"] = "1"
                worker.environment?["MOUNTORA_RENAME_AGENT_SHA256"] = Self.renameAgentDigest
                #if MOUNTORA_LARGE_ADB_UPLOAD
                worker.environment?["MOUNTORA_UPLOAD_AGENT_SHA256"] = Self.adbUploadAgentDigest
                worker.environment?["MOUNTORA_TREE_AGENT_SHA256"] =
                    Bundle.main.object(forInfoDictionaryKey: "MountoraADBTreeAgentSHA256") as? String
                #endif
            }
            #endif
            #if MOUNTORA_MKDIR_TRIAL
            if mkdirTrial {
                worker.environment?["MOUNTORA_ADB_MKDIR_TRIAL"] = "1"
                #if MOUNTORA_TREE_TRIAL
                worker.environment?["MOUNTORA_ADB_TREE_SOURCE"] = treeSource
                worker.environment?["MOUNTORA_TREE_AGENT_SHA256"] = Self.mkdirAgentDigest
                #else
                worker.environment?["MOUNTORA_MKDIR_AGENT_SHA256"] = Self.mkdirAgentDigest
                #endif
            }
            #endif
            worker.environment?["HOME"] = NSHomeDirectory()
            #if MOUNTORA_DELETE_TRIAL
            if deleteTrial { worker.environment?["MOUNTORA_ADB_DELETE_TRIAL"] = "1" }
            #endif
            #if MOUNTORA_UPLOAD_TRIAL
            if uploadTrial {
                worker.environment?["MOUNTORA_ADB_UPLOAD_TRIAL"] = "1"
                #if MOUNTORA_LARGE_ADB_UPLOAD
                worker.environment?["MOUNTORA_LARGE_ADB_UPLOAD"] = "1"
                #endif
                worker.environment?["MOUNTORA_UPLOAD_AGENT_SHA256"] = Self.adbUploadAgentDigest
            }
            #endif
        }
        if let mtpADB, let composite {
            if hybridReads { worker.environment?["MOUNTORA_HYBRID_ADB"] = mtpADB.path }
            worker.environment?["MOUNTORA_COMPOSITE_ID"] = composite
            #if MOUNTORA_UPLOAD_TRIAL
            if hybridUpload {
                worker.environment?["HOME"] = NSHomeDirectory()
                worker.environment?["MOUNTORA_HYBRID_UPLOAD_TRIAL"] = "1"
                worker.environment?["MOUNTORA_UPLOAD_AGENT_SHA256"] = Self.adbUploadAgentDigest
            }
            #endif
            #if MOUNTORA_DELETE_TRIAL
            if deleteTrial {
                worker.environment?["HOME"] = NSHomeDirectory()
                worker.environment?["MOUNTORA_MTP_DELETE_ADB"] = mtpADB.path
            }
            #endif
        }
        #endif
        #if MOUNTORA_FILE_MANAGEMENT_PREVIEW && MOUNTORA_UPLOAD_TRIAL
        if adbUpload || hybridUpload {
            worker.environment?["MOUNTORA_VERSIONED_UPLOAD_AGENT"] = "1"
        }
        #endif
        worker.standardInput = commands
        worker.standardOutput = replies
        #if !PERSONAL_USE || PERSONAL_AGENT_TEST
        worker.standardError = CommandLine.arguments.contains("--offline-mount-check") ? FileHandle.standardError : FileHandle.nullDevice
        #else
        worker.standardError = lease.workerLease
        worker.environment?["MACDROIDBRIDGE_INHERITED_LEASE"] = "1"
        #endif
        try worker.run()
        let output = replies.fileHandleForReading
        #if PERSONAL_USE
        var random = SystemRandomNumberGenerator()
        let password = (0..<24).map { _ in String(format: "%02x", UInt8.random(in: .min ... .max, using: &random)) }.joined()
        struct StartupAddress: Decodable { let port: Int; let host: String? }
        #endif
        var owned: FinderVolume?
        do {
            #if PERSONAL_USE
            try commands.fileHandleForWriting.write(contentsOf: Data((password + "\n").utf8))
            // The native MTP startup adds a 250 ms publication window and a
            // 2 s interrupt drain allowance to the original service budget.
            let startupTimeout = advancedADB == nil ? 17.25 : 15.0
            let startup = try line(output, timeout: startupTimeout) {
                mountLog.error("stage=worker_startup outcome=timeout timer=worker-watchdog timeout_s=\(startupTimeout, privacy: .public)")
            }
            let address = try JSONDecoder().decode(StartupAddress.self, from: startup)
            let endpoint = FinderEndpoint(port: address.port, password: password, host: address.host)
            #else
            let endpoint = try JSONDecoder().decode(FinderEndpoint.self, from: line(output, timeout: 5))
            #endif
            owned = try FinderVolume(endpoint, deleteTrial: deleteTrial, uploadTrial: uploadTrial, renameTrial: renameTrial, mkdirTrial: mkdirTrial)
            try owned!.mount()
            return (worker, commands.fileHandleForWriting, output, owned!)
        } catch {
            var pending: PendingFinderMount?
            if var owned {
                do { try owned.eject() }
                catch { pending = PendingFinderMount(volume: owned) }
            }
            try? commands.fileHandleForWriting.close()
            if personal {
                let stopDeadline = ProcessInfo.processInfo.systemUptime + 1
                while worker.isRunning && ProcessInfo.processInfo.systemUptime < stopDeadline {
                    Thread.sleep(forTimeInterval: 0.025)
                }
                if worker.isRunning, expectedInterface != nil {
                    // Closing stdin requests shutdown. The native worker may
                    // still own the interface while a callback is outstanding.
                    if let pending { throw pending }
                    throw PersonalLaunchFailure(status: 56)
                }
                if worker.isRunning { worker.terminate() }
                worker.waitUntilExit()
                if let pending { throw pending }
                if case FinderBetaError.mountTimedOut = error { throw error }
                if worker.terminationStatus != 0 {
                    let code = worker.terminationStatus
                    mountLog.error("stage=service outcome=exited exit_code=\(code, privacy: .public)")
                    throw PersonalLaunchFailure(status: code)
                }
            }
            if let pending { throw pending }
            throw error
        }
    }

    static func readStatus(commands: FileHandle, replies: FileHandle, volume: FinderVolume) throws -> FinderBetaStatus {
        try commands.write(contentsOf: Data("STATUS\n".utf8))
        let status = try JSONDecoder().decode(FinderBetaStatus.self, from: line(replies, timeout: 2, limit: 8192))
        if personal, !volume.deleteTrial, status.state == .ready, let parts = status.refreshDirectory {
            volume.refreshDirectory(parts)
        }
        return status
    }

    private func sample() {
        guard !busy, let volume, !volume.awaitingOpeningCleanup else { return }
        if !volume.isMounted {
            if disconnectedMountpoint == nil { eject() }
            return
        }
        guard (Self.personal || menuVisible), !sampling, !sleeping, !sessionFailed, let commands, let replies else { return }
        sampling = true
        let expectedMount = volume.mountpoint
        volumeQueue.async { [weak self] in
            let sampledAt = ProcessInfo.processInfo.systemUptime
            let answer = try? Self.readStatus(commands: commands, replies: replies, volume: volume)
            DispatchQueue.main.async {
                guard let self else { return }
                self.sampling = false
                if self.volume?.mountpoint == expectedMount, !self.busy && !self.sleeping && !self.sessionFailed {
                    let state = answer ?? FinderBetaStatus(state: .workerExited)
                    if Self.personal, [.usbLost, .workerExited, .modeChanged].contains(state.state) {
                        self.recordDownloadStatus(state)
                        self.ejectDisconnectedVolume(state.state)
                    } else {
                        self.updateStatus(state)
                        if Self.personal, state.state != .ready { self.eject() }
                    }
                }
                #if MOUNTORA_DELETE_TRIAL
                let pending = volume.renameTrial ? answer?.renameTrialPending : answer?.deleteTrialPending
                if let pending, self.volume?.mountpoint == expectedMount, volume.deleteTrial || volume.renameTrial {
                    self.confirmFinderOperation(pending, volume: volume, sampledAt: sampledAt)
                }
                #endif
            }
        }
    }

    @objc private func willSleep(_ note: Notification? = nil) {
        sleeping = true
        verifiedDownloadJob?.cancel()
        #if PERSONAL_READ_ONLY
        if let adbTask, adbTask.isRunning { adbTask.terminate() }
        #endif
        #if PERSONAL_USE
        attachmentTimer?.invalidate()
        attachmentTimer = nil
        mtpArrivalMonitor = nil
        mtpReattachment.begin(nil)
        #endif
        guard volume != nil else { refreshActions(); return }
        updateStatus(FinderBetaStatus(state: .sleep))
        if guardedEndpoint != nil {
            publish(event: "suspended")
        } else if let commands {
            try? commands.write(contentsOf: Data("SUSPEND\n".utf8))
        }
    }

    @objc private func didWake(_ note: Notification? = nil) {
        sleeping = false
        #if PERSONAL_USE
        beginAttachmentMonitoring()
        #endif
        if volume != nil {
            if guardedEndpoint == nil { eject() }
            else if sessionStatus.state == .sleep { refreshActions() }
        } else {
            refreshActions()
        }
    }

    @objc private func openFinder() {
        guard !sessionFailed, !sleeping, let volume, volume.isMounted else { return }
        NSWorkspace.shared.open(volume.mountpoint)
    }

    private var verifiedFolderEject: Bool {
        #if MOUNTORA_TREE_TRIAL
        return volume?.mkdirTrial == true && sessionStatus.verifiedTreeComplete &&
            !sessionFailed && disconnectedMountpoint == nil && guardedEndpoint == nil
        #else
        return false
        #endif
    }

    private var allowsDeferredEject: Bool {
        guardedEndpoint == nil && (volume?.isReadOnly == true || verifiedFolderEject)
    }

    @objc private func toggleDeferredEject() {
        guard !busy, !sleeping, !quitPending, allowsDeferredEject, ejectSawBusyVolume else { return }
        if ejectDeadline != nil {
            stopDeferredEject()
            status.title = verifiedFolderEject ? "Folder verified · Pending eject cancelled" : "Volume busy · You can stop the copy in Finder"
            refreshActions()
            return
        }
        ejectDeadline = ProcessInfo.processInfo.systemUptime + 30
        ejectVolume()
    }

    private func stopDeferredEject() {
        ejectDeadline = nil
        ejectRetryTimer?.invalidate()
        ejectRetryTimer = nil
    }

    private func ejectDisconnectedVolume(_ state: FinderBetaStatus.State) {
        guard let current = volume, !busy, disconnectedMountpoint != current.mountpoint else { return }
        disconnectedMountpoint = current.mountpoint
        monitor?.invalidate()
        monitor = nil
        if !sessionFailed { updateStatus(FinderBetaStatus(state: state)) }
        mountLog.info("stage=disconnect_eject outcome=started")
        eject()
    }

    @objc private func eject() {
        stopDeferredEject()
        // Finder can retain the destination directory after a verified tree
        // copy. Keep the worker alive and retry only ordinary busy unmounts.
        if verifiedFolderEject && !sleeping && !quitPending {
            ejectDeadline = ProcessInfo.processInfo.systemUptime + 30
        }
        ejectVolume()
    }

    @objc private func volumeDidUnmount(_ notification: Notification) {
        guard let path = notification.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, let current = self.volume, self.disconnectedMountpoint == current.mountpoint,
                  current.hasMountpointPath(path) else { return }
            if self.busy {
                self.observedExternalUnmount = true
            } else {
                self.ejectVolume(alreadyUnmounted: true)
            }
        }
    }

    private func ejectVolume(alreadyUnmounted: Bool = false) {
        guard !busy, let current = volume else { return }
        let child = process
        let input = commands
        let output = replies
        let disconnected = disconnectedMountpoint == current.mountpoint
        #if PERSONAL_AGENT_TEST
        let injectBusy = simulateBusyEject && !alreadyUnmounted
        #endif
        #if PERSONAL_USE
        let fenceLocalEndpoint = disconnected && mountedInterface != nil && !alreadyUnmounted
        #else
        let fenceLocalEndpoint = false
        #endif
        busy = true
        refreshActions()
        volumeQueue.async { [weak self] in
            do {
                if fenceLocalEndpoint, let input, let output {
                    // Leave the detached server available during ordinary unmount.
                    // This acknowledgement travels over the app-owned pipe.
                    do {
                        try input.write(contentsOf: Data("DETACH\n".utf8))
                        let line = try Self.line(output, timeout: 2, limit: 8192)
                        if let report = try? JSONDecoder().decode(FinderBetaStatus.self, from: line) {
                            DispatchQueue.main.async { [weak self] in self?.recordDownloadStatus(report) }
                        }
                    } catch {
                        mountLog.error("stage=disconnect_eject outcome=endpoint_ack_unavailable")
                    }
                }
                var owned = current
                #if PERSONAL_AGENT_TEST
                if injectBusy { throw FinderBetaError.volumeBusy }
                #endif
                if alreadyUnmounted {
                    try owned.finishUnmounted()
                } else {
                    try owned.eject()
                }
                if disconnected { mountLog.info("stage=disconnect_eject outcome=unmounted") }
                try? input?.close()
                // The next generation may only start once the previous service exited.
                child?.waitUntilExit()
                let workerClosed = child == nil || child?.terminationStatus == 0
                try? output?.close()
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.monitor?.invalidate()
                    self.monitor = nil
                    self.commands = nil
                    self.replies = nil
                    self.process = nil
                    self.volume = nil
                    self.disconnectedMountpoint = nil
                    self.observedExternalUnmount = false
                    self.ejectSawBusyVolume = false
                    self.stopDeferredEject()
                    #if PERSONAL_USE
                    self.mountedInterface = nil
                    #endif
                    self.busy = false
                    #if MOUNTORA_UPDATER
                    if !workerClosed { self.unsettledUpdateSession = true }
                    if workerClosed && self.sessionStatus.state == .ready { self.unsettledUpdateSession = false }
                    #endif
                    if Self.personal && self.sessionFailed {
                        self.status.title = self.sessionStatus.title
                    } else if Self.personal && !workerClosed {
                        self.retryAvailable = true
                        self.status.title = "Session interrupted · Manual Retry required"
                    } else {
                        self.status.title = "Session stopped"
                    }
                    #if MOUNTORA_DELETE_TRIAL
                    if current.deleteTrial && (self.sessionFailed || !workerClosed) {
                        self.status.title = "Deletion trial interrupted · Check the phone"
                    }
                    #endif
                    self.transfer.isHidden = true
                    if self.guardedEndpoint != nil {
                        FileHandle.standardInput.readabilityHandler = nil
                        self.publish(event: "ejected")
                        NSApplication.shared.terminate(nil)
                        return
                    }
                    self.refreshActions()
                    if self.quitPending { NSApplication.shared.reply(toApplicationShouldTerminate: true) }
                }
            } catch {
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.busy = false
                    let volumeBusy = (error as? FinderBetaError) == .volumeBusy
                    self.ejectSawBusyVolume = volumeBusy
                    let cleanupObservedUnmount = disconnected && self.observedExternalUnmount && !alreadyUnmounted
                    self.observedExternalUnmount = false
                    if cleanupObservedUnmount {
                        self.ejectVolume(alreadyUnmounted: true)
                        return
                    }
                    let canWait = volumeBusy && self.allowsDeferredEject && !disconnected && !self.sleeping && !self.quitPending &&
                        (self.ejectDeadline ?? 0) > ProcessInfo.processInfo.systemUptime
                    if canWait {
                        self.status.title = "Volume busy · Eject pending"
                        self.ejectRetryTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: false) { [weak self] _ in
                            DispatchQueue.main.async { self?.retryDeferredEject(at: current.mountpoint) }
                        }
                    } else {
                        self.stopDeferredEject()
                        if !volumeBusy && !self.sessionFailed {
                            self.updateStatus(FinderBetaStatus(state: .workerExited))
                        }
                        if disconnected {
                            mountLog.error("stage=disconnect_eject outcome=normal_unmount_failed busy=\(volumeBusy, privacy: .public)")
                            self.status.title = "Volume disconnected. Close windows using it, then eject"
                            #if PERSONAL_AGENT_TEST
                            if self.guardedEndpoint != nil { self.publish(event: "eject-blocked") }
                            #endif
                        } else {
                            self.status.title = volumeBusy
                                ? "Volume busy · Stop or finish the copy in Finder"
                                : "Eject incomplete · Check the session and try again"
                        }
                    }
                    self.refreshActions()
                    if self.quitPending {
                        self.quitPending = false
                        NSApplication.shared.reply(toApplicationShouldTerminate: false)
                        self.notice("Finish or cancel any Finder copy, then choose Eject. Retry stays unavailable until cleanup succeeds.")
                    }
                }
            }
        }
    }

    private func retryDeferredEject(at mountpoint: URL) {
        ejectRetryTimer = nil
        guard !busy, !sleeping, !quitPending, volume?.mountpoint == mountpoint,
              allowsDeferredEject, let ejectDeadline,
              ejectDeadline > ProcessInfo.processInfo.systemUptime else {
            stopDeferredEject()
            if ejectSawBusyVolume { status.title = "Volume busy · Stop or finish the copy in Finder" }
            refreshActions()
            return
        }
        ejectVolume()
    }

    @objc private func quit() { NSApplication.shared.terminate(nil) }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if volume == nil { return busy ? .terminateCancel : .terminateNow }
        guard !busy else { return .terminateCancel }
        quitPending = true
        eject()
        return .terminateLater
    }

    #if MOUNTORA_UPDATER
    private func updateIsSafe() -> Bool {
        #if PERSONAL_READ_ONLY
        guard adbTask == nil else { return false }
        #endif
        // GET progress is cumulative, so it cannot prove that a mounted
        // Finder session is idle. Require a normal eject and no attachment.
        return !busy && !sleeping && !quitPending && volume == nil && process == nil &&
            !unsettledUpdateSession && sessionStatus.state != .uncertainWrite &&
            PersonalAttachmentRegistry.observe(previousKey: attachment.key) == .absent
    }

    fileprivate static func updateAlert(_ presentation: MountoraUpdatePresentation) -> NSAlert {
        let alert = NSAlert()
        alert.messageText = presentation.title
        alert.informativeText = presentation.message
        for label in presentation.buttons { alert.addButton(withTitle: label) }
        return alert
    }

    @objc private func checkForUpdates() {
        guard !checkingUpdates, let resources = Bundle.main.resourceURL,
              let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
              let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String,
              let installed = MountoraVersion(version, build: build) else { return }
        let key = (try? Data(contentsOf: resources.appendingPathComponent("MountoraUpdatePublicKey"))) ?? Data()
        let updater = MountoraUpdater(publicKey: key,
            includeBetas: Bundle.main.object(forInfoDictionaryKey: "MountoraUpdateChannel") as? String == "beta")
        checkingUpdates = true
        refreshActions()
        Task { @MainActor in
            var staged: URL?
            defer {
                if let staged { try? FileManager.default.removeItem(at: staged.deletingLastPathComponent()) }
                updateHandoff = false
                checkingUpdates = false
                refreshActions()
            }
            do {
                let result = try await updater.check(installed: installed)
                let alert = Self.updateAlert(MountoraUpdatePresentation(result))
                NSApplication.shared.activate(ignoringOtherApps: true)
                let choice = alert.runModal()
                switch result {
                case .current:
                    break
                case .manual:
                    if choice == .alertFirstButtonReturn { NSWorkspace.shared.open(MountoraUpdater.releases) }
                case .verified(let offer):
                    guard choice == .alertFirstButtonReturn else { return }
                    guard updateIsSafe() else {
                        notice("Finish or cancel copies, eject and unplug Android. Resolve any uncertain write before upgrading.")
                        return
                    }
                    updateHandoff = true
                    refreshActions()
                    let installer = try await updater.download(offer, resources: resources)
                    staged = installer
                    try await updater.checkStillPublished(offer)
                    guard updateIsSafe() else {
                        notice("Android reconnected or a Finder session is still active. The update was cancelled.")
                        return
                    }
                    try await IsolatedInstallation().activateUpdate(installer, running: Bundle.main.bundleURL,
                                                                    safe: updateIsSafe)
                    try? FileManager.default.removeItem(at: installer.deletingLastPathComponent())
                    staged = nil
                    NSApplication.shared.terminate(nil)
                }
            } catch {
                notice("Update failed. " + error.localizedDescription +
                       " Reopen Mountora from Applications. If needed, use Rollback in the installer.")
            }
        }
    }
    #endif

    #if MOUNTORA_RENAME_TRIAL
    @objc private func showRenameRecovery() {
        guard let current = volume, current.renameTrial, let recovery = sessionStatus.renameRecovery else { return }
        let alert = NSAlert()
        alert.messageText = "Android rename or move recovery"
        alert.informativeText = recovery.detail
        alert.addButton(withTitle: "Close")
        if recovery.command != nil && !sessionFailed && !sleeping {
            alert.addButton(withTitle: "Verify Both Paths Read-Only")
        }
        guard alert.runModal() == .alertSecondButtonReturn, !busy, !sleeping, !quitPending,
              !sessionFailed, volume?.mountpoint == current.mountpoint,
              sessionStatus.renameRecovery?.ticket == recovery.ticket,
              let command = sessionStatus.renameRecovery?.command, let commands, let replies else { return }
        busy = true
        refreshActions()
        volumeQueue.async { [weak self] in
            let result = Result {
                try commands.write(contentsOf: Data(command.utf8))
                struct Reply: Decodable { let accepted: Bool }
                return try JSONDecoder().decode(Reply.self, from: Self.line(replies, timeout: 2, limit: 8192)).accepted
            }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.busy = false
                self.refreshActions()
                guard self.volume?.mountpoint == current.mountpoint, !self.sleeping else { return }
                switch result {
                case .success(true):
                    self.sample()
                case .success(false):
                    self.notice("The worker refused this inspection. The journal and both Android paths are preserved.")
                    self.sample()
                case .failure:
                    // Control replies are not multiplexed. A timeout may leave
                    // an unread reply, so end the mount before another STATUS.
                    self.sessionFailed = true
                    self.status.title = "Recovery control interrupted · Eject the volume"
                    self.refreshActions()
                }
            }
        }
    }
    #endif

    #if PERSONAL_USE
    static var recoveryOnly: Bool {
        Array(CommandLine.arguments.dropFirst()) == ["--recovery-only"]
    }

    @objc private func exportRetainedCopy() {
        let source = NSOpenPanel()
        source.title = "Choose a Mountora recovery folder on this Mac"
        source.message = "Select a trusted private folder containing receipt.json. The phone is not needed."
        source.canChooseFiles = false
        source.canChooseDirectories = true
        source.resolvesAliases = false
        source.showsHiddenFiles = true
        let version = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 260, height: 30))
        version.addItems(withTitles: ["Original file", "Proposed edit or upload", "Quarantined file"])
        source.accessoryView = version
        guard source.runModal() == .OK, let folder = source.url else { return }
        let key = ["original", "proposed", "quarantined"][version.indexOfSelectedItem]
        let destination = NSOpenPanel()
        destination.title = "Choose a local Mac folder for the recovered copy"
        destination.message = "Mountora creates a new file and checks its size and SHA-256. The recovery record stays unchanged."
        destination.canChooseFiles = false
        destination.canChooseDirectories = true
        destination.canCreateDirectories = true
        destination.resolvesAliases = false
        guard destination.runModal() == .OK, let output = destination.url,
              let resources = Bundle.main.resourceURL else { return }
        let name = "Mountora-" + key + "-" + UUID().uuidString + ".bin"
        let task = Process()
        task.executableURL = resources.appendingPathComponent("MacdroidBridgePersonalAgent")
        task.arguments = ["--export-retained", folder.path, key, output.path, name]
        task.terminationHandler = { process in
            let result = process.terminationReason == .exit ? process.terminationStatus : -1
            DispatchQueue.main.async {
                switch result {
                case 0: NSWorkspace.shared.activateFileViewerSelecting([output.appendingPathComponent(name)])
                case 65: self.notice("The destination already exists. Export stopped.")
                case 66: self.notice("The recovery folder is in use. Export stopped.")
                default: self.notice("Could not verify the selected copy or finish export. Keep the recovery folder. Any partial output named " + name + " is unverified.")
                }
            }
        }
        do { try task.run() } catch { notice("The local recovery helper could not start.") }
    }
    #endif

    @objc private func showRecovery() {
        #if MOUNTORA_TREE_TRIAL
        if volume?.mkdirTrial == true {
            let folder = sessionStatus.treeName ?? "the selected folder"
            let state = sessionStatus.treePhase ?? "enabled"
            notice("Folder copy: \(state). Inspect \(folder) in Android Download. The operation journal records which entries verified. An uncertain destination is preserved and blocked from another copy.")
            return
        }
        #endif
        #if MOUNTORA_LARGE_ADB_UPLOAD
        if let current = volume, current.uploadTrial || current.renameTrial, let recovery = sessionStatus.uploadRecovery {
            let alert = NSAlert()
            alert.messageText = current.renameTrial ? "Android copy recovery" : "Large upload recovery"
            alert.informativeText = recovery.details + "\n\nKeep the destination and the original file. Verify only on the same authorized Android device."
            alert.addButton(withTitle: "Close")
            let canInspect = !busy && !sampling && !sleeping && recovery.inspection != "running" &&
                ["creating", "streaming", "verifying", "interrupted"].contains(recovery.phase)
            if canInspect { alert.addButton(withTitle: "Verify Destination Read-Only") }
            guard alert.runModal() == .alertSecondButtonReturn, canInspect,
                  !busy, !sampling, volume?.mountpoint == current.mountpoint, let commands, let replies else { return }
            busy = true
            refreshActions()
            DispatchQueue.global(qos: .utility).async { [weak self] in
                let result = Result {
                    let command = current.renameTrial ? "INSPECT_COPY\n" : "INSPECT\n"
                    try commands.write(contentsOf: Data(command.utf8))
                    return try Self.line(replies, timeout: 3, limit: 8192)
                }
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    self.busy = false
                    if case .failure = result { self.notice("Recovery could not start. Preserve the Android destination.") }
                    self.refreshActions()
                    self.sample()
                }
            }
            return
        }
        #endif
        #if MOUNTORA_DELETE_TRIAL
        if volume?.deleteTrial == true, let help = sessionStatus.deleteRetryHelp {
            notice(help)
            return
        }
        #endif
        if Self.personal {
            #if PERSONAL_READ_ONLY
            notice("Stop the copy in Finder, eject if mounted, then reconnect, unlock Android and choose File Transfer. Choose Manual Retry if needed. Check the Mac destination for partial files before retrying. Nothing is queued for upload.")
            #else
            notice("After eject, unplug and reconnect the Android device, unlock it, and choose File Transfer. Verify the destination of any interrupted writes before selecting Manual Retry.")
            #endif
        } else {
            notice(sessionStatus.recovery(guarded: guardedEndpoint != nil))
        }
    }

    private func notice(_ message: String) {
        let alert = NSAlert()
        alert.messageText = "Mountora"
        alert.informativeText = message
        alert.runModal()
    }
}

#if !M14_MOUNT_HELPER
@main enum FinderBetaEntry {
    static func main() {
        do { try run() }
        catch {
            FileHandle.standardError.write(Data("Finder beta stopped: \(error)\n".utf8))
            exit(1)
        }
    }

    #if MOUNTORA_UPDATER
    private static func verifyUpdaterAlerts() throws {
        guard let installed = MountoraVersion("0.2.5", build: "8") else { throw FinderBetaError.invalidSession }
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let cases: [(String, String, String, [String])] = [
            ("0.2.4", "7", "You’re up to date", ["OK"]),
            ("0.2.5", "8", "You’re up to date", ["OK"]),
            ("0.2.6", "9", "Mountora 0.2.6 (build 9)", ["Update and Relaunch", "Later"])
        ]
        for (version, build, title, buttons) in cases {
            let result = try MountoraUpdater.presentationFixture(installed: installed, version: version, build: build)
            let alert = FinderBetaMenu.updateAlert(MountoraUpdatePresentation(result))
            guard alert.messageText == title, alert.buttons.map(\.title) == buttons else {
                throw FinderBetaError.invalidSession
            }
            if buttons.count == 2 {
                guard alert.informativeText.contains("Release highlights\nVerified notes with a checksum.\nRead the guide."),
                      !alert.informativeText.contains("https://example.org") else { throw FinderBetaError.invalidSession }
            }
            let stop = Timer(timeInterval: 0.2, repeats: false) { _ in
                NSApplication.shared.stopModal(withCode: buttons.count == 1 ? .alertFirstButtonReturn : .alertSecondButtonReturn)
            }
            RunLoop.main.add(stop, forMode: .modalPanel)
            let choice = alert.runModal()
            guard choice == (buttons.count == 1 ? .alertFirstButtonReturn : .alertSecondButtonReturn) else {
                throw FinderBetaError.invalidSession
            }
            print("Packaged updater alert: \(version) (\(build)) · \(title) · \(buttons.joined(separator: " / "))")
        }
    }
    #endif

    private static func run() throws {
        #if PERSONAL_AGENT_TEST
        if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--offline-verified-publication-check" {
            try FinderBetaMenu.checkVerifiedPublication(in: URL(fileURLWithPath: CommandLine.arguments[2]))
            return
        }
        #endif
        #if MOUNTORA_UPDATER
        if CommandLine.arguments == [CommandLine.arguments[0], "--offline-updater-ui-check"] {
            try verifyUpdaterAlerts()
            return
        }
        if CommandLine.arguments == [CommandLine.arguments[0], "--offline-updater-check"] {
            guard let resources = Bundle.main.resourceURL,
                  let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
                  let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String,
                  MountoraVersion(version, build: build) != nil else { throw FinderBetaError.invalidSession }
            #if MOUNTORA_TREE_TRIAL
            guard let helperDigest = FinderBetaMenu.mkdirAgentDigest,
                  helperDigest.range(of: "^[a-f0-9]{64}$", options: .regularExpression) != nil,
                  try MountoraUpdater.sha256(resources.appendingPathComponent("mountora-exclusive-tree-probe")) == helperDigest
            else { throw FinderBetaError.invalidSession }
            #endif
            #if MOUNTORA_LARGE_ADB_UPLOAD
            guard let uploadDigest = FinderBetaMenu.adbUploadAgentDigest,
                  uploadDigest.range(of: "^[a-f0-9]{64}$", options: .regularExpression) != nil,
                  try MountoraUpdater.sha256(resources.appendingPathComponent("mountora-exclusive-upload-probe")) == uploadDigest
            else { throw FinderBetaError.invalidSession }
            #endif
            let key = resources.appendingPathComponent("MountoraUpdatePublicKey")
            let fingerprint = FileManager.default.fileExists(atPath: key.path) ? try MountoraUpdater.sha256(key) : "manual-only"
            print("\(version) \(build) \(fingerprint)")
            return
        }
        #endif
        let lease = try FinderBetaExclusiveLease()
        #if PERSONAL_USE
        if FinderBetaMenu.recoveryOnly {
            let app = NSApplication.shared
            let menu = FinderBetaMenu(lease: lease)
            app.delegate = menu
            app.setActivationPolicy(.accessory)
            withExtendedLifetime(menu) { app.run() }
            return
        }
        #endif
        try FinderVolume.recoverStaleMounts(holding: lease)
        defer { withExtendedLifetime(lease) {} }
        #if PERSONAL_USE && PERSONAL_AGENT_TEST
        #if PERSONAL_READ_ONLY && MOUNTORA_LOCAL_EDIT
        if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--offline-local-edit-menu" {
            try FinderBetaMenu.runOfflineLocalEditMenu(lease: lease,
                folder: URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true).resolvingSymlinksInPath())
            return
        }
        if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--offline-local-edit-check" {
            NSApplication.shared.setActivationPolicy(.accessory)
            try FinderBetaMenu.verifyLocalEditWorkflow(lease: lease,
                folder: URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true).resolvingSymlinksInPath())
            return
        }
        #endif
        if CommandLine.arguments == [CommandLine.arguments[0], "--offline-disconnected-busy-eject"] {
            NSApplication.shared.setActivationPolicy(.accessory)
            try FinderBetaMenu.verifyDisconnectedBusyEject(lease: lease)
            return
        }
        if CommandLine.arguments == [CommandLine.arguments[0], "--offline-automatic-lifecycle"] {
            NSApplication.shared.setActivationPolicy(.accessory)
            try FinderBetaMenu.verifyAutomaticLifecycle(lease: lease)
            return
        }
        #endif
        if CommandLine.arguments == [CommandLine.arguments[0], "--offline-status-check"] {
            NSApplication.shared.setActivationPolicy(.prohibited)
            try verifyMenuStatus()
            return
        }
        if CommandLine.arguments == [CommandLine.arguments[0], "--offline-recover-stale"] {
            print("PASS verified stale mount recovery")
            return
        }
        #if !PERSONAL_USE || PERSONAL_AGENT_TEST
        if CommandLine.arguments == [CommandLine.arguments[0], "--offline-hold-mount"] {
            let (worker, commands, _, initial) = try FinderBetaMenu.startSession(lease: lease)
            var volume = initial
            defer { try? volume.eject(); try? commands.close(); worker.waitUntilExit() }
            FileHandle.standardOutput.write(Data((volume.mountpoint.path + "\n").utf8))
            _ = readLine()
            return
        }
        #if PERSONAL_USE && PERSONAL_AGENT_TEST
        if CommandLine.arguments == [CommandLine.arguments[0], "--offline-rehearse-handoff"] {
            let (worker, commands, _, initial) = try FinderBetaMenu.startSession(lease: lease)
            var volume = initial
            defer {
                try? volume.eject()
                try? commands.close()
                worker.waitUntilExit()
            }
            FileHandle.standardOutput.write(Data((volume.mountpoint.path + "\n").utf8))
            guard readLine() == "EJECT" else { throw FinderBetaError.invalidSession }
            try volume.eject()
            try commands.close()
            worker.waitUntilExit()
            guard worker.terminationStatus == 0 else { throw FinderBetaError.serviceUnavailable }
            FileHandle.standardOutput.write(Data("EJECTED\n".utf8))
            guard readLine() == "CLOSE" else { throw FinderBetaError.invalidSession }
            return
        }
        if CommandLine.arguments == [CommandLine.arguments[0], "--offline-refresh-mount"] {
            let (worker, commands, replies, initial) = try FinderBetaMenu.startSession(lease: lease)
            var volume = initial
            defer { try? volume.eject(); try? commands.close(); worker.waitUntilExit() }
            FileHandle.standardOutput.write(Data((volume.mountpoint.path + "\n").utf8))
            let deadline = ProcessInfo.processInfo.systemUptime + 60
            while ProcessInfo.processInfo.systemUptime < deadline {
                var input = pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0)
                let result = poll(&input, 1, 250)
                if result != 0 { break }
                let status = try FinderBetaMenu.readStatus(commands: commands, replies: replies, volume: volume)
                if status.refreshDirectory != nil {
                    FileHandle.standardOutput.write(Data("REFRESHED\n".utf8))
                }
            }
            return
        }
        #endif
        if CommandLine.arguments == [CommandLine.arguments[0], "--offline-mount-check"] {
            let (worker, commands, replies, initial) = try FinderBetaMenu.startSession(lease: lease)
            var volume = initial
            defer { try? commands.close(); worker.waitUntilExit() }
            do {
                let folderName = "Installed session " + UUID().uuidString.prefix(8)
                let root = volume.mountpoint.appendingPathComponent("Phone")
                let folder = root.appendingPathComponent(String(folderName))
                let nested = folder.appendingPathComponent("Nested Folder")
                let input = nested.appendingPathComponent("Café space.bin")
                let data = Data((0..<813_921).map { UInt8(truncatingIfNeeded: $0 ^ ($0 >> 5)) })
                try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
                try data.write(to: input)
                let secondData = Data([0x71, 0x81, 0xF3])
                try secondData.write(to: folder.appendingPathComponent("Second file.bin"))
                let renamed = nested.appendingPathComponent("Renamed file.bin")
                try FileManager.default.moveItem(at: input, to: renamed)
                try FileManager.default.moveItem(at: renamed, to: folder.appendingPathComponent("Renamed file.bin"))
                // A new mount uses the same USB generation and cannot satisfy
                // the download from the previous Finder mount's upload cache.
                let endpoint = volume.endpoint
                try volume.eject()
                volume = try FinderVolume(endpoint)
                try volume.mount()
                let fresh = volume.mountpoint.appendingPathComponent("Phone").appendingPathComponent(String(folderName))
                let moved = fresh.appendingPathComponent("Renamed file.bin")
                let second = fresh.appendingPathComponent("Second file.bin")
                let copied = try Data(contentsOf: moved)
                guard copied == data, try Data(contentsOf: second) == secondData else { throw FinderBetaError.unexpectedVolume }
                try FileManager.default.removeItem(at: moved)
                try FileManager.default.removeItem(at: second)
                try FileManager.default.removeItem(at: fresh.appendingPathComponent("Nested Folder"))
                try FileManager.default.removeItem(at: fresh)
                try commands.write(contentsOf: Data("STATUS\n".utf8))
                let state = try JSONDecoder().decode(FinderBetaStatus.self,
                    from: FinderBetaMenu.line(replies, limit: 8192))
                guard state.state == .ready, state.sentToFinder >= UInt64(data.count + secondData.count)
                else { throw FinderBetaError.serviceUnavailable }
                try volume.eject()
                try commands.close()
                worker.waitUntilExit()
                guard worker.terminationStatus == 0 else { throw FinderBetaError.serviceUnavailable }

                // An explicit retry opens a fresh generation only after the
                // prior owned volume and worker have both closed.
                let (retried, retryCommands, _, retryVolume) = try FinderBetaMenu.startSession(lease: lease)
                var next = retryVolume
                defer { try? retryCommands.close(); retried.waitUntilExit() }
                guard retried.processIdentifier != worker.processIdentifier else { throw FinderBetaError.sessionBusy }
                try next.eject()
                try retryCommands.close()
                retried.waitUntilExit()
                guard retried.terminationStatus == 0 else { throw FinderBetaError.serviceUnavailable }
                print("PASS installed mock USB unpinned uploads, verified native readback after remount, move, deletion, eject and explicit retry")
            } catch {
                try? volume.eject()
                throw error
            }
            return
        }
        #endif
        let app = NSApplication.shared
        let args = Array(CommandLine.arguments.dropFirst())
        let endpoint: FinderEndpoint?
        switch args {
        case []:
            endpoint = nil
        #if !PERSONAL_USE || PERSONAL_AGENT_TEST
        case ["--guarded-finder-menu"]:
            endpoint = try JSONDecoder().decode(FinderEndpoint.self, from: FinderBetaMenu.line(.standardInput))
        #endif
        default:
            throw FinderBetaError.invalidSession
        }
        let menu = FinderBetaMenu(lease: lease, guardedEndpoint: endpoint)
        app.delegate = menu
        app.setActivationPolicy(.accessory)
        withExtendedLifetime(menu) { app.run() }
    }
    private static func verifyMenuStatus() throws {
        let decoder = JSONDecoder()
        let pending = try decoder.decode(FinderBetaStatus.self,
            from: Data(#"{"state":"ready","sentToFinder":123,"uploadForwarded":65536,"uploadSize":65536}"#.utf8))
        let empty = try decoder.decode(FinderBetaStatus.self,
            from: Data(#"{"state":"ready","sentToFinder":0,"pendingEmpty":true}"#.utf8))
        guard empty.transfer?.contains("Keep the original") == true,
              FinderBetaAppearance.system.appearance == nil, FinderBetaAppearance.light.appearance?.name == .aqua,
              FinderBetaAppearance.dark.appearance?.name == .darkAqua,
              pending.transfer == "Upload data forwarded · Verifying",
              FinderBetaStatus(state: .uncertainWrite).transfer == nil
        else { throw FinderBetaError.unexpectedVolume }
        do {
            _ = try FinderBetaExclusiveLease()
            throw FinderBetaError.unexpectedVolume
        } catch FinderBetaError.sessionBusy { }
        let verification = try decoder.decode(FinderBetaStatus.self, from: Data(
            #"{"state":"ready","sentToFinder":3,"downloadIncomplete":true,"downloadVerification":{"size":3,"sha256":"ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"}}"#.utf8))
        guard verification.downloadIncomplete == true, let receipt = verification.downloadVerification else {
            throw FinderBetaError.serviceUnavailable
        }
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: scratch) }
        let file = scratch.appendingPathComponent("copy")
        let link = scratch.appendingPathComponent("link")
        try Data("abc".utf8).write(to: file)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        guard receipt.matches(file), !receipt.matches(link) else { throw FinderBetaError.serviceUnavailable }
        for invalid in ["ab", "abd"] {
            try Data(invalid.utf8).write(to: file)
            guard !receipt.matches(file) else { throw FinderBetaError.serviceUnavailable }
        }
        print("PASS saved copy SHA-256 matches; short, same-size altered, and symlink copies are refused")
        #if MOUNTORA_DELETE_TRIAL
        let expired = try decoder.decode(FinderBetaStatus.self, from:
            Data(#"{"state":"ready","sentToFinder":0,"deleteTrialOutcome":"expired"}"#.utf8))
        let unknown = try decoder.decode(FinderBetaStatus.self, from:
            Data(#"{"state":"ready","sentToFinder":0,"deleteTrialOutcome":"unknown"}"#.utf8))
        guard expired.deleteRetryHelp?.contains("choose Delete again in Finder") == true,
              unknown.deleteRetryHelp == nil else { throw FinderBetaError.serviceUnavailable }
        print("PASS expired deletion has retry guidance and unknown outcomes have none")
        #endif
        #if MOUNTORA_RENAME_TRIAL
        let ticket = String(repeating: "a", count: 32)
        for (inspection, sameDevice, canInspect) in [
            ("not-checked", true, true), ("running", true, false),
            ("observed-at-destination", true, true), ("inspection-required", true, true),
            ("not-checked", false, false),
        ] {
            let payload = """
            {"state":"ready","sentToFinder":0,"renameRecovery":{"ticket":"\(ticket)",
            "source":"/storage/emulated/0/Download/old.bin","destination":"/storage/emulated/0/Download/new.bin",
            "size":69000,"inspection":"\(inspection)","sameDevice":\(sameDevice)}}
            """
            let status = try decoder.decode(FinderBetaStatus.self, from: Data(payload.utf8))
            guard let recovery = status.renameRecovery,
                  recovery.command == (canInspect ? "INSPECT_RENAME \(ticket)\n" : nil),
                  recovery.detail.contains("replay stays blocked"),
                  recovery.detail.contains("matched at the destination") == (inspection == "observed-at-destination")
            else { throw FinderBetaError.serviceUnavailable }
        }
        print("PASS rename and move recovery status, read-only command and device/session gates")
        #endif
        #if PERSONAL_USE
        let original = PersonalMTPReattachment.Target(identity: "same", key: "port", interface: 1)
        let returned = PersonalMTPReattachment.Target(identity: "same", key: "port", interface: 2)
        let other = PersonalMTPReattachment.Target(identity: "different", key: "port", interface: 3)
        var reattachment = PersonalMTPReattachment()
        guard reattachment.arrived(returned) == nil else { throw FinderBetaError.invalidSession }
        reattachment.begin(original)
        guard reattachment.arrived(original) == nil, reattachment.arrived(other) == nil,
              reattachment.arrived(returned) == nil, reattachment.arrived(returned) == nil,
              reattachment.terminated() == returned, reattachment.arrived(returned) == nil,
              reattachment.terminated() == nil else { throw FinderBetaError.invalidSession }
        reattachment.begin(original)
        guard reattachment.terminated() == nil, reattachment.arrived(other) == nil,
              reattachment.arrived(returned) == returned, reattachment.arrived(returned) == nil
        else { throw FinderBetaError.invalidSession }
        var startup = PersonalAttachmentAdmission()
        startup.observe(.present(key: original.key, interface: original.interface), at: 0)
        guard startup.admit(automatic: true) == original.interface else { throw FinderBetaError.invalidSession }
        startup.startupTerminated(on: original.interface)
        startup.observe(.present(key: returned.key, interface: returned.interface), at: 1)
        guard startup.admit(automatic: true) == nil,
              startup.admit(automatic: true, notifiedInterface: other.interface) == nil,
              startup.admit(automatic: true, notifiedInterface: returned.interface) == returned.interface,
              startup.admit(automatic: true) == nil else { throw FinderBetaError.invalidSession }
        print("PASS MTP startup termination and one event-bound same-device recovery")

        var attachment = PersonalAttachmentAdmission()
        attachment.observe(.present(key: "phone", interface: 1), at: 0)
        guard attachment.admit(automatic: true) == 1 else { throw FinderBetaError.invalidSession }
        attachment.requireStorageRetryByUser()
        attachment.observe(.absent, at: 2)
        attachment.observe(.absent, at: 4)
        attachment.observe(.present(key: "phone", interface: 2), at: 5)
        guard attachment.attempted, attachment.requiresManualRetry, attachment.admit(automatic: true) == nil,
              attachment.admit(automatic: false) == 2, !attachment.requiresManualRetry,
              FinderBetaMenu.PersonalLaunchFailure(status: 41).message.hasPrefix("Waiting for Android storage"),
              !FinderBetaMenu.PersonalLaunchFailure(status: 46).message.hasPrefix("Waiting"),
              !FinderBetaMenu.PersonalLaunchFailure(status: 55).message.hasPrefix("Waiting")
        else { throw FinderBetaError.invalidSession }
        print("PASS empty storage waits for manual retry across USB re-enumeration")
        #endif
        let stalled = Pipe()
        var watchdogFired = false
        do {
            _ = try FinderBetaMenu.line(stalled.fileHandleForReading, timeout: 0.01) { watchdogFired = true }
            throw FinderBetaError.invalidSession
        } catch FinderBetaError.serviceUnavailable {}
        guard watchdogFired else { throw FinderBetaError.invalidSession }
        try stalled.fileHandleForWriting.close()
        do {
            _ = try FinderBetaMenu.line(stalled.fileHandleForReading, timeout: 1) { watchdogFired = false }
            throw FinderBetaError.invalidSession
        } catch FinderBetaError.serviceUnavailable {}
        guard watchdogFired else { throw FinderBetaError.invalidSession }
        print("PASS worker watchdog is distinct from an early pipe close")
        print("PASS appearance, measured status, reconnect suppression and duplicate-session gate")
    }

}

#endif
