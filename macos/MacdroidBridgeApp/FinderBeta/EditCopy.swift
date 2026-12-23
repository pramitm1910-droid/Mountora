#if MOUNTORA_EDIT_COPY
import AppKit
import CryptoKit
import Darwin
import UniformTypeIdentifiers

enum EditCopyError: LocalizedError {
    case selection, incomplete, corrupt, changed, occupied, actionExists

    var errorDescription: String? {
        switch self {
        case .selection: return "Select one file on the active Mountora volume in Finder."
        case .incomplete: return "Mountora could not verify a complete copy. Reconnect Android if needed and try again."
        case .corrupt: return "Mountora could not read this saved copy. Check the edit folder in Finder."
        case .changed: return "The editor changed the copy during export. Finish saving and try again."
        case .occupied: return "An item already exists at that destination. Choose a fresh filename."
        case .actionExists: return "A Quick Action with this name is already installed in Library/Services."
        }
    }
}

enum EditCopyEditor {
    private static let textEdit = URL(fileURLWithPath: "/System/Applications/TextEdit.app", isDirectory: true)

    static func application(for file: URL) -> URL? {
        guard let type = try? file.resourceValues(forKeys: [.contentTypeKey]).contentType,
              let handler = NSWorkspace.shared.urlForApplication(toOpen: file) else { return nil }
        return application(for: type, defaultHandler: handler)
    }

    static func application(for type: UTType, defaultHandler: URL) -> URL? {
        // Use exact text document types. Actionable types can also conform to
        // text, and Launch Services can associate text with any application.
        let documents: Set<UTType> = [.plainText, .utf8PlainText, .utf16PlainText, .rtf]
        guard documents.contains(type), defaultHandler.isFileURL,
              defaultHandler.resolvingSymlinksInPath().path == textEdit.path else { return nil }
        return textEdit
    }
}

struct EditCopyDownload: Sendable {
    let file: URL
    let size: Int64
    let source: [String]

    static func fetch(endpoint: FinderEndpoint, path: [String]) async throws -> Self {
        guard let origin = endpoint.url, path.count >= 2,
              path.first == "Phone", path.allSatisfy(EditCopyStore.validName) else {
            throw EditCopyError.selection
        }
        var target = origin
        for component in path { target.appendPathComponent(component, isDirectory: false) }
        var request = URLRequest(url: target, cachePolicy: .reloadIgnoringLocalCacheData)
        let authorization = Data("finder:\(endpoint.password)".utf8).base64EncodedString()
        request.setValue("Basic " + authorization, forHTTPHeaderField: "Authorization")
        request.setValue("1", forHTTPHeaderField: "X-Mountora-Edit-Copy")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.urlCredentialStorage = nil
        configuration.httpShouldSetCookies = false
        let session = URLSession(configuration: configuration, delegate: EditCopyNoRedirect(), delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let (file, response) = try await session.download(for: request)
        do {
            guard let response = response as? HTTPURLResponse, response.statusCode == 200,
                  response.url == target, response.value(forHTTPHeaderField: "Content-Encoding") == nil,
                  let length = response.value(forHTTPHeaderField: "Content-Length"),
                  let size = Int64(length), size >= 0,
                  let evidence = response.value(forHTTPHeaderField: "X-Mountora-Source") else {
                throw EditCopyError.incomplete
            }
            let source = evidence.components(separatedBy: ".")
            guard source.count == 2, source.allSatisfy(EditCopyStore.validDigest) else {
                throw EditCopyError.incomplete
            }
            return Self(file: file, size: size, source: source)
        } catch {
            try? FileManager.default.removeItem(at: file)
            throw error
        }
    }
}

private final class EditCopyNoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

struct EditCopySignature: Codable, Equatable, Sendable {
    let device: Int32
    let inode: UInt64
    let size: Int64
    let modified: Int
    let modifiedNanoseconds: Int

    init(_ info: stat) {
        device = info.st_dev
        inode = info.st_ino
        size = info.st_size
        modified = info.st_mtimespec.tv_sec
        modifiedNanoseconds = info.st_mtimespec.tv_nsec
    }
}

struct EditCopyRecord: Codable, Sendable {
    let id: UUID
    let path: [String]
    let sourceIdentity: String
    let metadataEvidence: String
    let openedSHA256: String
    let openedAt: Date
    let initial: EditCopySignature

