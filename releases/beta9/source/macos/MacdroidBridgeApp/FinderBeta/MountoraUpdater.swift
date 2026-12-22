import CryptoKit
import Darwin
import Foundation
import Security

enum MountoraUpdateError: LocalizedError {
    case unavailable, unverified, incompatible, withdrawn, download, installer

    var errorDescription: String? {
        switch self {
        case .unavailable: return "Mountora could not reach the official release service."
        case .unverified: return "This release could not be authenticated for in-app installation."
        case .incompatible: return "This release does not support this Mac or update channel."
        case .withdrawn: return "The official release or its installer has changed or been withdrawn."
        case .download: return "The download was interrupted or the installer did not match its signed checksum."
        case .installer: return "The verified installer could not be prepared. Your current installation is intact."
        }
    }
}

struct MountoraVersion: Comparable {
    let parts: [Int]
    let build: Int

    init?(_ version: String, build: String) {
        let fields = version.split(separator: ".", omittingEmptySubsequences: false)
        let parts = fields.compactMap { Self.number(String($0)) }
        guard fields.count == 3, parts.count == 3, let build = Self.number(build), build > 0 else { return nil }
        self.parts = parts
        self.build = build
    }

    private static func number(_ value: String) -> Int? {
        guard (1...9).contains(value.utf8.count), value.utf8.allSatisfy({ (48...57).contains($0) }),
              value == "0" || value.first != "0" else { return nil }
        return Int(value)
    }

    static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.parts == rhs.parts ? lhs.build < rhs.build : lhs.parts.lexicographicallyPrecedes(rhs.parts)
    }

    func canUpgrade(_ current: Self) -> Bool {
        self > current && build > current.build
    }
}

struct MountoraRelease: Decodable, Equatable {
    struct Asset: Decodable, Equatable {
        let id: Int64
        let name: String
        let size: Int
        let browser_download_url: String
    }

    let id: Int64
    let tag_name: String
    let draft: Bool
    let prerelease: Bool
    let body: String?
    let assets: [Asset]

    var canonical: Bool {
        !draft && id > 0 && tag_name.utf8.count < 45 && tag_name.wholeMatch(of: #/v[0-9]+\.[0-9]+\.[0-9]+(?:-beta\.[1-9][0-9]*)?/#) != nil
            && prerelease == tag_name.contains("-beta.")
    }

    var releaseOrder: MountoraVersion? {
        guard canonical else { return nil }
        let fields = String(tag_name.dropFirst()).components(separatedBy: "-beta.")
        return MountoraVersion(fields[0], build: prerelease ? fields[1] : "999999999")
    }

    // The first two public distributions predate signed updater metadata.
    // Match their immutable GitHub release IDs as well as their tag names.
    var legacyVersion: MountoraVersion? {
        guard canonical else { return nil }
        switch (tag_name, id) {
        case ("v0.1.0-beta.1", 479268493): return MountoraVersion("0.2.0", build: "3")
        case ("v0.1.0-beta.2", 479656199): return MountoraVersion("0.2.4", build: "7")
        default: return nil
        }
    }

    func asset(_ name: String, limit: Int) throws -> Asset {
        let matches = assets.filter { $0.name == name }
        guard canonical, matches.count == 1, let asset = matches.first, asset.id > 0, (1...limit).contains(asset.size),
              asset.browser_download_url == "\(MountoraUpdater.repository)/releases/download/\(tag_name)/\(name)"
        else { throw MountoraUpdateError.unverified }
        return asset
    }
}

struct MountoraUpdateManifest: Codable, Equatable {
    let schema: Int
    let repository: String
    let releaseID: Int64
    let tag: String
    let channel: String
    let version: String
    let build: String
    let architecture: String
    let minimumMacOSMajor: Int
    let assetID: Int64
    let asset: String
    let size: Int
    let sha256: String

