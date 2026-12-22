"""Bounded, attachment-local snapshots for small Finder downloads."""
from collections import OrderedDict
from contextlib import contextmanager
from dataclasses import dataclass
from hashlib import file_digest, sha256
import os
import shutil
from tempfile import TemporaryFile, gettempdir
from threading import Condition

from webdav import CHUNK, Failure

DOWNLOAD_STAGE_LIMIT = 16 * 1024 * 1024
DOWNLOAD_STAGE_DISK_QUOTA = 64 * 1024 * 1024
DOWNLOAD_STAGE_ENTRIES = 32
DOWNLOAD_STAGE_IDENTITIES = 4096


class StageWriter:
    """Capture the fully validated body from the ordinary DAV sender."""
    def __init__(self, file, size):
        self.file = file
        self.size = size
        self.has_header = False
        self.digest = sha256()

    def write(self, data):
        if self.has_header:
            if self.file.tell() + len(data) > self.size:
                raise OSError('stage content exceeded reservation')
            written = self.file.write(data)
            self.digest.update(data[:written])
            return written
        self.has_header = True
        return len(data)

    def flush(self):
        self.file.flush()

    def abort(self):
        # The candidate is private and will be closed by its owner.
        pass


@dataclass
class Snapshot:
    file: object
    size: int
    readers: int = 0
    retired: bool = False


class DownloadStages:
    def __init__(self, *, directory=None, limit=DOWNLOAD_STAGE_LIMIT, quota=DOWNLOAD_STAGE_DISK_QUOTA):
        self.directory = gettempdir() if directory is None else directory
        self.limit = limit
        self.quota = quota
        self.changed = Condition()
        self.entries = OrderedDict()
        self.preparing = set()
        self.fingerprints = {}
        self.reserved = 0
        self.closed = False

    def eligible(self, node):
        return node.content_key != 'local' and node.size is not None and 0 <= node.size <= self.limit

    def _release(self, key):
        entry = self.entries.pop(key)
        assert not entry.readers
        self.reserved -= entry.size
        entry.file.close()

    def discard(self, identity):
        with self.changed:
            entry = self.entries[identity]
            entry.retired = True
            if not entry.readers:
                self._release(identity)
            self.changed.notify_all()

    def _wake(self):
        with self.changed:
            self.changed.notify_all()

    def _has_room(self, size):
        while self.reserved + size > self.quota or len(self.entries) + len(self.preparing) >= DOWNLOAD_STAGE_ENTRIES:
            idle = next((key for key, entry in self.entries.items() if not entry.readers), None)
            if idle is None:
                return False
            self._release(idle)
        return True

    def _acquire(self, node, cancel, produce):
        key, size = node.identity, node.size
        if size > self.quota:
            raise Failure(507, 'download stage disk quota')
        with cancel.wake_on_cancel(lambda: self._wake()), self.changed:
            while True:
                cancel.check()
                if self.closed:
                    raise Failure(410, 'download session ended')
                previous = self.fingerprints.get(key)
                if previous is not None and previous[0] != node:
                    raise Failure(409, 'download source changed; reconnect for a new snapshot')
                entry = self.entries.get(key)
                if entry is not None and not entry.retired:
                    entry.readers += 1
                    self.entries.move_to_end(key)
                    return entry
                if entry is None and key not in self.preparing:
                    if previous is None and len(self.fingerprints) + len(self.preparing) >= DOWNLOAD_STAGE_IDENTITIES:
                        raise Failure(507, 'download snapshot identity limit reached')
                    if self._has_room(size):
                        self.preparing.add(key)
                        self.reserved += size
                        break
                self.changed.wait()

        file = None
        publish = False
        try:
            file, observed = self._prepare(node, previous, cancel, produce)
            with self.changed:
                cancel.check()
                if self.closed:
                    raise Failure(410, 'download session ended')
                entry = Snapshot(file, size, readers=1)
                self.entries[key] = entry
                self.fingerprints[key] = (node, observed)
                publish = True
                return entry
        finally:
            try:
                if file is not None and not publish:
                    file.close()
            finally:
                with self.changed:
                    self.preparing.remove(key)
                    if not publish:
                        self.reserved -= size
                    self.changed.notify_all()

    @contextmanager
    def open(self, node, cancel, produce):
        entry = self._acquire(node, cancel, produce)
        try:
            yield entry.file
        finally:
            with self.changed:
                entry.readers -= 1
                if not entry.readers and (entry.retired or self.closed):
                    self._release(node.identity)
                self.changed.notify_all()

    def _prepare(self, node, previous, cancel, produce):
        size = node.size
        file = None
        keep = False
        try:
            if shutil.disk_usage(self.directory).free < size + self.quota:
                raise Failure(507, 'insufficient download staging space')
            file = TemporaryFile(dir=self.directory)
            writer = StageWriter(file, size)
            delivery = produce(writer)
            cancel.check()
            if not delivery.complete or delivery.sent != size or file.tell() != size:
                status = delivery.failure_http_status or (delivery.status if delivery.status >= 400 else 502)
                raise Failure(status, 'download snapshot incomplete')
            file.flush()
            file.seek(0)
            observed = file_digest(file, 'sha256').hexdigest()
            if observed != writer.digest.hexdigest() or (previous is not None and observed != previous[1]):
                raise Failure(409, 'download snapshot changed or failed verification')
            cancel.check()
            keep = True
            return file, observed
        except OSError as error:
            raise Failure(507, 'download staging I/O failed') from error
        finally:
            if file is not None and not keep:
                file.close()

    def close(self):
        with self.changed:
            self.closed = True
            for key, entry in tuple(self.entries.items()):
                if not entry.readers:
                    self._release(key)
            self.fingerprints.clear()
            self.changed.notify_all()


def staged_chunks(file, offset, count, cancel):
    while count:
        cancel.check()
        chunk = os.pread(file.fileno(), min(CHUNK, count), offset)
        if not chunk:
            raise Failure(502, 'verified download snapshot became unreadable')
        yield chunk
        offset += len(chunk)
        count -= len(chunk)
