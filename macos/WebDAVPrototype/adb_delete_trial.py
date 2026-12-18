"""Private, explicitly approved single-file deletion over the authenticated ADB DAV mount."""
from contextlib import contextmanager
from dataclasses import dataclass
from hashlib import sha256
import re
from secrets import token_hex
from shlex import quote
from threading import Event, Lock
from time import monotonic

from adb_finder import ADBFinderServer, ReadOnlyADBHandler, STAT
from finder_ordinary_streaming import OrdinaryFinderFiles
from finder_write_dav import FinderLocalFiles, name_key
from webdav import (ALLOW, Cancel, Failure, MUTATING, Node, Response, State,
                    href, path_parts, read_request_body, read_request_head)

STAMP = STAT + '|%y|%z'
REQUEST_SECONDS = 22
DUPLICATE_SECONDS = 3
MTP_DELETE_LIMIT = 4 * 1024 * 1024
OWNER_USER = '[ "$(am get-current-user)" = 0 ] || exit 42; '


@dataclass(frozen=True)
class Selection:
    ticket: str
    path: tuple[str, ...]
    parent: Node
    file: Node
    stamp: str
    binding: tuple | None = None


class DeleteTrialHandler(ReadOnlyADBHandler):
    def __init__(self, device, *, authorization, authority):
        if not authorization:
            raise ValueError('trial requires authenticated loopback')
        super().__init__(device, authorization=authorization, authority=authority)
        self._lock = Lock()
        self._readers = {}
        self._outcome = 'unarmed'
        self._selection = None
        self._deadline = 0
        self._decision = None
        self._decision_ready = Event()
        self._last_path = None
        self._retry_after = 0

    @property
    def outcome(self):
        with self._lock:
            return self._outcome

    def status_fields(self):
        with self._lock:
            status = {'deleteTrialOutcome': self._outcome}
            if self._outcome == 'awaiting-confirmation' and self._decision is None:
                remaining = self._deadline - monotonic()
                if remaining > 0:
                    selection = self._selection
                    status['deleteTrialPending'] = dict(
                        ticket=selection.ticket, name=selection.file.name,
                        path=self.metadata._source(selection.path), size=selection.file.size,
                        seconds=remaining)
            # Finder updates its own mount on a successful DELETE. Do not
            # request a parent scan on the app's confirmation polling path.
            return status

    def _snapshot(self, path, cancel):
        device = self.metadata
        parent = device.resolve(path[:-1])
        if not parent.directory:
            raise Failure(409, 'selected parent is not a directory')
        listing = device.children(parent)
        if listing.state is not State.COMPLETE:
            raise Failure(409, 'selected file listing unavailable')
        matches = [node for node in listing.entries if name_key(node.name) == name_key(path[-1])]
        if len(matches) != 1 or matches[0].name != path[-1] or matches[0].directory:
            raise Failure(409, 'selected file is missing, a directory, or ambiguous')
        file = device.resolve(path)
        if (file.directory or matches[0].size != file.size
                or matches[0].content_key[1].split()[-1] != file.content_key[1].split()[-1]):
            raise Failure(409, 'selected file changed during listing')
        source = device._source(path)
        stamp = device._remote(device._guard(source) +
                               f'[ ! -L "$p" ] && [ -f "$p" ] && stat -c {quote(STAMP)} -- "$p" || exit 42',
                               256, timeout=4).decode('ascii', errors='replace').strip()
        if (stamp.partition('|')[0] != file.content_key[1]
                or not re.fullmatch(r'[^|]+(?:\|[0-9 TtZz:+.\-]{15,48}){2}', stamp)):
            raise Failure(409, 'selected file identity could not be verified')
        return parent, file, stamp, None

    def control(self, command):
        """A decision applies only to the live request on the app-owned pipe."""
        action, _, ticket = command.rstrip(b'\n').partition(b' ')
        if action not in (b'APPROVE', b'DENY') or not re.fullmatch(rb'[a-f0-9]{32}', ticket):
            return {'error': 'Invalid deletion decision.'}
        with self._lock:
            if self._outcome == 'expired':
                return {'expired': True}
            if (self._outcome != 'awaiting-confirmation' or self._selection.ticket.encode('ascii') != ticket
                    or self._decision is not None):
                return {'error': 'Finder’s deletion request has changed.'}
            if monotonic() >= self._deadline:
                return {'expired': True}
            self._decision = action == b'APPROVE'
            self._decision_ready.set()
            return {'accepted': True}

    def check_pending_session(self):
        self.metadata.session_state.check()

    def _wait_for_approval(self, cancel):
        while True:
            cancel.check()
            self.check_pending_session()
            with self._lock:
                remaining = self._deadline - monotonic()
                if remaining <= 0:
                    return 'expired'
                if self._decision is not None:
                    if self._decision:
                        self._outcome = 'in-progress'
                        return None
                    return 'canceled'
            self._decision_ready.wait(min(.1, remaining))

    @contextmanager
    def object_lease(self, node, cancel):
        path = node.content_key[0]
        with self._lock:
            if self._outcome in ('awaiting-confirmation', 'in-progress') and self._selection.path == path:
                raise Failure(409, 'selected file deletion is in progress')
            self._readers[path] = self._readers.get(path, 0) + 1
        try:
            yield
        finally:
            with self._lock:
                self._readers[path] -= 1
                if not self._readers[path]:
                    del self._readers[path]

    def _commit_guard(self, selection):
        return ""

    def _command(self, selection):
        parent = self.metadata._source(selection.path[:-1])
        directory_fingerprint = selection.parent.content_key[1]
        return (
            f'cd -P {quote(parent)} && [ "$(pwd -P)" = {quote(parent)} ] || exit 42; '
            f'[ "$(stat -c {quote(STAT)} -- .)" = {quote(directory_fingerprint)} ] || exit 42; '
            f'name={quote("./" + selection.path[-1])}; '
            f'{self._commit_guard(selection)}'
            '[ ! -L "$name" ] && [ -f "$name" ] && '
            f'[ "$(stat -c {quote(STAMP)} -- "$name")" = {quote(selection.stamp)} ] || exit 42; '
            # A pathname replacement can still race unlink. Never force,
            # recurse, fall back, or reuse an approval.
            'rm -- "$name" || exit 43; '
            f'[ "$(pwd -P)" = {quote(parent)} ] && [ ! -e "$name" ] && [ ! -L "$name" ] || exit 43; '
            "printf 'removed\\n'"
        )

    def _delete(self, target, cancel):
        # WebDAVFS can leave apostrophes and other URI pchars unescaped.
        # Compare the exact decoded UTF-8 names, never normalized aliases.
        if target.endswith('/'):
            raise Failure(403, 'directory deletion is disabled')
        path = path_parts(target)
        if (len(path) < 2 or path[0] != 'Phone' or any(not part.isprintable() for part in path)
                or FinderLocalFiles.sidecar(path[-1]) or len(href(path, False)) > 4000):
            raise Failure(403, 'only individual shared-storage files may be deleted')
        with self._lock:
            now = monotonic()
            if (self._outcome in ('checking', 'awaiting-confirmation', 'in-progress', 'unknown')
                    or (self._last_path == path and now < self._retry_after)):
                raise Failure(409, 'another deletion is active, repeated, or unresolved')
            if self._readers.get(path):
                raise Failure(409, 'selected file is being read')
            self._outcome = 'checking'
            self._deadline = now + REQUEST_SECONDS
            self._decision = None
            self._decision_ready.clear()
        outcome = 'rejected'
        try:
            cancel.check()
            if not self.metadata.connected():
                raise Failure(503, 'ADB USB transport changed')
            with self.metadata.request_context(cancel):
                snapshot = self._snapshot(path, cancel)
                selection = Selection(token_hex(16), path, *snapshot)
                if monotonic() >= self._deadline:
                    outcome = 'expired'
                    raise Failure(409, 'file request expired during verification')
                with self._lock:
                    if self._readers.get(path):
                        raise Failure(409, 'selected file is being read')
                    self._selection = selection
                    self._outcome = 'awaiting-confirmation'
                refusal = self._wait_for_approval(cancel)
                if refusal:
                    outcome = refusal
                    raise Failure(403, 'file deletion was not approved')
                cancel.check()
                if not self.metadata.connected():
                    raise Failure(503, 'ADB USB transport changed')
                if self._snapshot(path, cancel) != snapshot:
                    raise Failure(409, 'approved file or parent changed')
                cancel.check()
                if monotonic() >= self._deadline:
                    outcome = 'expired'
                    raise Failure(409, 'file approval expired during verification')
                outcome = 'unknown'
                try:
                    receipt = self.metadata._remote(self._command(selection), 8, cancel, timeout=4)
                except Failure as error:
                    if error.status == 409:
                        outcome = 'rejected'
                        raise
                    raise Failure(503, 'deletion outcome unknown; check the phone; do not retry') from error
                if receipt != b'removed\n':
                    raise Failure(503, 'deletion outcome unknown; check the phone; do not retry')
                self._removed(selection)
                outcome = 'deleted'
                return Response(204)
        except ProofExpired:
            outcome = 'expired'
            raise
        finally:
            with self._lock:
                self._selection = None
                self._outcome = outcome
                self._last_path = path
                self._retry_after = monotonic() + DUPLICATE_SECONDS

    def _removed(self, selection):
        pass

    def delete_request(self, request, cancel):
        if (request.headers.get('depth') not in (None, '0')
                or request.headers.get('content-length', '0') != '0'
                or any(header.startswith('if-') or header in
                       ('transfer-encoding', 'if', 'range', 'destination', 'overwrite', 'lock-token')
                       for header in request.headers)):
            raise Failure(400, 'unsupported delete request framing or conditions')
        return self._delete(request.target, cancel or Cancel())

    def dispatch(self, stream, cancel=None, *, allow_upload_streaming=None, on_request_line=None):
        request = read_request_head(stream, self.authority, on_request_line)
        if request is None:
            return None
        challenge = self.authentication_failure(request)
        if challenge is not None:
            return challenge
        if request.method in MUTATING:
            if request.method != 'DELETE':
                raise Failure(403, 'other writes are disabled')
            return self.delete_request(request, cancel)
        response = self.handle(read_request_body(stream, request), cancel)
        if request.method == 'OPTIONS' and response.status == 200:
            # Class 1 forces WebDAVFS read-only. Only the private trial mount
            # advertises Class 2 compatibility. LOCK is rejected.
            response.headers.update({'DAV': '1, 2', 'Allow': ALLOW + ', DELETE'})
        return response


