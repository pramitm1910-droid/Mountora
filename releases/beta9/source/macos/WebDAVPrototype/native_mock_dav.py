"""Authenticated candidate wired to the Swift MTP stack's mock USB worker."""
import base64
import hmac
from contextlib import contextmanager
import json
from pathlib import Path
import struct
import subprocess
import sys
from tempfile import TemporaryFile
from threading import Lock

from email.utils import formatdate
from beta_session_state import BetaSessionState, StopReason
from synthetic_streaming_dav import StreamingWriteHandler, SyntheticDAVServer
from webdav import CHUNK, Failure, Identity, Listing, Node, State, safe_name

MAX_UPLOAD = (1 << 32) - 14
MAX_PAYLOAD = (1 << 63) - 1  # Match signed file offsets.
MAX_CHUNKED_SPOOL = 16 * 1024 * 1024
MAX_REPLY = 256 * 1024
ORDINARY_WINDOW = 512 * 1024
MAX_BATCH_WINDOWS = 4
ORDINARY_REPLY = 768 * 1024
PERSONAL_REPLY = 12 * 1024 * 1024
RECONNECT_GUIDANCE = ('Transfer outcome uncertain. Eject the Finder volume if present, unplug the phone, '
                      'then reconnect it unlocked in File Transfer mode. Check the affected files '
                      'before retrying. MacdroidBridge will not retry or delete them automatically.')


def require_upload_size(size, limit):
    if type(size) is not int or not 0 <= size <= MAX_PAYLOAD:
        reason = 'Upload size exceeds the supported file-offset range.'
        capability = 'file-offset-range'
    elif size > limit:
        reason = f'Uploads above {limit} bytes are unverified for this storage.'
        capability = 'large-upload-unverified'
    else:
        return
    raise Failure(413, reason, {'Content-Type': 'text/plain; charset=utf-8',
                                'X-Macdroid-Capability': capability}, reason.encode())


class UploadSource:
    def __init__(self, chunks, cancel, session=None, *, coalesce=False):
        self.coalesce = coalesce
        self.chunks = iter(chunks)
        self.cancel = cancel
        self.session = session
        self.pending = b''
        self.error = None

    def pull(self, limit):
        # Each personal worker request is bounded by the declared remaining
        # length. Combine short WebDAVFS fragments without reading past it.
        data = self._fragment(limit)
        if not self.coalesce or not data or len(data) == limit:
            return data
        block = bytearray(data)
        while len(block) < limit:
            data = self._fragment(limit - len(block))
            if not data:
                return b''
            block.extend(data)
        return bytes(block)

    def check(self):
        try:
            if self.session is not None:
                self.session.check()
            if self.cancel is not None:
                self.cancel.check()
            return True
        except (Failure, OSError) as error:
            self.error = error if isinstance(error, Failure) else Failure(400, 'upload interrupted')
            return False

    def _fragment(self, limit):
        try:
            if self.session is not None:
                self.session.check()
            if self.cancel is not None:
                self.cancel.check()
            if not self.pending:
                try:
                    self.pending = next(self.chunks)
                except StopIteration as error:
                    raise Failure(400, 'upload ended before declared length') from error
                if type(self.pending) is not bytes or not 0 < len(self.pending) <= CHUNK:
                    raise Failure(400, 'invalid content fragment')
            if self.cancel is not None:
                self.cancel.check()
            result, self.pending = self.pending[:limit], self.pending[limit:]
            return result
        except (Failure, OSError) as error:
            self.error = error if isinstance(error, Failure) else Failure(400, 'upload interrupted')
            return b''