    static func verify(_ bytes: Data, signature: Data, key: Data, release: MountoraRelease,
                       macOSMajor: Int) throws -> Self {
        guard bytes.count <= MountoraUpdater.metadataLimit, signature.count == 64,
              let publicKey = try? Curve25519.Signing.PublicKey(rawRepresentation: key),
              publicKey.isValidSignature(signature, for: bytes),
              let signed = try? JSONDecoder().decode(Self.self, from: bytes)
        else { throw MountoraUpdateError.unverified }
        let asset = try release.asset(MountoraUpdater.installerName, limit: MountoraUpdater.archiveLimit)
        guard signed.schema == 1, signed.repository == MountoraUpdater.slug, signed.releaseID == release.id,
              signed.tag == release.tag_name, signed.channel == (release.prerelease ? "beta" : "stable"),
              signed.assetID == asset.id, signed.asset == asset.name, signed.size == asset.size,
              signed.sha256.wholeMatch(of: #/[0-9a-f]{64}/#) != nil
        else { throw MountoraUpdateError.unverified }
        guard signed.architecture == "arm64", signed.minimumMacOSMajor >= 26,
              signed.minimumMacOSMajor <= macOSMajor,
              MountoraVersion(signed.version, build: signed.build) != nil
        else { throw MountoraUpdateError.incompatible }
        return signed
    }
}

enum MountoraUpdateCheck {
    case current, manual, verified(MountoraUpdateOffer)
}

struct MountoraUpdatePresentation {
    let title: String
    let message: String
    let buttons: [String]

    init(_ result: MountoraUpdateCheck) {
        switch result {
        case .current:
            title = "You’re up to date"
            message = "No newer compatible version is available."
            buttons = ["OK"]
        case .manual:
            title = "Couldn’t verify the release"
            message = "Check the official release page to compare versions and download manually."
            buttons = ["Open Official Releases", "Later"]
        case .verified(let offer):
            title = "Mountora \(offer.manifest.version) (build \(offer.manifest.build))"
            message = Self.releaseNotes(offer.release.body) +
                "\n\nFinish copies, eject and unplug Android before upgrading."
            buttons = ["Update and Relaunch", "Later"]
        }
    }

    static func releaseNotes(_ markdown: String?) -> String {
        guard let markdown, let parsed = try? AttributedString(markdown: String(markdown.prefix(6000))) else {
            return "See the official release page for details."
        }
        var text = ""
        var previousBlock: Int?
        for run in parsed.runs {
            let block = run.presentationIntent?.components.first?.identity
            if !text.isEmpty && block != previousBlock { text += "\n" }
            text += String(parsed[run.range].characters)
            previousBlock = block
        }
        let notes = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if notes.isEmpty { return "See the official release page for details." }
        return notes.count <= 1400 ? notes : String(notes.prefix(1400)) + "…"
    }
}

struct MountoraUpdateOffer {
    let release: MountoraRelease
    let manifest: MountoraUpdateManifest
    let assets: [MountoraRelease.Asset]
}

// Writes network data in bounded chunks to a private file. Redirects never
// introduce a new origin for API calls or a non-GitHub host for assets.
final class MountoraFetch: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let file: FileHandle
    private let limit: Int
    private let isAsset: Bool
    private var length = 0
    private var failure: Error?
    private let completion: (Result<Int, Error>) -> Void

    static func allowed(_ url: URL?, asset: Bool) -> Bool {
        guard let url, url.scheme == "https", url.port == nil || url.port == 443,
              url.user == nil, url.password == nil, let host = url.host?.lowercased() else { return false }
        if !asset { return host == "api.github.com" }
        return ["github.com", "release-assets.githubusercontent.com", "objects.githubusercontent.com"].contains(host)
    }

