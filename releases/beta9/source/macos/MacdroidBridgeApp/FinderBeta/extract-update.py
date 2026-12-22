"""Extract a verified installer ZIP without links or out-of-tree writes."""
from contextlib import ExitStack
import os
from pathlib import Path
import shutil
import stat
import sys
import unicodedata
import zipfile

APP = "Mountora-Beta-Installer.app"
LIMIT = 256 * 1024 * 1024


def extract(archive, destination):
    with zipfile.ZipFile(archive) as bundle:
        entries = bundle.infolist()
        if len(entries) > 4096 or sum(item.file_size for item in entries) > LIMIT:
            raise ValueError("oversize installer")
        paths = set()
        layout = {}
        for item in entries:
            name = item.orig_filename
            parts = name.removesuffix("/").split("/")
            key = tuple(unicodedata.normalize("NFD", part).casefold() for part in parts)
            mode = item.external_attr >> 16
            expected = stat.S_IFDIR if item.is_dir() else stat.S_IFREG
            if (parts[0] != APP or any(p in ("", ".", "..") for p in parts)
                    or "\\" in name or any(ord(c) < 32 for c in name) or key in paths
                    or item.create_system != 3 or stat.S_IFMT(mode) != expected
                    or (item.is_dir() and item.file_size)):
                raise ValueError("invalid installer entry")
            paths.add(key)
            # Include implicit directories. A file may never alias a parent
            # or change its spelling on a case-insensitive filesystem.
            if len(parts) > 64 or len(name.encode()) > 1024 or (len(parts) == 1 and not item.is_dir()):
                raise ValueError("invalid installer path")
            for length in range(1, len(parts) + 1):
                shape = (parts[length-1], length < len(parts) or item.is_dir())
                if layout.setdefault(key[:length], shape) != shape:
                    raise ValueError("conflicting installer paths")
        if not entries:
            raise ValueError("empty installer")
        flags = os.O_RDONLY | os.O_NOFOLLOW | os.O_DIRECTORY | os.O_CLOEXEC
        with ExitStack() as stack:
            parent = os.open(destination, flags)
            stack.callback(os.close, parent)
            # The caller's private staging directory also contains the ZIP.
            # Claim a new app root and never merge with an existing tree.
            created = {}
            for item in entries:
                parts = item.orig_filename.removesuffix("/").split("/")
                current = os.dup(parent)
                try:
                    for index, part in enumerate(parts if item.is_dir() else parts[:-1]):
                        key = tuple(parts[:index+1])
                        if key not in created:
                            try:
                                os.mkdir(part, mode=0o700, dir_fd=current)
                            except FileExistsError as error:
                                raise ValueError("installer directory already exists") from error
                            created[key] = os.stat(part, dir_fd=current, follow_symlinks=False)
                        child = os.open(part, flags, dir_fd=current)
                        os.close(current)
                        current = child
                        if not os.path.samestat(created[key], os.fstat(current)):
                            raise ValueError("installer directory changed")
                    if item.is_dir():
                        continue
                    write = os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW | os.O_CLOEXEC
                    with bundle.open(item) as source, os.fdopen(
                            os.open(parts[-1], write, 0o600, dir_fd=current), "wb") as output:
                        shutil.copyfileobj(source, output, length=65536)
                        output.flush()
                        if os.fstat(output.fileno()).st_size != item.file_size:
                            raise ValueError("truncated installer entry")
                        os.fchmod(output.fileno(), stat.S_IMODE(item.external_attr >> 16) & 0o755)
                finally:
                    os.close(current)


if __name__ == "__main__":
    os.umask(0o077)
    extract(Path(sys.argv[1]), Path(sys.argv[2]))
