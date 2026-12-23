"""Read-only Finder provider backed by one authorized USB ADB transport."""
from contextlib import contextmanager
from contextvars import ContextVar
from email.utils import formatdate
from functools import lru_cache
import hashlib
import os
import re
from select import select
import shlex
import stat
import subprocess
from time import monotonic
import uuid

from adb_download import DeviceError, transport
from beta_session_state import BetaSessionState
from synthetic_streaming_dav import SyntheticDAVServer
from webdav import (CHUNK, MAX_CHILDREN, MAX_OBJECT_SIZE, Cancel, Failure, Handler,
                    Identity, Listing, MUTATING, Node, State, path_parts, read_request_body,
                    read_request_head, safe_name)

ROOT = '/storage/emulated/0'
STORAGE = 'Phone'
WINDOW = 4 * 1024 * 1024
READ_LIMIT = 2 * 1024 * 1024
STAT = '%f %s %Y %Z %d %i'
request_cancel = ContextVar('adb_finder_cancel', default=None)


@lru_cache(maxsize=128)
def modified_date(timestamp):
    return formatdate(timestamp, usegmt=True)


def target_key(shell):
    # Pin each mount to the exact USB transport. Never select a network device.
    return hashlib.sha256(shell[2].encode('ascii')).hexdigest()


