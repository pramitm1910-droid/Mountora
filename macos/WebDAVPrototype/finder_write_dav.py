"""Session-local DAV write locks for MacdroidBridge's Finder beta."""
from contextlib import contextmanager
from dataclasses import dataclass, replace
from hashlib import sha256
from hmac import compare_digest
import re
from secrets import token_hex
from threading import Lock, RLock
from time import monotonic
from unicodedata import normalize
from uuid import uuid4
from urllib.parse import quote
from xml.etree import ElementTree as ET

from native_mock_dav import GuardedUSBStreamingHandler, NativeStreamingHandler
from synthetic_streaming_dav import SyntheticDAVServer, chunked_upload, upload_chunks
from synthetic_write_dav import WRITE_METHODS
from webdav import (CHUNK, ALLOW, DAV, MUTATING, Failure, Identity, Node, Response, State,
                    complete_children, parse_request_xml)

LOCK_TIMEOUT = 300
LOCK_LIMIT = 32
LOCAL_LIMIT = 32
SIDECAR_LIMIT = 16 * 1024
XML = {'Content-Type': 'application/xml; charset=utf-8'}
TOKEN = r'opaquelocktoken:[a-f0-9]{32}'
IF_LIST = re.compile(r'(?:<([^<> ]+)>\s*)?\(\s*<(' + TOKEN + r')>\s*\)')
FINDER_ALLOW = ALLOW + ', MKCOL, PUT, MOVE, DELETE, LOCK, UNLOCK'


def name_key(name):
    return normalize('NFC', normalize('NFC', name).casefold())



@dataclass(frozen=True)
class Lease:
    token: str
    path: tuple
    depth: str
    expires: float

    def covers(self, path):
        return self.path == path or self.depth == 'infinity' and path[:len(self.path)] == self.path


@dataclass(frozen=True)
class LocalFile:
    parent: Node
    node: Node
    data: bytes
    expires: float


