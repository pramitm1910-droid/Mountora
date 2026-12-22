"""Read-only Finder provider backed by one authorized USB ADB transport."""
from collections import OrderedDict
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
from threading import Lock
from time import monotonic
import uuid

from adb_download import DeviceError, mount_key, usb_binding
from beta_session_state import BetaSessionState, StopReason
from synthetic_streaming_dav import SyntheticDAVServer
from webdav import (CHUNK, MAX_CHILDREN, MAX_OBJECT_SIZE, Cancel, Failure, Handler,
                    Identity, Listing, MUTATING, Node, State, path_parts, read_request_body,
                    read_request_head, safe_name)

ROOT = '/storage/emulated/0'
STORAGE = 'Phone'
SHARED_NAME = re.compile(r'[A-Za-z0-9][A-Za-z0-9 ._-]{0,95}')


def supported_download_path(path):
    return (3 <= len(path) <= 8 and path[:2] == (STORAGE, 'Download') and
            all(SHARED_NAME.fullmatch(p) and p[-1] not in ' .' for p in path[2:]))

WINDOW = 4 * 1024 * 1024
READ_LIMIT = 2 * 1024 * 1024
SIDECAR_INVENTORY_SECONDS = 12
SIDECAR_INVENTORY_LIMIT = 8
STAT = '%f %s %Y %Z %d %i'
request_cancel = ContextVar('adb_finder_cancel', default=None)


@lru_cache(maxsize=128)
def modified_date(timestamp):
    return formatdate(timestamp, usegmt=True)


class ADBFinderDevice:
    # A backend may supply these operations only if it compares the approved
    # source version and parent bindings inside the mutation itself. ADB shell
    # rm and renameat2 cannot do that. No pin or session setting enables them.
    conditional_unlink = None
    conditional_move_noreplace = None

    def __init__(self, adb, expected_key, *, composite=None, session_state=None):
        self.shell, self.usb_identity = usb_binding(adb, composite=composite)
        self.key = mount_key(self.shell, self.usb_identity)
        if expected_key is not None and self.key != expected_key:
            raise DeviceError(12)
        self.adb = adb
        self.composite = composite
        self.generation = uuid.uuid4().hex
        self.session_state = session_state if session_state is not None else BetaSessionState()
        self._root = self._node((), 'Android', None)
        self.resolve((STORAGE,))

    def connected(self):
        try:
            shell, identity = usb_binding(self.adb, composite=self.composite)
            return mount_key(shell, identity) == self.key and identity == self.usb_identity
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

    def _reject_lost_binding(self):
        if not self.connected():
            self.session_state.stop(StopReason.USB_LOST)
            raise Failure(503, 'Pinned ADB transport unavailable')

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
                    raise subprocess.TimeoutExpired(self.shell[0], timeout)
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
            status = task.returncode
            if status and status not in (41, 42):
                self._reject_lost_binding()
            return status, bytes(stdout), bytes(stderr)
        except subprocess.TimeoutExpired as error:
            if task.poll() is None:
                task.kill()
                task.wait()
            self._reject_lost_binding()
            raise Failure(503, 'ADB command timed out') from error
        except OSError as error:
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
        selection = '' if strict else r'\( -type d -o -type f \) '
        command = (self._guard(source) + check + 'find "$p" -mindepth 1 -maxdepth 1 ' +
                   selection + f'-printf {layout} || exit 42; ' + check)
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
                    raise Failure(409, 'directory contains an unsupported name')
                continue
            row = re.fullmatch(rb'([d\-])[rwxstST\-]{9} ([0-9]{1,20}) ([0-9]{1,12})(?:\.[0-9]{1,12})? ([0-9]{1,20})', fields[index + 1])
            if not row:
                raise Failure(502, 'invalid ADB directory row')
            mode = b'4000' if row[1] == b'd' else b'8000'
            info = b' '.join((mode, row[2], row[3], b'0', b'0', row[4]))
            nodes.append(self._node((*parts, name), name, info))
        return Listing(State.COMPLETE if nodes else State.EMPTY_SUCCESS, tuple(nodes))

    def export_children(self, node):
        return ((child.name, child) for child in self.children(node, strict=True).entries)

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
        guard, revalidate = self._version_guard(node)
        if count == 0:
            self._remote(guard + revalidate + ':', 0, cancel)
        while count:
            size = min(count, WINDOW)
            read = f'dd bs=65536 iflag=skip_bytes,count_bytes skip={offset} count={size} status=none'
            data = self._remote(guard + read + ' || exit 42; ' + revalidate + ':', size, cancel)
            proof = self._remote('set -o pipefail; ' + guard + read + ' | sha256sum || exit 42; ' + revalidate + ':', 128, cancel)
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
        self._sidecar_inventories = OrderedDict()
        self._sidecar_lock = Lock()
        self._refresh = OrderedDict()

    def queue_refresh(self, *parents):
        # Finder caches directory entries independently of the backend.
        # Only hand the app bounded, relative paths in this worker generation.
        with self._sidecar_lock:
            for parent in parents:
                parts = tuple(parent)
                if (not parts or parts[0] != STORAGE or len(parts) > 18 or
                        sum(len(p.encode()) + 1 for p in parts) > 768 or
                        any(not p or p in ('.', '..') or '/' in p or chr(92) in p or
                            not p.isprintable() or len(p.encode()) > 255 for p in parts)):
                    continue
                self._sidecar_inventories.pop(parts, None)
                self._refresh[parts] = None
                if len(self._refresh) > 32:
                    self._refresh.popitem(last=False)

    def take_refresh(self):
        with self._sidecar_lock:
            return self._refresh.popitem(last=False)[0] if self._refresh else None

    def _use_sidecar_inventory(self):
        # Handlers that can create virtual AppleDouble files must opt out.
        return type(self) is ReadOnlyADBHandler

    def _propfind_children(self, parts, node):
        if not self._use_sidecar_inventory():
            return super()._propfind_children(parts, node)
        parent = tuple(parts)
        with self._sidecar_lock:
            self._sidecar_inventories.pop(parent, None)
        entries = super()._propfind_children(parts, node)
        names = frozenset(item.name.casefold() for _, item in entries if item.name.startswith('._'))
        with self._sidecar_lock:
            self._sidecar_inventories[parent] = monotonic(), names
            self._sidecar_inventories.move_to_end(parent)
            if len(self._sidecar_inventories) > SIDECAR_INVENTORY_LIMIT:
                self._sidecar_inventories.popitem(last=False)
        return entries

    def _handle(self, request):
        # WebDAVFS checks for an AppleDouble companion for each listed name.
        # Batch negative probes using a recent complete directory listing.
        # Resolve present names, content reads and all mutation routes normally.
        if (self._use_sidecar_inventory() and request.method == 'PROPFIND'
                and request.headers.get('depth') == '0'):
            target = request.resource_path or request.target
            parts = path_parts(target)
            if parts and parts[-1].startswith('._'):
                self.metadata.session_state.check()
                with self._sidecar_lock:
                    inventory = self._sidecar_inventories.get(tuple(parts[:-1]))
                if inventory is not None:
                    recorded, names = inventory
                    if (monotonic() - recorded < SIDECAR_INVENTORY_SECONDS
                            and parts[-1].casefold() not in names):
                        raise Failure(404, 'sidecar absent from recent directory inventory')
        return super()._handle(request)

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
