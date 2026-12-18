"""Size-declared Finder streaming for the isolated ordinary-file candidate."""
from hmac import compare_digest
from threading import Lock
from time import monotonic

from finder_write_dav import FinderLocalFiles, FinderLocks
from native_mock_dav import MAX_UPLOAD, GuardedUSBDevice, NativeStreamingHandler, require_upload_size
from synthetic_streaming_dav import UPLOAD_LENGTH, SyntheticDAVServer, upload_chunks
from synthetic_write_dav import WRITE_METHODS
from webdav import CHUNK, Failure, read_chunk_size


def finder_chunks(stream, size):
    """Hold the final fragment until the complete HTTP boundary is validated."""
    remaining = size
    final = b''
    # WebDAVFS can send chunks smaller than 16 KiB on sustained copies.
    # Bound parsing work independently of the single-fragment memory limit.
    minimum_average_chunk = 4096
    max_chunks = max(1024, (size + minimum_average_chunk - 1) // minimum_average_chunk + 1)
    try:
        for _ in range(max_chunks):
            length = read_chunk_size(stream)
            if length == 0:
                if remaining != 0 or stream.read(2) != b'\r\n':
                    raise Failure(400, 'chunked upload length or trailer mismatch')
                if final:
                    yield final
                return
            if length > remaining:
                raise Failure(400, 'chunked upload exceeds declared size')
            for fragment in upload_chunks(stream, length):
                remaining -= len(fragment)
                if remaining == 0:
                    final = fragment
                else:
                    yield fragment
            if stream.read(2) != b'\r\n':
                raise Failure(400, 'invalid chunk delimiter')
    except OSError as error:
        raise Failure(400, 'interrupted upload') from error
    raise Failure(413, 'chunk count')


class OrdinaryFinderFiles(FinderLocalFiles):
    @property
    def supports_streaming(self):
        return getattr(self.device, 'read_window_size', CHUNK) > CHUNK

    def stream_with_request_id(self, node, offset, count, cancel, request_id):
        # Never reuse a completed response. A simultaneous range can join
        # a still-pending USB read in the personal device service.
        native = node.identity.handle <= 0xFFFFFFFF
        window = self.device.read_window_size if native else CHUNK
        # Open each range with one window. Only sustained reads on a
        # negotiated binary worker may amortize USB metadata round trips.
        maximum = getattr(self.device, 'read_batch_windows', 1) if native else 1
        waiting = getattr(self.device, "directory_waiting", None) if maximum > 1 else None
        # Keep a single call within 250 ms at the raw link rate. Actual
        # throughput below the nominal speed trims subsequent batches.
        rate = getattr(self.device, 'usb_rate', None)
        if rate:
            maximum = min(maximum, max(1, rate // (32 * window)))
        batch = 1
        end = offset + count
        read = self.read
        resume = getattr(self.device, 'resume_read', read) if native else read
        while offset < end:
            cancel.check()
            if not self.current(node):
                raise Failure(409, 'stale Finder identity')
            # A single window cannot yield any sooner. Avoid taking the
            # directory cache lock for every small Finder range request.
            if batch > 1 and end - offset > window and waiting is not None and waiting():
                batch = 1
            length = min(window * batch, end - offset)
            adapt = maximum > 1 and offset + length < end
            if adapt:
                started = monotonic()
            data = read(node, offset, length, cancel)
            if adapt:
                # Keep a slow responder interruptible between native calls.
                elapsed = monotonic() - started
                if elapsed > .25:
                    batch = max(1, batch // 2)
                elif elapsed <= .125:
                    batch = min(maximum, batch * 2)
            if len(data) != length:
                raise Failure(502, 'native read window length')
            if offset + length == node.size and resume(node, node.size, 1, cancel):
                raise Failure(502, 'native read window EOF')
            view = memoryview(data)
            for start in range(0, len(view), CHUNK):
                cancel.check()
                yield view[start:start + CHUNK]
            del view, data
            offset += length
            read = resume
        if count == 0 and offset == node.size and self.read(node, offset, 1, cancel):
            raise Failure(502, 'native empty file EOF')


class FinderOrdinaryStreamingHandler(FinderLocks, NativeStreamingHandler):
    files_type = OrdinaryFinderFiles
    lock_handoff_wait = 0.5

    def __init__(self, *args, **kwargs):
        super().__init__(*args, **kwargs)
        self._native_mutation = Lock()

    def dispatch_request(self, stream, request, cancel):
        if request.method != 'PUT':
            return super().dispatch_request(stream, request, cancel)
        if not compare_digest(request.headers.get('authorization', '').encode(), self.authorization.encode()):
            return self.handle(request, cancel)
        encoding = request.headers.get('transfer-encoding')
        if encoding is not None and (encoding.lower() != 'chunked' or 'content-length' in request.headers):
            raise Failure(400, 'ambiguous transfer framing')
        length = request.headers.get('x-expected-entity-length' if encoding else 'content-length')
        if length is None:
            raise Failure(411, 'upload length required')
        if not UPLOAD_LENGTH.fullmatch(length):
            raise Failure(400, 'invalid upload length')
        size = int(length)
        require_upload_size(size, getattr(self.metadata, 'finder_upload_limit', MAX_UPLOAD))
        fragments = finder_chunks(stream, size) if encoding else upload_chunks(stream, size)
        if encoding and size == 0:
            # Empty Finder opens are local placeholders; validate framing anyway.
            for _ in fragments:
                raise Failure(400, 'nonempty zero-length upload')
        token = self._body.set((fragments, size))
        try:
            return self.handle(request, cancel)
        finally:
            self._body.reset(token)

    def _handle(self, request):
        if request.method not in WRITE_METHODS | {'LOCK', 'UNLOCK'}:
            return super()._handle(request)
        source = self._parts(request.resource_path or request.target)
        target = request.headers.get('destination')
        destination = self._parts(target) if request.method == 'MOVE' and target else ()
        auxiliary = (source and FinderLocalFiles.sidecar(source[-1]) and request.method != 'MKCOL'
                     and (request.method != 'MOVE' or destination and FinderLocalFiles.sidecar(destination[-1])))
        # A bodyless LOCK only refreshes an existing exact URL and token.
        # FinderLocks validates both under the lease gate. Acquiring a new
        # lock, unlocking or mutating still needs native admission.
        refresh = request.method == 'LOCK' and not request.body
        if auxiliary or refresh:
            return super()._handle(request)
        if not self._native_mutation.acquire(blocking=False):
            raise Failure(409, 'another Finder mutation is active')
        try:
            return super()._handle(request)
        finally:
            self._native_mutation.release()

    def _require_new_native_destination(self, parent, name, no_replace):
        existing = self.metadata.destination(parent, name)
        if existing is not None and existing.identity.handle <= 0xFFFFFFFF:
            raise Failure(412 if no_replace == '*' else 501, 'native replacement is unavailable')

    def _put(self, request, parent, name, no_replace, cancel):
        self._require_new_native_destination(parent, name, no_replace)
        if FinderLocalFiles.sidecar(name) or self._body.get(None) is None:
            return super()._put(request, parent, name, no_replace, cancel)
        # The native mutation gate remains held, so only local sidecar
        # operations can proceed while Finder is still sending the file.
        self._lease_gate.release()
        try:
            return super()._put(request, parent, name, no_replace, cancel)
        finally:
            self._lease_gate.acquire()


class FinderOrdinaryStreamingServer(SyntheticDAVServer):
    handler_type = FinderOrdinaryStreamingHandler


class FinderOrdinaryUSBHandler(FinderOrdinaryStreamingHandler):
    """For a separately authorized ordinary-file worker with a bounded USB scope."""
    device_type = GuardedUSBDevice


class FinderOrdinaryUSBServer(SyntheticDAVServer):
    handler_type = FinderOrdinaryUSBHandler