class FinderLocalFiles:
    """Finder open-file placeholders and AppleDouble stay in this DAV session.

    Never overwrite a native object to promote a placeholder. The first
    nonempty content becomes a new, independently verified native object.
    """
    def __init__(self, device, gate):
        self.device = device
        self._gate = gate
        self._files = {}
        self._uploading = None

    def __getattr__(self, name):
        return getattr(self.device, name)

    @contextmanager
    def content_lease(self, cancel):
        if cancel is not None:
            cancel.check()
        if not self._gate.acquire(blocking=False):
            raise Failure(409, 'another Finder transfer is active')
        try:
            yield
        finally:
            self._gate.release()

    @staticmethod
    def sidecar(name):
        return name_key(name) == '.ds_store' or name.startswith('._')

    @staticmethod
    def key(parent, name):
        return parent.identity, name_key(name)

    def _active(self, entry):
        return (entry is self._uploading or entry.expires > monotonic()) and self.device.current(entry.parent)

    def _local(self, node):
        return next((item for item in tuple(self._files.values())
                     if item.node == node and self._active(item)), None)

    def current(self, node):
        return self._local(node) is not None if node.identity.handle > 0xFFFFFFFF else self.device.current(node)

    def children(self, parent):
        listing = self.device.children(parent)
        if listing.state not in (State.COMPLETE, State.EMPTY_SUCCESS):
            return listing
        if not self._files:
            return listing
        natives = {name_key(entry.name) for entry in listing.entries}
        extras = tuple(item.node for item in tuple(self._files.values()) if item.parent == parent
                       and self._active(item) and name_key(item.node.name) not in natives)
        return replace(listing, state=State.COMPLETE, entries=listing.entries + extras) if extras else listing

    def path_matches(self, parent, key):
        return [child for display, child in complete_children(self, parent)
                if name_key(display) == key]

    def destination(self, parent, name):
        key = name_key(name)
        matches = [node for node in self.device.children(parent).entries if name_key(node.name) == key]
        if len(matches) > 1:
            raise Failure(409, 'ambiguous Finder destination')
        item = self._files.get(self.key(parent, name))
        return matches[0] if matches else item.node if item and self._active(item) else None

    def create_folder(self, parent, name):
        if self.sidecar(name):
            raise Failure(403, 'Finder metadata is not a native collection')
        if self.destination(parent, name) is not None:
            raise Failure(409, 'Finder destination exists')
        self.device.create_folder(parent, name)

    def create_empty(self, parent, name, cancel):
        if self.destination(parent, name) is not None:
            raise Failure(412, 'Finder destination already exists')
        self.device.upload(parent, name, iter(()), size=0, cancel=cancel)

    def read(self, node, offset, count, cancel=None):
        if node.identity.handle <= 0xFFFFFFFF:
            return self.device.read(node, offset, count, cancel)
        if cancel is not None:
            cancel.check()
        item = self._local(node)
        if item is None:
            raise Failure(409, 'stale Finder placeholder')
        return item.data[offset:offset + count]

    def _save(self, parent, name, data):
        self._files = {key: item for key, item in self._files.items() if self._active(item)}
        key = self.key(parent, name)
        if len(self._files) >= LOCAL_LIMIT and key not in self._files:
            raise Failure(507, 'Finder placeholder limit')
        identity = Identity(parent.identity.generation, parent.identity.namespace, parent.identity.storage, (1 << 128) + uuid4().int)
        self._files[key] = LocalFile(parent, Node(identity, name, False, len(data), 'local'), data,
                                     monotonic() + LOCK_TIMEOUT)

    def upload(self, parent, name, chunks, *, size, cancel=None, replacing=None):
        item = self._local(replacing) if replacing is not None else None
        if self.sidecar(name):
            if (replacing is not None and item is None) or self.device.destination(parent, name) is not None:
                raise Failure(403, 'native sidecar is protected')
            if size is None or size > SIDECAR_LIMIT:
                raise Failure(413, 'Finder sidecar size')
            data = bytearray()
            for chunk in chunks:
                if cancel is not None:
                    cancel.check()
                if len(data) + len(chunk) > size:
                    raise Failure(400, 'sidecar length')
                data.extend(chunk)
            if len(data) != size:
                raise Failure(400, 'sidecar length')
            self._save(parent, name, bytes(data))
            return
        if size == 0 and (replacing is None or item is not None):
            # webdavfs sends PUT with zero bytes before acquiring the lock
            # for a new file. An unfinished open leaves no Android residue.
            if self.device.destination(parent, name) is not None:
                raise Failure(409, 'native destination changed')
            self._save(parent, name, b'')
            return
        if item is not None:
            # Only the active placeholder survives its local expiry. This
            # does not renew any DAV lock or make an empty file persistent.
            self._uploading = item
            try:
                self.device.upload(parent, name, chunks, size=size, cancel=cancel)
                self._files.pop(self.key(parent, name), None)
            finally:
                self._uploading = None
            return
        self.device.upload(parent, name, chunks, size=size, cancel=cancel, replacing=replacing)

    def delete(self, parent, node):
        if self._local(node) is not None:
            del self._files[self.key(parent, node.name)]
            return
        if self.sidecar(node.name):
            raise Failure(403, 'native sidecar is protected')
        self.device.delete(parent, node)

    def move(self, source, node, destination, name, *, replacing=None):
        item = self._local(node)
        if item is not None:
            if not self.sidecar(node.name) or not self.sidecar(name) or self.device.destination(destination, name) is not None:
                raise Failure(403, 'Finder placeholder cannot become a native object')
            if self.key(source, node.name) != self.key(destination, name):
                self._save(destination, name, item.data)
                del self._files[self.key(source, node.name)]
            return
        if self.sidecar(node.name) or self.sidecar(name):
            raise Failure(403, 'native sidecar is protected')
        self.device.move(source, node, destination, name, replacing=replacing)


class GuardedFinderFiles(FinderLocalFiles):
    def __init__(self, device, gate):
        super().__init__(device, gate)
        self.fixture = None

    def read(self, node, offset, count, cancel=None):
        if node.identity.handle > 0xFFFFFFFF:
            return super().read(node, offset, count, cancel)
        if cancel is not None:
            cancel.check()
        item = self.fixture
        if (item is None or item[0] != node or not self.device.current(node)
                or not 0 <= offset <= CHUNK or not 0 <= count <= CHUNK):
            raise Failure(403, 'native read outside verified Finder fixture')
        return item[1][offset:offset+count]


def resolve_finder_path(metadata, parts):
    node = metadata.root()
    for part in parts:
        if not node.directory:
            raise Failure(404, 'not found')
        key = name_key(part)
        matches = metadata.path_matches(node, key)
        if len(matches) > 1:
            raise Failure(409, 'ambiguous Finder path')
        if not matches:
            raise Failure(404, 'not found')
        node = matches[0]
    if not metadata.current(node):
        raise Failure(409, 'stale Finder identity')
    return node