class ADBFinderDevice:
    def __init__(self, adb, expected_key, *, composite=None, session_state=None):
        self.shell = transport(adb, composite=composite)
        if expected_key is not None and target_key(self.shell) != expected_key:
            raise DeviceError(12)
        self.adb = adb
        self.key = target_key(self.shell)
        self.composite = composite
        self.generation = uuid.uuid4().hex
        self.session_state = session_state if session_state is not None else BetaSessionState()
        self._root = self._node((), 'Android', None)
        self.resolve((STORAGE,))

    def connected(self):
        try:
            return target_key(transport(self.adb, composite=self.composite)) == self.key
        except (DeviceError, ValueError, OSError):
            return False

    @contextmanager
    def request_context(self, cancel):
        token = request_cancel.set(cancel)
        try:
            yield
        finally:
            request_cancel.reset(token)

    def _remote(self, command, limit, cancel=None, timeout=12):
        status, data, _ = self._remote_result(command, limit, cancel, timeout, stderr_limit=0)
        if status:
            raise Failure(404 if status == 41 else 409 if status == 42 else 503,
                          'ADB source unavailable or changed')
        return data

    def _remote_result(self, command, limit, cancel=None, timeout=12, *, stderr_limit=512):
        cancel = cancel or request_cancel.get() or Cancel()
        cancel.check()
        self.session_state.check()
        try:
            task = subprocess.Popen([*self.shell, command], stdin=subprocess.DEVNULL,
                                    stdout=subprocess.PIPE,
                                    stderr=subprocess.PIPE if stderr_limit else subprocess.DEVNULL)
        except OSError as error:
            raise Failure(503, 'ADB unavailable') from error
        try:
            deadline = monotonic() + timeout
            stdout, stderr = bytearray(), bytearray()
            streams = [task.stdout]
            if task.stderr is not None:
                streams.append(task.stderr)
            while streams or task.poll() is None:
                cancel.check()
                self.session_state.check()
                remaining = deadline - monotonic()
                if remaining <= 0:
                    raise Failure(503, 'ADB command timed out')
                for stream in select(streams, [], [], min(.1, remaining))[0]:
                    part = os.read(stream.fileno(), CHUNK)
                    if not part:
                        streams.remove(stream)
                    elif stream is task.stdout:
                        if len(stdout) + len(part) > limit:
                            raise Failure(507, 'ADB response exceeds its limit')
                        stdout.extend(part)
                    elif len(stderr) < stderr_limit:
                        stderr.extend(part[:stderr_limit - len(stderr)])
            return task.returncode, bytes(stdout), bytes(stderr)
        except (OSError, subprocess.TimeoutExpired) as error:
            raise Failure(503, 'ADB command interrupted') from error
        finally:
            if task.poll() is None:
                task.kill()
                task.wait()
            task.stdout.close()
            if task.stderr is not None:
                task.stderr.close()

    @staticmethod
    def _source(parts):
        return ROOT + (('/' + '/'.join(parts[1:])) if len(parts) > 1 else '')

    @staticmethod
    def _guard(path):
        # A symlink or redirected component must never escape shared storage.
        return f'p={shlex.quote(path)}; [ "$(realpath -- "$p")" = "$p" ] || exit 41; '

    @staticmethod
    def _stat(raw):
        try:
            value = raw.decode('ascii').strip()
            m, n, modified, changed, device, inode = value.split()
            mode = int(m, 16)
            size = int(n)
            date = modified_date(int(modified))
            if not re.fullmatch(r'[0-9a-f]+(?: [0-9]+){5}', value) or not 0 <= size <= MAX_OBJECT_SIZE:
                raise ValueError
            if not (stat.S_ISDIR(mode) or stat.S_ISREG(mode)):
                raise Failure(404, 'not a shared-storage file or directory')
            return value, mode, size, date
        except (UnicodeError, ValueError, OverflowError, OSError) as error:
            raise Failure(502, 'invalid ADB metadata') from error

    def _node(self, parts, name, metadata):
        handle = int.from_bytes(hashlib.sha256('/'.join(parts).encode()).digest()[:16], 'big')
        identity = Identity(self.generation, 'adb-shared', int(bool(parts)), handle)
        if metadata is None:
            return Node(identity, name, True)
        fingerprint, mode, size, date = self._stat(metadata)
        folder = stat.S_ISDIR(mode)
        # Keep an immutable fingerprint for range requests and replacement detection.
        return Node(identity, name, folder, None if folder else size,
                    (parts, fingerprint), date)

    def root(self):
        return self._root

    def current(self, node):
        self.session_state.check()
        return node.identity.generation == self.generation

    def resolve(self, parts):
        if not parts:
            return self.root()
        parts = tuple(parts)
        if parts[0] != STORAGE:
            raise Failure(404, 'storage not found')
        for part in parts:
            safe_name(part)
        source = self._source(parts)
        raw = self._remote(self._guard(source) + f'stat -c {shlex.quote(STAT)} -- "$p" || exit 41', 256)
        return self._node(parts, parts[-1], raw)

    def children(self, node, *, strict=False):
        if not node.directory:
            raise Failure(404, 'not a directory')
        if node is self._root:
            return Listing(State.COMPLETE, (self.resolve((STORAGE,)),))
        parts, fingerprint = node.content_key
        source = self._source(parts)
        # One Android find process emits NUL-framed names and metadata. A
        # fresh stat pins content identity when Finder opens an individual file.
        check = f'[ "$(stat -c {shlex.quote(STAT)} -- "$p")" = {shlex.quote(fingerprint)} ] || exit 42; '
        layout = shlex.quote(r'%f\0%M %s %T@ %i\0')
        command = (self._guard(source) + check +
                   r'find "$p" -mindepth 1 -maxdepth 1 \( -type d -o -type f \) '
                   f'-printf {layout} || exit 42; ' + check)
        fields = self._remote(command, READ_LIMIT).split(b'\0')
        if fields.pop() or len(fields) % 2:
            raise Failure(502, 'incomplete ADB directory')
        if len(fields) // 2 > MAX_CHILDREN:
            raise Failure(507, 'directory cap')
        nodes = []
        for index in range(0, len(fields), 2):
            try:
                name = safe_name(fields[index].decode())
            except (UnicodeError, Failure):
                if strict:
                    raise Failure(502, "invalid ADB export name") from None
                continue
            row = re.fullmatch(rb'([d\-])[rwxstST\-]{9} ([0-9]{1,20}) ([0-9]{1,12})(?:\.[0-9]{1,12})? ([0-9]{1,20})', fields[index + 1])
            if not row:
                raise Failure(502, 'invalid ADB directory row')
            mode = b'4000' if row[1] == b'd' else b'8000'
            info = b' '.join((mode, row[2], row[3], b'0', b'0', row[4]))
            nodes.append(self._node((*parts, name), name, info))
        return Listing(State.COMPLETE if nodes else State.EMPTY_SUCCESS, tuple(nodes))

    def export_children(self, node):
        return ((child.name, self.resolve((*node.content_key[0], child.name))
                 if node.content_key else child)
                for child in self.children(node, strict=True).entries)

    supports_streaming = True

    def _version_guard(self, node):
        parts, fingerprint = node.content_key
        source = self._source(parts)
        file_path = '/proc/self/fd/0'
        check = f'[ "$(stat -Lc {shlex.quote(STAT)} {file_path})" = {shlex.quote(fingerprint)} ] || exit 42; '
        guard = (self._guard(source) + 'test -f "$p" || exit 41; exec <"$p"; ' +
                 f'[ "$(readlink {file_path})" = "$p" ] || exit 42; ' + check)
        # A replaced pathname can leave the open descriptor readable. Require
        # both its version and the anchored name to survive each read.
        path_check = (self._guard(source) +
                      f'[ "$(stat -c {shlex.quote(STAT)} -- "$p")" = {shlex.quote(fingerprint)} ] || exit 42; ')
        return guard, check + path_check

    def export_digest(self, node, cancel, timeout):
        guard, revalidate = self._version_guard(node)
        proof = self._remote(guard + 'sha256sum || exit 42; ' + revalidate + ':', 128, cancel, timeout)
        match = re.fullmatch(rb'([a-f0-9]{64})  -\n', proof)
        if not match:
            raise Failure(502, 'invalid Android source checksum')
        return bytes.fromhex(match[1].decode('ascii'))

    def stream_with_request_id(self, node, offset, count, cancel, request_id):
        parts, fingerprint = node.content_key
        source = self._source(parts)
        file_path = '/proc/self/fd/0'
        check = f'[ "$(stat -Lc {shlex.quote(STAT)} {file_path})" = {shlex.quote(fingerprint)} ] || exit 42; '
        guard = (self._guard(source) + 'test -f "$p" || exit 41; exec <"$p"; ' +
                 f'[ "$(readlink {file_path})" = "$p" ] || exit 42; ' + check)
        if count == 0:
            self._remote(guard + ':', 0, cancel)
        while count:
            size = min(count, WINDOW)
            read = f'dd bs=65536 iflag=skip_bytes,count_bytes skip={offset} count={size} status=none'
            data = self._remote(guard + read + ' || exit 42; ' + check, size, cancel)
            proof = self._remote('set -o pipefail; ' + guard + read + ' | sha256sum || exit 42; ' + check, 128, cancel)
            if len(data) != size or proof != hashlib.sha256(data).hexdigest().encode('ascii') + b'  -\n':
                raise Failure(502, 'ADB range integrity failed')
            for start in range(0, len(data), CHUNK):
                cancel.check()
                self.session_state.check()
                yield data[start:start + CHUNK]
            offset += size
            count -= size


class ReadOnlyADBHandler(Handler):
    # ADB resolve() validates the requested path with a fresh guarded stat.
    # Finder's Depth: 0 probes do not need to enumerate any children.
    verify_members_on_collection_stat = False

    def __init__(self, device, *, authorization, authority):
        super().__init__(device, device, authorization=authorization)
        self.authority = authority

    def resolve(self, parts):
        return self.metadata.resolve(parts)

    def dispatch(self, stream, cancel=None, *, allow_upload_streaming=None, on_request_line=None):
        request = read_request_head(stream, self.authority, on_request_line)
        if request is None:
            return None
        challenge = self.authentication_failure(request)
        if challenge is not None:
            return challenge
        if request.method in MUTATING:
            raise Failure(403, 'read-only policy')
        return self.handle(read_request_body(stream, request), cancel)


class ADBFinderServer(SyntheticDAVServer):
    handler_type = ReadOnlyADBHandler
    watch_metadata_disconnect = True
    cancel_content_disconnect = True
