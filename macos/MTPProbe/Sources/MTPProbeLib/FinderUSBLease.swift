#if os(macOS)
import Darwin
import Foundation

enum FinderUSBLease {
    static func path() -> String? {
        let key = Int32(_CS_DARWIN_USER_TEMP_DIR)
        let count = confstr(key, nil, 0)
        guard (2...4096).contains(count) else { return nil }
        var bytes = [CChar](repeating: 0, count: count)
        guard confstr(key, &bytes, count) == count,
              let directory = String(validatingCString: bytes), directory.hasPrefix("/") else { return nil }
        return URL(fileURLWithPath: directory, isDirectory: true).resolvingSymlinksInPath()
            .appendingPathComponent("macdroid-finder-beta-session.lock").path
    }

    static func acquire(at path: String) -> Int32? {
        let fd = open(path, O_RDONLY | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return nil }
        guard claim(fd, at: path) else {
            close(fd)
            return nil
        }
        return fd
    }

    static func retain(_ inherited: Int32? = nil) throws -> FileHandle {
        guard let path = path() else { throw POSIXError(.EINVAL) }
        if let inherited {
            let fd = fcntl(inherited, F_DUPFD_CLOEXEC, 3)
            guard fd >= 0 else { throw POSIXError(.EBADF) }
            guard claim(fd, at: path) else {
                close(fd)
                throw POSIXError(.EBUSY)
            }
            return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        }
        guard let fd = acquire(at: path) else { throw POSIXError(.EBUSY) }
        return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    static func claim(_ fd: Int32, at path: String) -> Bool {
        var opened = stat(), named = stat()
        return fstat(fd, &opened) == 0 && lstat(path, &named) == 0 &&
            opened.st_dev == named.st_dev && opened.st_ino == named.st_ino &&
            named.st_uid == geteuid() && named.st_nlink == 1 &&
            named.st_mode & S_IFMT == S_IFREG && named.st_mode & 0o777 == 0o600 &&
            flock(fd, LOCK_EX | LOCK_NB) == 0
    }
}

// A worker can die while Android still treats every OUT packet as file data.
// A new process must not send even OpenSession on that attachment. The
// canonical lease is unchanged and remains held around this separate marker.
final class USBMutationFence {
    enum Failure: Error { case reconnect, unavailable }
    private let path: String
    private var descriptor: Int32 = -1

    init(leasePath: String, registryID: UInt64) throws {
        guard registryID != 0 else { throw Failure.unavailable }
        // A re-enumerated device receives a different registry entry ID.
        // No file names, device serials or payload bytes are stored.
        path = leasePath + ".pending-" + String(registryID)
        var info = stat()
        if lstat(path, &info) == 0 { throw Failure.reconnect }
        guard errno == ENOENT else { throw Failure.unavailable }
    }

    func begin() throws {
        if descriptor >= 0 { return }
        descriptor = open(path, O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC | O_WRONLY, 0o600)
        guard descriptor >= 0 else { throw Failure.unavailable }
    }

    func settled() throws {
        guard descriptor >= 0 else { return }
        var opened = stat(), named = stat()
        guard fstat(descriptor, &opened) == 0, lstat(path, &named) == 0,
              opened.st_ino == named.st_ino, opened.st_dev == named.st_dev,
              named.st_uid == geteuid(), named.st_nlink == 1, named.st_size == 0,
              named.st_mode & S_IFMT == S_IFREG, unlink(path) == 0 else { throw Failure.unavailable }
        close(descriptor)
        descriptor = -1
    }

    deinit {
        // Never clear an unresolved marker on EOF, a crash, or agent teardown.
        if descriptor >= 0 { close(descriptor) }
    }
}
#endif