    var name: String { path.last ?? "" }
}

struct EditCopyStore: Sendable {
    let root: URL
    private var files: FileManager { .default }

    static var standard: Self {
        #if PERSONAL_AGENT_TEST
        if ProcessInfo.processInfo.environment["MACDROIDBRIDGE_OFFLINE_MOUNT_ROOT"] != nil {
            return Self(root: FinderBetaExclusiveLease.root.appendingPathComponent("Edit Copies", isDirectory: true))
        }
        #endif
        let support = URL.libraryDirectory.appendingPathComponent("Application Support", isDirectory: true)
        return Self(root: support.appendingPathComponent("Mountora/Edit Copies", isDirectory: true))
    }

    static func validName(_ value: String) -> Bool {
        !value.isEmpty && value != "." && value != ".." && value.utf8.count <= 255 &&
            !value.utf8.contains(0) && !value.contains("/") && !value.contains("\\")
    }

    static func validDigest(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    func commit(_ download: EditCopyDownload, path: [String]) throws -> EditCopyRecord {
        guard let name = path.last, path.count >= 2, path.first == "Phone",
              path.allSatisfy(Self.validName), download.source.count == 2 else {
            throw EditCopyError.selection
        }
        try files.createDirectory(at: root, withIntermediateDirectories: true,
                                  attributes: [.posixPermissions: 0o700])
        try requirePrivateDirectory(root)
        let id = UUID()
        let staging = root.appendingPathComponent(".preparing-" + id.uuidString, isDirectory: true)
        try files.createDirectory(at: staging, withIntermediateDirectories: false,
                                  attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(at: staging) }
        let opened = staging.appendingPathComponent("opened")
        let work = staging.appendingPathComponent("Working", isDirectory: true)
        try files.createDirectory(at: work, withIntermediateDirectories: false,
                                  attributes: [.posixPermissions: 0o700])
        let working = work.appendingPathComponent(name)
        let (size, digest) = try copy(download.file, to: opened, permissions: 0o400)
        guard size == download.size else { throw EditCopyError.incomplete }
        let (workingSize, workingDigest) = try copy(opened, to: working, permissions: 0o600)
        guard workingSize == size, workingDigest == digest else { throw EditCopyError.incomplete }
        let record = EditCopyRecord(id: id, path: path, sourceIdentity: download.source[0],
                                    metadataEvidence: download.source[1], openedSHA256: digest,
                                    openedAt: Date(), initial: EditCopySignature(try regularInfo(working)))
        let manifest = staging.appendingPathComponent("edit.json")
        try JSONEncoder().encode(record).write(to: manifest)
        let handle = try FileHandle(forWritingTo: manifest)
        try handle.synchronize()
        try handle.close()
        try syncDirectory(work)
        try syncDirectory(staging)
        guard renamex_np(staging.path, directory(id).path, UInt32(RENAME_EXCL)) == 0 else {
            throw posixFailure()
        }
        try syncDirectory(root)
        return record
    }

    func records() throws -> [EditCopyRecord] {
        var info = stat()
        if lstat(root.path, &info) != 0, errno == ENOENT { return [] }
        try requirePrivateDirectory(root)
        return try files.contentsOfDirectory(at: root, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)
            .compactMap { folder in
                guard let id = UUID(uuidString: folder.lastPathComponent),
                      id.uuidString == folder.lastPathComponent else { return nil }
                return try? readRecord(id)
            }
            .sorted { $0.openedAt > $1.openedAt }
    }

    func directory(_ id: UUID) -> URL {
        root.appendingPathComponent(id.uuidString, isDirectory: true)
    }

    func workingURL(_ record: EditCopyRecord) throws -> URL {
        try requirePrivateDirectory(root)
        let folder = directory(record.id)
        try requirePrivateDirectory(folder)
        let work = folder.appendingPathComponent("Working", isDirectory: true)
        try requirePrivateDirectory(work)
        guard Self.validName(record.name) else { throw EditCopyError.corrupt }
        let working = work.appendingPathComponent(record.name)
        _ = try regularInfo(working)
        return working
    }

    func status(_ record: EditCopyRecord) -> String {
        guard let url = try? workingURL(record), let info = try? regularInfo(url) else {
            return "Working copy unavailable"
        }
        return EditCopySignature(info) == record.initial ? "Working copy ready" : "Saved on Mac"
    }

    func export(_ record: EditCopyRecord, to destination: URL) throws {
        let source = try workingURL(record)
        let scratch = destination.deletingLastPathComponent()
            .appendingPathComponent(".mountora-export-" + UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: scratch, withIntermediateDirectories: false,
                                  attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(at: scratch) }
        let stage = scratch.appendingPathComponent("payload")
        _ = try copy(source, to: stage, permissions: 0o600)
        // A hard link installs the completed file only if the destination is
        // free, including aliases resolved by the local filesystem.
        guard link(stage.path, destination.path) == 0 else {
            if errno == EEXIST { throw EditCopyError.occupied }
            throw posixFailure()
        }
    }

    private func readRecord(_ id: UUID) throws -> EditCopyRecord {
        let folder = directory(id)
        try requirePrivateDirectory(folder)
        let handle = try openRegular(folder.appendingPathComponent("edit.json"))
        defer { try? handle.close() }
        guard let bytes = try handle.read(upToCount: 40_961), bytes.count <= 40_960 else {
            throw EditCopyError.corrupt
        }
        let record = try JSONDecoder().decode(EditCopyRecord.self, from: bytes)
        guard record.id == id, record.path.count >= 2, record.path.first == "Phone",
              record.path.allSatisfy(Self.validName), Self.validDigest(record.openedSHA256),
              Self.validDigest(record.sourceIdentity), Self.validDigest(record.metadataEvidence) else {
            throw EditCopyError.corrupt
        }
        return record
    }

    private func copy(_ source: URL, to destination: URL, permissions: mode_t) throws -> (Int64, String) {
        let input = try openRegular(source)
        defer { try? input.close() }
        var initial = stat()
        guard fstat(input.fileDescriptor, &initial) == 0 else { throw posixFailure() }
        let fd = open(destination.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, permissions)
        guard fd >= 0 else { throw posixFailure() }
        let output = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? output.close() }
        var hash = SHA256()
        var length: Int64 = 0
        while let chunk = try input.read(upToCount: 1_048_576), !chunk.isEmpty {
            length += Int64(chunk.count)
            guard length <= initial.st_size else { throw EditCopyError.changed }
            hash.update(data: chunk)
            try output.write(contentsOf: chunk)
        }
        let latest = try regularInfo(source)
        guard length == initial.st_size, EditCopySignature(latest) == EditCopySignature(initial),
              latest.st_ctimespec.tv_sec == initial.st_ctimespec.tv_sec,
              latest.st_ctimespec.tv_nsec == initial.st_ctimespec.tv_nsec else { throw EditCopyError.changed }
        try output.synchronize()
        return (length, hash.finalize().map { String(format: "%02x", $0) }.joined())
    }

