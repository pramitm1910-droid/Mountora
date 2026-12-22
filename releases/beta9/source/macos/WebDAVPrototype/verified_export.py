"""Private read-only export framing shared by the mounted transports."""
import hashlib
from itertools import islice
import json

from webdav import Failure, Response, State, display_children, path_parts

MODE = 'X-Mountora-Export'
IDENTITY = 'X-Mountora-Export-Identity'
TRAILER = 32
ENTRY_LIMIT = 16384
CATALOG_LIMIT = 8 * 1024 * 1024


def identity(node):
    return hashlib.sha256(repr(node).encode()).hexdigest()


def describe(node):
    return dict(name=node.name, directory=node.directory, size=node.size, identity=identity(node))


def reference_timeout(size):
    # Whole-file ADB hashing runs on the phone before the first HTTP byte.
    return 30 + (size + (8 << 20) - 1) // (8 << 20)


def response_for(handler, request, cancel):
    if (request.method != 'GET' or 'range' in request.headers or 'if-range' in request.headers
            or not getattr(handler, 'capture_download_digest', False) or handler.authorization is None):
        raise Failure(403, 'private verified export unavailable')
    mode = request.headers[MODE.lower()]
    parts = path_parts(request.resource_path or request.target)
    if not parts:
        raise Failure(400, 'select a file or directory in storage')
    node = handler.resolve(parts)
    if not handler.metadata.current(node) or node.content_key == 'local':
        raise Failure(409, 'export source unavailable')
    descriptor = describe(node)
    if mode == 'file-v1':
        if node.directory or request.headers.get(IDENTITY.lower()) != descriptor['identity']:
            raise Failure(409, 'export source changed')
        response = handler._handle(request)
        if response.status != 200 or response.node != node or response.count != node.size:
            raise Failure(409, 'export source unavailable')
        response.verified_export = True
        reference = getattr(handler.metadata, 'export_digest', None)
        if reference:
            response.export_sha256 = reference(node, cancel, reference_timeout(node.size))
        response.headers[MODE] = mode
        response.headers['Content-Length'] = str(response.count + TRAILER)
        return response
    if mode != 'catalog-v1':
        raise Failure(400, 'unknown verified export format')
    if node.directory:
        export_children = getattr(handler.metadata, 'export_children', None)
        if export_children:
            children = export_children(node)
        else:
            listing = handler.metadata.children(node)
            if listing.state not in (State.COMPLETE, State.EMPTY_SUCCESS):
                raise Failure(409, 'export requires a complete directory')
            children = iter(display_children(listing.entries))
        with_children = list(islice(children, ENTRY_LIMIT + 1))
        if len(with_children) > ENTRY_LIMIT:
            raise Failure(507, 'export directory limit')
        descriptor['children'] = sorted(
            (dict(describe(child), name=name) for name, child in with_children),
            key=lambda child: child['name'])
    if not handler.metadata.current(node):
        raise Failure(409, 'export source changed during inventory')
    body = json.dumps(descriptor, separators=(',', ':')).encode()
    if len(body) > CATALOG_LIMIT:
        raise Failure(507, 'export catalog limit')
    return Response(200, {MODE: mode, 'Content-Type': 'application/json'}, body)
