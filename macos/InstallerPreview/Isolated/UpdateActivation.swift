import AppKit

extension IsolatedInstallation {
    // Called by the menu while its exclusive Finder lease is still held.
    @MainActor
    func activateUpdate(_ installer: URL, running: URL, safe: () -> Bool) async throws {
        let entry = try MountoraLauncher.verifiedEntry(self)
        guard MountoraLauncher.matches(running, expected: try verifiedActiveApplication()),
              let bundle = Bundle(url: installer),
              let pin = bundle.object(forInfoDictionaryKey: "CandidateManifestSHA256") as? String,
              let resources = bundle.resourceURL else { throw InstallerError.verificationFailed }
        let package = resources.appendingPathComponent("Candidate")
        let target = package.appendingPathComponent("payload/MacdroidBridgeBeta.app")
        guard MountoraUpdater.codeIdentity(installer) != nil,
              let expected = MountoraUpdater.codeIdentity(target),
              getxattr(target.path, "com.apple.quarantine", nil, 0, 0, XATTR_NOFOLLOW) > 0,
              let current = Bundle(url: running), let next = Bundle(url: target),
              current.bundleIdentifier == next.bundleIdentifier,
              let backend = current.object(forInfoDictionaryKey: "USBBackendKind") as? String,
              next.object(forInfoDictionaryKey: "USBBackendKind") as? String == backend,
              let key = next.url(forResource: "MountoraUpdatePublicKey", withExtension: nil),
              try Data(contentsOf: key).count == 32 else { throw InstallerError.verificationFailed }
        guard safe() else { throw InstallerError.finderSessionActive }
        let previous = try state()
        guard previous.active != pin else { throw InstallerError.invalidManifest }
        do {
            try install(from: package, expectedManifest: pin, beforeActivation: {
                guard safe() else { throw InstallerError.finderSessionActive }
            })
            guard MountoraUpdater.codeIdentity(try verifiedActiveApplication()) == expected,
                  safe() else { throw InstallerError.verificationFailed }
            try await MountoraLauncher.open(entry, arguments: ["--after-exit", String(getpid())])
        } catch {
            try restoreAfterFailure(previous, replacing: pin)
            throw error
        }
    }
}