    private func openRegular(_ url: URL) throws -> FileHandle {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw posixFailure() }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == geteuid(),
              info.st_mode & S_IFMT == S_IFREG else { throw EditCopyError.corrupt }
        return handle
    }

    private func regularInfo(_ url: URL) throws -> stat {
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_uid == geteuid(),
              info.st_mode & S_IFMT == S_IFREG else { throw EditCopyError.corrupt }
        return info
    }

    private func requirePrivateDirectory(_ url: URL) throws {
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_uid == geteuid(),
              info.st_mode & S_IFMT == S_IFDIR, info.st_mode & 0o077 == 0 else {
            throw EditCopyError.corrupt
        }
    }

    private func syncDirectory(_ url: URL) throws {
        let fd = open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw posixFailure() }
        defer { close(fd) }
        guard fsync(fd) == 0 else { throw posixFailure() }
    }
}

#if PERSONAL_AGENT_TEST
extension EditCopyStore {
    static func verifyOffline() throws {
        let files = FileManager.default
        let test = files.temporaryDirectory.appendingPathComponent("mountora-edit-" + UUID().uuidString)
        try files.createDirectory(at: test, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(at: test) }
        let source = test.appendingPathComponent("download")
        let original = Data("opened bytes".utf8)
        try original.write(to: source)
        let root = test.appendingPathComponent("edits")
        let store = Self(root: root)
        let evidence = [String(repeating: "a", count: 64), String(repeating: "b", count: 64)]
        let path = ["Phone", "café 50% #1.txt"]
        let partial = EditCopyDownload(file: source, size: Int64(original.count + 1), source: evidence)
        do {
            _ = try store.commit(partial, path: path)
            throw EditCopyError.corrupt
        } catch EditCopyError.incomplete { }
        guard try store.records().isEmpty else { throw EditCopyError.corrupt }

        let complete = EditCopyDownload(file: source, size: Int64(original.count), source: evidence)
        let first = try store.commit(complete, path: path)
        let second = try store.commit(complete, path: path)
        let firstPath = try store.workingURL(first)
        let firstInode = try store.regularInfo(firstPath).st_ino
        let edited = Data("local editor save".utf8)
        try edited.write(to: firstPath, options: .atomic)
        guard try store.regularInfo(firstPath).st_ino != firstInode else { throw EditCopyError.corrupt }

        let restarted = Self(root: root)
        let recovered = try restarted.records()
        let opened = store.directory(first.id).appendingPathComponent("opened")
        guard Set(recovered.map(\.id)) == [first.id, second.id],
              try Data(contentsOf: opened) == original,
              try Data(contentsOf: restarted.workingURL(second)) == original,
              restarted.status(first) == "Saved on Mac" else { throw EditCopyError.corrupt }
        let exported = test.appendingPathComponent("export")
        try restarted.export(first, to: exported)
        do {
            try restarted.export(second, to: exported)
            throw EditCopyError.corrupt
        } catch EditCopyError.occupied { }
        guard try Data(contentsOf: exported) == edited else { throw EditCopyError.corrupt }
        print("PASS interrupted staging, replacement save, independent edit recovery, and no-clobber export")
        let textEdit = URL(fileURLWithPath: "/System/Applications/TextEdit.app", isDirectory: true)
        let otherHandler = URL(fileURLWithPath: "/System/Applications/Utilities/Terminal.app", isDirectory: true)
        guard EditCopyEditor.application(for: .plainText, defaultHandler: textEdit) == textEdit,
              EditCopyEditor.application(for: .plainText, defaultHandler: otherHandler) == nil else {
            throw EditCopyError.corrupt
        }
        for suffix in ["command", "webloc", "dmg", "pkg"] {
            guard let type = UTType(filenameExtension: suffix),
                  EditCopyEditor.application(for: type, defaultHandler: textEdit) == nil else {
                throw EditCopyError.corrupt
            }
        }
        print("PASS automatic opening admits supported text in system TextEdit and rejects other handlers and file types")
    }
}
#endif