class FinderLocks:
    """Serialize a Finder content transfer against all other mutations."""
    explicit_empty_creation = False
    lock_handoff_wait = 0
    files_type = FinderLocalFiles
    def __init__(self, *args, **kwargs):
        super().__init__(*args, **kwargs)
        self._lease_gate = RLock()
        storage = self.files_type(self.metadata, self._lease_gate)
        self.metadata = self.content = storage
        self._leases = {}
        self._published_leases = ()

    def resolve(self, parts):
        return resolve_finder_path(self.metadata, parts)

    def _path(self, target):
        return tuple(name_key(part) for part in self._parts(target))

    @staticmethod
    def _entry(output, lease):
        active = ET.SubElement(output, DAV + 'activelock')
        ET.SubElement(ET.SubElement(active, DAV + 'locktype'), DAV + 'write')
        ET.SubElement(ET.SubElement(active, DAV + 'lockscope'), DAV + 'exclusive')
        ET.SubElement(active, DAV + 'depth').text = lease.depth
        remaining = max(1, int(lease.expires - monotonic()))
        ET.SubElement(active, DAV + 'timeout').text = f'Second-{remaining}'
        ET.SubElement(ET.SubElement(active, DAV + 'locktoken'), DAV + 'href').text = lease.token
        ET.SubElement(ET.SubElement(active, DAV + 'lockroot'), DAV + 'href').text = '/' + '/'.join(
            quote(part, safe='') for part in lease.path)

    def extra_dav_properties(self, path, _mode, _requested):
        locked = ET.Element(DAV + 'lockdiscovery')
        supported = ET.Element(DAV + 'supportedlock')
        entry = ET.SubElement(supported, DAV + 'lockentry')
        ET.SubElement(ET.SubElement(entry, DAV + 'lockscope'), DAV + 'exclusive')
        ET.SubElement(ET.SubElement(entry, DAV + 'locktype'), DAV + 'write')
        leases = self._published_leases
        if not leases:
            return {element.tag: element for element in (locked, supported)}
        normalized = tuple(name_key(part) for part in path)
        now = monotonic()
        for lease in leases:
            if lease.expires > now and lease.covers(normalized):
                self._entry(locked, lease)
        return {element.tag: element for element in (locked, supported)}

    def _handle(self, request):
        if self.metadata.reconnect_required:
            raise self.metadata._recovery_failure()
        method = request.method
        if method not in WRITE_METHODS | {'LOCK', 'UNLOCK'}:
            if method in MUTATING:
                raise Failure(405, 'unsupported Finder operation', {'Allow': FINDER_ALLOW})
            response = super()._handle(request)
            if method == 'OPTIONS' and response.status == 200:
                response.headers['DAV'] = '1, 2'
                response.headers['Allow'] = FINDER_ALLOW
            return response
        if request.headers.get('host') != self.authority:
            raise Failure(400, 'host not allowed')
        # Finder negotiates copy locks while AppleDouble and .DS_Store
        # updates are in flight. Wait for the local gate before evaluating
        # the path and tokens, so transient contention is not a conflict.
        parts = self._parts(request.resource_path or request.target)
        if not self._lease_gate.acquire(timeout=self.lock_handoff_wait):
            raise Failure(409, 'another Finder write is active')
        try:
            now = monotonic()
            self._leases = {token: lease for token, lease in self._leases.items() if lease.expires > now}
            path = tuple(name_key(part) for part in parts)
            if (len(path) < 2 or path[0] != 'phone') and not (
                    path == ('.ds_store',) and method in {'PUT', 'DELETE', 'LOCK', 'UNLOCK'}):
                raise Failure(403, 'fixture root is protected')
            if method in ('LOCK', 'UNLOCK'):
                self._parent(parts)
                return self._change_lock(request, path)
            other = None
            if method == 'MOVE' and request.headers.get('destination'):
                other = self._path(request.headers['destination'])
                if len(other) < 2 or other[0] != 'phone':
                    raise Failure(403, 'fixture root is protected')
            tokens = self._conditions(request.headers.get('if'), path, other)
            targets = (path,) if other is None else (path, other)
            for lease in self._leases.values():
                if any(lease.covers(target) or
                       method in ('DELETE', 'MOVE') and lease.path[:len(target)] == target
                       for target in targets) and lease.token not in tokens:
                    raise Failure(423, 'write lock token required')
            headers = {key: value for key, value in request.headers.items() if key != 'if'}
            response = super()._handle(replace(request, headers=headers))
            if method == 'DELETE':
                self._leases = {key: value for key, value in self._leases.items()
                                if value.path[:len(path)] != path}
            elif other is not None:
                # RFC 4918 locks do not move with the resource. A destination
                # lock, if any, remains attached to its existing URL.
                self._leases = {key: value for key, value in self._leases.items()
                                if value.path[:len(path)] != path or other == path}
            return response
        finally:
            self._published_leases = tuple(self._leases.values())
            self._lease_gate.release()

    def _upload(self, parent, name, no_replace, cancel, chunks, size):
        # An explicit create-if-absent is distinguishable from webdavfs's
        # unlocked provisional PUT. Guarded validation scopes still opt out.
        if size == 0 and no_replace == '*' and not self.metadata.sidecar(name):
            if not self.explicit_empty_creation:
                raise Failure(501, 'explicit empty-file creation is not available in this scope')
            self.metadata.create_empty(parent, name, cancel)
            return Response(201)
        return super()._upload(parent, name, no_replace, cancel, chunks, size)

    def _conditions(self, header, source, destination=None):
        if header is None:
            return set()
        header = header.strip()
        tokens = set()
        paths = set()
        while header:
            match = IF_LIST.match(header)
            if match is None:
                raise Failure(412, 'unsupported lock condition')
            tag, token = match.groups()
            path = self._path(tag) if tag else source
            lease = self._leases.get(token)
            if path not in (source, destination) or path in paths or lease is None or not lease.covers(path):
                raise Failure(412, 'lock condition did not match')
            paths.add(path)
            tokens.add(token)
            header = header[match.end():].strip()
        if not tokens:
            raise Failure(412, 'empty lock condition')
        return tokens

    def _change_lock(self, request, path):
        if request.method == 'UNLOCK':
            match = re.fullmatch('<(' + TOKEN + ')>', request.headers.get('lock-token', ''))
            lease = self._leases.get(match[1]) if match else None
            if request.body or lease is None or lease.path != path:
                raise Failure(409, 'lock token did not match')
            del self._leases[lease.token]
            return Response(204)
        if request.body:
            if request.headers.get('if') is not None or len(request.body) > 4096:
                raise Failure(400, 'invalid lock request')
            try:
                root = parse_request_xml(request.body, lock=True)
                scope = root.find(DAV + 'lockscope')
                kind = root.find(DAV + 'locktype')
                if (root.tag != DAV + 'lockinfo' or scope is None or kind is None or
                        [node.tag for node in scope] != [DAV + 'exclusive'] or
                        [node.tag for node in kind] != [DAV + 'write']):
                    raise ValueError()
            except (ET.ParseError, ValueError) as error:
                raise Failure(400, 'exclusive write lock required') from error
            depth = request.headers.get('depth', 'infinity')
            if depth not in ('0', 'infinity'):
                raise Failure(400, 'invalid lock depth')
            if len(self._leases) >= LOCK_LIMIT:
                raise Failure(507, 'lock limit reached')
            if any(item.covers(path) or depth == 'infinity' and item.path[:len(path)] == path
                   for item in self._leases.values()):
                raise Failure(423, 'conflicting lock')
            # A lock on a missing URL is only a reservation in memory. It
            # cannot create or delete an Android object outside the native guard.
            lease = Lease('opaquelocktoken:' + token_hex(16), path, depth, monotonic() + LOCK_TIMEOUT)
        else:
            tokens = self._conditions(request.headers.get('if'), path)
            lease = self._leases.get(next(iter(tokens), None))
            if lease is None or lease.path != path:
                raise Failure(412, 'lock refresh requires the exact URL and token')
            lease = replace(lease, expires=monotonic() + LOCK_TIMEOUT)
        self._leases[lease.token] = lease
        root = ET.Element(DAV + 'prop')
        self._entry(ET.SubElement(root, DAV + 'lockdiscovery'), lease)
        return Response(200, {**XML, 'Lock-Token': f'<{lease.token}>'}, ET.tostring(root, encoding='utf-8'))