class NativeMockDevice:
    def __init__(self, worker, *, mode='atomic', chunked_spool_limit=MAX_CHUNKED_SPOOL):
        if not 0 <= chunked_spool_limit <= MAX_CHUNKED_SPOOL:
            raise ValueError('invalid chunked spool bound')
        process = subprocess.Popen([str(Path(worker).resolve(strict=True)), mode],
                                   stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                   stderr=subprocess.DEVNULL)
        self._connect(process, chunked_spool_limit, expect_mock=True)
        self.atomic_editor_save = mode == "atomic"

    def _connect(self, process, chunked_spool_limit, *, expect_mock, session_token=None, control_output=None):
        self._lock = Lock()
        self._expect_mock = expect_mock
        self._generation = None
        self._revision = -1
        self._metadata = ({}, {})
        self._root_handle = None
        self._storage = None
        self._quarantined = False
        self.session_state = BetaSessionState()
        self.reconnect_required = False
        self._spool_limit = chunked_spool_limit
        self._spool_lock = Lock()
        self.peak_spool = 0
        self.upload_pulls = 0
        self._process = process
        self.read_window_size = CHUNK
        self._binary_read = False
        self.read_batch_windows = 1
        self._reply_limit = MAX_REPLY
        self._control_output = process.stdout if control_output is None else control_output
        try:
            hello = self._rpc('hello')
            if hello.get('mock') is not expect_mock or self._quarantined:
                raise Failure(503, 'unexpected or unavailable worker')
            if not expect_mock and not hmac.compare_digest(
                    hello.get('sessionToken', '').encode(), session_token.encode()):
                raise Failure(503, 'guarded worker identity mismatch')
            self.finder_upload_limit = self._upload_limit = MAX_UPLOAD
            if expect_mock and hello.get('sentinelUpload') is True:
                limit = hello.get('sentinelUploadLimit', hello.get('experimentalUploadLimit'))
                if type(limit) is not int or not MAX_UPLOAD < limit <= MAX_PAYLOAD:
                    raise Failure(503, 'invalid large-upload limit from mock worker')
                self.finder_upload_limit = self._upload_limit = limit
            if not expect_mock and hello.get('ordinaryReadWindow') == ORDINARY_WINDOW:
                self._binary_read = hello.get('personalStorage') is True and hello.get('binaryRead') is True
                self.read_window_size = ORDINARY_WINDOW
                batch = hello.get('readBatchWindows')
                if self._binary_read and type(batch) is int and 1 < batch <= MAX_BATCH_WINDOWS:
                    self.read_batch_windows = batch
                self._reply_limit = PERSONAL_REPLY if hello.get('personalStorage') is True else ORDINARY_REPLY
        except BaseException:
            self.close()
            raise

    def close(self):
        self.session_state.stop(StopReason.CLOSED)
        process = self._process
        if not process.stdin.closed:
            process.stdin.close()
        try:
            process.wait(timeout=3)
        except subprocess.TimeoutExpired:
            if not getattr(self, '_retain_usb_on_close_timeout', False):
                process.kill()
                process.wait()
            else:
                # The native worker retains its inherited USB lease until
                # the interrupt completion has drained.
                print('USB worker closing with resources retained', file=sys.stderr, flush=True)
        self._control_output.close()
        if process.stdout is not None and process.stdout is not self._control_output:
            process.stdout.close()

    @contextmanager
    def _exclusive(self, *, diagnostics=False, wait=0):
        if not self._lock.acquire(timeout=wait):
            raise Failure(409, 'native transaction active')
        try:
            if not diagnostics:
                self._check_available()
            yield
        finally:
            self._lock.release()

    def mark_uncertain_save(self):
        self.reconnect_required = True
        self.stop_admission(StopReason.UNCERTAIN_WRITE)

    def stop_admission(self, reason):
        self.session_state.stop(reason)
        self._quarantined = True

    def snapshot_status(self):
        if self._process.poll() is not None:
            current = self.session_state.snapshot()['state']
            if current == 'ready':
                self.stop_admission({0: StopReason.CLOSED, 44: StopReason.USB_LOST}.get(self._process.returncode, StopReason.WORKER_EXIT))
        return self.session_state.snapshot()

    def _check_available(self):
        if self.snapshot_status()['state'] != 'ready':
            raise self._recovery_failure()

    def _rpc(self, method, *, source=None, listing_batch=None, **fields):
        try:
            line = json.dumps(dict(method=method, **fields), ensure_ascii=True).encode() + b'\n'
            if len(line) >= 4096:
                raise Failure(400, 'worker command too large')
            self._process.stdin.write(line)
            self._process.stdin.flush()
            while True:
                limit = self._reply_limit if method == 'list' and listing_batch is None else min(self._reply_limit, 1536 * 1024)
                packet = self._control_output.readline(limit + 1)
                if not packet.endswith(b'\n') or len(packet) > limit:
                    raise ValueError('invalid worker reply framing')
                reply = json.loads(packet)
                if type(reply) is not dict:
                    raise ValueError('invalid worker reply type')
                if 'rows' in reply and listing_batch is not None:
                    try:
                        listing_batch(reply)
                    except Exception:
                        self._process.stdin.write(b'cancel\n')
                        self._process.stdin.flush()
                        final = self._control_output.readline(limit + 1)
                        if not final.endswith(b'\n') or len(final) > limit:
                            raise ValueError('incomplete directory cancellation')
                        terminal = json.loads(final)
                        if (type(terminal) is not dict or 'rows' in terminal or terminal.get('directory') != fields['parent']
                                or terminal.get('status') != 400 or terminal.get('quarantined') is not False
                                or terminal.get('generation') != self._generation):
                            raise ValueError('invalid directory cancellation acknowledgement')
                        raise
                    self._process.stdin.write(b'continue\n')
                    self._process.stdin.flush()
                    continue
                if 'uploadAllocated' in reply:
                    handle = reply['uploadAllocated']
                    on_allocated = getattr(self, 'on_trial_allocation', None)
                    if (method != 'put' or source is None or on_allocated is None
                            or type(handle) is not int or not 0 < handle < 0xffffffff):
                        raise ValueError('unexpected MTP allocation signal')
                    on_allocated(handle)
                    continue
                if 'uploadDataSent' in reply:
                    sent, handle = reply['uploadDataSent'], reply.get('handle')
                    on_data_sent = getattr(self, 'on_trial_data_sent', None)
                    if (method != 'put' or source is None or on_data_sent is None
                            or type(handle) is not int or not 0 < handle < 0xffffffff
                            or type(sent) is not int or not 0 < sent <= CHUNK):
                        raise ValueError('unexpected MTP data signal')
                    on_data_sent(handle, sent)
                    continue
                if reply.get('checkUpload') is True:
                    if method != 'put' or source is None:
                        raise ValueError('unexpected upload check')
                    self._process.stdin.write(b'\x01' if source.check() else b'\x00')
                    self._process.stdin.flush()
                    continue
                if 'pull' not in reply:
                    break
                requested = reply['pull']
                if source is None or type(requested) is not int or not 0 < requested <= CHUNK:
                    raise ValueError('invalid worker pull')
                self.upload_pulls += 1
                data = source.pull(requested)
                self._process.stdin.write(struct.pack('<I', len(data)) + data)
                self._process.stdin.flush()
                self.session_state.forwarded(len(data))
            if (method == 'list' and reply.get('directoryLimit') is True and reply.get('status') == 507
                    and reply.get('directory') == fields['parent'] and reply.get('quarantined') is True):
                self.reconnect_required = True
                self.stop_admission(StopReason.WORKER_EXIT)
                raise Failure(507, 'Android directory exceeds supported size',
                              {'X-MacdroidBridge-Recovery': 'reconnect'})
            if method == 'read' and self._binary_read and reply.get('status') == 200:
                count = reply.get('binaryCount')
                bound = self.read_window_size * self.read_batch_windows
                if type(count) is not int or not 0 <= count <= min(fields['count'], bound):
                    raise ValueError('invalid binary count')
                data = self._control_output.read(count)
                if len(data) != count:
                    raise ValueError('short binary window')
                reply['data'] = data
            self.reconnect_required |= reply.get('reconnectRequired') is True
            if self.reconnect_required:
                self.stop_admission(StopReason.UNCERTAIN_WRITE if method in ('put', 'move', 'mkdir', 'delete')
                                    else StopReason.USB_LOST)
            self._apply(reply)
        except (KeyError, TypeError, ValueError, OSError) as error:
            self._quarantined = True
            self.reconnect_required |= method in ('put', 'move', 'mkdir', 'delete')
            self.stop_admission(StopReason.UNCERTAIN_WRITE if method in ('put', 'move', 'mkdir', 'delete')
                                else StopReason.WORKER_EXIT)
            raise self._recovery_failure() from error
        if method not in ('hello', 'stats') and self._quarantined:
            raise self._recovery_failure()
        if source is not None and source.error is not None:
            raise source.error
        if method == 'put' and not self._expect_mock:
            reasons = {
                413: 'Android rejected this upload size on the destination storage.',
                428: 'Approve the next unverified large upload in the Mountora menu.',
                507: 'Android reported insufficient or unverifiable free space for this upload.',
            }
            if (reason := reasons.get(reply['status'])) is not None:
                raise Failure(reply['status'], reason, {'Content-Type': 'text/plain; charset=utf-8'}, reason.encode())
        if reply['status'] != 200:
            raise Failure(reply['status'], 'native request failed')
        return reply

    def _apply(self, reply):
        generation, revision = reply['generation'], reply['revision']
        if self._generation not in (None, generation) or revision < self._revision:
            raise ValueError('stale worker state')
        self._generation = generation
        self._revision = revision
        if self._root_handle is None:
            self._root_handle = reply['rootHandle']
            self._storage = reply['storage']
            if not 0 < self._root_handle < 0xFFFFFFFF or not 0 < self._storage < 0xFFFFFFFF:
                raise ValueError('invalid worker scope')
        self._quarantined |= reply['quarantined']
        if 'objects' not in reply:
            return
        if len(reply['objects']) > 128:
            raise ValueError('native fixture listing exceeds limit')
        identity = lambda handle: Identity(generation, 'candidate-usb', self._storage, handle)
        root = self._root_handle
        nodes = {0: Node(identity(0), 'Android', True), root: Node(identity(root), 'Phone', True)}
        parents = {0: (root,), root: ()}
        for item in reply['objects']:
            handle, parent = item['handle'], item['parent']
            if handle in nodes or not 0 < handle < 0xFFFFFFFF or parent < 1:
                raise ValueError('invalid fixture object identity')
            directory = item['format'] == 0x3001
            name = safe_name(item['name'])
            size = None if directory else item['size']
            readable = item.get('readable', self._expect_mock) is True and size is not None
            # Mock object handles are immutable content generations. Keep
            # their creation date stable across unrelated directory refreshes.
            modified = None
            if self._expect_mock and not directory:
                previous = self._metadata[0].get(handle)
                modified = (previous.modified if previous and previous.size == size
                            else formatdate(usegmt=True))
            nodes[handle] = Node(identity(handle), name, directory, size,
                                 'candidate-usb' if readable else None, modified=modified, format=item['format'])
            parents[parent] = parents.get(parent, ()) + (handle,)
        if any(parent not in nodes or not nodes[parent].directory for parent in parents):
            raise ValueError('invalid fixture parent')
        self._metadata = nodes, parents

    def _recovery_failure(self):
        state = self.session_state.snapshot()['state']
        reconnect = self.reconnect_required or state in (StopReason.USB_LOST, StopReason.USB_MODE,
                                                         StopReason.LOCKED, StopReason.SLEEP)
        reason = 'Finder session unavailable'
        if reconnect:
            reason = (RECONNECT_GUIDANCE if state == StopReason.UNCERTAIN_WRITE else
                      'Connection interrupted. Eject the Finder volume and reconnect the unlocked phone in File Transfer mode.')
        return Failure(503, reason, {'X-MacdroidBridge-Recovery': 'reconnect'} if reconnect else {})

    def root(self):
        self._check_available()
        if self._quarantined:
            raise self._recovery_failure()
        return self._metadata[0][0]

    def current(self, node):
        return not self._quarantined and self._metadata[0].get(node.identity.handle) == node

    def children(self, node):
        nodes, parents = self._metadata
        if self._quarantined or nodes.get(node.identity.handle) != node or not node.directory:
            raise Failure(409, 'stale native directory')
        entries = tuple(nodes[handle] for handle in parents.get(node.identity.handle, ()))
        return Listing(State.COMPLETE if entries else State.EMPTY_SUCCESS, entries)

    def destination(self, parent, name):
        safe_name(name)
        matches = [item for item in self.children(parent).entries if item.name.casefold() == name.casefold()]
        if len(matches) > 1:
            raise Failure(409, 'ambiguous native name')
        return matches[0] if matches else None

    def _require_child(self, parent, node):
        if node.identity.handle in (0, self._root_handle) or node not in self.children(parent).entries:
            raise Failure(409, 'stale or protected native object')

    def create_folder(self, parent, name):
        with self._exclusive():
            if self.destination(parent, name) is not None:
                raise Failure(409, 'native destination exists')
            self._rpc('mkdir', parent=parent.identity.handle, name=name)

    def delete(self, parent, node):
        with self._exclusive():
            self._require_child(parent, node)
            self._rpc('delete', parent=parent.identity.handle, handle=node.identity.handle)

    def move(self, source, node, destination, name, *, replacing=None, cancel=None):
        if cancel is not None:
            cancel.check()
        with self._exclusive():
            self._require_child(source, node)
            if self.destination(destination, name) != replacing:
                raise Failure(409, 'native destination changed')
            if cancel is not None:
                cancel.check()
            self._rpc('move', parent=source.identity.handle, handle=node.identity.handle,
                      destination=destination.identity.handle, name=name, expected=self._handle(replacing))

    @staticmethod
    def _handle(node):
        return None if node is None else node.identity.handle

    def upload(self, parent, name, chunks, *, size, cancel=None, replacing=None):
        if size is None:
            if not self._spool_lock.acquire(blocking=False):
                raise Failure(409, 'another unknown-length upload is staging')
            try:
                with TemporaryFile(mode='w+b', buffering=0) as spool:
                    size = 0
                    for chunk in chunks:
                        if cancel is not None:
                            cancel.check()
                        if len(chunk) + size > self._spool_limit:
                            raise Failure(413, 'unknown-length upload exceeds spool limit')
                        if spool.write(chunk) != len(chunk):
                            raise Failure(507, 'short spool write')
                        size += len(chunk)
                        self.peak_spool = max(self.peak_spool, size)
                    spool.seek(0)
                    return self.upload(parent, name, iter(lambda: spool.read(CHUNK), b''), size=size,
                                       cancel=cancel, replacing=replacing)
            except OSError as error:
                raise Failure(507, 'spool unavailable') from error
            finally:
                self._spool_lock.release()
        require_upload_size(size, self._upload_limit)
        with self._exclusive():
            if self.destination(parent, name) != replacing:
                raise Failure(409, 'native destination changed')
            if cancel is not None:
                cancel.check()
            self.session_state.begin_upload(size)
            try:
                self._rpc('put', parent=parent.identity.handle, name=name, size=size,
                          source=UploadSource(chunks, cancel, self.session_state,
                                              coalesce=self._binary_read), expected=self._handle(replacing))
            finally:
                self.session_state.finish_upload()

    def read(self, node, offset, count, cancel=None, *, wait=0):
        if cancel is not None:
            cancel.check()
        with self._exclusive(wait=wait):
            if cancel is not None:
                cancel.check()
            if not self.current(node):
                raise Failure(409, 'stale native file')
            reply = self._rpc('read', handle=node.identity.handle, offset=offset, count=count)
            return reply['data'] if self._binary_read else base64.b64decode(reply['data'], validate=True)

    def stats(self):
        with self._exclusive(diagnostics=True):
            return self._rpc('stats')