enum EditCopyQuickAction {
    static func selection(from url: URL) -> URL? {
        let prefix = "mountora-edit-copy://selection#"
        let target = url.absoluteString
        guard target.hasPrefix(prefix),
              target.utf8.count <= prefix.utf8.count + 4 * ((Int(PATH_MAX) + 2) / 3),
              let bytes = Data(base64Encoded: String(target.dropFirst(prefix.count))),
              bytes.count < Int(PATH_MAX), !bytes.contains(0),
              let path = String(data: bytes, encoding: .utf8), path.hasPrefix("/") else { return nil }
        return URL(fileURLWithPath: path, isDirectory: false)
    }

    static func install() throws {
        guard let source = Bundle.main.url(forResource: "EditCopy", withExtension: "workflow"),
              let identifier = Bundle.main.bundleIdentifier else { throw EditCopyError.corrupt }
        let services = URL.libraryDirectory.appendingPathComponent("Services", isDirectory: true)
        try install(source: source, app: Bundle.main.bundleURL, identifier: identifier, in: services)
        NSUpdateDynamicServices()
    }

    private static func install(source: URL, app: URL, identifier: String, in services: URL) throws {
        let files = FileManager.default
        try files.createDirectory(at: services, withIntermediateDirectories: true)
        let destination = services.appendingPathComponent("Edit a Copy.workflow", isDirectory: true)
        let staging = services.appendingPathComponent(".mountora-action-" + UUID().uuidString, isDirectory: true)
        try files.copyItem(at: source, to: staging)
        defer { try? files.removeItem(at: staging) }
        try bindWorkflow(at: staging, to: app)

        var info = stat()
        if lstat(destination.path, &info) == 0 {
            guard info.st_mode & S_IFMT == S_IFDIR, info.st_uid == geteuid(),
                  Bundle(url: destination)?.bundleIdentifier == identifier + ".edit-a-copy" else {
                throw EditCopyError.actionExists
            }
            // Replace Mountora's previous workflow atomically. This also
            // rebinds it when the app runs from a different bundle path.
            guard renamex_np(staging.path, destination.path, UInt32(RENAME_SWAP)) == 0 else {
                throw posixFailure()
            }
            return
        }
        guard errno == ENOENT else { throw posixFailure() }
        guard renamex_np(staging.path, destination.path, UInt32(RENAME_EXCL)) == 0 else {
            if errno == EEXIST { throw EditCopyError.actionExists }
            throw posixFailure()
        }
    }