    init(file: FileHandle, limit: Int, isAsset: Bool, completion: @escaping (Result<Int, Error>) -> Void) {
        self.file = file
        self.limit = limit
        self.isAsset = isAsset
        self.completion = completion
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        // The API path is fixed. Asset redirects are the GitHub CDN handoff.
        completionHandler(isAsset && Self.allowed(request.url, asset: true) ? request : nil)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let response = response as? HTTPURLResponse, response.statusCode == 200,
              Self.allowed(response.url, asset: isAsset), response.expectedContentLength <= Int64(limit) else {
            failure = (response as? HTTPURLResponse)?.statusCode == 404 ? MountoraUpdateError.withdrawn : MountoraUpdateError.unavailable
            completionHandler(.cancel)
            return
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard failure == nil else { return }
        do {
            guard data.count <= limit - length else { throw MountoraUpdateError.download }
            try file.write(contentsOf: data)
            length += data.count
        } catch {
            failure = error
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        defer { session.finishTasksAndInvalidate() }
        do {
            try file.close()
            if let issue = failure ?? error { throw issue }
            completion(.success(length))
        } catch {
            completion(.failure(error))
        }
    }
}

struct MountoraUpdater {
    static let slug = "pramitm1910-droid/Mountora"
    static let repository = "https://github.com/" + slug
    static let releases = URL(string: repository + "/releases")!
    static let installerName = "Mountora-Beta-Installer.zip"
    static let manifestName = "Mountora-update.json"
    static let signatureName = "Mountora-update.sig"
    static let metadataLimit = 16_384
    static let archiveLimit = 128 * 1024 * 1024
    private static let api = "https://api.github.com/repos/" + slug + "/releases"
    let publicKey: Data
    let includeBetas: Bool
    #if MOUNTORA_UPDATER_TEST
    var protocolClasses: [AnyClass] = []
    #endif

    static func privateDirectory() throws -> URL {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("mountora-update.XXXXXXXX").path
        var buffer = Array(path.utf8CString)
        guard mkdtemp(&buffer) != nil else { throw MountoraUpdateError.download }
        return URL(fileURLWithPath: String(cString: buffer), isDirectory: true)
    }

    private func fetch(_ url: URL, to destination: URL, limit: Int, asset: Bool) async throws -> Int {
        guard MountoraFetch.allowed(url, asset: asset) else { throw MountoraUpdateError.unverified }
        let descriptor = open(destination.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw MountoraUpdateError.download }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        let configuration = URLSessionConfiguration.ephemeral
        #if MOUNTORA_UPDATER_TEST
        configuration.protocolClasses = protocolClasses
        #endif
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = asset ? 900 : 60
        return try await withCheckedThrowingContinuation { continuation in
            let delegate = MountoraFetch(file: file, limit: limit, isAsset: asset) { continuation.resume(with: $0) }
            let session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
            var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
            if !asset { request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept") }
            session.dataTask(with: request).resume()
        }
    }

    private func apiData(_ path: String) async throws -> Data {
        let scratch = try Self.privateDirectory()
        defer { try? FileManager.default.removeItem(at: scratch) }
        let destination = scratch.appendingPathComponent("release.json")
        _ = try await fetch(URL(string: Self.api + path)!, to: destination, limit: 2 * 1024 * 1024, asset: false)
        return try Data(contentsOf: destination)
    }

    private func metadata(_ asset: MountoraRelease.Asset, in folder: URL) async throws -> Data {
        let destination = folder.appendingPathComponent(asset.name)
        guard try await fetch(URL(string: asset.browser_download_url)!, to: destination,
                              limit: asset.size, asset: true) == asset.size else { throw MountoraUpdateError.unverified }
        return try Data(contentsOf: destination)
    }

    func check(installed: MountoraVersion) async throws -> MountoraUpdateCheck {
        let list = try JSONDecoder().decode([MountoraRelease].self, from: await apiData("?per_page=20"))
        let eligible = list.compactMap { item -> (MountoraVersion, MountoraRelease)? in
            guard includeBetas || !item.prerelease, let order = item.releaseOrder else { return nil }
            return (order, item)
        }
        guard let release = eligible.max(by: { $0.0 == $1.0 ? ($0.1.prerelease && !$1.1.prerelease) : $0.0 < $1.0 })?.1 else { return .current }
        if let legacy = release.legacyVersion, !legacy.canUpgrade(installed) { return .current }
        guard publicKey.count == 32 else { return .manual }
        do {
            let scratch = try Self.privateDirectory()
            defer { try? FileManager.default.removeItem(at: scratch) }
            let manifestAsset = try release.asset(Self.manifestName, limit: Self.metadataLimit)
            let signatureAsset = try release.asset(Self.signatureName, limit: 64)
            let bytes = try await metadata(manifestAsset, in: scratch)
            let signature = try await metadata(signatureAsset, in: scratch)
            let manifest = try MountoraUpdateManifest.verify(bytes, signature: signature, key: publicKey, release: release,
                      macOSMajor: ProcessInfo.processInfo.operatingSystemVersion.majorVersion)
            return Self.authenticatedResult(installed: installed, manifest: manifest, release: release,
                assets: [manifestAsset, signatureAsset, try release.asset(Self.installerName, limit: Self.archiveLimit)])
        } catch {
            return .manual
        }
    }

    static func authenticatedResult(installed: MountoraVersion, manifest: MountoraUpdateManifest,
                                    release: MountoraRelease, assets: [MountoraRelease.Asset]) -> MountoraUpdateCheck {
        guard let version = MountoraVersion(manifest.version, build: manifest.build) else { return .manual }
        guard version.canUpgrade(installed) else { return .current }
        return .verified(MountoraUpdateOffer(release: release, manifest: manifest, assets: assets))
    }

    // For the packaged UI probe only. These offers use a process-local key
    // and are never passed to the download or installation code.
    static func presentationFixture(installed: MountoraVersion, version: String,
                                    build: String) throws -> MountoraUpdateCheck {
        let tag = "v0.1.0-beta.99"
        let installer = MountoraRelease.Asset(id: 99, name: installerName, size: 1,
            browser_download_url: repository + "/releases/download/" + tag + "/" + installerName)
        let release = MountoraRelease(id: 98, tag_name: tag, draft: false, prerelease: true,
            body: "# Release highlights\n\n- **Verified notes** with a `checksum`.\n- Read [the guide](https://example.org/).",
            assets: [installer])
        let manifest = MountoraUpdateManifest(schema: 1, repository: slug, releaseID: release.id, tag: tag,
            channel: "beta", version: version, build: build, architecture: "arm64", minimumMacOSMajor: 26,
            assetID: installer.id, asset: installer.name, size: 1, sha256: String(repeating: "a", count: 64))
        let key = Curve25519.Signing.PrivateKey()
        let bytes = try JSONEncoder().encode(manifest)
        let verified = try MountoraUpdateManifest.verify(bytes, signature: key.signature(for: bytes),
            key: key.publicKey.rawRepresentation, release: release, macOSMajor: 26)
        return authenticatedResult(installed: installed, manifest: verified, release: release, assets: [])
    }

    func checkStillPublished(_ offer: MountoraUpdateOffer) async throws {
        let current = try JSONDecoder().decode(MountoraRelease.self, from: await apiData("/tags/" + offer.manifest.tag))
        guard current.canonical, current.id == offer.release.id, current.tag_name == offer.manifest.tag,
              current.prerelease == offer.release.prerelease,
              offer.assets.allSatisfy({ original in
                  (try? current.asset(original.name, limit: Self.archiveLimit)) == original
              }) else { throw MountoraUpdateError.withdrawn }
    }

    func download(_ offer: MountoraUpdateOffer, resources: URL) async throws -> URL {
        let folder = try Self.privateDirectory()
        do {
            let zip = folder.appendingPathComponent(Self.installerName)
            let asset = offer.assets[2]
            guard try await fetch(URL(string: asset.browser_download_url)!, to: zip,
                limit: offer.manifest.size, asset: true) == offer.manifest.size,
                try Self.sha256(zip) == offer.manifest.sha256 else { throw MountoraUpdateError.download }
            let runner = resources.appendingPathComponent("PythonRuntime/bin/python3")
            let extractor = resources.appendingPathComponent("extract-update.py")
            try Self.run(runner, ["-I", "-S", "-B", extractor.path, zip.path, folder.path])
            let app = folder.appendingPathComponent("Mountora-Beta-Installer.app")
            let target = app.appendingPathComponent("Contents/Resources/Candidate/payload/MacdroidBridgeBeta.app")
            #if MOUNTORA_BETA4
            let suffix = ".beta4finder"
            #else
            let suffix = ""
            #endif
            guard let installer = Bundle(url: app), installer.bundleIdentifier == "org.macdroidbridge.legal-review-installer" + suffix,
                  installer.object(forInfoDictionaryKey: "MountoraSafeUpdateHandoff") as? Bool == true,
                  let bundle = Bundle(url: target),
                  bundle.bundleIdentifier == "org.macdroidbridge.legal-review" + suffix,
                  bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String == offer.manifest.version,
                  bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String == offer.manifest.build else {
                throw MountoraUpdateError.installer
            }
            try Self.run(URL(fileURLWithPath: "/usr/bin/codesign"), ["--verify", "--strict", "--deep", app.path])
            let quarantine = "0081;\(String(Int(Date().timeIntervalSince1970), radix: 16));Mountora;"
            for path in [app.path, target.path] {
                guard quarantine.withCString({
                    setxattr(path, "com.apple.quarantine", $0, quarantine.utf8.count, 0, XATTR_NOFOLLOW)
                }) == 0 else { throw MountoraUpdateError.installer }
            }
            try FileManager.default.removeItem(at: zip)
            return app
        } catch {
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
    }

    static func codeIdentity(_ app: URL) -> Data? {
        var code: SecStaticCode?
        var info: CFDictionary?
        guard SecStaticCodeCreateWithPath(app as CFURL, [], &code) == errSecSuccess,
              let code, SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSStrictValidate), nil) == errSecSuccess,
              SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess
        else { return nil }
        return (info as? [String: Any])?[kSecCodeInfoUnique as String] as? Data
    }

    static func sha256(_ path: URL) throws -> String {
        let file = try FileHandle(forReadingFrom: path)
        defer { try? file.close() }
        var sha = SHA256()
        while let block = try file.read(upToCount: 1 << 20), !block.isEmpty { sha.update(data: block) }
        return sha.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func run(_ executable: URL, _ arguments: [String]) throws {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.environment = ["PATH": "/usr/bin:/bin", "LANG": "en_US.UTF-8"]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw MountoraUpdateError.installer }
    }
}
