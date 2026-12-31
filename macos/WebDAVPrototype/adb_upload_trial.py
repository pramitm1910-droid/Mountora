"""Disposable Finder uploads via authorized USB ADB. No replacing publication."""
import hashlib
import errno
import os
from pathlib import Path
import re
from dataclasses import replace
from select import select
from shlex import quote
import subprocess
from tempfile import TemporaryFile
from threading import Lock
from uuid import uuid4
from time import monotonic

from adb_finder import ADBFinderServer, ReadOnlyADBHandler
from finder_ordinary_streaming import finder_chunks
from finder_write_dav import FinderLocks, SIDECAR_LIMIT, name_key
from synthetic_streaming_dav import upload_chunks
from upload_journal import NEEDS_INSPECTION, PAYLOAD_LIMIT, UploadJournal
from webdav import (ALLOW, MUTATING, Cancel, Failure, Node, Response, State,
                    path_parts, read_request_body, read_request_head, request_resource_path)

LIMIT = PAYLOAD_LIMIT
FIXTURE = re.compile(r'Mountora-Upload-[a-f0-9]{16,32}\.bin')
AGENT = '/data/local/tmp/mountora-exclusive-upload-probe'
PUBLICATION_COMMAND = 'openat(O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW)'
IDENTITY = re.compile(r'[0-9]{1,20}:[0-9]{1,20}')
SHA256 = re.compile(r'[a-f0-9]{64}')


def identity(node):
    return ':'.join(node.content_key[1].split()[-2:])


