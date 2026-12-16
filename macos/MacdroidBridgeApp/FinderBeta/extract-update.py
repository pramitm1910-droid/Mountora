"""Extract a verified installer ZIP without links or out-of-tree writes."""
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
        for item in entries:
            target = destination / item.filename
            if item.is_dir():
                target.mkdir(mode=0o700, parents=True, exist_ok=True)
                continue
            target.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
            with bundle.open(item) as source, target.open("xb") as output:
                shutil.copyfileobj(source, output, length=65536)
            if target.stat().st_size != item.file_size:
                raise ValueError("truncated installer entry")
            target.chmod(stat.S_IMODE(item.external_attr >> 16) & 0o755)


if __name__ == "__main__":
    os.umask(0o077)
    extract(Path(sys.argv[1]), Path(sys.argv[2]))
