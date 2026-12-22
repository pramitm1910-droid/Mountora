"""Opt-in write model for the synthetic MTP fixture. No transport or HTTP route."""
from dataclasses import dataclass, field, replace
from hashlib import sha256
from tempfile import TemporaryFile
from threading import RLock
from typing import BinaryIO
from unicodedata import normalize
from uuid import uuid4

from webdav import CHUNK, Failure, Identity, Node, SyntheticProvider, complete_children, safe_name


@dataclass
class PendingUpload:
    parent: Node
    name: str
    size: int | None
    stream: BinaryIO
    received: int = 0
    digests: list = field(default_factory=list)
    digest: object = field(default_factory=sha256)

    def record(self, chunk):
        view = memoryview(chunk)
        while view:
            amount = min(len(view), CHUNK - self.received % CHUNK)
            self.digest.update(view[:amount])
            self.received += amount
            view = view[amount:]
            if self.received % CHUNK == 0:
                self.digests.append(self.digest.digest())
                self.digest = sha256()


class MockMTPDevice(SyntheticProvider):
    """Stage one upload privately and publish only a complete object."""
    atomic_editor_save = True

    def __init__(self, *, upload_limit=8 * 1024 * 1024, storage_limit=32 * 1024 * 1024):
        if type(upload_limit) is not int or upload_limit < 0:
            raise ValueError('invalid fixture upload limit')
        if type(storage_limit) is not int or storage_limit < 0:
            raise ValueError('invalid fixture storage limit')
        super().__init__()
        self.storage_limit = storage_limit
        self.upload_limit = upload_limit
        self._lock = RLock()
        self._connected = True
        self.reconnect_required = False
        self._pending = None
        self._payloads = {}
        self._next_handle = max(self.nodes) + 1
        self._revision = 0

    def mark_uncertain_save(self):
        self.reconnect_required = True

    def _recovery_failure(self):
        return Failure(503, 'save outcome uncertain; inspect the destination')

    @property
    def pending_bytes(self):
        with self._lock:
            return self._pending.received if self._pending else 0

    def current(self, node):
        with self._lock:
            return self._connected and super().current(node)

    def children(self, node):
        with self._lock:
            self._validate(node)
            return super().children(node)

    def metadata(self, parent):
        """Return an atomic revision and directory listing for refresh."""
        with self._lock:
            self._validate(parent, directory=True)
            return self._revision, self.children(parent)

    def disconnect(self):
        with self._lock:
            self._connected = False
            if self._pending is not None:
                self._pending.stream.close()
            self._pending = None

    def close(self):
        with self._lock:
            self.disconnect()
            for stream, _ in self._payloads.values():
                stream.close()
            self._payloads.clear()

    def reconnect(self):
        with self._lock:
            self.disconnect()
            self.namespace = str(uuid4())
            self.nodes = {handle: replace(node, identity=replace(node.identity, namespace=self.namespace))
                          for handle, node in self.nodes.items()}
            self.states.clear()
            self._connected = True
            self._revision += 1
            return self.root()

    def invalidate(self):
        self.disconnect()

    def _validate(self, node, *, directory=False):
        if not self._connected:
            raise Failure(503, 'mock device disconnected')
        if not self.current(node):
            raise Failure(409, 'stale object identity')
        if directory and not node.directory:
            raise Failure(409, 'parent is not a directory')

    @staticmethod
    def _name_key(name):
        return normalize('NFC', name).casefold()

    def destination(self, parent, name):
        with self._lock:
            self._validate(parent, directory=True)
            if type(name) is not str:
                raise Failure(400, 'invalid object name')
            try:
                safe_name(name)
            except (Failure, UnicodeError) as error:
                raise Failure(400, 'invalid object name') from error
            key = self._name_key(name)
            matches = [entry for _, entry in complete_children(self, parent)
                       if self._name_key(entry.name) == key]
            if len(matches) > 1:
                raise Failure(409, 'ambiguous destination')
            return matches[0] if matches else None

    def _name_available(self, parent, name, *, exclude=None):
        found = self.destination(parent, name)
        if found is not None and found.identity.handle != exclude:
            raise Failure(409, 'name already exists')

    def _check_parent(self, parent, node):
        self._validate(parent, directory=True)
        self._validate(node)
        if node.identity.handle not in self.tree[parent.identity.handle]:
            raise Failure(409, 'object is not in this directory')
        if node.identity.handle in (0, 1):
            raise Failure(403, 'fixture storage root is protected')

    def _replacement(self, parent, name, expected):
        actual = self.destination(parent, name)
        if actual != expected:
            raise Failure(409, 'destination changed')
        return actual

    def _publish(self, parent, name, *, directory, data=None, size=None, replacing=None):
        self._replacement(parent, name, replacing)
        handle = self._next_handle
        self._next_handle += 1
        node = Node(Identity(self.generation, self.namespace, parent.identity.storage, handle),
                    name, directory, size=size,
                    content_key=None if directory else 'mock-upload')
        if replacing is not None:
            self._remove(parent, replacing, [replacing.identity.handle])
        self.nodes[handle] = node
        self.tree[parent.identity.handle] += (handle,)
        self.states.pop(parent.identity.handle, None)
        if directory:
            self.tree[handle] = ()
        else:
            self._payloads[handle] = data
        self._revision += 1
        return node

    def create_folder(self, parent, name):
        with self._lock:
            return self._publish(parent, name, directory=True)

    def rename(self, parent, node, name):
        """Rename one object within its existing directory, without replacement."""
        with self._lock:
            self._validate(parent, directory=True)
            self._validate(node)
            handle = node.identity.handle
            if handle not in self.tree[parent.identity.handle]:
                raise Failure(409, 'object is not in this directory')
            if name == node.name:
                return node
            self._name_available(parent, name, exclude=handle)
            renamed = replace(node, name=name)
            self.nodes[handle] = renamed
            self._revision += 1
            return renamed

    def _remove(self, parent, node, handles):
        self.tree[parent.identity.handle] = tuple(h for h in self.tree[parent.identity.handle]
                                                   if h != node.identity.handle)
        self.states.pop(parent.identity.handle, None)
        for handle in handles:
            del self.nodes[handle]
            self.tree.pop(handle, None)
            self.states.pop(handle, None)
            stream = self._payloads.pop(handle, None)
            if stream is not None:
                stream[0].close()

    def _subtree(self, node):
        pending = [node.identity.handle]
        handles = set()
        while pending:
            handle = pending.pop()
            if handle in handles or len(handles) >= 4096:
                raise Failure(409, 'invalid or oversized subtree')
            handles.add(handle)
            current = self.nodes[handle]
            if current.directory:
                pending.extend(entry.identity.handle for _, entry in complete_children(self, current))
        return handles

    def delete(self, parent, node):
        with self._lock:
            self._check_parent(parent, node)
            handles = self._subtree(node)
            self._remove(parent, node, handles)
            self._revision += 1

    def move(self, source, node, destination, name, *, replacing=None, cancel=None):
        if cancel is not None:
            cancel.check()
        with self._lock:
            if cancel is not None:
                cancel.check()
            self._check_parent(source, node)
            actual = self._replacement(destination, name, replacing)
            handle = node.identity.handle
            if actual == node and source == destination:
                self._name_available(destination, name, exclude=handle)
                return self.rename(source, node, name)
            if node.directory and destination.identity.handle in self._subtree(node):
                raise Failure(409, 'move would create a directory cycle')
            if actual is not None:
                if actual.identity.handle in (0, 1) or actual.directory != node.directory:
                    raise Failure(409, 'incompatible overwrite')
                if actual.directory and self.tree[actual.identity.handle]:
                    raise Failure(409, 'cannot overwrite a nonempty collection')
            if actual is not None:
                self._remove(destination, actual, [actual.identity.handle])
            self.tree[source.identity.handle] = tuple(h for h in self.tree[source.identity.handle] if h != handle)
            moved = replace(node, name=name)
            self.nodes[handle] = moved
            self.tree[destination.identity.handle] += (handle,)
            self.states.pop(source.identity.handle, None)
            self.states.pop(destination.identity.handle, None)
            self._revision += 1
            return moved

    def upload(self, parent, name, chunks, *, size, cancel=None, replacing=None):
        if size is not None and (type(size) is not int or not 0 <= size <= self.upload_limit):
            raise Failure(413, 'upload exceeds fixture limit')
        with self._lock:
            actual = self._replacement(parent, name, replacing)
            if actual is not None and actual.directory:
                raise Failure(409, 'cannot overwrite a collection with a file')
            available = self.storage_limit - sum(self.nodes[handle].size for handle in self._payloads)
            if size is not None and size > available:
                raise Failure(507, 'insufficient space to stage upload')
            if self._pending is not None:
                raise Failure(409, 'mock write already active')
            try:
                stream = TemporaryFile(mode='w+b', buffering=0)
            except OSError as error:
                raise Failure(507, 'cannot stage upload') from error
            transfer = PendingUpload(parent, name, size, stream)
            self._pending = transfer
        published = False
        try:
            if cancel is not None:
                cancel.check()
            for chunk in chunks:
                with self._lock:
                    self._check_transfer(transfer, cancel)
                    if type(chunk) is not bytes or not 0 < len(chunk) <= CHUNK:
                        raise Failure(400, 'invalid upload chunk')
                    received = transfer.received + len(chunk)
                    if size is not None and received > size:
                        raise Failure(400, 'upload longer than declared')
                    if received > self.upload_limit:
                        raise Failure(413, 'upload exceeds fixture limit')
                    if received > available:
                        raise Failure(507, 'insufficient space to stage upload')
                    try:
                        if transfer.stream.write(chunk) != len(chunk):
                            raise Failure(507, 'incomplete staging write')
                    except OSError as error:
                        raise Failure(507, 'cannot stage upload') from error
                    transfer.record(chunk)
            with self._lock:
                self._check_transfer(transfer, cancel)
                if transfer.size is not None and transfer.received != transfer.size:
                    raise Failure(400, 'incomplete upload')
                size = transfer.received
                if size % CHUNK:
                    transfer.digests.append(transfer.digest.digest())
                node = self._publish(transfer.parent, transfer.name, directory=False,
                                     data=(transfer.stream, tuple(transfer.digests)), size=size,
                                     replacing=replacing)
                self._pending = None
                published = True
                return node
        finally:
            with self._lock:
                if not published:
                    transfer.stream.close()
                if self._pending is transfer:
                    self._pending = None

    def _check_transfer(self, transfer, cancel):
        if cancel is not None:
            cancel.check()
        if not self._connected or self._pending is not transfer:
            raise Failure(503, 'mock write interrupted')

    def read(self, node, offset, count, cancel=None):
        with self._lock:
            self._validate(node)
            if node.content_key != 'mock-upload':
                return super().read(node, offset, count, cancel)
            if cancel is not None:
                cancel.check()
            if not 0 <= count <= CHUNK or not 0 <= offset <= node.size:
                raise Failure(500, 'invalid read')
            stream, hashes = self._payloads[node.identity.handle]
            end = min(offset + count, node.size)
            result = bytearray()
            while offset < end:
                block, start = divmod(offset, CHUNK)
                stream.seek(block * CHUNK)
                contents = stream.read(min(CHUNK, node.size - block * CHUNK))
                if sha256(contents).digest() != hashes[block]:
                    raise Failure(502, 'staged upload integrity mismatch')
                take = min(end - offset, len(contents) - start)
                result.extend(contents[start:start + take])
                offset += take
            return bytes(result)

    def digest(self, node, offset, count):
        if node.content_key != 'mock-upload':
            return super().digest(node, offset, count)
        return sha256(self.read(node, offset, count)).hexdigest()