class FinderMockHandler(FinderLocks, NativeStreamingHandler):
    explicit_empty_creation = True


@dataclass(frozen=True)
class GuardedFinderUpload:
    folder: str
    filename: str
    digest: str
    renamed: str

    def __post_init__(self):
        if (not all(re.fullmatch(r'[A-Za-z0-9][A-Za-z0-9.-]{0,99}', part)
                    for part in (self.folder, self.filename, self.renamed))
                or len({self.folder.casefold(), self.filename.casefold(), self.renamed.casefold()}) != 3
                or not re.fullmatch(r'[a-f0-9]{64}', self.digest)):
            raise ValueError('invalid guarded Finder fixture')


class FinderGuardedHandler(FinderLocks, GuardedUSBStreamingHandler):
    files_type = GuardedFinderFiles
    upload_scope = None

    def __init__(self, *args, **kwargs):
        super().__init__(*args, **kwargs)
        self._fixture_intake = Lock()

    def dispatch_request(self, stream, request, cancel):
        scope = self.upload_scope
        if scope is None or request.method != 'PUT':
            return super().dispatch_request(stream, request, cancel)
        path = request.resource_path or request.target
        if path.endswith('/') or self._parts(path) != ('Phone', scope.folder, scope.filename):
            return super().dispatch_request(stream, request, cancel)
        if not compare_digest(request.headers.get('authorization', '').encode(), self.authorization.encode()):
            return self.handle(request, cancel)
        encoding = request.headers.get('transfer-encoding')
        length = request.headers.get('content-length')
        if encoding is not None:
            if encoding.lower() != 'chunked' or length is not None:
                raise Failure(400, 'ambiguous transfer framing')
            fragments = chunked_upload(stream)
        elif length == str(CHUNK):
            fragments = upload_chunks(stream, CHUNK)
        elif length == '0':
            return super().dispatch_request(stream, request, cancel)
        else:
            raise Failure(400, 'guarded Finder fixture length changed')

        if not self._fixture_intake.acquire(blocking=False):
            raise Failure(409, 'guarded Finder fixture already receiving')
        try:
            data = bytearray()
            for fragment in fragments:
                if cancel is not None:
                    cancel.check()
                if len(data) + len(fragment) > CHUNK:
                    raise Failure(413, 'guarded Finder fixture exceeds 64 KiB')
                data.extend(fragment)
            payload = bytes(data)
            if len(payload) != CHUNK or not compare_digest(sha256(payload).hexdigest(), scope.digest):
                raise Failure(400, 'guarded Finder fixture mismatch')
            headers = {key: value for key, value in request.headers.items() if key != 'transfer-encoding'}
            headers['content-length'] = str(CHUNK)
            token = self._body.set((iter((payload,)), CHUNK))
            try:
                with self._lease_gate:
                    response = self.handle(replace(request, headers=headers), cancel)
                    if response.status in (201, 204):
                        node = self.resolve(('Phone', scope.folder, scope.filename))
                        if node.size != CHUNK:
                            raise Failure(503, 'native upload metadata does not match fixture')
                        # Finder may reopen the original immediately. Serve only
                        # the admitted upload bytes until the rename is verified.
                        self.metadata.fixture = (node, payload)
                    return response
            finally:
                self._body.reset(token)
        finally:
            self._fixture_intake.release()

    def _handle(self, request):
        scope = self.upload_scope
        if scope is None:
            return super()._handle(request)
        if request.method != 'MOVE':
            response = super()._handle(request)
            if request.method == 'DELETE' and response.status == 204:
                path = self._parts(request.resource_path or request.target)
                if path in (('Phone', scope.folder),
                            ('Phone', scope.folder, scope.filename),
                            ('Phone', scope.folder, scope.renamed)):
                    self.metadata.fixture = None
            return response

        source = self._parts(request.resource_path or request.target)
        destination = request.headers.get('destination')
        target = ('Phone', scope.folder, scope.renamed)
        if source != ('Phone', scope.folder, scope.filename) or not destination or self._parts(destination) != target:
            return super()._handle(request)
        if not self._lease_gate.acquire(blocking=False):
            raise Failure(409, 'another Finder write is active')
        try:
            response = super()._handle(request)
            self.metadata.fixture = None
            if response.status in (201, 204):
                node = self.resolve(target)
                if node.size != CHUNK:
                    raise Failure(503, 'renamed fixture size mismatch')
                device = self.metadata.device
                # This is the single admitted physical read and its EOF check.
                # Subsequent Finder opens consume only these verified bytes.
                payload = device.read(node, 0, CHUNK)
                eof = device.read(node, CHUNK, 1)
                if len(payload) != CHUNK or eof or not compare_digest(sha256(payload).hexdigest(), scope.digest):
                    raise Failure(503, 'native Finder readback mismatch')
                self.metadata.fixture = (node, payload)
            return response
        finally:
            self._lease_gate.release()


class FinderMockServer(SyntheticDAVServer):
    handler_type = FinderMockHandler


class FinderGuardedServer(SyntheticDAVServer):
    handler_type = FinderGuardedHandler

    def __init__(self, device, *, authorization, upload=None):
        if upload is not None and type(upload) is not GuardedFinderUpload:
            raise TypeError('guarded upload scope required')
        super().__init__(device, authorization=authorization)
        self.dav_handler.upload_scope = upload
