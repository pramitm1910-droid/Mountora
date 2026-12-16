"""Pack beta files with stable names, ordering, modes and timestamps."""

import gzip
from pathlib import Path
import shutil
import stat
import sys
import tarfile
import zipfile


def contents(directory, prefix=Path()):
    for item in sorted(directory.iterdir(), key=lambda path: path.name):
        mode = item.lstat().st_mode
        relative = prefix / item.name
        if item.name.startswith("._") or not (stat.S_ISDIR(mode) or stat.S_ISREG(mode)):
            raise ValueError(f"Unexpected package entry {relative}")
        executable = bool(mode & stat.S_IXUSR)
        if stat.S_ISDIR(mode):
            yield item, relative.as_posix() + "/", stat.S_IFDIR | 0o755
            yield from contents(item, relative)
        else:
            yield item, relative.as_posix(), stat.S_IFREG | (0o755 if executable else 0o644)


def write_tar(source, output):
    with output.open("xb") as destination:
        with gzip.GzipFile(filename="", fileobj=destination, mode="wb", mtime=0) as compressed:
            with tarfile.open(fileobj=compressed, mode="w", format=tarfile.USTAR_FORMAT) as archive:
                for item, name, mode in contents(source):
                    info = tarfile.TarInfo(name)
                    info.mode = stat.S_IMODE(mode)
                    if stat.S_ISDIR(mode):
                        info.type = tarfile.DIRTYPE
                        archive.addfile(info)
                    else:
                        info.size = item.stat().st_size
                        with item.open("rb") as payload:
                            archive.addfile(info, payload)


def write_zip(source, output):
    # The ZIP keeps the enclosing .app, just as Finder's Archive Utility does.
    with zipfile.ZipFile(output, "x", compression=zipfile.ZIP_DEFLATED) as archive:
        entries = [(source, source.name + "/", stat.S_IFDIR | 0o755)]
        entries.extend(contents(source, Path(source.name)))
        for item, name, mode in entries:
            info = zipfile.ZipInfo(name)
            info.create_system = 3
            info.external_attr = mode << 16
            if stat.S_ISDIR(mode):
                info.external_attr |= 0x10
                archive.writestr(info, b"")
            else:
                info.compress_type = zipfile.ZIP_DEFLATED
                with item.open("rb") as payload, archive.open(info, "w") as member:
                    shutil.copyfileobj(payload, member)


if __name__ == "__main__":
    if len(sys.argv) != 4 or sys.argv[1] not in ("tar", "zip"):
        sys.exit("Usage: archive-beta.py {tar|zip} SOURCE_DIRECTORY NEW_ARCHIVE")
    mode, source, output = sys.argv[1:]
    directory, destination = Path(source).absolute(), Path(output).absolute()
    if directory.is_symlink() or not directory.is_dir() or directory in destination.parents:
        sys.exit("Use a real source directory and an output path outside it")
    {"tar": write_tar, "zip": write_zip}[mode](directory, destination)
