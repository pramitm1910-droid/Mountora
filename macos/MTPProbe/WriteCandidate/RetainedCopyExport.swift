import CryptoKit
import Darwin
import Foundation

// Local-only reader for the retained receipt format used by earlier builds.
enum RetainedCopyExport {
    enum Failure: Error { case invalid, busy, conflict, corrupt, uncertain }
    enum Version { case original, proposed, quarantined }
    private struct Digest: Decodable {
        let size: UInt64
        let sha256: String
    }
    private struct Receipt: Decodable {
        let id: UUID
        let backup: Digest?
        let stage: Digest?
        let quarantineCopy: Digest?
    }

    private static func withJournalLock<T>(_ directory: URL, _ action: () throws -> T) throws -> T {
        guard directory.isFileURL else { throw Failure.invalid }
        let fd = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY)
        guard fd >= 0 else { throw Failure.invalid }
        defer { close(fd) }
        var fs = statfs()
        guard fstatfs(fd, &fs) == 0, fs.f_flags & UInt32(MNT_LOCAL) != 0 else { throw Failure.invalid }
        var st = stat()
        guard fstat(fd, &st) == 0, st.st_uid == geteuid(), st.st_mode & 0o077 == 0 else {
            throw Failure.invalid
        }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw Failure.busy }
        return try action()
    }

    static func exportLocal(from directory: URL, version: Version,
                            to folder: URL, name: String) throws {
        try withJournalLock(directory) {
            let journal = directory.appendingPathComponent("receipt.json")
            let receiptFD = open(journal.path, O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK)
            guard receiptFD >= 0 else { throw Failure.corrupt }
            let file = FileHandle(fileDescriptor: receiptFD, closeOnDealloc: true)
            defer { try? file.close() }
            var info = stat()
            guard fstat(receiptFD, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
                  info.st_uid == geteuid(), info.st_size > 0, info.st_size <= 1048576,
                  let bytes = try file.read(upToCount: 1048577), bytes.count == info.st_size else {
                throw Failure.corrupt
            }
            let r = try JSONDecoder().decode(Receipt.self, from: bytes)
            guard valid(name), folder.isFileURL else { throw Failure.invalid }
            let source: URL
            let digest: Digest?
            switch version {
            case .original: (source, digest) = (directory.appendingPathComponent("original"), r.backup)
            case .proposed: (source, digest) = (directory.appendingPathComponent("proposed"), r.stage)
            case .quarantined: (source, digest) = (directory.appendingPathComponent("quarantined"), r.quarantineCopy)
            }
            guard let digest else { throw Failure.invalid }
            let dir = open(folder.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY)
            guard dir >= 0 else { throw Failure.invalid }
            defer { close(dir) }
            var fs = statfs()
            guard fstatfs(dir, &fs) == 0, fs.f_flags & UInt32(MNT_LOCAL) != 0 else { throw Failure.invalid }
            let input = open(source.path, O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK)
            guard input >= 0 else { throw Failure.corrupt }
            let reader = FileHandle(fileDescriptor: input, closeOnDealloc: true)
            defer { try? reader.close() }
            var st = stat()
            guard fstat(input, &st) == 0, st.st_mode & S_IFMT == S_IFREG else { throw Failure.corrupt }
            guard st.st_uid == geteuid(), st.st_nlink == 1, st.st_size == digest.size else { throw Failure.corrupt }
            var before = SHA256()
            while let data = try reader.read(upToCount: 1048576), !data.isEmpty { before.update(data: data) }
            guard before.finalize().map({ String(format: "%02x", $0) }).joined() == digest.sha256 else {
                throw Failure.corrupt
            }
            try reader.seek(toOffset: 0)
            let fd = openat(dir, name, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
            guard fd >= 0 else { throw errno == EEXIST ? Failure.conflict : Failure.invalid }
            let output = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            defer { try? output.close() }
            while let data = try reader.read(upToCount: 1048576), !data.isEmpty {
                try output.write(contentsOf: data)
            }
            try output.synchronize()
            try output.seek(toOffset: 0)
            var sha = SHA256()
            var size: UInt64 = 0
            while let data = try output.read(upToCount: 1048576), !data.isEmpty {
                sha.update(data: data)
                size += UInt64(data.count)
            }
            guard size == digest.size, sha.finalize().map({ String(format: "%02x", $0) }).joined() == digest.sha256,
                  fsync(dir) == 0 else { throw Failure.uncertain }
            var named = stat(), written = stat()
            guard fstat(fd, &written) == 0, fstatat(dir, name, &named, AT_SYMLINK_NOFOLLOW) == 0,
                  named.st_dev == written.st_dev, named.st_ino == written.st_ino,
                  named.st_nlink == 1, named.st_size == digest.size else { throw Failure.uncertain }
        }
    }

    private static func valid(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && name.utf16.count < 255 &&
        !name.contains("/") && !name.contains("\\") && !name.contains("\0")
    }
}