    private static func bindWorkflow(at workflow: URL, to bundle: URL) throws {
        let document = workflow.appendingPathComponent("Contents/Resources/document.wflow")
        let data = try Data(contentsOf: document)
        guard var plist = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              var entries = plist["actions"] as? [[String: Any]], entries.count == 1,
              var action = entries[0]["action"] as? [String: Any],
              var parameters = action["ActionParameters"] as? [String: Any],
              let fallback = parameters["COMMAND_STRING"] as? String else { throw EditCopyError.corrupt }
        let app = bundle.path.replacingOccurrences(of: "'", with: "'\\''")
        // A bundle identifier can also identify other local Mountora builds.
        // Target the app that installed the action while it is still present.
        parameters["COMMAND_STRING"] = "mountora_app='\(app)'\n" + fallback
        action["ActionParameters"] = parameters
        entries[0]["action"] = action
        plist["actions"] = entries
        let bound = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try bound.write(to: document, options: .atomic)
    }

    #if PERSONAL_AGENT_TEST
    static func verifyOffline() throws {
        guard let template = Bundle.main.url(forResource: "EditCopy", withExtension: "workflow"),
              let identifier = Bundle.main.bundleIdentifier else { throw EditCopyError.corrupt }
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent("mountora-action-" + UUID().uuidString)
        try files.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(at: root) }
        let services = root.appendingPathComponent("Services", isDirectory: true)
        let installed = services.appendingPathComponent("Edit a Copy.workflow", isDirectory: true)
        let document = installed.appendingPathComponent("Contents/Resources/document.wflow")
        let first = root.appendingPathComponent("First Build.app", isDirectory: true)
        let second = root.appendingPathComponent("Second Build.app", isDirectory: true)
        let filename = "/mount/café 50% #1.webloc"
        let encoded = Data(filename.utf8).base64EncodedString()
        let target = URL(string: "mountora-edit-copy://selection#" + encoded)!
        let invalid = URL(string: "mountora-edit-copy://selection#invalid")!
        guard selection(from: target)?.path == filename, selection(from: invalid) == nil else {
            throw EditCopyError.corrupt
        }
        try install(source: template, app: first, identifier: identifier, in: services)
        guard try String(contentsOf: document, encoding: .utf8).contains(first.path) else {
            throw EditCopyError.corrupt
        }
        try install(source: template, app: second, identifier: identifier, in: services)
        let rebound = try Data(contentsOf: document)
        let text = String(decoding: rebound, as: UTF8.self)
        guard text.contains(second.path), !text.contains(first.path) else { throw EditCopyError.corrupt }

        do {
            try install(source: template, app: first, identifier: "org.example.unrelated", in: services)
            throw EditCopyError.corrupt
        } catch EditCopyError.actionExists { }
        guard try Data(contentsOf: document) == rebound else { throw EditCopyError.corrupt }
        print("PASS Quick Action reinstallation refreshed the app path and preserved an unrelated workflow")
    }
    #endif
}

private func posixFailure() -> POSIXError {
    POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
}
#endif
