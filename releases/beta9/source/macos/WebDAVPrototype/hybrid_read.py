"""One read-only acceleration lane inside an existing MTP Finder session."""
import hashlib
import select
import shlex
import subprocess
from contextlib import suppress
from tempfile import SpooledTemporaryFile
from threading import Event, Lock
from time import monotonic

from adb_download import transport
from webdav import CHUNK, Failure

BLOCK = 1024 * 1024
REQUIREMENT = 'anchor apple generic and certificate leaf[subject.OU] = "EQHXZ8M8AV" and identifier "adb"'


class HybridReader:
    """Qualify a repeat GET by content, never by filename or USB speed alone."""

    def __init__(self, device, adb, composite):
        self.device = device
        self.adb = adb
        self.composite = composite
        self.backend = 'mtp'
        self._lane = Lock()
        self._stopped = Event()
        self._proof = None
        self._retry = 0
        self._rates = {}
        self._overlap = False

    def _forget(self):
        if self._proof is not None:
            with suppress(OSError):
                self._proof[1].close()
            self._proof = None

    def stop(self):
        self._stopped.set()
        if self._lane.acquire(False):
            try:
                self._forget()
            finally:
                self._lane.release()

    def _check(self, cancel):
        cancel.check()
        if self._stopped.is_set():
            raise Failure(503, 'Finder session ended')
        self.device.session_state.check()

    def _record(self, mode, size, elapsed):
        rate = size / max(elapsed, .001)
        self._rates[mode] = (self._rates.get(mode, rate) + rate) / 2

    def stream(self, node, cancel, mtp):
        self._check(cancel)
        # Only sustained reads can amortize launching adb. Smaller files,
        # previews, and parallel readers retain the normal MTP scheduler.
        if self.device.writable or node.size < BLOCK or monotonic() < self._retry:
            yield from mtp
            return
        if not self._lane.acquire(False):
            # Overlap limits both transports. Do not use a shared-link
            # sample to disable ADB for the next single-file request.
            self._overlap = True
            yield from mtp
            return
        try:
            self._overlap = False
            self._check(cancel)
            key = self.device.hybrid_key(node)
            if not key or key[1][0].name.casefold() == 'android':
                self._forget()
                yield from mtp
                return
            if self._proof is not None and self._proof[0] == key:
                started = monotonic()
                delivered = False
                try:
                    for chunk in self._verified(key, node, cancel):
                        delivered = True
                        yield chunk
                    if self._overlap:
                        return
                    self._record('adb', node.size, monotonic() - started)
                    if self._rates['adb'] <= self._rates.get('mtp', 0):
                        self._retry = monotonic() + 60
                        self._forget()
                    return
                except (Failure, GeneratorExit):
                    self._forget()
                    raise
                except (OSError, ValueError, subprocess.SubprocessError):
                    self.backend = 'mtp'
                    self._forget()
                    self._retry = monotonic() + 15
                    self._check(cancel)
                    if delivered:
                        raise Failure(502, 'ADB read interrupted. Retry the download over MTP.') from None
                    yield from mtp
                    return
                finally:
                    self.backend = 'mtp'
            self._forget()
            yield from self._learn(key, node, cancel, mtp)
        finally:
            if self._stopped.is_set():
                self._forget()
            self._lane.release()

    def _learn(self, key, node, cancel, mtp):
        # Cache one fingerprint sequence, never payloads. Spill only hashes to
        # an anonymous temporary file. Cache failure cannot fail an MTP read.
        hashes = SpooledTemporaryFile(max_size=64 * 1024)
        whole, block = hashlib.sha256(), hashlib.sha256()
        started = monotonic()
        seen = 0
        try:
            for chunk in mtp:
                whole.update(chunk)
                tail = memoryview(chunk)
                while tail:
                    count = min(len(tail), BLOCK - seen % BLOCK)
                    block.update(tail[:count])
                    seen += count
                    tail = tail[count:]
                    if seen % BLOCK == 0 or seen == node.size:
                        try:
                            hashes.write(block.digest())
                        except OSError:
                            yield chunk
                            yield from mtp
                            return
                        block = hashlib.sha256()
                yield chunk
            self._check(cancel)
            if seen == node.size and self.device.hybrid_key(node) == key:
                if not self._overlap:
                    self._record('mtp', seen, monotonic() - started)
                self._proof = key, hashes, whole.digest()
                hashes = None
        finally:
            if hashes is not None:
                with suppress(OSError):
                    hashes.close()

    def _open(self, key, size):
        subprocess.run(['/usr/bin/codesign', '--verify', '--strict', '-R=' + REQUIREMENT, self.adb],
                       check=True, timeout=2, stdin=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        shell = transport(self.adb, composite=self.composite)
        source = shlex.quote('/storage/emulated/0/' + '/'.join(part.name for part in key[1]))
        # Stat and read the same descriptor. No mount changes or helper install.
        command = (f'test -f {source} && exec < {source} && '
                   f'test "$(stat -Lc %s /proc/self/fd/0)" = {size} && cat')
        return subprocess.Popen([*shell, command], stdin=subprocess.DEVNULL,
                                stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, bufsize=0)

    def _read_into(self, pipe, view, cancel):
        deadline = monotonic() + 5
        while view:
            self._check(cancel)
            if select.select([pipe], [], [], .1)[0]:
                n = pipe.readinto(view)
                if not n:
                    raise OSError('short ADB response')
                view = view[n:]
                deadline = monotonic() + 5
            elif monotonic() >= deadline:
                raise TimeoutError('ADB stalled')

    def _verified(self, key, node, cancel):
        _, hashes, expected = self._proof
        hashes.seek(0)
        whole = hashlib.sha256()
        # Ask the native worker to revalidate the handle before opening ADB.
        prefix = self.device.resume_read(node, 0, 1, cancel)
        remaining = node.size
        with self._open(key, remaining) as child:
            try:
                buffer = memoryview(bytearray(BLOCK))
                while remaining:
                    data = buffer[:remaining]
                    self._read_into(child.stdout, data, cancel)
                    if (hashlib.sha256(data).digest() != hashes.read(32)
                            or (remaining == node.size and data[:1] != prefix)):
                        raise ValueError('ADB content changed')
                    whole.update(data)
                    remaining -= len(data)
                    if not remaining:
                        if (whole.digest() != expected or child.wait(timeout=2) != 0
                                or child.stdout.read(1)):
                            raise ValueError('ADB EOF verification failed')
                        if self.device.resume_read(node, node.size, 1, cancel):
                            raise Failure(409, 'MTP object changed')
                    if self.device.hybrid_key(node) != key:
                        raise Failure(409, 'Finder object changed')
                    self.backend = 'adb'
                    for start in range(0, len(data), CHUNK):
                        self._check(cancel)
                        # Only immutable fragments leave the reusable block.
                        yield bytes(data[start:start + CHUNK])
            finally:
                if child.poll() is None:
                    child.kill()
