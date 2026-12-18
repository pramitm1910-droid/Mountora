"""Bounded Mac-only journal for one disposable upload trial."""
from contextlib import contextmanager
import fcntl
import json
import os
from pathlib import Path
import stat

LIMIT = 4096
NEEDS_INSPECTION = {'creating', 'streaming', 'verifying', 'interrupted'}


class UploadJournal:
    def __init__(self, directory):
        self.directory = Path(directory)
        self.directory.mkdir(mode=0o700, exist_ok=True)
        info = self.directory.lstat()
        if not stat.S_ISDIR(info.st_mode) or info.st_uid != os.getuid() or info.st_mode & 0o077:
            raise OSError('Upload journal directory must be private')
        self.path = self.directory / 'latest.json'

    @contextmanager
    def locked(self):
        flags = os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW | os.O_NONBLOCK
        with os.fdopen(os.open(self.directory / 'session.lock', flags, 0o600), 'rb+') as lock:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            yield

    def load(self):
        try:
            fd = os.open(self.path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
        except FileNotFoundError:
            return {}
        with os.fdopen(fd, 'rb') as stream:
            info = os.fstat(stream.fileno())
            if not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid() or info.st_mode & 0o077:
                raise OSError('Upload journal is not a private regular file')
            data = stream.read(LIMIT + 1)
        if len(data) > LIMIT:
            raise OSError('Upload journal exceeds its size bound')
        try:
            record = json.loads(data)
            if not isinstance(record, dict):
                raise ValueError('Expected an object')
            return record
        except ValueError as error:
            raise OSError('Upload journal needs inspection') from error

    def save(self, record, phase, **fields):
        updated = dict(record, **fields, phase=phase)
        data = json.dumps(updated, separators=(',', ':')).encode()
        if len(data) > LIMIT:
            raise OSError('Upload journal exceeds its size bound')
        temporary = self.directory / '.receipt-next'
        temporary.unlink(missing_ok=True)
        try:
            flags = os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW
            with os.fdopen(os.open(temporary, flags, 0o600), 'wb') as stream:
                stream.write(data)
                stream.flush()
                os.fsync(stream.fileno())
            os.replace(temporary, self.path)
            fd = os.open(self.directory, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
            try:
                os.fsync(fd)
            finally:
                os.close(fd)
        finally:
            temporary.unlink(missing_ok=True)
        record.update(updated)
