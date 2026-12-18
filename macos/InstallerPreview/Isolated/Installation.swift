import CryptoKit
import Darwin
import Foundation
import Security

struct CandidateFile: Codable {
    let path: String
    let sha256: String
    let size: UInt64
    let executable: Bool
}

struct CandidateManifest: Codable {
    let label: String
    let files: [CandidateFile]
}

struct InstallationState: Codable, Equatable {
    var active: String?
    var rollback: String?
}

enum InstallerError: LocalizedError {
    case unsafeTarget, invalidManifest, verificationFailed, busy, noRollback, noActiveCandidate, differentBetaRunning, finderSessionActive

    var errorDescription: String? {
        switch self {
        case .unsafeTarget: return "The installer sandbox is unavailable or unsafe."
        case .invalidManifest: return "The candidate inventory is invalid."
        case .verificationFailed: return "The candidate did not match its recorded inventory."
        case .busy: return "Another installer action is in progress."
        case .noRollback: return "No prior candidate is available."
        case .noActiveCandidate: return "No Finder beta is installed in the sandbox."
        case .finderSessionActive: return "Finish copies, eject Android, and quit Mountora before changing the installation."
        case .differentBetaRunning: return "Quit the other Finder beta from its menu bar before opening the active candidate."
        }
    }
}

struct IsolatedInstallation {
    private static let folderPrefix = "MacdroidBridge.InstallerLab"
    private static let manifestLimit = 65_536
    private static let totalLimit: UInt64 = 128 * 1024 * 1024
    private static let sandboxMode: mode_t = 0o700
    private let root: URL

    init(testSuffix: UUID? = nil) {
        #if PERSONAL_USE
        if testSuffix == nil {
            let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            #if MOUNTORA_BETA4
            self.root = support.appendingPathComponent("Mountora.Beta4Finder", isDirectory: true)
            #else
            self.root = support.appendingPathComponent("MacdroidBridge.LegalReview", isDirectory: true)
            #endif
            return
        }
        #endif
        let base = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        let folder = Self.folderPrefix + (testSuffix.map { "-" + $0.uuidString } ?? "")
        self.root = base.appendingPathComponent(folder, isDirectory: true)
    }

    var sandbox: URL { root }

    func activePayload(for state: InstallationState) -> URL? {
        state.active.map { release($0).appendingPathComponent("payload", isDirectory: true) }
    }

    func state() throws -> InstallationState {
        try locked { try loadState() }
    }

