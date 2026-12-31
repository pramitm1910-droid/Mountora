/* Android exclusive-create helper and standalone publication trials. */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <stdint.h>
#include <inttypes.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/statvfs.h>
#include <unistd.h>
#ifdef __linux__
#include <linux/fs.h>
#include <sys/syscall.h>
#endif

static volatile sig_atomic_t cancelled;

static void stop_transfer(int signum) {
    (void)signum;
    cancelled = 1;
}

static int transfer(int fd, void *bytes, size_t length, int writing) {
    unsigned char *position = bytes;
    while (length) {
        if (cancelled) { errno = ECANCELED; return -1; }
        ssize_t count = writing ? write(fd, position, length) : read(fd, position, length);
        if (count < 0 && errno == EINTR) continue;
        if (count <= 0) {
            if (count == 0) errno = EIO;
            return -1;
        }
        position += count;
        length -= (size_t)count;
    }
    return 0;
}

static int safe_component(const char *name) {
    return *name && strcmp(name, ".") && strcmp(name, "..") && !strchr(name, '/');
}

/* Walk a real absolute path. Use retained descriptors for staging and commit. */
static int open_parent(const char *path) {
    if (*path != '/') { errno = EINVAL; return -1; }
    int dir = open("/", O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    if (dir < 0) return -1;
    char *components = strdup(path + 1);
    if (!components) {
        close(dir);
        return -1;
    }
    char *rest = NULL;
    for (const char *entry = strtok_r(components, "/", &rest); entry;
         entry = strtok_r(NULL, "/", &rest)) {
        int next = -1;
        if (safe_component(entry)) {
            int flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC;
#ifdef O_PATH
            // Intermediate directories need search permission only.
            if (rest && *rest) flags |= O_PATH;
#endif
            next = openat(dir, entry, flags);
        } else {
            errno = EINVAL;
        }
        int saved = errno;
        close(dir);
        dir = next;
        errno = saved;
        if (dir < 0) break;
    }
    free(components);
    return dir;
}

static int stage_name(char name[48]) {
    unsigned char random_bytes[16];
    int random = open("/dev/urandom", O_RDONLY | O_CLOEXEC);
    if (random < 0) return -1;
    int result = transfer(random, random_bytes, sizeof random_bytes, 0);
    int saved = errno;
    close(random);
    errno = saved;
    if (result < 0) return -1;
    strcpy(name, ".mountora-");
    for (size_t index = 0; index < sizeof random_bytes; index++) {
        snprintf(name + 10 + index * 2, 3, "%02x", (unsigned int)random_bytes[index]);
    }
    return 0;
}

static int publish(int from, const char *source, int to, const char *name) {
#if defined(__APPLE__)
    return renameatx_np(from, source, to, name, RENAME_EXCL);
#elif defined(__linux__) && defined(SYS_renameat2)
    return (int)syscall(SYS_renameat2, from, source, to, name, RENAME_NOREPLACE);
#else
    errno = ENOTSUP;
    return -1;
#endif
}

static int private_stage(int parent, int stage) {
    struct stat destination, folder;
    if (fstat(parent, &destination) < 0 || fstat(stage, &folder) < 0) return -1;
    if (folder.st_dev != destination.st_dev) {
        errno = EXDEV;
        return -1;
    }
    if (folder.st_uid != geteuid() || (folder.st_mode & 0777) != 0700) {
        fprintf(stderr, "Storage returned owner %u and mode %04o for a private directory "
                "(required owner %u and permissions 0700). Upload blocked.\n",
                (unsigned)folder.st_uid, (unsigned)(folder.st_mode & 07777), (unsigned)geteuid());
        errno = EACCES;
        return -1;
    }
    return 0;
}

static int same_access(const struct stat *a, const struct stat *b) {
    return a->st_dev == b->st_dev && a->st_ino == b->st_ino &&
           a->st_uid == b->st_uid && a->st_mode == b->st_mode &&
           a->st_nlink == b->st_nlink;
}

/* A successful readback only covers the version we actually read. */
static int same_version(const struct stat *a, const struct stat *b) {
#ifdef __APPLE__
    struct timespec before = a->st_ctimespec, after = b->st_ctimespec;
#else
    struct timespec before = a->st_ctim, after = b->st_ctim;
#endif
    return same_access(a, b) && a->st_size == b->st_size &&
           before.tv_sec == after.tv_sec && before.tv_nsec == after.tv_nsec;
}

/* Disposable qualification only. The anonymous inode is never addressable
 * by a staging name. Link the open descriptor directly, with no replacement
 * operation or copy fallback. Unsupported mounts fail closed. */
static int anonymous_file(int parent) {
#if defined(__linux__) && defined(O_TMPFILE)
    return openat(parent, ".", O_TMPFILE | O_RDWR | O_CLOEXEC, 0600);
#else
    (void)parent;
    errno = ENOTSUP;
    return -1;
#endif
}

static int link_descriptor(int file, int parent, const char *name) {
#if defined(__linux__)
    char path[64];
    snprintf(path, sizeof path, "/proc/self/fd/%d", file);
    return linkat(AT_FDCWD, path, parent, name, AT_SYMLINK_FOLLOW);
#else
    (void)file; (void)parent; (void)name;
    errno = ENOTSUP;
    return -1;
#endif
}

/* Exercise both outcomes on this filesystem before accepting the source. */
static int probe_publication(int stage) {
    int first = openat(stage, "probe-source", O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC, 0600);
    if (first < 0) return -1;
    close(first);
    int result = -1;
    int second = openat(stage, "probe-existing", O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC, 0600);
    if (second >= 0) {
        close(second);
        if (publish(stage, "probe-source", stage, "probe-existing") == 0) {
            errno = ENOTSUP;
        } else if (errno == EEXIST) {
            result = publish(stage, "probe-source", stage, "probe-new");
        }
    }
    int saved = errno;
    unlinkat(stage, result == 0 ? "probe-new" : "probe-source", 0);
    if (second >= 0) unlinkat(stage, "probe-existing", 0);
    errno = saved;
    return result;
}

/* Direct exclusive creation makes the final name visible as soon as it
 * exists. Never reopen it for writing or remove it on any outcome. */
static int exclusive_create(const char *directory, const char *name,
                            const char *expected_parent, const char *declared_size) {
    char *end;
    errno = 0;
    uintmax_t size = strtoumax(declared_size, &end, 10);
    size_t name_length = strlen(name);
    if (errno || !*declared_size || *end || size == 0 || size > 8 * 1024 * 1024) return 2;
#ifdef MOUNTORA_ADB_CREATE_ONLY
    if (!safe_component(name) || name[0] == '.' || name_length > 255 ||
        strpbrk(name, "\\:*?\"<>|")) return 2;
    for (size_t index = 0; index < name_length; index++) {
        unsigned char byte = (unsigned char)name[index];
        if (byte < 32 || byte == 127) return 2;
    }
#else
    if (name_length < 36 || name_length > 52 || strncmp(name, "Mountora-Upload-", 16) ||
        strcmp(name + name_length - 4, ".bin") ||
        strspn(name + 16, "0123456789abcdef") != name_length - 20) return 2;
#endif
#if defined(__ANDROID__)
    if (strcmp(directory, "/storage/emulated/0/Download")) return 2;
#endif
    int parent = -1, file = -1, status = 1;
    const char *phase = "parent";
    struct stat folder, original, uploaded, final;
    struct statvfs space;
    char identity[96];
    unsigned char buffer[65536];

    parent = open_parent(directory);
    if (parent < 0 || fstat(parent, &folder) < 0) goto done;
    snprintf(identity, sizeof identity, "%ju:%ju",
             (uintmax_t)folder.st_dev, (uintmax_t)folder.st_ino);
    if (strcmp(identity, expected_parent)) { errno = ESTALE; goto done; }

    phase = "space";
    if (fstatvfs(parent, &space) < 0) goto done;
    if (!space.f_frsize || (size - 1) / space.f_frsize >= space.f_bavail) {
        errno = ENOSPC;
        goto done;
    }

    phase = "create";
    if (cancelled) { errno = ECANCELED; goto done; }
    file = openat(parent, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0600);
    if (file < 0) goto done;

    phase = "created";
    if (fstat(file, &original) < 0) goto done;
    if (!S_ISREG(original.st_mode) || original.st_dev != folder.st_dev ||
        original.st_nlink != 1 || original.st_size != 0) { errno = ESTALE; goto done; }
    if (printf("CREATED %ju:%ju\n", (uintmax_t)original.st_dev,
               (uintmax_t)original.st_ino) < 0 || fflush(stdout) == EOF) goto done;

    phase = "stream";
    for (uintmax_t remaining = size; remaining;) {
        size_t count = remaining < sizeof buffer ? (size_t)remaining : sizeof buffer;
        if (transfer(STDIN_FILENO, buffer, count, 0) < 0 ||
            transfer(file, buffer, count, 1) < 0) goto done;
        remaining -= count;
    }

    phase = "verify";
    if (cancelled) { errno = ECANCELED; goto done; }
    if (fsync(file) < 0 || fsync(parent) < 0 || fstat(file, &uploaded) < 0 ||
        fstatat(parent, name, &final, AT_SYMLINK_NOFOLLOW) < 0) goto done;
    if (!same_access(&original, &uploaded) || !same_version(&uploaded, &final) ||
        !S_ISREG(final.st_mode) || final.st_nlink != 1 ||
        (uintmax_t)final.st_size != size) { errno = ESTALE; goto done; }
    if (close(file) < 0) { file = -1; goto done; }
    file = -1;
    status = 0;

done:
    if (status) fprintf(stderr, "EXCLUSIVE %s %d\n", phase, errno);
    if (file >= 0) close(file);
    if (parent >= 0) close(parent);
    return status;
}

int main(int argc, char **argv) {
    if (argc == 6 && !strcmp(argv[1], "--exclusive-create")) {
        signal(SIGPIPE, SIG_IGN);
        struct sigaction stop = {0};
        stop.sa_handler = stop_transfer;
        sigemptyset(&stop.sa_mask);
        if (sigaction(SIGHUP, &stop, NULL) || sigaction(SIGTERM, &stop, NULL) ||
            sigaction(SIGINT, &stop, NULL)) return 1;
        return exclusive_create(argv[2], argv[3], argv[4], argv[5]);
    }
#ifdef MOUNTORA_ADB_CREATE_ONLY
    return 2;
#endif
    int anonymous = argc == 4 && strcmp(argv[1], "--anonymous-trial") == 0;
    if (anonymous) { --argc; ++argv; }
    if (argc != 3 || !safe_component(argv[2])) {
        fprintf(stderr, "Usage: staged-upload [--anonymous-trial] ABSOLUTE_PARENT NEW_FILENAME\n");
        return 2;
    }
    signal(SIGPIPE, SIG_IGN);
    // adbd can hang up a raw shell when the host disconnects. Let the
    // normal descriptor-checked cleanup run on interruptible I/O.
    struct sigaction stop = {0};
    stop.sa_handler = stop_transfer;
    sigemptyset(&stop.sa_mask);
    if (sigaction(SIGHUP, &stop, NULL) || sigaction(SIGTERM, &stop, NULL) ||
        sigaction(SIGINT, &stop, NULL)) return 1;
    int parent = -1, stage = -1, file = -1, created = 0, published = 0;
    int status = 1, retain = 0;
    char temporary[48];
    unsigned char header[8], buffer[65536], approve;
    const char *failure = "open destination directory";
    parent = open_parent(argv[1]);
    if (parent < 0) goto done;
    struct stat existing;
    failure = "check destination";
    if (fstatat(parent, argv[2], &existing, AT_SYMLINK_NOFOLLOW) == 0) {
        errno = EEXIST;
        goto done;
    }
    if (errno != ENOENT) goto done;

    if (anonymous) {
        failure = "open protected unnamed inode on destination filesystem";
        file = anonymous_file(parent);
    } else {
        failure = "create staging directory";
        if (stage_name(temporary) < 0 || mkdirat(parent, temporary, 0700) < 0) goto done;
        created = 1;
        failure = "open staging directory";
        stage = openat(parent, temporary, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
        if (stage < 0) goto done;
        failure = "verify private same-filesystem staging";
        if (private_stage(parent, stage) < 0) goto done;
        failure = "qualify atomic publication on destination filesystem";
        if (probe_publication(stage) < 0) goto done;
        failure = "create private staging file";
        file = openat(stage, "object", O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0600);
    }
    if (file < 0) goto done;
    failure = "sync destination directory";
    if (fsync(parent) < 0) goto done;
    failure = "verify protected staging file";
    struct stat info, parent_info;
    if (fstat(file, &info) < 0 || fstat(parent, &parent_info) < 0) goto done;
    if (!S_ISREG(info.st_mode) || info.st_nlink != (anonymous ? 0 : 1) ||
        info.st_dev != parent_info.st_dev ||
        info.st_uid != geteuid() || (info.st_mode & 0777) != 0600) {
        errno = EACCES;
        goto done;
    }

    failure = "receive staged file";
    unsigned char ready = 1;
    if (transfer(STDOUT_FILENO, &ready, 1, 1) < 0) goto done;
    if (transfer(STDIN_FILENO, header, sizeof header, 0) < 0) goto done;
    uint64_t size = 0;
    for (size_t index = 0; index < sizeof header; index++) size = (size << 8) | header[index];
    struct statvfs space;
    failure = "check available storage";
    if (fstatvfs(file, &space) < 0) goto done;
    if (space.f_frsize == 0 || size / space.f_frsize + (size % space.f_frsize != 0) > space.f_bavail) {
        errno = ENOSPC;
        goto done;
    }
    failure = "protected stage changed before receipt";
    retain = 1;
    struct stat before;
    if ((!anonymous && private_stage(parent, stage) < 0) || fstat(file, &before) < 0) goto done;
    if (!same_version(&info, &before)) { errno = ESTALE; goto done; }
    retain = 0;
    failure = "receive staged file";
    for (uint64_t remaining = size; remaining;) {
        size_t count = remaining < sizeof buffer ? (size_t)remaining : sizeof buffer;
        if (transfer(STDIN_FILENO, buffer, count, 0) < 0 ||
            transfer(file, buffer, count, 1) < 0) goto done;
        remaining -= count;
    }

    failure = "read back staged file";
    struct stat snapshot;
    if (fsync(file) < 0 || fstat(file, &snapshot) < 0 || lseek(file, 0, SEEK_SET) < 0) goto done;
    failure = "protected stage changed before readback";
    retain = 1;
    if (!anonymous && private_stage(parent, stage) < 0) goto done;
    if (!same_access(&info, &snapshot) || (uint64_t)snapshot.st_size != size) {
        errno = ESTALE;
        goto done;
    }
    retain = 0;
    failure = "read back staged file";
    for (uint64_t remaining = size; remaining;) {
        size_t count = remaining < sizeof buffer ? (size_t)remaining : sizeof buffer;
        if (transfer(file, buffer, count, 0) < 0 ||
            transfer(STDOUT_FILENO, buffer, count, 1) < 0) goto done;
        remaining -= count;
    }

    failure = "receive SHA-256 approval";
    if (transfer(STDIN_FILENO, &approve, 1, 0) < 0) goto done;
    if (cancelled || approve != 1) { errno = ECANCELED; goto done; }

    failure = "recheck private same-filesystem staging";
    retain = 1;
    if (!anonymous && private_stage(parent, stage) < 0) goto done;
    failure = "staged file changed during verification";
    struct stat original, staged;
    if (fstat(file, &original) < 0 || (!anonymous &&
        fstatat(stage, "object", &staged, AT_SYMLINK_NOFOLLOW) < 0)) goto done;
    if (!same_version(&snapshot, &original) ||
        (!anonymous && !same_version(&snapshot, &staged)) ||
        (uint64_t)original.st_size != size) {
        errno = ESTALE;
        goto done;
    }
    retain = 0;
    failure = "atomic no-replace publication";
    if (cancelled) { errno = ECANCELED; goto done; }
    if (anonymous) {
        if (link_descriptor(file, parent, argv[2]) < 0) goto done;
    } else if (publish(stage, "object", parent, argv[2]) < 0) goto done;
    published = 1;
    failure = "published, but directory sync is uncertain";
    if (fsync(parent) < 0) goto done;
    failure = "publication identity uncertain, inspect destination";
    if (fstatat(parent, argv[2], &staged, AT_SYMLINK_NOFOLLOW) < 0) goto done;
    if (staged.st_dev != original.st_dev || staged.st_ino != original.st_ino ||
        staged.st_nlink != 1 || staged.st_size != original.st_size) {
        errno = ESTALE;
        goto done;
    }
    status = 0;

done:
    if (status != 0) fprintf(stderr, "%s: %s\n", failure, strerror(errno));
    if (stage >= 0) {
        if (retain) fprintf(stderr, "Inspect retained stage %s before retrying.\n", temporary);
        if (file >= 0 && !retain && !published && fstat(file, &original) == 0 &&
            fstatat(stage, "object", &staged, AT_SYMLINK_NOFOLLOW) == 0 &&
            original.st_dev == staged.st_dev && original.st_ino == staged.st_ino) {
            unlinkat(stage, "object", 0);
        }
        if (created && fstat(stage, &original) == 0 &&
            fstatat(parent, temporary, &staged, AT_SYMLINK_NOFOLLOW) == 0 &&
            original.st_dev == staged.st_dev && original.st_ino == staged.st_ino) {
            unlinkat(parent, temporary, AT_REMOVEDIR);
        }
        close(stage);
    }
    if (file >= 0) close(file);
    if (parent >= 0) close(parent);
    return status;
}