class NativeStreamingHandler(StreamingWriteHandler):
    device_type = NativeMockDevice


class NativeMockDAVServer(SyntheticDAVServer):
    handler_type = NativeStreamingHandler


class GuardedUSBDevice(NativeMockDevice):
    """Use an already started, authorized private worker. Never start USB here."""
    def __init__(self, process, *, session_token, control_output):
        if not isinstance(session_token, str) or not session_token.isascii() or len(session_token) < 32:
            raise ValueError('guarded USB session token required')
        self._connect(process, MAX_CHUNKED_SPOOL, expect_mock=False, session_token=session_token,
                      control_output=control_output)


    def upload(self, parent, name, chunks, *, size, cancel=None, replacing=None):
        if replacing is not None:
            raise Failure(501, 'atomic replacement is unavailable')
        if size is None:
            raise Failure(411, 'guarded hardware requires a fixed content length')
        return super().upload(parent, name, chunks, size=size, cancel=cancel, replacing=replacing)

    def move(self, source, node, destination, name, *, replacing=None, cancel=None):
        if replacing not in (None, node):
            raise Failure(501, 'atomic replacement is unavailable')
        return super().move(source, node, destination, name, replacing=replacing, cancel=cancel)


class GuardedUSBStreamingHandler(StreamingWriteHandler):
    device_type = GuardedUSBDevice


class GuardedUSBDAVServer(SyntheticDAVServer):
    handler_type = GuardedUSBStreamingHandler