class UploadTrialHandler(ReadOnlyADBHandler):
    # Reuse the bounded DAV lock parser and token validation. These are
    # local reservations on the exact URL, never Android lock files.
    _change_lock = FinderLocks._change_lock
    _conditions = FinderLocks._conditions
    _entry = staticmethod(FinderLocks._entry)
    report_publication = staticmethod(lambda _event: None)
    parent_identity = staticmethod(identity)
    blocked_outcomes = ('inspect', 'refused', 'verified-stage-retained')
    placeholder_key = None
    upload_name = staticmethod(FIXTURE.fullmatch)
    target_guidance = 'use a uniquely named Mountora upload fixture directly in Phone/Download'

    def __init__(self, device, **kwargs):
        super().__init__(device, **kwargs)
        self._leases = {}
        self._gate = Lock()
        self._placeholder = None
        self._sidecar = None
        self._outcome = 'ready'
        self._publication_error = None
        self._received = 0
        self._size = None
        self.journal = self._new_journal()
        if self.journal.load().get('phase') in NEEDS_INSPECTION:
            self._outcome = 'inspect'

    @staticmethod
    def _new_journal():
        return UploadJournal(Path.home() / '.mountora-exclusive-upload')

    @property
    def upload_device(self):
        return self.metadata

    def _journal_key(self):
        return self.upload_device.key

    def _path(self, target):
        return path_parts(request_resource_path("PUT", target, self.authority))

    def status_fields(self):
        return dict(uploadTrialOutcome=self._outcome, uploadTrialError=self._publication_error,
                    uploadForwarded=self._received, uploadSize=self._size)

    def resolve(self, parts):
        try:
            return super().resolve(parts)
        except Failure as error:
            if error.status != 404:
                raise
            sidecar = self._sidecar
            if sidecar is not None and sidecar[0] == parts:
                size = len(sidecar[1])
            elif self._placeholder == parts:
                size = 0
            else:
                raise error
            parent = super().resolve(parts[:-1])
            return Node(parent.identity, parts[-1], False, size, self.placeholder_key)

    def _propfind_children(self, parts, node):
        children = super()._propfind_children(parts, node)
        # Finder re-enumerates Download after its zero-byte provisional PUT.
        # Show the same Mac-only reservation as an exact resource stat.
        reserved = self._placeholder
        if (reserved is not None and reserved[:-1] == parts
                and not any(name_key(name) == name_key(reserved[-1]) for name, _ in children)):
            name = reserved[-1]
            children.append((name, Node(node.identity, name, False, 0, self.placeholder_key)))
        return children

    def dispatch(self, stream, cancel=None, *, allow_upload_streaming=None, on_request_line=None):
        request = read_request_head(stream, self.authority, on_request_line)
        if request is None:
            return None
        challenge = self.authentication_failure(request)
        if challenge is not None:
            return challenge
        path = path_parts(request.resource_path) if request.resource_path != '*' else ()
        if on_request_line is not None:
            target = path[-1] if path else ''
            fixture = len(path) == 3 and path[:2] == ('Phone', 'Download') and self.upload_name(target)
            frame = ('chunked' if request.headers.get('transfer-encoding') else
                     'provisional' if request.headers.get('content-length') == '0' else
                     'fixed' if 'content-length' in request.headers else 'none')
            on_request_line(dict(scope='fixture' if fixture else 'other', upload_frame=frame))
        reserved = self._placeholder
        sidecar = self._sidecar
        if (reserved and path == (*reserved[:-1], '._' + reserved[-1])) or (sidecar and path == sidecar[0]):
            if request.method == 'PUT' and reserved is not None:
                if allow_upload_streaming is not None:
                    allow_upload_streaming()
                data = read_request_body(stream, request).body
                if len(data) > SIDECAR_LIMIT:
                    raise Failure(413, 'Finder metadata limit')
                self._sidecar = (path, data)
                return Response(201)
            if request.method in ('GET', 'HEAD') and sidecar:
                return Response(200, body=sidecar[1], head=request.method == 'HEAD')
        if request.method == 'GET' and reserved and path == reserved:
            with self.metadata.request_context(cancel):
                try:
                    super().resolve(path)
                except Failure as error:
                    if error.status == 404:
                        return Response(200)
                    raise
        if request.method not in MUTATING:
            response = self.handle(read_request_body(stream, request), cancel)
            if request.method == 'OPTIONS' and response.status == 200:
                response.headers.update({'DAV': '1, 2', 'Allow': ALLOW + ', PUT, LOCK, UNLOCK'})
            return response
        if request.method not in ('PUT', 'LOCK', 'UNLOCK'):
            raise Failure(403, 'only new-file uploads are enabled')
        if (len(path) != 3 or path[:2] != ('Phone', 'Download') or request.resource_path.endswith('/')
                or any(not piece.isprintable() for piece in path) or not self.upload_name(path[-1])):
            raise Failure(403, self.target_guidance)
        if not self._gate.acquire(blocking=False):
            raise Failure(409, 'one upload at a time')
        cancel = cancel or Cancel()
        try:
            self._leases = {token: lease for token, lease in self._leases.items() if lease.expires > monotonic()}
            if request.method != 'PUT':
                if request.method == 'LOCK':
                    with self.metadata.request_context(cancel):
                        self._target(path)
                    if self._leases and request.headers.get('if') is None:
                        raise Failure(409, 'one upload reservation at a time')
                    request = replace(request, headers={**request.headers, 'depth': '0'})
                return self._change_lock(read_request_body(stream, request), path)

            if self._outcome in self.blocked_outcomes:
                raise Failure(409, 'previous transfer requires inspection; check the phone and eject')
            self._publication_error = None
            self._outcome, self._received, self._size = 'receiving', 0, None
            try:
                with self.metadata.request_context(cancel):
                    return self._put_new_file(path, stream, request, cancel, allow_upload_streaming)
            except (Failure, OSError, subprocess.SubprocessError):
                if self._outcome == 'receiving':
                    self._outcome = 'failed'
                elif self._outcome in ('sending', 'verifying'):
                    self._outcome = 'inspect'
                raise
        finally:
            self._gate.release()

    def _target(self, path):
        parent = self.upload_device.resolve(path[:-1])
        if not parent.directory:
            raise Failure(409, 'target parent is not a directory')
        listing = self.upload_device.children(parent)
        if listing.state not in (State.COMPLETE, State.EMPTY_SUCCESS):
            raise Failure(409, 'target parent could not be verified')
        if any(name_key(child.name) == name_key(path[-1]) for child in listing.entries):
            raise Failure(412, 'the destination already exists')
        return parent

    def _put_new_file(self, path, stream, request, cancel, allow_upload_streaming):
        headers = request.headers
        encoding = headers.get('transfer-encoding')
        if (encoding is not None and (encoding.lower() != 'chunked' or 'content-length' in headers)
                or any(key in headers for key in ('content-range', 'range', 'if-match', 'overwrite', 'destination'))
                or headers.get('if-none-match') not in (None, '*')):
            raise Failure(400, 'unsupported upload request')
        tokens = self._conditions(headers.get('if'), path)
        if self._leases and not any(self._leases[token].path == path for token in tokens):
            raise Failure(423, 'an exact Finder lock is required')
        length = headers.get('x-expected-entity-length' if encoding else 'content-length')
        if length is None or not re.fullmatch(r'[0-9]{1,10}', length):
            raise Failure(411, 'a declared upload length is required')
        size = int(length)
        self._size = size
        if size > LIMIT:
            raise Failure(413, 'upload limit is 8 MiB')
        if not self.metadata.connected():
            raise Failure(503, 'authorized upload transport is no longer available')
        parent = self._target(path)
        if allow_upload_streaming is not None:
            allow_upload_streaming()
        chunks = finder_chunks(stream, size) if encoding else upload_chunks(stream, size)
        if size == 0:
            if headers.get('if-none-match') == '*':
                raise Failure(403, 'empty-file upload is disabled')
            for _ in chunks:
                raise Failure(400, 'unexpected empty request data')
            if self._placeholder not in (None, path):
                raise Failure(409, 'another Finder reservation is active')
            self._placeholder = path
            self._outcome = 'ready'
            return Response(201)  # Finder's provisional open, Mac memory only.

        record = dict(id=uuid4().hex, key=self._journal_key(), name=path[-1],
                      parent=self.parent_identity(parent), size=size)
        digest = hashlib.sha256()
        try:
            with self.journal.locked(), TemporaryFile(dir=self.journal.directory) as source:
                previous = self.journal.load()
                if previous.get('phase') in NEEDS_INSPECTION:
                    self._outcome = 'inspect'
                    raise Failure(409, 'previous upload requires inspection')
                self.journal.save(record, 'receiving')
                try:
                    for data in chunks:
                        cancel.check()
                        self.metadata.session_state.check()
                        source.write(data)
                        digest.update(data)
                        self._received += len(data)
                    if self._received != size:
                        raise Failure(400, 'incomplete Finder upload')
                    cancel.check()
                    source.flush()
                    os.fsync(source.fileno())
                    source.seek(0)
                    record['sha256'] = digest.hexdigest()
                    self.journal.retain(record, source)
                    self.journal.save(record, 'received', retained=True)
                    self._publish(path, source, record, cancel)
                except (Failure, OSError, subprocess.SubprocessError):
                    phase = record.get('phase')
                    if phase in NEEDS_INSPECTION:
                        self._outcome = 'inspect'
                        self.journal.save(record, 'interrupted', last_phase=phase)
                    elif phase in ('receiving', 'received'):
                        self.journal.save(record, 'aborted', last_phase=phase)
                    raise
        finally:
            self._placeholder = None
        return Response(201)

    def _helper_command(self, path, record):
        digest = os.environ.get('MOUNTORA_UPLOAD_AGENT_SHA256', '')
        if not SHA256.fullmatch(digest):
            raise Failure(503, 'the pinned Android upload helper is unavailable')
        versioned = os.environ.get('MOUNTORA_VERSIONED_UPLOAD_AGENT') == '1'
        path_to_agent = f'{AGENT}.{digest}/helper' if versioned else AGENT
        agent = quote(path_to_agent)
        pinned = ''
        if versioned:
            directory = quote(str(Path(path_to_agent).parent))
            pinned = (f'[ "$(id -u)" = 2000 ] && [ ! -L {directory} ] && [ -d {directory} ] && '
                      f"[ \"$(stat -c '%u:%a' {directory})\" = 2000:700 ] && "
                      f"[ \"$(stat -c '%u:%a:%h' {agent})\" = 2000:500:1 ] && ")
        args = [self.upload_device._source(path[:-1]), path[-1], record['parent'], str(record['size'])]
        return (pinned + f'[ ! -L {agent} ] && [ -f {agent} ] && [ -x {agent} ] && '
                f'sum=$(sha256sum < {agent}) && [ "${{sum%% *}}" = {quote(digest)} ] || exit 42; '
                f'exec {agent} --exclusive-create ' + ' '.join(map(quote, args)))

    def _publish(self, path, source, record, cancel):
        device = self.upload_device
        if not device.connected() or not IDENTITY.fullmatch(record['parent']):
            raise Failure(503, 'authorized device or Download identity changed')
        command = self._helper_command(path, record)
        cancel.check()
        self.journal.save(record, 'creating')
        self._outcome = 'sending'
        self._send(command, source, record, cancel)
        self._outcome = 'verifying'
        self.journal.save(record, 'verifying')
        self._verify(path, record, cancel)
        self.journal.save(record, 'complete')
        self._outcome = 'verified'

    def _verify(self, path, record, cancel):
        device = self.upload_device
        if (record.get('key') != device.key or not device.connected()
                or not IDENTITY.fullmatch(record.get('created', ''))
                or not SHA256.fullmatch(record.get('sha256', ''))
                or type(record.get('size')) is not int or not 0 < record['size'] <= LIMIT):
            raise Failure(409, 'no verified destination identity; inspect without changing the phone')
        parent = device.resolve(path[:-1])
        final = device.resolve(path)
        if (not parent.directory or identity(parent) != record['parent'] or final.directory
                or final.size != record['size'] or identity(final) != record['created']):
            raise Failure(409, 'upload destination identity or size differs; inspect the phone')
        if (self._read_hash(final, record['size'], cancel) != record['sha256']
                or not device.connected()
                or device.resolve(path).content_key != final.content_key
                or device.resolve(path[:-1]).content_key != parent.content_key):
            raise Failure(502, 'Android readback changed or SHA-256 differs; inspect the phone')

    def inspect_upload(self):
        """Reconcile a previously verified identity without a second phone write."""
        try:
            with self._gate, self.journal.locked():
                record = self.journal.load()
                phase = record.get('phase')
                if phase not in NEEDS_INSPECTION:
                    return {'state': phase or 'none'}
                name = record.get('name', '')
                if not isinstance(name, str) or not self.upload_name(name):
                    raise Failure(409, 'record does not identify an allowed upload name')
                cancel = Cancel()
                with self.upload_device.request_context(cancel):
                    self._verify(('Phone', 'Download', name), record, cancel)
                self.journal.save(record, 'complete', reconciled=True)
                self._outcome = 'verified'
                return {'state': 'verified', 'name': name, 'size': record['size'], 'sha256': record['sha256']}
        except (Failure, OSError, KeyError, TypeError, subprocess.SubprocessError):
            return {'state': 'inspect', 'guidance': 'Check the exact destination on the authorized phone. '
                    'A partial file may remain. Preserve it and the journal; do not retry or delete automatically.'}

    def _send(self, command, source, record, cancel):
        with subprocess.Popen([*self.upload_device.shell, command], stdin=source,
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE) as transfer:
            outputs = {transfer.stdout: bytearray(), transfer.stderr: bytearray()}
            live = list(outputs)
            deadline = monotonic() + 25
            try:
                while live or transfer.poll() is None:
                    cancel.check()
                    self.metadata.session_state.check()
                    if monotonic() >= deadline:
                        raise Failure(503, 'ADB upload timed out; inspect the phone')
                    for stream in select(live, [], [], .1)[0]:
                        data = os.read(stream.fileno(), 513)
                        if not data:
                            live.remove(stream)
                            continue
                        outputs[stream].extend(data)
                        if len(outputs[stream]) > 512:
                            raise Failure(503, 'invalid upload receipt')
                        if stream is transfer.stdout and b'\n' in outputs[stream] and 'created' not in record:
                            match = re.fullmatch(rb'CREATED ([0-9]{1,20}:[0-9]{1,20})\n', outputs[stream])
                            if not match:
                                raise Failure(503, 'invalid creation identity')
                            self.journal.save(record, 'streaming', created=match[1].decode('ascii'))
                error = re.fullmatch(rb'EXCLUSIVE (parent|space|create|created|stream|verify) ([0-9]{1,4})\n',
                                     outputs[transfer.stderr])
                phase, number = (error[1].decode(), int(error[2])) if error else ('unknown', None)
                if transfer.returncode or 'created' not in record or outputs[transfer.stderr]:
                    collision = transfer.returncode == 1 and phase == 'create' and number == errno.EEXIST
                    if collision and not outputs[transfer.stdout]:
                        self.journal.save(record, 'refused', errno=number)
                        self._outcome, self._publication_error = 'refused', 'destination-exists'
                    try:
                        self.report_publication(dict(command=PUBLICATION_COMMAND, state=phase,
                                                     category=self._publication_error or 'uncertain',
                                                     exit_status=transfer.returncode, stderr=number,
                                                     stage='none', destination='unknown'))
                    except Exception:
                        pass
                    raise Failure(412 if self._publication_error else 503,
                                  'destination exists' if self._publication_error else 'upload unconfirmed; inspect the phone')
                if outputs[transfer.stdout] != f"CREATED {record['created']}\n".encode():
                    raise Failure(503, 'invalid final upload receipt')
            finally:
                if transfer.poll() is None:
                    transfer.kill()

    def _read_hash(self, node, size, cancel):
        digest = hashlib.sha256()
        received = 0
        for data in self.upload_device.stream_with_request_id(node, 0, size, cancel, None):
            cancel.check()
            digest.update(data)
            received += len(data)
        if received != size:
            raise Failure(502, 'upload readback was incomplete')
        return digest.hexdigest()



class UploadTrialServer(ADBFinderServer):
    handler_type = UploadTrialHandler

class CreateOnlyADBHandler(UploadTrialHandler):
    target_guidance = 'copy a new file directly into Phone/Download'

    @staticmethod
    def upload_name(name):
        return (bool(name) and not name.startswith('.') and name.isprintable()
                and not any(character in name for character in '/\\:*?"<>|')
                and len(name.encode('utf-8')) <= 255)

    @staticmethod
    def _new_journal():
        return UploadJournal(Path.home() / '.mountora-adb-uploads')


class CreateOnlyADBServer(UploadTrialServer):
    handler_type = CreateOnlyADBHandler