    func verifiedActiveApplication() throws -> URL {
        try locked {
            guard let active = try loadState().active else { throw InstallerError.noActiveCandidate }
            let path = release(active)
            let manifest = try verifyRelease(path, id: active)
            let app = "MacdroidBridgeBeta.app"
            let executable = app + "/Contents/MacOS/MacdroidBridgeBeta"
            guard manifest.files.contains(where: { $0.path == executable && $0.executable }),
                  manifest.files.contains(where: { $0.path == app + "/Contents/Info.plist" })
            else { throw InstallerError.noActiveCandidate }
            let application = path.appendingPathComponent("payload", isDirectory: true)
                .appendingPathComponent(app, isDirectory: true)
            var code: SecStaticCode?
            guard SecStaticCodeCreateWithPath(application as CFURL, [], &code) == errSecSuccess,
                  let code,
                  SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSStrictValidate), nil) == errSecSuccess
            else { throw InstallerError.verificationFailed }
            return application
        }
    }

    @discardableResult
    func install(from package: URL, expectedManifest: String, beforeActivation: () throws -> Void = {}) throws -> InstallationState {
        try locked {
            var state = try loadState()
            let manifest = try readManifest(package, id: expectedManifest)
            let destination = release(expectedManifest)
            try ensureDirectory(releases)
            if exists(destination) {
                _ = try verifyRelease(destination, id: expectedManifest)
            } else {
                let stage = releases.appendingPathComponent(".staging-" + UUID().uuidString)
                try ensureDirectory(stage)
                defer { try? FileManager.default.removeItem(at: stage) }
                let payload = stage.appendingPathComponent("payload", isDirectory: true)
                try ensureDirectory(payload)
                let source = package.appendingPathComponent("payload", isDirectory: true)
                try verifyShape(source, manifest)
                for item in manifest.files {
                    let target = payload.appendingPathComponent(item.path)
                    try makeParents(target.deletingLastPathComponent(), under: payload)
                    try verifyFile(source.appendingPathComponent(item.path), item, copyTo: target)
                }
                let manifestData = try readRegular(package.appendingPathComponent("manifest.json"),
                                                   max: Self.manifestLimit)
                try writeExclusive(manifestData, at: stage.appendingPathComponent("manifest.json"))
                _ = try verifyRelease(stage, id: expectedManifest)
                try synchronizeDirectoryTree(in: payload)
                try synchronizeDirectory(stage)
                try FileManager.default.moveItem(at: stage, to: destination)
                try synchronizeDirectory(releases)
            }
            #if MOUNTORA_INSTALL_INTERLOCK
            // The installer copies inventory bytes. Preserve quarantine on
            // the copied app too, before it can become the active release.
            try Self.carryQuarantine(from: package, to: destination)
            #endif
            try beforeActivation()
            if state.active != expectedManifest {
                let prior = state.active ?? state.rollback
                state = InstallationState(active: expectedManifest, rollback: prior == expectedManifest ? nil : prior)
                #if MOUNTORA_UPDATER_TEST
                if ProcessInfo.processInfo.environment["MOUNTORA_TEST_INTERRUPT_BEFORE_ACTIVATION"] == "1" {
                    _exit(77)
                }
                #endif
                try publish(state)
            }
            return state
        }
    }

    #if MOUNTORA_INSTALL_INTERLOCK
    private static func carryQuarantine(from source: URL, to destination: URL) throws {
        let app = "payload/MacdroidBridgeBeta.app"
        let attribute = "com.apple.quarantine"
        let original = source.appendingPathComponent(app).path
        let count = getxattr(original, attribute, nil, 0, 0, XATTR_NOFOLLOW)
        let value: Data
        if count < 0 && errno == ENOATTR {
            // App Translocation can change the source path. An updater
            // handoff must still leave the installed app quarantined.
            guard ProcessInfo.processInfo.environment["MOUNTORA_UPDATE_HANDOFF"] == "1" else { return }
            value = Data("0081;\(String(Int(Date().timeIntervalSince1970), radix: 16));Mountora;".utf8)
        } else {
            guard (1...1024).contains(count) else { throw InstallerError.verificationFailed }
            var originalValue = Data(count: count)
            let read = originalValue.withUnsafeMutableBytes {
                getxattr(original, attribute, $0.baseAddress, count, 0, XATTR_NOFOLLOW)
            }
            guard read == count else { throw InstallerError.verificationFailed }
            value = originalValue
        }
        let installed = destination.appendingPathComponent(app).path
        guard value.withUnsafeBytes({
            setxattr(installed, attribute, $0.baseAddress, value.count, 0, XATTR_NOFOLLOW)
        }) == 0 else { throw InstallerError.verificationFailed }
    }
    #endif

    @discardableResult
    func uninstall() throws -> InstallationState {
        try locked {
            let state = try loadState()
            guard let active = state.active else { return state }
            let result = InstallationState(active: nil, rollback: active)
            try publish(result)
            return result
        }
    }

    @discardableResult
    func rollback() throws -> InstallationState {
        try locked {
            let state = try loadState()
            guard let backup = state.rollback else { throw InstallerError.noRollback }
            try ensureDirectory(releases)
            _ = try verifyRelease(release(backup), id: backup)
            let result = InstallationState(active: backup, rollback: state.active)
            try publish(result)
            return result
        }
    }

    func restoreAfterFailure(_ previous: InstallationState, replacing pin: String) throws {
        try locked {
            let current = try loadState()
            if current == previous { return }
            guard current.active == pin, current.rollback == previous.active, let id = previous.active
            else { throw InstallerError.busy }
            _ = try verifyRelease(release(id), id: id)
            try publish(previous)
        }
    }

    private var releases: URL { root.appendingPathComponent("releases", isDirectory: true) }
    private var statePath: URL { root.appendingPathComponent("state.json") }
    private func release(_ id: String) -> URL { releases.appendingPathComponent(id, isDirectory: true) }

    private func locked<T>(_ body: () throws -> T) throws -> T {
        try ensureDirectory(root)
        let fd = open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw InstallerError.unsafeTarget }
        defer { close(fd) }
        var metadata = stat()
        guard fstat(fd, &metadata) == 0, metadata.st_uid == getuid(),
              metadata.st_mode & 0o777 == Self.sandboxMode else { throw InstallerError.unsafeTarget }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw InstallerError.busy }
        defer { flock(fd, LOCK_UN) }
        return try body()
    }

    private func exists(_ url: URL) -> Bool {
        var metadata = stat()
        return lstat(url.path, &metadata) == 0
    }

    private func ensureDirectory(_ url: URL) throws {
        if mkdir(url.path, Self.sandboxMode) != 0, errno != EEXIST { throw InstallerError.unsafeTarget }
        var metadata = stat()
        guard lstat(url.path, &metadata) == 0, metadata.st_uid == getuid(),
              metadata.st_mode & S_IFMT == S_IFDIR,
              metadata.st_mode & 0o777 == Self.sandboxMode else { throw InstallerError.unsafeTarget }
    }

    private func makeParents(_ directory: URL, under base: URL) throws {
        if directory.path == base.path { return }
        try makeParents(directory.deletingLastPathComponent(), under: base)
        try ensureDirectory(directory)
    }

    private func loadState() throws -> InstallationState {
        guard exists(statePath) else { return InstallationState() }
        let state = try JSONDecoder().decode(InstallationState.self, from: readRegular(statePath, max: 1024))
        guard [state.active, state.rollback].compactMap({ $0 }).allSatisfy(validHash),
              state.active == nil || state.active != state.rollback else { throw InstallerError.unsafeTarget }
        return state
    }

    private func publish(_ state: InstallationState) throws {
        let draft = root.appendingPathComponent(".state-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: draft) }
        try writeExclusive(JSONEncoder().encode(state), at: draft)
        guard rename(draft.path, statePath.path) == 0 else { throw InstallerError.unsafeTarget }
        try synchronizeDirectory(root)
    }

    private func writeExclusive(_ bytes: Data, at url: URL) throws {
        let fd = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw InstallerError.unsafeTarget }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        try file.write(contentsOf: bytes)
        try file.synchronize()
        try file.close()
    }

    private func synchronizeDirectoryTree(in directory: URL) throws {
        let contents = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isDirectoryKey])
        for child in contents where try child.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true {
            try synchronizeDirectoryTree(in: child)
        }
        try synchronizeDirectory(directory)
    }

    private func synchronizeDirectory(_ directory: URL) throws {
        let fd = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw InstallerError.unsafeTarget }
        defer { close(fd) }
        guard fsync(fd) == 0 else { throw InstallerError.unsafeTarget }
    }

    private func validHash(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    private func validPath(_ value: String) -> Bool {
        guard value.utf8.count <= 512 else { return false }
        return value.split(separator: "/", omittingEmptySubsequences: false).allSatisfy { part in
            !part.isEmpty && part != "." && part != ".." && !part.hasPrefix("._") &&
                part.utf8.allSatisfy { (48...57).contains($0) || (65...90).contains($0) ||
                    (97...122).contains($0) || [45, 46, 95].contains($0) }
        }
    }

    private func readManifest(_ base: URL, id: String) throws -> CandidateManifest {
        guard validHash(id) else { throw InstallerError.invalidManifest }
        let bytes = try readRegular(base.appendingPathComponent("manifest.json"), max: Self.manifestLimit)
        guard hex(SHA256.hash(data: bytes)) == id else { throw InstallerError.verificationFailed }
        let manifest = try JSONDecoder().decode(CandidateManifest.self, from: bytes)
        guard !manifest.label.isEmpty, manifest.label.utf8.count <= 100,
              (1...128).contains(manifest.files.count) else { throw InstallerError.invalidManifest }
        var seen = Set<String>()
        var total: UInt64 = 0
        for item in manifest.files {
            guard validPath(item.path), validHash(item.sha256), item.size <= Self.totalLimit - total,
                  seen.insert(item.path.lowercased()).inserted else { throw InstallerError.invalidManifest }
            total += item.size
        }
        return manifest
    }

    private func verifyRelease(_ path: URL, id: String) throws -> CandidateManifest {
        // Refuse a replacement directory or a symlink posing as a retained release.
        var metadata = stat()
        guard lstat(path.path, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFDIR,
              metadata.st_uid == getuid(), metadata.st_mode & 0o777 == Self.sandboxMode
        else { throw InstallerError.unsafeTarget }
        let manifest = try readManifest(path, id: id)
        let payload = path.appendingPathComponent("payload", isDirectory: true)
        try verifyShape(payload, manifest, requirePrivate: true)
        for item in manifest.files {
            try verifyFile(payload.appendingPathComponent(item.path), item)
        }
        return manifest
    }

    private func verifyShape(_ payload: URL, _ manifest: CandidateManifest, requirePrivate: Bool = false) throws {
        let files = Set(manifest.files.map(\.path))
        var parents = Set<String>()
        for file in files {
            var parts = file.split(separator: "/")
            while parts.count > 1 {
                parts.removeLast()
                parents.insert(parts.joined(separator: "/"))
            }
        }
        var seen = Set<String>()
        func visit(_ directory: URL, at prefix: String) throws {
            var metadata = stat()
            guard lstat(directory.path, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFDIR,
                  !requirePrivate || (metadata.st_uid == getuid() && metadata.st_mode & 0o777 == Self.sandboxMode)
            else {
                throw InstallerError.verificationFailed
            }
            for child in try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) {
                let path = prefix + child.lastPathComponent
                if files.contains(path) {
                    seen.insert(path)
                } else if parents.contains(path) {
                    try visit(child, at: path + "/")
                } else {
                    throw InstallerError.verificationFailed
                }
            }
        }
        try visit(payload, at: "")
        guard seen == files else { throw InstallerError.verificationFailed }
    }

    private func readRegular(_ url: URL, max: Int) throws -> Data {
        let input = try regularFile(url, max: UInt64(max))
        defer { try? input.close() }
        let data = try input.read(upToCount: max + 1) ?? Data()
        guard data.count <= max else { throw InstallerError.verificationFailed }
        return data
    }

    private func regularFile(_ url: URL, max: UInt64) throws -> FileHandle {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw InstallerError.verificationFailed }
        var metadata = stat()
        guard fstat(fd, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFREG,
              metadata.st_nlink == 1, metadata.st_uid == getuid(),
              metadata.st_size >= 0, UInt64(metadata.st_size) <= max else {
            close(fd)
            throw InstallerError.verificationFailed
        }
        return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    private func verifyFile(_ source: URL, _ item: CandidateFile, copyTo target: URL? = nil) throws {
        let input = try regularFile(source, max: item.size)
        defer { try? input.close() }
        var output: FileHandle?
        if let target {
            let fd = open(target.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC,
                          item.executable ? 0o700 : 0o600)
            guard fd >= 0 else { throw InstallerError.unsafeTarget }
            output = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        } else {
            var metadata = stat()
            let mode: mode_t = item.executable ? 0o700 : 0o600
            guard fstat(input.fileDescriptor, &metadata) == 0, metadata.st_mode & 0o777 == mode
            else { throw InstallerError.verificationFailed }
        }
        defer { try? output?.close() }
        var hash = SHA256()
        var count: UInt64 = 0
        while let bytes = try input.read(upToCount: 65_536), !bytes.isEmpty {
            count += UInt64(bytes.count)
            guard count <= item.size else { throw InstallerError.verificationFailed }
            hash.update(data: bytes)
            try output?.write(contentsOf: bytes)
        }
        guard count == item.size, hex(hash.finalize()) == item.sha256 else { throw InstallerError.verificationFailed }
        try output?.synchronize()
    }

    private func hex(_ digest: SHA256Digest) -> String {
        digest.map { String(format: "%02x", $0) }.joined()
    }
}
