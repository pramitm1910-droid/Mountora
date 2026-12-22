"""In-memory WebDAV integration candidate. No listener, USB, or production registration."""
from contextvars import ContextVar
import re

from synthetic_writes import MockMTPDevice
from webdav import ALLOW, CHUNK, MAX_REQUEST, Failure, Handler, Response, path_parts, request_resource_path

WRITE_METHODS = frozenset({'MKCOL', 'PUT', 'MOVE', 'DELETE'})


class SyntheticWriteHandler(Handler):
    device_type = MockMTPDevice
    allow_named_loopback = False

    def __init__(self, device, *, authorization, authority='127.0.0.1:18765'):
        if type(device) is not self.device_type:
            raise TypeError('write candidate requires the synthetic device')
        if not isinstance(authorization, str) or not authorization.startswith('Basic ') or len(authorization) <= 6:
            raise ValueError('write candidate requires fixture authentication')
        host, separator, port = authority.partition(':')
        named = self.allow_named_loopback and re.fullmatch(r'[a-z0-9](?:[a-z0-9-]{0,46}[a-z0-9])?\.localhost', host)
        if ((host != '127.0.0.1' and not named) or not separator or not port.isascii()
                or not port.isdecimal() or not 1 <= int(port) <= 65535):
            raise ValueError('write candidate requires a loopback authority')
        super().__init__(device, device, authorization=authorization)
        self.authority = authority
        self._cancel = ContextVar('synthetic_write_cancel', default=None)

    def handle(self, request, cancel=None):
        token = self._cancel.set(cancel)
        try:
            return super().handle(request, cancel)
        finally:
            self._cancel.reset(token)

    def _parts(self, target):
        return path_parts(request_resource_path('MOVE', target, self.authority))

    def _parent(self, parts):
        try:
            parent = self.resolve(parts[:-1])
        except Failure as error:
            if error.status == 404:
                raise Failure(409, 'parent collection missing') from error
            raise
        if not parent.directory:
            raise Failure(409, 'parent is not a collection')
        return parent

    def _handle(self, request):
        if request.method not in WRITE_METHODS:
            result = super()._handle(request)
            if request.method == 'OPTIONS':
                result.headers['Allow'] = ALLOW + ', MKCOL, PUT, MOVE, DELETE'
            return result
        if request.headers.get('host') != self.authority:
            raise Failure(400, 'host not allowed')
        if any(key in request.headers for key in ('if', 'if-match', 'lock-token', 'content-range')):
            raise Failure(412, 'unsupported write precondition')
        no_replace = request.headers.get('if-none-match')
        if no_replace is not None and (request.method != 'PUT' or no_replace != '*'):
            raise Failure(412, 'unsupported write precondition')
        cancel = self._cancel.get()
        if cancel is not None:
            cancel.check()
        target = request.resource_path or request.target
        parts = self._parts(target)
        if not parts:
            raise Failure(403, 'fixture root is protected')
        parent = self._parent(parts)
        name = parts[-1]
        if request.method == 'PUT':
            if target.endswith('/'):
                raise Failure(409, 'upload target is a collection')
            return self._put(request, parent, name, no_replace, cancel)
        if request.body:
            raise Failure(415, 'request body unsupported')
        if request.method == 'MKCOL':
            create = getattr(self.metadata, 'create_finder_folder', None)
            if create is None:
                self.metadata.create_folder(parent, name)
            else:
                create(parent, name, cancel=cancel)
            return Response(201)
        node = self.resolve(parts)
        if target.endswith('/') and not node.directory:
            raise Failure(404, 'source is not a collection')
        if request.method == 'DELETE':
            if node.directory and request.headers.get('depth', 'infinity') != 'infinity':
                raise Failure(400, 'collection DELETE requires infinity depth')
            self.metadata.delete(parent, node)
            return Response(204)
        destination = request.headers.get('destination')
        if not destination:
            raise Failure(400, 'missing Destination')
        parts = self._parts(destination)
        if not parts:
            raise Failure(403, 'fixture root is protected')
        if destination.endswith('/') and not node.directory:
            raise Failure(409, 'destination is a collection')
        if request.headers.get('depth', 'infinity') != 'infinity':
            raise Failure(400, 'MOVE requires infinity depth')
        overwrite = request.headers.get('overwrite', 'T')
        if overwrite not in ('T', 'F'):
            raise Failure(400, 'invalid Overwrite header')
        new_parent = self._parent(parts)
        actual = self.metadata.destination(new_parent, parts[-1])
        if overwrite == 'F' and actual is not None:
            raise Failure(412, 'destination already exists')
        self.metadata.move(parent, node, new_parent, parts[-1], replacing=actual, cancel=cancel)
        return Response(201 if actual is None else 204)

    def _put(self, request, parent, name, no_replace, cancel):
        if len(request.body) > MAX_REQUEST:
            raise Failure(413, 'body cap')
        chunks = (request.body[i:i + CHUNK] for i in range(0, len(request.body), CHUNK))
        return self._upload(parent, name, no_replace, cancel, chunks, len(request.body))

    def _upload(self, parent, name, no_replace, cancel, chunks, size):
        actual = self.metadata.destination(parent, name)
        if no_replace == '*' and actual is not None:
            raise Failure(412, 'destination already exists')
        self.metadata.upload(parent, name, chunks, size=size, cancel=cancel, replacing=actual)
        return Response(201 if actual is None else 204)
