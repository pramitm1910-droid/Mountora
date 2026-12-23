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
    case invalidSession, mountDenied, mountTimedOut, unexpectedVolume, ejectFailed, serviceUnavailable, sessionBusy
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
    let uploadTrial: Bool
    private let originalDevice: dev_t
    private let originalInode: ino_t
    private let directoryDevice: dev_t
    private let directoryInode: ino_t
    private var opening: FinderMountAttempt?
    private var mountedID: fsid_t?
    private var receipt: FinderBetaMountRecord?

    init(_ endpoint: FinderEndpoint, uploadTrial: Bool = false) throws {
        guard endpoint.url != nil else { throw FinderBetaError.invalidSession }
        self.uploadTrial = uploadTrial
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
        #if MOUNTORA_UPLOAD_TRIAL
        let flags = MNT_NODEV | MNT_NOSUID | MNT_NOEXEC | (uploadTrial ? 0 : MNT_RDONLY)
        #elseif PERSONAL_METADATA_VALIDATION || PERSONAL_READ_ONLY || (PERSONAL_USE && !PERSONAL_AGENT_TEST)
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

    private static func mounts() -> [Mount]? {
        mountTableLock.lock()
        defer { mountTableLock.unlock() }
        var table: UnsafeMutablePointer<statfs>?
        let count = getmntinfo(&table, MNT_NOWAIT)
        guard count > 0, let table else { return nil }
        return (0..<Int(count)).compactMap { index in
            var fs = table[index]
            let type = withUnsafeBytes(of: &fs.f_fstypename) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
            guard type == "webdav" else { return nil }
            let source = withUnsafeBytes(of: &fs.f_mntfromname) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
            let location = withUnsafeBytes(of: &fs.f_mntonname) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
            // Keep the kernel path. Standardizing an offline WebDAV path can
            // resolve /private/var and /var differently after the service exits.
            return Mount(path: URL(fileURLWithPath: location, isDirectory: true),
                         source: source, fs: fs)
        }
    }

    private static func matchesOrigin(_ source: String, port: Int, host: String?) -> Bool {
        guard let host = FinderEndpoint.loopbackHost(host) else { return false }
        let address = "\(host):\(port)"
        return [address, "http://" + address, "http://finder@" + address, "finder@" + address]
            .contains { source == $0 || source == $0 + "/" }
    }

    static func allowsExportDestination(_ path: String) -> Bool {
        guard let mounts = mounts() else { return false }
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

    private func targetsMountpoint(_ path: URL) -> Bool {
        // Compare only the private local directory and the leaf name. A dead
        // WebDAV endpoint must never be consulted to prove mount ownership.
        guard path.lastPathComponent == mountpoint.lastPathComponent else { return false }
        let parent = path.deletingLastPathComponent()
        guard parent.lastPathComponent == directory.lastPathComponent,
              parent.standardizedFileURL.path == directory.standardizedFileURL.path else { return false }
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

    // A busy WebDAV volume can outlive the USB worker. Recheck the
    // mount's origin and fsid before every normal unmount. An unavailable
    // table or a replacement mount never permits cleanup.
    private func ownedMountPresent() throws -> Bool {
        guard let table = Self.mounts() else { throw FinderBetaError.ejectFailed }
        let matches = table.filter { targetsMountpoint($0.path) }
        guard let entry = matches.first else { return false }
        guard matches.count == 1, let expected = mountedID,
              Self.matchesOrigin(entry.source, port: endpoint.port, host: endpoint.host),
              entry.fs.f_fsid.val.0 == expected.val.0, entry.fs.f_fsid.val.1 == expected.val.1
        else { throw FinderBetaError.ejectFailed }
        return true
    }

    static func normalUnmount(present: () throws -> Bool, attempt: () -> Int32,
                              pause: (TimeInterval) -> Void) throws {
        // Run on the eject queue. Allow short-lived copy handles to drain,
        // then leave the service alive for a later ordinary Finder eject.
        for delay in [0.0, 0.25, 0.75] {
            if delay > 0 { pause(delay) }
            guard try present() else { return }
            let error = attempt()
            if error == 0 { return }
            if error != EBUSY { break }
        }
        // Finder may have won the race with our last unmount.
        if try present() { throw FinderBetaError.ejectFailed }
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
        try Self.normalUnmount(present: ownedMountPresent, attempt: {
            unmount(mountpoint.path, 0) == 0 ? 0 : errno
        }, pause: { Thread.sleep(forTimeInterval: $0) })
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
    private let copyWarning = NSMenuItem(title: "Read interrupted · Verify the Mac copy before using it", action: nil, keyEquivalent: "")
    private let transfer = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private var volume: FinderVolume?
    private var process: Process?
    private var commands: FileHandle?
    private var replies: FileHandle?
    private var busy = false
    private var monitor: Timer?
    private var startItem: NSMenuItem!
    private var retryItem: NSMenuItem!
    private var appearanceItems: [NSMenuItem] = []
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
    private var adbTask: Process?
    private var advancedTarget: (URL, String)?
    private var advancedAttempt: String?
    private var lastADBProbe: Double = 0
    #endif
    private var menuVisible = false
    #if MOUNTORA_UPLOAD_TRIAL
    private var uploadTrialItem: NSMenuItem!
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
    private var recoveryItem: NSMenuItem!
    #if PERSONAL_READ_ONLY
    private var verifiedDownloadItem: NSMenuItem?
    private var verifiedDownloadJob: VerifiedDownloadJob?
    private var downloadVerification: FinderBetaStatus.DownloadVerification?
    #endif
    #if MOUNTORA_EDIT_COPY
    private let editStore = EditCopyStore.standard
    private let edits = NSMenu()
    private var preparingEdit: String?
    #endif
    private var largeUploadItem: NSMenuItem?
    private var largeUploadTask: URLSessionUploadTask?
    private var sessionStatus = FinderBetaStatus(state: .closed)
    private var sessionFailed = false
    private var awaitingFinderEject = false
    private let guardedEndpoint: FinderEndpoint?
    private let lease: FinderBetaExclusiveLease
    private var control = Data()
    #if PERSONAL_USE
    private static let safetyVersion = 2
    private static let safetyKey = "finderBetaSafetyNoticeVersion"
    #if PERSONAL_METADATA_VALIDATION || PERSONAL_READ_ONLY || !PERSONAL_AGENT_TEST
    private var safetyReviewed = true
    #else
    private var safetyReviewed = UserDefaults.standard.integer(forKey: FinderBetaMenu.safetyKey) == FinderBetaMenu.safetyVersion
    #endif
    private var safetyItem: NSMenuItem!
    #if PERSONAL_METADATA_VALIDATION
    private var attachment = PersonalAttachmentAdmission(singleAttempt: true)
    #else
    private var attachment = PersonalAttachmentAdmission()
    #endif
    private var attachmentTimer: Timer?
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
        menu.delegate = self
        menu.autoenablesItems = false
        status.isEnabled = false
        menu.addItem(status)
        copyWarning.isEnabled = false
        copyWarning.isHidden = true
        menu.addItem(copyWarning)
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
        #endif
        openItem = add("Open in Finder", #selector(openFinder), to: menu)
        ejectItem = add("Eject", #selector(eject), to: menu)
        #if MOUNTORA_UPLOAD_TRIAL
        uploadTrialItem = add("Enable Disposable Finder Uploads…", #selector(confirmUploadTrial), to: menu)
        #endif
        #if MOUNTORA_EDIT_COPY
        _ = add("Install Edit a Copy Quick Action…", #selector(installEditCopyAction), to: menu)
        let recoveredEdits = NSMenuItem(title: "Local Edits", action: nil, keyEquivalent: "")
        recoveredEdits.submenu = edits
        edits.autoenablesItems = false
        edits.delegate = self
        menu.addItem(recoveredEdits)
        reloadEdits()
        #if PERSONAL_AGENT_TEST
        if CommandLine.arguments.contains("--offline-edit-copy-recover") {
            DispatchQueue.main.async { [weak self] in self?.recoverEditCopyFixture() }
        }
        #endif
        #endif
        #if PERSONAL_READ_ONLY
        let verificationMenu = NSMenu(title: "Verification & Recovery")
        verificationMenu.autoenablesItems = false
        verifiedDownloadItem = add("Download a Verified Copy…", #selector(downloadVerifiedCopy), to: verificationMenu)
        _ = add("Verify Saved Finder Copy…", #selector(verifySavedFinderCopy), to: verificationMenu)
        _ = add("Export Retained MTP Copy…", #selector(exportRetainedCopy), to: verificationMenu)
        recoveryItem = add("Recovery Steps", #selector(showRecovery), to: verificationMenu)
        _ = add("Download Help…", #selector(downloadHelp), to: verificationMenu)
        let verificationItem = NSMenuItem(title: verificationMenu.title, action: nil, keyEquivalent: "")
        verificationItem.submenu = verificationMenu
        menu.addItem(verificationItem)
        #else
        recoveryItem = add("Recovery Steps", #selector(showRecovery), to: menu)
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
        #if PERSONAL_AGENT_TEST && !PERSONAL_METADATA_VALIDATION && !PERSONAL_READ_ONLY
        largeUploadItem = add("Upload a Verified Copy…", #selector(uploadLargeFile), to: menu)
        #endif
        safetyItem = add("Review Write Safety", #selector(reviewWriteSafety), to: menu)
        #endif
        _ = add("Quit Mountora", #selector(quit), to: menu)
        let workspace = NSWorkspace.shared.notificationCenter
        workspace.addObserver(self, selector: #selector(willSleep(_:)), name: NSWorkspace.willSleepNotification, object: nil)
        workspace.addObserver(self, selector: #selector(didWake(_:)), name: NSWorkspace.didWakeNotification, object: nil)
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
        #if MOUNTORA_UPLOAD_TRIAL
        let scope = "Finder cannot delete, move or rename files on Android. Manage existing files on the phone."
        #else
        let scope = "Downloads only."
        #endif
        notice("""
        Standard · Unlock Android, use a data cable, select File Transfer and allow access. Open in Finder. USB debugging is unnecessary.

        Advanced · Authorize this Mac for USB debugging, then open Android shared storage in Finder. Mountora looks for Google’s adb in standard installation locations.

        Hybrid · Connect as in Standard. Authorized ADB can assist eligible reads. Finder still works over MTP when ADB is unavailable.

        \(scope) Cancel Finder copies in Finder. Finder byte counts include previews and repeat reads. Check the saved file before removing the original.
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
        alert.informativeText = "This beta can upload phone files. Manage existing files on the phone. A phone app creating a file with the same name during a USB upload can cause data loss. An interrupted upload can leave a partial copy. Keep a verified backup, start with disposable files, and eject before unplugging."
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
        let timer = Timer(timeInterval: 0.75, repeats: true) { [weak self] _ in self?.observeAttachment() }
        timer.tolerance = 0.1
        RunLoop.main.add(timer, forMode: .common)
        attachmentTimer = timer
        observeAttachment()
    }
    #endif

    private func add(_ label: String, _ action: Selector, to menu: NSMenu) -> NSMenuItem {
        let entry = NSMenuItem(title: label, action: action, keyEquivalent: "")
        entry.target = self
        menu.addItem(entry)
        return entry
    }

    func menuWillOpen(_ menu: NSMenu) {
        #if MOUNTORA_EDIT_COPY
        reloadEdits()
        if menu === edits { return }
        #endif
        menuVisible = true
        if volume != nil { monitorMount() }
        refreshActions()
        sample()
    }

    func menuDidClose(_ menu: NSMenu) {
        #if MOUNTORA_EDIT_COPY
        if menu === edits { return }
        #endif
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

    #if MOUNTORA_MTP_UPLOAD_TRIAL || MOUNTORA_FILE_MANAGEMENT_PREVIEW
    private var relayedFinderStop: UInt32?

    private func relayFinderStop(_ value: FinderBetaStatus) {
        guard value.state == .ready,
              ["sending", "verifying"].contains(value.uploadTrialOutcome ?? ""),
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

    private func updateStatus(_ value: FinderBetaStatus) {
        #if PERSONAL_READ_ONLY
        if let verification = value.downloadVerification { downloadVerification = verification }
        #endif
        #if MOUNTORA_MTP_UPLOAD_TRIAL || MOUNTORA_FILE_MANAGEMENT_PREVIEW
        relayFinderStop(value)
        #endif
        #if MOUNTORA_UPDATER
        if value.state == .uncertainWrite { unsettledUpdateSession = true }
        #endif
        if value.downloadInterrupted == true {
            copyWarning.isHidden = false
            item?.button?.title = " ⚠︎"
            item?.button?.toolTip = copyWarning.title
        }
        sessionStatus = value
        sessionFailed = value.state != .ready
        if sessionFailed && guardedEndpoint == nil { retryAvailable = true }
        #if PERSONAL_READ_ONLY
        status.title = value.state == .ready && value.deviceName == nil ? "Android connected · Read-only" : value.title
        #else
        status.title = value.state == .ready && guardedEndpoint == nil && !Self.personal ? "Synthetic Finder volume · Read–write" : value.title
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
        // The personal service also delivers pending Finder refreshes while the menu is closed.
        let interval: TimeInterval = volume?.uploadTrial == true ? 0.5 : (Self.personal || menuVisible ? 2 : 8)
        let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in self?.sample() }
        timer.tolerance = min(interval / 5, 0.2)
        RunLoop.main.add(timer, forMode: .common)
        monitor = timer
    }

    private func refreshActions() {
        #if PERSONAL_READ_ONLY
        verifiedDownloadItem?.title = verifiedDownloadJob == nil ? "Download a Verified Copy…" : "Cancel Verified Download"
        verifiedDownloadItem?.isEnabled = verifiedDownloadJob != nil ||
            (volume?.uploadTrial == false && !busy && !sleeping && !quitPending && !sessionFailed)
        #endif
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
        #if PERSONAL_METADATA_VALIDATION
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
        recoveryItem.isHidden = !sessionFailed
        #if PERSONAL_READ_ONLY
        let active = connectionMode == .advanced ? "ADB" :
            (volume == nil ? connectionMode.rawValue :
                (connectionMode == .hybrid && sessionStatus.readBackend == "adb" ? "MTP + ADB" : "MTP"))
        connectionItem.title = "Connection Mode · \(active)"
        configureADBItem.isHidden = connectionMode == .standard
        configureADBItem.isEnabled = modeSwitchAllowed
        for item in modeItems {
            item.state = item.title == connectionMode.rawValue ? .on : .off
            item.isEnabled = !busy && !sleeping && !quitPending
        }
        adbDownloadItem.isHidden = connectionMode != .advanced
        adbDownloadItem.title = adbTask == nil ? "Download from Android…" : "Cancel Download"
        adbDownloadItem.isEnabled = adbTask != nil || modeSwitchAllowed
        if connectionMode == .advanced {
            retryItem.isHidden = volume != nil
            retryItem.isEnabled = canStart
        }
        #if MOUNTORA_UPLOAD_TRIAL
        #if MOUNTORA_MTP_UPLOAD_TRIAL
        uploadTrialItem.isHidden = false
        uploadTrialItem.isEnabled = modeSwitchAllowed &&
            (connectionMode == .advanced ? advancedTarget != nil : attachment.interface != nil)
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
                    if self.volume != nil, !self.awaitingFinderEject, self.advancedTarget?.1 != key {
                        self.updateStatus(FinderBetaStatus(state: .usbLost))
                        self.eject()
                    }
                    self.advancedTarget = (adb, key)
                    if self.volume == nil { self.startConnection(automatic: true) }
                } else {
                    self.advancedTarget = nil
                    self.advancedAttempt = nil
                    if self.awaitingFinderEject { return }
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
                if !self.busy, !self.awaitingFinderEject, self.volume != nil, let mounted = self.mountedInterface {
                    if case let .present(_, interface) = snapshot, interface != mounted {
                        self.updateStatus(FinderBetaStatus(state: .modeChanged))
                        self.eject()
                        return
                    }
                    if snapshot == .absent, self.attachment.key == nil {
                        self.updateStatus(FinderBetaStatus(state: .usbLost))
                        self.eject()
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

    #if MOUNTORA_UPLOAD_TRIAL
    private static var adbUploadAgentDigest: String? {
        #if MOUNTORA_MTP_UPLOAD_TRIAL || MOUNTORA_FILE_MANAGEMENT_PREVIEW
        return Bundle.main.object(forInfoDictionaryKey: "MountoraADBUploadAgentSHA256") as? String
        #else
        return ProcessInfo.processInfo.environment["MOUNTORA_UPLOAD_AGENT_SHA256"]
        #endif
    }

    @objc private func confirmUploadTrial() {
        #if MOUNTORA_MTP_UPLOAD_TRIAL
        if connectionMode == .standard {
            guard modeSwitchAllowed, let interface = attachment.interface else { return }
            guard FinderStopObserver.isAvailable else {
                notice("Allow this private build in System Settings → Privacy & Security → Accessibility to observe Finder’s Stop control. Then enable the disposable upload session again.")
                return
            }
            let alert = NSAlert()
            alert.alertStyle = .critical
            alert.messageText = "Enable one experimental Standard MTP upload?"
            alert.informativeText = """
            Use one disposable, nonempty .bin file up to 8 MiB with a fresh name made from Mountora-Upload- and 16 to 32 lowercase hexadecimal characters. Paste it into Phone → Download. Keep other apps and devices from writing there. Android MTP may overwrite a file created with the same name after Mountora checks. This makes the experiment unsuitable for personal files. Finder Stop may leave a partial copy. Inspect the exact destination after any interruption. Mountora leaves uncertain files in place. Manage existing files on the phone.
            """
            alert.addButton(withTitle: "Keep Read-Only")
            alert.addButton(withTitle: "Enable This Session")
            busy = true
            let consent = alert.runModal() == .alertSecondButtonReturn
            busy = false
            refreshActions()
            guard consent, modeSwitchAllowed, connectionMode == .standard, attachment.interface == interface else { return }
            startConnection(automatic: false, uploadTrial: true)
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
        Use only disposable, nonempty .bin files up to 8 MiB named Mountora-Upload- followed by 16 to 32 lowercase hexadecimal characters. Copy directly into Phone → Download. Mountora creates a new filename exclusively and verifies the finished file by SHA-256. The file is visible while bytes arrive. Cancellation or disconnection can leave an incomplete file. Check the exact destination before taking any further action. The trial will not retry or remove that file. Manage existing files on the phone.\(hybridGuidance)
        """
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

    private func startConnection(automatic: Bool, uploadTrial: Bool = false) {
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
            guard let selected = attachment.admit(automatic: automatic) else { return }
            expected = selected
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
        let mtpADB = hybridReads ? verifiedADB() : nil
        #else
        let hybridReads = false
        let mtpADB: URL? = nil
        #endif
        refreshActions()
        DispatchQueue.global(qos: .userInitiated).async { [weak self, lease] in
            do {
                if injectFailure { throw FinderBetaError.mountDenied }
                if uploadTrial && hybridReads, advanced == nil, mtpADB == nil { throw PersonalLaunchFailure(status: 14) }
                let (worker, input, result, mounted) = try Self.startSession(
                    lease: lease, expectedInterface: expected, mtpADB: mtpADB, hybridReads: hybridReads,
                    advancedADB: advanced, uploadTrial: uploadTrial)
                DispatchQueue.main.async {
                    self?.process = worker
                    worker.terminationHandler = { [weak self] child in
                        DispatchQueue.main.async {
                            guard let self, self.process === child, !self.busy, !self.sleeping else { return }
                            if !self.sessionFailed { self.updateStatus(FinderBetaStatus(state: .workerExited)) }
                            // A failed session no longer polls status. Clean up here even
                            // if the service died before the next status sample.
                            if Self.personal { self.eject() }
                        }
                    }
                    self?.commands = input
                    self?.replies = result
                    self?.volume = mounted
                    self?.copyWarning.isHidden = true
                    self?.item?.button?.title = ""
                    self?.item?.button?.toolTip = nil
                    self?.busy = false
                    #if PERSONAL_USE
                    self?.mountedInterface = expected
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
                    self?.updateStatus(FinderBetaStatus(state: .workerExited))
                    if Self.personal {
                        mountLog.error("stage=mount_attempt outcome=failed")
                        #if PERSONAL_USE
                        if automatic, let expected, let failure = error as? PersonalLaunchFailure,
                           failure.allowsStorageRetry {
                            self?.attachment.offerStorageRetry(after: expected)
                        }
                        #endif
                        if case FinderBetaError.mountTimedOut = error {
                            self?.status.title = "Android mount timed out"
                        } else {
                            self?.status.title = (error as? PersonalLaunchFailure)?.message ?? "Android could not be mounted"
                        }
                    } else {
                        self?.notice("The synthetic volume could not be verified. Check that Python 3.10 or later is available.")
                    }
                }
            }
        }
    }

    #if PERSONAL_USE && PERSONAL_AGENT_TEST
    #if MOUNTORA_EDIT_COPY
    func configureEditCopyFixture(mounted: Bool) {
        safetyReviewed = true
        simulatedAttachment = mounted ? .present(key: "edit-copy-fixture", interface: 77) : .absent
    }

    private func recoverEditCopyFixture() {
        do {
            let recovered = try editStore.records()
            guard let actions = edits.items.compactMap(\.submenu).first(where: {
                $0.items.first?.title == "Saved on Mac"
            }), let index = actions.items.firstIndex(where: { $0.action == #selector(reopenEdit(_:)) }) else {
                throw EditCopyError.corrupt
            }
            actions.performActionForItem(at: index)
            let message = "PASS Mountora restart with no fixture mount listed \(recovered.count) local edits and invoked Open Working Copy"
            FileHandle.standardOutput.write(Data((message + "\n").utf8))
        } catch {
            FileHandle.standardError.write(Data("Edit copy recovery fixture failed: \(error)\n".utf8))
        }
    }
    #endif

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
        menu.eject()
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
        menu.simulatedAttachment = .absent
        try wait(10) { menu.volume == nil && !menu.busy && menu.attachment.key == nil }
        guard menu.testMountAttempts == 3, menu.status.title == FinderBetaStatus(state: .usbLost).title
        else { throw FinderBetaError.sessionBusy }
        menu.simulatedAttachment = .present(key: "port-2", interface: 74)
        try wait(12) { menu.volume != nil }
        menu.monitor?.invalidate() // ensure only termination notification can initiate cleanup
        try menu.commands?.write(contentsOf: Data("STOP\n".utf8))
        try wait(10) { menu.volume == nil && !menu.busy }
        guard menu.testMountAttempts == 4, menu.process == nil, menu.retryItem.isEnabled,
              menu.status.title == FinderBetaStatus(state: .workerExited).title
        else { throw FinderBetaError.unexpectedVolume }
        menu.start()
        try wait(12) { menu.volume != nil }
        menu.willSleep()
        guard menu.attachmentTimer == nil, !menu.openItem.isEnabled else { throw FinderBetaError.sessionBusy }
        menu.didWake()
        try wait(10) { menu.volume == nil && !menu.busy }
        guard menu.testMountAttempts == 5, menu.attachmentTimer != nil, menu.retryItem.isEnabled,
              menu.status.title == FinderBetaStatus(state: .sleep).title
        else { throw FinderBetaError.unexpectedVolume }
        print("PASS mock startup, delayed File Transfer, eject, mode changes, mount failure, Retry, disconnect, service exit and sleep/wake")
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
            eject()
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
                eject()
            default:
                let prefix = "STATUS "
                if command.hasPrefix(prefix),
                   let snapshot = try? JSONDecoder().decode(FinderBetaStatus.self,
                       from: Data(command.dropFirst(prefix.count).utf8)) {
                    if !sleeping && (!sessionFailed || snapshot.state != .ready) { updateStatus(snapshot) }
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

    static func line(_ stream: FileHandle, timeout: Double = 5, limit: Int = 256) throws -> Data {
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        var bytes = Data()
        while bytes.count < limit, ProcessInfo.processInfo.systemUptime < deadline {
            var source = pollfd(fd: stream.fileDescriptor, events: Int16(POLLIN), revents: 0)
            guard poll(&source, 1, 100) >= 0 else { throw FinderBetaError.serviceUnavailable }
            if source.revents & Int16(POLLIN) != 0 {
                guard let byte = try stream.read(upToCount: 1)?.first else { break }
                if byte == 10 { return bytes }
                bytes.append(byte)
            } else if source.revents & Int16(POLLHUP | POLLERR) != 0 { break }
        }
        throw FinderBetaError.serviceUnavailable
    }

    private struct PersonalLaunchFailure: Error {
        let status: Int32
        var allowsStorageRetry: Bool { status == 41 || status == 46 }

        var message: String {
            switch status {
            #if PERSONAL_READ_ONLY
        case 10...14: return DownloadFeedback.result(status, exited: true)
        case 15: return "ADB does not match the mounted Android device · Reconnect only the intended phone"
        #endif
        case 41: return "Android storage is not available. Keep the phone unlocked, select File Transfer and tap Allow if asked. If it stays unavailable, reconnect the cable."
            case 42: return "Android presented multiple or unrecognized storage volumes"
            case 49: return "Sending the MTP session request timed out. Reconnect Android and choose Manual Retry."
            case 50: return "Android did not answer the MTP session request. Reconnect and choose Manual Retry."
            case 51: return "Android already has an MTP session. Close the other transfer app before retrying."
            case 48: return "Android listed storage but could not open it. Check Android storage, then reconnect."
            case 43: return "Connect a compatible Android device in File Transfer mode"
            case 45: return "Android is in use by another Mountora session. Eject that session, then retry."
            case 46: return "USB changed while checking storage. Check File Transfer, then choose Manual Retry."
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
                             uploadTrial: Bool = false) throws -> (Process, FileHandle, FileHandle, FinderVolume) {
        guard let resources = Bundle.main.resourceURL else { throw FinderBetaError.invalidSession }
        #if MOUNTORA_UPLOAD_TRIAL
        #if MOUNTORA_MTP_UPLOAD_TRIAL
        let mtpUpload = uploadTrial && expectedInterface != nil && advancedADB == nil && !hybridReads
        #else
        let mtpUpload = false
        #endif
        let adbUpload = uploadTrial && advancedADB != nil && expectedInterface == nil
        let hybridUpload = uploadTrial && hybridReads && expectedInterface != nil && advancedADB == nil && mtpADB != nil
        guard !uploadTrial || hybridUpload || ((mtpUpload || adbUpload) && mtpADB == nil && !hybridReads)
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
        if CommandLine.arguments.contains("--offline-edit-copy-mount") {
            worker.environment?["MOUNTORA_OFFLINE_EDIT_COPY"] = "1"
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
            worker.environment?["HOME"] = NSHomeDirectory()
            #if MOUNTORA_UPLOAD_TRIAL
            if uploadTrial {
                worker.environment?["MOUNTORA_ADB_UPLOAD_TRIAL"] = "1"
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
            let address = try JSONDecoder().decode(StartupAddress.self, from: line(output, timeout: 15))
            let endpoint = FinderEndpoint(port: address.port, password: password, host: address.host)
            #else
            let endpoint = try JSONDecoder().decode(FinderEndpoint.self, from: line(output, timeout: 5))
            #endif
            owned = try FinderVolume(endpoint, uploadTrial: uploadTrial)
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
        if personal, status.state == .ready, let parts = status.refreshDirectory {
            volume.refreshDirectory(parts)
        }
        return status
    }

    private func sample() {
        guard !busy, let volume, !volume.awaitingOpeningCleanup else { return }
        if !volume.isMounted { eject(); return }
        guard (Self.personal || menuVisible), !sampling, !sleeping, !sessionFailed, let commands, let replies else { return }
        sampling = true
        let expectedMount = volume.mountpoint
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let answer = try? Self.readStatus(commands: commands, replies: replies, volume: volume)
            DispatchQueue.main.async {
                guard let self else { return }
                self.sampling = false
                if self.volume?.mountpoint == expectedMount, !self.busy && !self.sleeping && !self.sessionFailed {
                    let state = answer ?? FinderBetaStatus(state: .workerExited)
                    self.updateStatus(state)
                    if Self.personal, state.state != .ready { self.eject() }
                }
            }
        }
    }

    @objc private func willSleep(_ note: Notification? = nil) {
        sleeping = true
        #if PERSONAL_READ_ONLY
        verifiedDownloadJob?.cancel()
        if let adbTask, adbTask.isRunning { adbTask.terminate() }
        #endif
        #if PERSONAL_USE
        attachmentTimer?.invalidate()
        attachmentTimer = nil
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

    @objc private func eject() {
        #if PERSONAL_READ_ONLY
        if let job = verifiedDownloadJob { job.cancel(); return }
        #endif
        guard !busy, let current = volume else { return }
        let child = process
        let input = commands
        let output = replies
        busy = true
        refreshActions()
        DispatchQueue.global(qos: .utility).async { [weak self] in
            do {
                var owned = current
                try owned.eject()
                try? input?.close()
                // The next generation may only start once the previous service exited.
                child?.waitUntilExit()
                let workerClosed = child == nil || child?.terminationStatus == 0
                try? output?.close()
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.monitor?.invalidate()
                    self.monitor = nil
                    self.awaitingFinderEject = false
                    self.commands = nil
                    self.replies = nil
                    self.process = nil
                    self.volume = nil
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
                    if !self.sessionFailed { self.updateStatus(FinderBetaStatus(state: .workerExited)) }
                    else { self.refreshActions() }
                    // An early disconnect or worker termination can call eject
                    // before the normal monitor exists. Keep checking the mount
                    // table even when status polling has stopped.
                    if !current.awaitingOpeningCleanup {
                        self.awaitingFinderEject = true
                        self.monitorMount()
                    }
                    self.status.title = "Eject incomplete · Stop the copy and eject in Finder"
                    if self.quitPending {
                        self.quitPending = false
                        NSApplication.shared.reply(toApplicationShouldTerminate: false)
                        self.notice("Finish or cancel any Finder copy, then choose Eject. Retry stays unavailable until cleanup succeeds.")
                    }
                }
            }
        }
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

    private func updateDialog(_ title: String, message: String, primary: String) -> Bool {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: primary)
        alert.addButton(withTitle: "Later")
        NSApplication.shared.activate(ignoringOtherApps: true)
        return alert.runModal() == .alertFirstButtonReturn
    }

    private func manualUpdate(_ message: String) {
        if updateDialog("Check for Updates", message: message, primary: "Open Official Releases") {
            NSWorkspace.shared.open(MountoraUpdater.releases)
        }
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
                    guard updateDialog("Open the verified installer?",
                        message: "Mountora will quit when the installer opens. Choose Upgrade Candidate, then Open Menu Bar Beta. macOS may ask you to approve the installer or app.",
                        primary: "Open Installer") else { return }
                    try await updater.checkStillPublished(offer)
                    guard updateIsSafe() else {
                        notice("Android reconnected or a Finder session is still active. The installer was not opened.")
                        return
                    }
                    try await openUpdateInstaller(installer)
                    staged = nil  // LaunchServices and the installer still need this directory.
                    NSApplication.shared.terminate(nil)
                }
            } catch {
                manualUpdate((error as? MountoraUpdateError)?.localizedDescription ??
                    "The update check or download could not be completed. Your current installation is intact.")
            }
        }
    }

    private func openUpdateInstaller(_ installer: URL) async throws {
        guard let identity = MountoraUpdater.codeIdentity(installer) else { throw MountoraUpdateError.installer }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.environment = ["MOUNTORA_UPDATE_HANDOFF": "1"]
            configuration.createsNewApplicationInstance = true
            NSWorkspace.shared.openApplication(at: installer, configuration: configuration) { app, error in
                if let error { continuation.resume(throwing: error) }
                // Gatekeeper may launch a quarantined app from a translocated
                // path. Require the same verified code identity in either case.
                else if let opened = app?.bundleURL, MountoraUpdater.codeIdentity(opened) == identity {
                    continuation.resume()
                } else { continuation.resume(throwing: MountoraUpdateError.installer) }
            }
        }
    }
    #endif

    #if MOUNTORA_EDIT_COPY
    func application(_ application: NSApplication, open urls: [URL]) {
        guard urls.count == 1, let request = urls.first,
              let selected = EditCopyQuickAction.selection(from: request),
              let volume, volume.isMounted, !volume.uploadTrial, !sessionFailed,
              !busy, !sleeping, !quitPending else {
            editNotice(EditCopyError.selection)
            return
        }
        guard preparingEdit == nil else {
            notice("Mountora is preparing another copy. Wait for it to finish and try again.")
            return
        }
        // Finder can spell the private /var prefix either way. Compare path
        // components without following a selected item's links through WebDAV.
        func components(_ url: URL) -> [String] {
            var parts = url.standardizedFileURL.pathComponents
            if parts.starts(with: ["/", "private", "var"]) { parts.remove(at: 1) }
            return parts
        }
        let parent = components(volume.mountpoint)
        let selectedParts = components(selected)
        guard selectedParts.starts(with: parent), selectedParts.count >= parent.count + 2 else {
            editNotice(EditCopyError.selection)
            return
        }
        let path = Array(selectedParts.dropFirst(parent.count))
        preparingEdit = selected.lastPathComponent
        reloadEdits()
        Task { @MainActor in
            defer { preparingEdit = nil; reloadEdits() }
            do {
                let download = try await EditCopyDownload.fetch(endpoint: volume.endpoint, path: path)
                defer { try? FileManager.default.removeItem(at: download.file) }
                guard self.volume?.mountpoint == volume.mountpoint, volume.isMounted,
                      !sessionFailed, !sleeping, !quitPending else { throw EditCopyError.incomplete }
                let store = editStore
                let record = try await Task.detached(priority: .userInitiated) {
                    try store.commit(download, path: path)
                }.value
                try openEdit(record)
            } catch let error as EditCopyError {
                editNotice(error)
            } catch {
                notice("Mountora couldn't prepare the copy. Check the Android connection and available space on your Mac.")
            }
        }
    }

    @objc private func installEditCopyAction() {
        do {
            try EditCopyQuickAction.install()
            notice("Select a file on the Mountora volume, then choose Quick Actions → Edit a Copy in Finder.")
        } catch {
            editNotice(error)
        }
    }

    private func reloadEdits() {
        edits.removeAllItems()
        func label(_ title: String, in menu: NSMenu) {
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            item.isEnabled = false
            menu.addItem(item)
        }
        if let preparingEdit { label("Preparing copy · " + preparingEdit, in: edits) }
        guard let records = try? editStore.records() else {
            label("Local edits are unavailable", in: edits)
            return
        }
        if records.isEmpty, preparingEdit == nil { label("No local edits", in: edits) }
        for record in records {
            let row = NSMenuItem(title: record.name, action: nil, keyEquivalent: "")
            let actions = NSMenu()
            actions.autoenablesItems = false
            label(editStore.status(record), in: actions)
            label(record.path.joined(separator: " / "), in: actions)
            label(record.openedAt.formatted(date: .abbreviated, time: .shortened), in: actions)
            for (title, action) in [("Open Working Copy", #selector(reopenEdit(_:))),
                                    ("Reveal in Finder", #selector(revealEdit(_:))),
                                    ("Export a Copy…", #selector(exportEdit(_:)))] {
                let entry = add(title, action, to: actions)
                entry.representedObject = record
            }
            row.submenu = actions
            edits.addItem(row)
        }
    }

    private func openEdit(_ record: EditCopyRecord) throws {
        let file = try editStore.workingURL(record)
        guard let editor = EditCopyEditor.application(for: file) else {
            NSWorkspace.shared.activateFileViewerSelecting([file])
            notice("The working copy is ready. Choose an editor for it in Finder.")
            return
        }
        NSWorkspace.shared.open([file], withApplicationAt: editor, configuration: .init()) { [weak self] _, error in
            if error != nil {
                DispatchQueue.main.async {
                    NSWorkspace.shared.activateFileViewerSelecting([file])
                    self?.notice("The working copy is ready. Choose an editor for it in Finder.")
                }
            }
        }
    }

    @objc private func reopenEdit(_ item: NSMenuItem) {
        guard let record = item.representedObject as? EditCopyRecord else { return }
        do { try openEdit(record) }
        catch { editNotice(error) }
    }

    @objc private func revealEdit(_ item: NSMenuItem) {
        guard let record = item.representedObject as? EditCopyRecord else { return }
        let file = (try? editStore.workingURL(record)) ?? editStore.directory(record.id)
        NSWorkspace.shared.activateFileViewerSelecting([file])
    }

    @objc private func exportEdit(_ item: NSMenuItem) {
        guard let record = item.representedObject as? EditCopyRecord else { return }
        let chooser = NSOpenPanel()
        chooser.canChooseFiles = false
        chooser.canChooseDirectories = true
        chooser.canCreateDirectories = true
        chooser.prompt = "Export"
        chooser.message = "Choose a folder for the exported copy."
        let name = NSTextField(string: record.name)
        name.placeholderString = "Filename"
        name.widthAnchor.constraint(greaterThanOrEqualToConstant: 280).isActive = true
        let accessory = NSStackView(views: [NSTextField(labelWithString: "Filename"), name])
        chooser.accessoryView = accessory
        NSApp.activate()
        guard chooser.runModal() == .OK, let folder = chooser.url else { return }
        guard EditCopyStore.validName(name.stringValue) else {
            notice("Enter a valid filename for the exported copy.")
            return
        }
        let destination = folder.appendingPathComponent(name.stringValue)
        let store = editStore
        Task { @MainActor in
            do {
                try await Task.detached(priority: .userInitiated) { try store.export(record, to: destination) }.value
                NSWorkspace.shared.activateFileViewerSelecting([destination])
            } catch {
                editNotice(error)
            }
        }
    }

    private func editNotice(_ error: Error) {
        NSApp.activate()
        notice(error.localizedDescription)
    }
    #endif

    #if PERSONAL_READ_ONLY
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

        init(parentURL requested: URL, name: String) throws {
            let systemAliases = ["var", "tmp", "etc"]
            let parentURL: URL
            if let root = requested.pathComponents.dropFirst().first, systemAliases.contains(root) {
                parentURL = URL(fileURLWithPath: "/private" + requested.path, isDirectory: true)
            } else {
                parentURL = requested
            }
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
            var fs = statfs()
            guard fstatfs(directoryFD, &fs) == 0, fs.f_flags & UInt32(MNT_LOCAL) != 0 else {
                throw FinderBetaError.invalidSession
            }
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

    @objc private func downloadVerifiedCopy() {
        if let job = verifiedDownloadJob {
            job.cancel()
            status.title = "Stopping verified download…"
            return
        }
        guard let source = volume, !source.uploadTrial, !busy, !sleeping, !quitPending, !sessionFailed,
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
                                         "parent": job.parentURL.path, "parentId": job.parentID,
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
                    self.sample()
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
    @objc private func downloadHelp() {
        notice("""
        Mountora stages eligible Finder files up to 16 MiB. Larger files stream directly.

        Use Download a Verified Copy to verify a file or folder before saving it. Verify Saved Finder Copy compares a local file with the last complete single-response download. Keep the Android original until verification succeeds.
        """)
    }

    #endif

    @objc private func showRecovery() {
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
            ("0.2.4", "7", "You're up to date!", ["OK"]),
            ("0.2.5", "8", "You're up to date!", ["OK"]),
            ("0.2.6", "9", "Mountora 0.2.6 (build 9)", ["Upgrade Now", "Later"])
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
        #if PERSONAL_READ_ONLY
        if CommandLine.arguments == [CommandLine.arguments[0], "--offline-verified-publication-check"] {
            let folder = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
                .appendingPathComponent("mountora-verification-" + UUID().uuidString)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
            defer { try? FileManager.default.removeItem(at: folder) }
            try FinderBetaMenu.checkVerifiedPublication(in: folder)
            return
        }
        #endif
        #if PERSONAL_AGENT_TEST && MOUNTORA_EDIT_COPY
        if CommandLine.arguments == [CommandLine.arguments[0], "--offline-edit-copy-check"] {
            try EditCopyStore.verifyOffline()
            try EditCopyQuickAction.verifyOffline()
            return
        }
        if CommandLine.arguments == [CommandLine.arguments[0], "--offline-edit-copy-install-action"] {
            try EditCopyQuickAction.install()
            print("PASS installed Finder Edit a Copy Quick Action")
            return
        }
        #endif
        #if PERSONAL_AGENT_TEST
        if CommandLine.arguments == [CommandLine.arguments[0], "--offline-eject-check"] {
            var attempts = 0
            var pauses: [TimeInterval] = []
            do {
                try FinderVolume.normalUnmount(present: { true }, attempt: {
                    attempts += 1
                    return EBUSY
                }, pause: { pauses.append($0) })
                throw FinderBetaError.unexpectedVolume
            } catch FinderBetaError.ejectFailed { }
            guard attempts == 3, pauses == [0.25, 0.75] else { throw FinderBetaError.unexpectedVolume }
            // A later Finder eject must allow cleanup without another syscall.
            try FinderVolume.normalUnmount(present: { false }, attempt: {
                attempts += 1
                return EBUSY
            }, pause: { _ in })
            guard attempts == 3 else { throw FinderBetaError.unexpectedVolume }
            attempts = 0
            try FinderVolume.normalUnmount(present: { true }, attempt: {
                attempts += 1
                return attempts == 1 ? EBUSY : 0
            }, pause: { _ in })
            guard attempts == 2 else { throw FinderBetaError.unexpectedVolume }
            attempts = 0
            do {
                try FinderVolume.normalUnmount(present: {
                    if attempts > 0 { throw FinderBetaError.ejectFailed }
                    return true
                }, attempt: { attempts += 1; return EBUSY }, pause: { _ in })
                throw FinderBetaError.unexpectedVolume
            } catch FinderBetaError.ejectFailed { }
            guard attempts == 1 else { throw FinderBetaError.unexpectedVolume }
            print("PASS bounded busy retries, external eject and ownership recheck")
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
            let key = resources.appendingPathComponent("MountoraUpdatePublicKey")
            let fingerprint = FileManager.default.fileExists(atPath: key.path) ? try MountoraUpdater.sha256(key) : "manual-only"
            print("\(version) \(build) \(fingerprint)")
            return
        }
        #endif
        let lease = try FinderBetaExclusiveLease()
        try FinderVolume.recoverStaleMounts(holding: lease)
        defer { withExtendedLifetime(lease) {} }
        #if PERSONAL_USE && PERSONAL_AGENT_TEST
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
        #if PERSONAL_AGENT_TEST && MOUNTORA_EDIT_COPY
        case ["--offline-edit-copy-mount"], ["--offline-edit-copy-recover"]:
            endpoint = nil
        #endif
        #if !PERSONAL_USE
        case ["--guarded-finder-menu"]:
            endpoint = try JSONDecoder().decode(FinderEndpoint.self, from: FinderBetaMenu.line(.standardInput))
        #endif
        default:
            throw FinderBetaError.invalidSession
        }
        let menu = FinderBetaMenu(lease: lease, guardedEndpoint: endpoint)
        #if PERSONAL_AGENT_TEST && MOUNTORA_EDIT_COPY
        if let fixture = args.first {
            menu.configureEditCopyFixture(mounted: fixture == "--offline-edit-copy-mount")
        }
        #endif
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
        print("PASS appearance, measured status, reconnect suppression and duplicate-session gate")
    }

}

#endif
