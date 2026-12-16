import AppKit
import Security

// The entry has its own LaunchServices identity. Only the payload owns a USB session.
enum MountoraLauncher {
    #if MOUNTORA_BETA4
    static let identifier = "org.macdroidbridge.mountora.launcher.beta4finder"
    #else
    static let identifier = "org.macdroidbridge.mountora.launcher"
    #endif
    #if MOUNTORA_BETA4
    static let entry = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Applications/Mountora Beta 4 Finder/Mountora.app", isDirectory: true)
    #else
    static let entry = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Applications/Mountora.app", isDirectory: true)
    #endif

    static func identity(_ url: URL) throws -> Data {
        guard url.resolvingSymlinksInPath().path == url.path, Bundle(url: url)?.bundleIdentifier == identifier
        else { throw InstallerError.unsafeTarget }
        return try codeHash(url)
    }

    private static func codeHash(_ url: URL) throws -> Data {
        var code: SecStaticCode?
        var info: CFDictionary?
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess,
              let code, SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSStrictValidate), nil) == errSecSuccess,
              SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let digest = (info as? [String: Any])?[kSecCodeInfoUnique as String] as? Data
        else { throw InstallerError.unsafeTarget }
        return digest
    }

    // Gatekeeper can run a quarantined app from a randomized read-only path.
    // A matching name or bundle identifier alone is never sufficient.
    static func matches(_ opened: URL?, expected: URL) -> Bool {
        guard let opened else { return false }
        if opened.resolvingSymlinksInPath().path == expected.resolvingSymlinksInPath().path { return true }
        guard opened.pathComponents.contains("AppTranslocation"),
              let digest = try? codeHash(expected) else { return false }
        return (try? codeHash(opened)) == digest
    }

    static func verifiedEntry(_ store: IsolatedInstallation) throws -> URL {
        let receipt = store.sandbox.appendingPathComponent("launcher.cdhash")
        guard try identity(entry) == Data(contentsOf: receipt) else { throw InstallerError.verificationFailed }
        return entry
    }

    static func install(from source: URL, store: IsolatedInstallation) throws {
        let fm = FileManager.default
        let parent = entry.deletingLastPathComponent()
        try fm.createDirectory(at: parent, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var metadata = stat()
        guard parent.resolvingSymlinksInPath().path == parent.path,
              lstat(parent.path, &metadata) == 0, metadata.st_uid == getuid(),
              metadata.st_mode & 0o022 == 0 else { throw InstallerError.unsafeTarget }
        let digest = try identity(source)
        let receipt = store.sandbox.appendingPathComponent("launcher.cdhash")
        if lstat(entry.path, &metadata) == 0 {
            // Never replace an unrelated app, symlink, or modified entry.
            if try identity(entry) != digest { _ = try verifiedEntry(store) }
        } else {
            guard errno == ENOENT else { throw InstallerError.unsafeTarget }
            let stage = parent.appendingPathComponent(".mountora-" + UUID().uuidString + ".app")
            try fm.copyItem(at: source, to: stage)
            defer { try? fm.removeItem(at: stage) }
            guard try identity(stage) == digest,
                  renamex_np(stage.path, entry.path, UInt32(RENAME_EXCL)) == 0 else { throw InstallerError.unsafeTarget }
        }
        try identity(entry).write(to: receipt, options: .atomic)
        guard LSRegisterURL(entry as CFURL, true) == noErr else { throw InstallerError.unsafeTarget }
    }

    @MainActor
    static func open(_ url: URL, arguments: [String] = []) async throws {
        let config = NSWorkspace.OpenConfiguration()
        config.arguments = arguments
        config.createsNewApplicationInstance = !arguments.isEmpty
        let app = try await NSWorkspace.shared.openApplication(at: url, configuration: config)
        guard matches(app.bundleURL, expected: url)
        else { throw InstallerError.differentBetaRunning }
    }
}

#if MOUNTORA_LAUNCHER
@main enum LaunchMountora {
    @MainActor static func main() async {
        NSApplication.shared.setActivationPolicy(.regular)
        let store = IsolatedInstallation()
        do {
            let args = CommandLine.arguments
            if args.count == 3, args[1] == "--after-exit", let pid = pid_t(args[2]), pid > 0 {
                for _ in 0..<200 {
                    if kill(pid, 0) != 0 && errno == ESRCH { break }
                    try await Task.sleep(nanoseconds: 100_000_000)
                }
                guard kill(pid, 0) != 0, errno == ESRCH else { throw InstallerError.busy }
            }
            let active = try store.verifiedActiveApplication()
            guard let id = Bundle(url: active)?.bundleIdentifier else { throw InstallerError.invalidManifest }
            let running = NSRunningApplication.runningApplications(withBundleIdentifier: id)
            guard running.allSatisfy({ MountoraLauncher.matches($0.bundleURL, expected: active) })
            else { throw InstallerError.differentBetaRunning }
            if running.isEmpty { try await MountoraLauncher.open(active) }
            else { running.first?.activate() }
        } catch {
            let alert = NSAlert()
            alert.messageText = "Mountora couldn’t open"
            alert.informativeText = error.localizedDescription + "\nCheck macOS approval. To restore a previous version, use Rollback in the Mountora installer."
            alert.runModal()
        }
    }
}
#endif
