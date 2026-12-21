"""Bounded Mac-only journal for one disposable upload trial."""
from contextlib import contextmanager
import fcntl
import hashlib
import json
import re
import shutil
from tempfile import NamedTemporaryFile
import os
from pathlib import Path
import stat

LIMIT = 4096
PAYLOAD_LIMIT = 8 * 1024 * 1024
# A full archive blocks new trials before dispatch. Never evict older versions.
MAX_STAGES = 32
TERMINAL = {'complete', 'refused', 'aborted'}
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

    def retain(self, record, source):
        """Called under the session lock before the first possible dispatch."""
        path = self._payload(record)
        with os.scandir(self.directory) as entries:
            count = 0
            for entry in entries:
                if re.fullmatch(r'upload-[a-f0-9]{32}\.bin', entry.name):
                    count += 1
                    if count >= MAX_STAGES:
                        raise OSError('Recovery archive full. Review retained uploads on the Mac.')
        flags = os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW | os.O_RDWR
        with os.fdopen(os.open(path, flags, 0o600), 'w+b') as stage:
            # Even a failed stage may have acquired another writer. Leave it
            # for manual review instead of checking and then unlinking a name.
            shutil.copyfileobj(source, stage)
            stage.flush()
            os.fsync(stage.fileno())
            stage.seek(0)
            self._verified(record, stage)
            record['stage_inode'] = os.fstat(stage.fileno()).st_ino
            source.seek(0)
        # The following receipt save also syncs the containing directory.

    def _payload(self, record):
        key = record.get('id')
        if not isinstance(key, str) or not re.fullmatch('[a-f0-9]{32}', key):
            raise OSError('Invalid upload ID')
        return self.directory / ('upload-' + key + '.bin')

    @staticmethod
    def _verified(record, stream):
        info = os.fstat(stream.fileno())
        size = record.get('size')
        if (not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid() or info.st_mode & 0o077
                or type(size) is not int or not 0 < size <= PAYLOAD_LIMIT or info.st_size != size):
            raise OSError('Invalid retained upload')
        data = stream.read(size + 1)
        if len(data) != size or hashlib.sha256(data).hexdigest() != record.get('sha256'):
            raise OSError('Retained upload digest differs')
        return data

    def _read_retained(self, record):
        flags = os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK
        with os.fdopen(os.open(self._payload(record), flags), 'rb') as stage:
            if os.fstat(stage.fileno()).st_ino != record.get('stage_inode'):
                raise OSError('Retained upload identity changed')
            return self._verified(record, stage)

    def export(self, destination):
        """Export an independent verified copy. Never acknowledge or retry a write."""
        destination = Path(destination)
        with self.locked():
            record = self.load()
            if record.get('phase') not in NEEDS_INSPECTION or not record.get('retained'):
                raise OSError('No pending recovery copy')
            data = self._read_retained(record)
            with NamedTemporaryFile(dir=destination.parent) as copy:
                copy.write(data)
                copy.flush()
                os.fsync(copy.fileno())
                copy.seek(0)
                self._verified(record, copy)
                os.link(copy.name, destination)
            return record['sha256']

    def save(self, record, phase, **fields):
        updated = dict(record, **fields, phase=phase)
        terminal = updated.get('retained') and phase in TERMINAL
        if terminal:
            # A changed recovery copy needs inspection even if Android verified.
            self._read_retained(updated)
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
        if terminal:
            # A same-inode writer may change bytes during the receipt commit.
            # Detect that window and keep the payload even after a clean check.
            # A later write cannot be excluded by any pathname or digest check.
            try:
                self._read_retained(updated)
            except OSError:
                self.save(record, 'interrupted', last_phase=phase, stage_conflict=True)
                raise
        record.update(updated)


if __name__ == '__main__':
    import argparse
    parser = argparse.ArgumentParser(description='Export a pending Mac upload to a fresh local filename')
    parser.add_argument('destination', type=Path)
    args = parser.parse_args()
    try:
        print(UploadJournal(Path.home() / '.mountora-exclusive-upload').export(args.destination))
    except OSError as error:
        parser.exit(1, f'Export failed: {error.strerror or error}\n')