class MTPBackedDeleteTrialHandler(DeleteTrialHandler):
    """MTP selects and independently reads the target. Only ADB can unlink it."""

    def __init__(self, device, finder):
        super().__init__(device, authorization=finder.authorization, authority=finder.authority)
        self.finder = finder

    def check_pending_session(self):
        super().check_pending_session()
        self.finder.metadata.device._check_available()

    def _snapshot(self, path, cancel):
        # Do not translate work-profile, secondary-volume or Android-private
        # paths to the owner shared-storage namespace.
        if path[1].casefold() == 'android':
            raise Failure(403, 'only owner shared-storage files can be deleted')
        self.metadata._remote(OWNER_USER, 0, cancel, timeout=3)
        finder = self.finder
        device = finder.metadata.device
        with device.request_context(cancel):
            source = finder.resolve(path)
        key = device.hybrid_key(source)
        if (not key or source.directory or source.size is None or not 0 < source.size <= MTP_DELETE_LIMIT
                or tuple(node.name for node in key[1]) != path[1:]):
            raise Failure(409, 'ADB-assisted MTP deletion requires an exact primary-storage file of 1 byte to 4 MiB')
        parent, file, stamp, _ = super()._snapshot(path, cancel)
        # Some MTP devices omit the time zone. Compare only a usable date;
        # exact names, sizes, MTP handles and both content hashes are mandatory.
        if file.size != source.size or (source.modified and file.modified != source.modified):
            raise Failure(409, 'ADB and MTP file metadata differ')

        # Call the native reader directly. A Hybrid GET might come from ADB
        # and would not be independent evidence of what Finder selected.
        proof_cancel = UnlinkProofCancel(cancel, self._deadline)
        mtp = OrdinaryFinderFiles.stream_with_request_id(
            finder.metadata, source, 0, source.size, proof_cancel, None)
        adb = self.metadata.stream_with_request_id(file, 0, file.size, proof_cancel, None)
        digest = self._digest(mtp, source.size, proof_cancel)
        if (self._digest(adb, file.size, proof_cancel) != digest
                or device.hybrid_key(source) != key):
            raise Failure(409, 'ADB and MTP file identity or contents differ')
        self.check_pending_session()
        if not self.metadata.connected():
            raise Failure(503, 'ADB USB transport changed during file verification')
        return parent, file, stamp, (key, digest)

    @staticmethod
    def _digest(chunks, size, cancel):
        digest, count = sha256(), 0
        for chunk in chunks:
            cancel.check()
            count += len(chunk)
            if count > size:
                raise Failure(409, 'MTP/ADB verification read too many bytes')
            digest.update(chunk)
        if count != size:
            raise Failure(409, 'MTP/ADB verification read was incomplete')
        return digest.hexdigest()

    def _commit_guard(self, selection):
        _, digest = selection.binding
        # Recheck the digest inside the final command. The existing regular
        # file and nanosecond stat guards still run directly before unlink.
        return (OWNER_USER + 'set -o pipefail; [ ! -L "$name" ] && [ -f "$name" ] && '
                f'[ "$(head -c {selection.file.size + 1} < "$name" | sha256sum)" = '
                f'{quote(digest + "  -")} ] || exit 42; ')

    def _removed(self, selection):
        key, _ = selection.binding
        self.finder.metadata.device.invalidate_external_delete(key[1])


class ProofExpired(Failure):
    def __init__(self):
        super().__init__(409, 'MTP/ADB file verification expired')


class UnlinkProofCancel:
    def __init__(self, cancel, deadline):
        self.cancel = cancel
        self.deadline = deadline

    def check(self):
        self.cancel.check()
        if monotonic() >= self.deadline:
            raise ProofExpired()


class DeleteTrialServer(ADBFinderServer):
    handler_type = DeleteTrialHandler
