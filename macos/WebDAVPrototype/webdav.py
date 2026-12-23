"""Bounded, metadata-provider WebDAV core. Importing this module opens no sockets.

The diagnostic owner supplies no content reader. An explicitly opted-in MTP
adapter may provide bounded object reads; bytes must never be derived from
metadata or sizes.
"""
import os
from dataclasses import dataclass, field, replace
from enum import Enum
from typing import Protocol
from urllib.parse import quote, unquote_to_bytes
from xml.etree import ElementTree as ET
import hashlib
import hmac
import json
import subprocess
import re
import secrets
import threading
import time
import uuid
from collections import deque
from email.utils import formatdate
from http import HTTPStatus
import mimetypes
from contextlib import contextmanager, nullcontext

CHUNK = 65536
MAX_RESPONSE = 8 * 1024 * 1024
# Object metadata and offsets are UINT64. USB frame/chunk bounds are separate.
MAX_OBJECT_SIZE = 0xffffffffffffffff
MAX_XML = 8 * 1024 * 1024
MAX_CHILDREN = 4096
MAX_REQUEST = 32768
MAX_XML_DEPTH = 24
MAX_XML_ELEMENTS = 256
MAX_XML_ATTRIBUTES = 32
XML_PARSE_SECONDS = 0.25
XML_FEED_CHARS = 1024
MAX_HEADERS = 16384
ALLOW = 'OPTIONS, PROPFIND, HEAD, GET'
MUTATING = {'PUT','POST','PATCH','DELETE','COPY','MOVE','MKCOL','PROPPATCH','LOCK','UNLOCK'}
DAV = '{DAV:}'
ET.register_namespace('D', 'DAV:')
TOKEN = re.compile(r"^[!#$%&'*+.^_`|~0-9A-Za-z-]+$")

class Failure(Exception):
    def __init__(self, status=503, reason='unavailable', headers=None, body=b''):
        self.status, self.reason, self.headers, self.body = status, reason, headers or {}, body

class State(Enum):
    COMPLETE = 'complete'
    EMPTY_SUCCESS = 'emptySuccess'
    PARTIAL = 'partial'
    DEVICE_UNAVAILABLE = 'deviceUnavailable'

@dataclass(frozen=True)
class Identity:
    generation: str
    namespace: str
    storage: int
    handle: int

@dataclass(frozen=True)
class Node:
    identity: Identity
    name: str
    directory: bool
    size: int | None = None
    content_key: str | None = None  # Only a verified content provider can resolve this.
    modified: str | None = None
    format: int | None = None  # Known MTP format, not a guessed MIME type or content capability.

@dataclass(frozen=True)
class Listing:
    state: State
    entries: tuple[Node, ...] = ()

class MetadataProvider(Protocol):
    def root(self) -> Node: ...
    def current(self, node: Node) -> bool: ...
    def children(self, node: Node) -> Listing: ...

class ContentProvider(Protocol):
    def read(self, node: Node, offset: int, count: int) -> bytes: ...
    # Synthetic fixtures may also expose digest() as an independent oracle.
    # MTP has no trusted per-chunk digest in the current transport.

class Cancel:
    def __init__(self):
        self.event = threading.Event()
        self._lock = threading.Lock()
        self._callbacks = set()

    def check(self):
        if self.event.is_set(): raise Failure(503, 'cancelled')

    @contextmanager
    def wake_on_cancel(self, callback):
        with self._lock:
            self._callbacks.add(callback)
        try:
            yield
        finally:
            with self._lock:
                self._callbacks.discard(callback)

    def cancel(self):
        with self._lock:
            self.event.set()
            callbacks = tuple(self._callbacks)
        for callback in callbacks:
            callback()


# Independent oracle algorithm in oracle.py uses a different construction.
def fixture_bytes(offset, count):
    return bytes(((i * 31 + 7) % 251) for i in range(offset, offset + count))

class SyntheticProvider:
    """Small Android-style metadata fixture; no device or filesystem content access."""
    def __init__(self):
        self.generation, self.namespace = str(uuid.uuid4()), str(uuid.uuid4())
        self.states = {}
        self.reads = deque(maxlen=128)
        self.metadata_reads = 0
        self.fault_at = None
        self.fault = 'short'
        self._make_tree()

    def _make_tree(self):
        def node(handle, name, directory=False, size=None, key=None):
            return Node(Identity(self.generation, self.namespace, 77, handle), name, directory, size, key, 'Wed, 28 Oct 2026 00:00:00 GMT')
        self.nodes = {
            0: node(0, 'Android synthetic', True),
            1: node(1, 'Phone', True),
            2: node(2, '写真 & Notes', True),
            3: node(3, 'integrity.bin', size=CHUNK * 3 + 17, key='pattern'),
            4: node(4, 'empty.bin', size=0, key='pattern'),
            5: node(5, 'Résumé <&>.txt', size=257, key='pattern'),
            6: node(6, 'duplicate.txt', size=17, key='pattern'),
            7: node(7, 'duplicate.txt', size=31, key='pattern'),
            8: node(8, 'metadata-only.bin'),
        }
        self.tree = {0: (1,), 1: (2, 3, 4, 6, 7, 8), 2: (5,)}

    def root(self): return self.nodes[0]
    def current(self, node):
        return (node.identity.generation == self.generation and node.identity.namespace == self.namespace
                and self.nodes.get(node.identity.handle) == node)
    def validate_response(self, nodes):
        for node in nodes:
            if not self.current(node): raise Failure(409, 'stale identity')
    def directory_id(self, node):
        if not getattr(node, 'directory', False): return None
        identity = getattr(node, 'identity', None)
        if identity is None: return None
        raw = f'{identity.generation}:{identity.namespace}:{identity.storage}:{identity.handle}'.encode()
        return hashlib.blake2s(raw, digest_size=8).hexdigest()
    def invalidate(self):
        self.namespace = str(uuid.uuid4()); self._make_tree()
    def children(self, node):
        if not self.current(node): raise Failure(409, 'stale identity')
        self.metadata_reads += 1
        entries = tuple(self.nodes[h] for h in self.tree.get(node.identity.handle, ()))
        state = self.states.get(node.identity.handle, State.COMPLETE if entries else State.EMPTY_SUCCESS)
        return Listing(state, entries)
    def digest(self, node, offset, count):
        return hashlib.sha256(fixture_bytes(offset, count)).hexdigest()
    def read(self, node, offset, count, cancel=None):
        if not self.current(node): raise Failure(409, 'stale identity')
        if node.content_key != 'pattern' or node.size is None: raise Failure()
        if not 0 <= count <= CHUNK or offset < 0 or offset > node.size: raise Failure(500, 'invalid read')
        self.reads.append((offset, count))
        result = fixture_bytes(offset, min(count, node.size - offset))
        if self.fault_at is not None and offset >= self.fault_at:
            if self.fault == 'raise': raise Failure(502, 'synthetic source failed')
            if self.fault == 'short': return result[:-1]
            if self.fault == 'corrupt': return bytes([result[0] ^ 1]) + result[1:] if result else b'x'
            if self.fault == 'extra': return result + b'x'
        return result


UNSAFE_NAME = re.compile(r'[/\\\x00-\x1f\x7f\ud800-\udfff\ufffe\uffff]')


def safe_name(name):
    if (not name or name in ('.', '..') or UNSAFE_NAME.search(name)
            or len(name.encode('utf-8')) > 255):
        raise Failure(502, 'unsafe metadata name')
    return name


def path_parts(target):
    if not target.startswith('/') or target.startswith('//') or '?' in target or '#' in target:
        raise Failure(400, 'invalid target')
    if re.search(r'%(?![0-9a-fA-F]{2})', target): raise Failure(400, 'invalid escape')
    raw = target[1:].removesuffix('/')
    if not raw: return ()
    parts = []
    for part in raw.split('/'):
        try: name = unquote_to_bytes(part).decode('utf-8', 'strict')
        except UnicodeError: raise Failure(400, 'invalid UTF-8')
        try: parts.append(safe_name(name))
        except Failure: raise Failure(400, 'invalid path')
    if len(parts) > 16: raise Failure(414, 'path depth cap')
    return tuple(parts)


def href(parts, directory):
    value = '/' + '/'.join(quote(p, safe='') for p in parts)
    return value + ('/' if directory and parts else '')


def complete_children(provider, node):
    listing = provider.children(node)
    if not provider.current(node): raise Failure(409, 'stale identity')
    if listing.state not in (State.COMPLETE, State.EMPTY_SUCCESS): raise Failure(503, listing.state.value)
    if listing.state == State.EMPTY_SUCCESS and listing.entries: raise Failure(502, 'invalid empty success')
    if len(listing.entries) > getattr(provider, 'directory_limit', MAX_CHILDREN): raise Failure(507, 'directory cap')
    identities = set()
    for entry in listing.entries:
        safe_name(entry.name)
        if entry.size is not None and (not isinstance(entry.size, int) or entry.size < 0):
            raise Failure(502, 'invalid metadata size')
        if (not provider.current(entry) or entry.identity.generation != node.identity.generation or
                entry.identity.namespace != node.identity.namespace or entry.identity in identities):
            raise Failure(409, 'stale or duplicate identity')
        identities.add(entry.identity)
    return display_children(listing.entries)

def display_children(entries):
    names = {}
    for entry in entries:
        names[entry.name] = names.get(entry.name, 0) + 1
    used = {name for name, count in names.items() if count == 1}
    result = []
    for entry in entries:
        display = entry.name
        if names[display] > 1:
            stem = f'{display} [MTP-{entry.identity.storage:x}-{entry.identity.handle:x}]'
            display, suffix = stem, 2
            while display in used:
                display = f'{stem} ({suffix})'; suffix += 1
            used.add(display)
            safe_name(display)
        result.append((display, entry))
    return result

@dataclass
class Request:
    method: str
    target: str
    headers: dict = field(default_factory=dict)
    body: bytes = b''
    close: bool = False
    request_id: str | None = None
    resource_path: str | None = None  # Validated HTTP target; original retained for safe shape diagnostics.


def request_resource_path(method, target, expected_host):
    """Map supported HTTP request-target forms into the existing path namespace.

    Compare the authority literally to the configured numeric loopback endpoint:
    no DNS aliases, userinfo, default-port inference, or URL-parser repairs.
    Decode path segments once for validation, then re-encode canonically so the
    router cannot accidentally decode an escaped separator or traversal twice.
    """
    if target == '*':
        if method != 'OPTIONS': raise Failure(400, 'asterisk requires OPTIONS')
        return target
    if target.startswith('/'):
        path = target
    else:
        absolute = re.fullmatch(r'(?i:http)://([^/?#]+)(/[^?#]*)?', target)
        if absolute is None or absolute[1] != expected_host:
            raise Failure(400, 'absolute target not allowed')
        path = absolute[2] or '/'
    if not re.fullmatch(r"/[A-Za-z0-9._~!$&'()*+,;=:@%/-]*", path):
        raise Failure(400, 'invalid target')
    parts = path_parts(path)
    return href(parts, path.endswith('/'))


def _log_target(target):
    path, separator, _ = target.partition('?')
    target = path + ('?<redacted>' if separator else '')
    if '://' in target:
        scheme, rest = target.split('://', 1)
        authority, slash, suffix = rest.partition('/')
        if '@' in authority: authority = '<redacted>@' + authority.rsplit('@', 1)[1]
        target = scheme + '://' + authority + (slash + suffix if slash else '')
    if '#' in target:
        target = target.split('#', 1)[0] + '#<redacted>'
    target = re.sub(r'(?i)\b(password|passwd|access[_-]?token|token|api[_-]?key|secret)(\s*[=:]\s*|/)[^/?#&\s]+',
                    lambda match: match.group(1) + match.group(2) + '<redacted>', target)
    return target[:1024]


def _log_user_agent(value):
    value = re.sub(r'(?i)\b(Bearer|Basic)\s+\S+', r'\1 <redacted>', value)
    return re.sub(r'(?i)\b(password|passwd|access[_-]?token|token|api[_-]?key|secret)(\s*[=:]\s*)[^&#;\s]+',
                  lambda match: match.group(1) + match.group(2) + '<redacted>', value)[:512]


def classify_request_target(target, mount_name=None, expected_authority='127.0.0.1:18765'):
    """Return bounded target-shape diagnostics without retaining path values."""
    fields = {'request_target_form':'invalid', 'mount_root_match':False,
              'named_namespace_match':False, 'allowed_root_alias':False,
              'trailing_slash':False, 'query_present':False,
              'percent_encoding_valid':False, 'path_normalization':'invalid',
              'expected_url_prefix_present':mount_name is None,
              'target_classification':'invalid'}
    if not isinstance(target, str): return fields
    if target == '*':
        fields.update(request_target_form='asterisk', path_normalization='not_applicable',
                      target_classification='asterisk', percent_encoding_valid=True)
        return fields
    if target.startswith('/'):
        path = target
        fields['request_target_form'] = 'origin'
    else:
        try:
            from urllib.parse import urlsplit
            parsed = urlsplit(target)
        except ValueError:
            return fields
        if not parsed.scheme or not parsed.netloc:
            return fields
        fields['request_target_form'] = 'absolute'
        fields['absolute_authority_matches'] = (
            parsed.scheme.lower() == 'http' and parsed.netloc.lower() == expected_authority.lower()
            and parsed.username is None and parsed.password is None and not parsed.fragment)
        path = parsed.path
        fields['query_present'] = '?' in target.split('#', 1)[0]
        fields['trailing_slash'] = path.endswith('/')
        fields['percent_encoding_valid'] = re.search(r'%(?![0-9a-fA-F]{2})', path) is None
        try: parts = path_parts(path)
        except Failure: return fields
        fields['path_normalization'] = 'success'
        fields['path_segment_count'] = len(parts)
        _classify_normalized_path(fields, path, parts, mount_name)
        return fields

    fields['query_present'] = '?' in target.split('#', 1)[0]
    fields['trailing_slash'] = path.endswith('/')
    fields['percent_encoding_valid'] = re.search(r'%(?![0-9a-fA-F]{2})', path) is None
    try: parts = path_parts(path)
    except Failure: return fields
    fields['path_normalization'] = 'success'
    fields['path_segment_count'] = len(parts)
    _classify_normalized_path(fields, path, parts, mount_name)
    return fields


def _classify_normalized_path(fields, path, parts, mount_name):
    root_alias = path == '/' and mount_name is not None
    namespace_match = bool(mount_name is not None and parts and parts[0] == mount_name)
    mount_root = bool(mount_name is not None and parts == (mount_name,))
    fields['named_namespace_match'] = namespace_match
    fields['mount_root_match'] = mount_root
    fields['allowed_root_alias'] = root_alias
    fields['expected_url_prefix_present'] = (mount_name is None or namespace_match)
    if path == '/': fields['target_classification'] = 'root'
    elif mount_root: fields['target_classification'] = 'mount_root'
    elif namespace_match: fields['target_classification'] = 'mount_child'
    elif mount_name is None: fields['target_classification'] = 'child_path'
    else: fields['target_classification'] = 'other_path'


def read_request_head(stream, expected_host='127.0.0.1:18765', on_request_line=None, on_authorization=None):
    """Parse and validate a bounded HTTP/1.1 request head without consuming the body."""
    def report_line(parsed, reason=None, method=None, target=None):
        if on_request_line is not None:
            event = {'parsed':parsed}
            if reason is not None: event['reason'] = reason
            if method is not None: event['method'] = method
            if target is not None: event['target'] = _log_target(target)
            on_request_line(event)

    def reject_line(reason):
        report_line(False, reason=reason)
        raise Failure(400, reason)

    line = stream.readline(4097)
    if not line: return None
    if len(line) > 4096 or not line.endswith(b'\r\n'): reject_line('request line')
    try: method, target, version = line[:-2].decode('ascii').split(' ')
    except (ValueError, UnicodeError): reject_line('request line')
    if not TOKEN.fullmatch(method) or version != 'HTTP/1.1': reject_line('HTTP/1.1 required')
    report_line(True, method=method, target=target)
    headers, total = {}, len(line)
    for _ in range(65):
        line = stream.readline(MAX_HEADERS + 1); total += len(line)
        if total > MAX_HEADERS: raise Failure(431, 'header cap')
        if line == b'\r\n': break
        if not line or not line.endswith(b'\r\n') or line[:1] in (b' ', b'\t'): raise Failure(400, 'header framing')
        try: name, value = line[:-2].decode('ascii').split(':', 1)
        except (ValueError, UnicodeError): raise Failure(400, 'header encoding')
        if not TOKEN.fullmatch(name) or any(ord(c) < 32 and c != '\t' or ord(c) == 127 for c in value):
            raise Failure(400, 'header syntax')
        name = name.lower()
        if name in headers: raise Failure(400, 'duplicate header')
        headers[name] = value.strip()
    else: raise Failure(431, 'header count')
    if on_authorization is not None: on_authorization('authorization' in headers)
    if headers.get('host') != expected_host: raise Failure(400, 'host not allowed')
    resource_path = request_resource_path(method, target, expected_host)
    if 'expect' in headers: raise Failure(417, 'expectation unsupported')
    return Request(method, target, headers,
                   close='close' in [v.strip() for v in headers.get('connection', '').lower().split(',')],
                   resource_path=resource_path)


def read_request(stream, expected_host='127.0.0.1:18765', on_request_line=None, on_authorization=None):
    """Bounded HTTP/1.1 parser used by the read-only server."""
    request = read_request_head(stream, expected_host, on_request_line, on_authorization)
    if request is None:
        return None
    return read_request_body(stream, request)


def read_chunk_size(stream):
    size_line = stream.readline(128)
    if not re.fullmatch(rb'[0-9A-Fa-f]{1,8}\r\n', size_line): raise Failure(400, 'chunk framing')
    return int(size_line, 16)


def read_request_body(stream, request):
    headers = request.headers
    body = b''
    if 'transfer-encoding' in headers:
        if 'content-length' in headers or headers['transfer-encoding'].lower() != 'chunked':
            raise Failure(400, 'ambiguous transfer framing')
        chunks = []
        for _ in range(1024):
            size = read_chunk_size(stream)
            if size == 0:
                if stream.readline(3) != b'\r\n': raise Failure(400, 'trailers unsupported')
                break
            if sum(map(len, chunks)) + size > MAX_REQUEST: raise Failure(413, 'body cap')
            chunk = stream.read(size)
            if len(chunk) != size or stream.read(2) != b'\r\n': raise Failure(400, 'incomplete chunk')
            chunks.append(chunk)
        else: raise Failure(413, 'chunk count')
        body = b''.join(chunks)
    else:
        length = headers.get('content-length', '0')
        if not re.fullmatch(r'[0-9]{1,10}', length): raise Failure(400, 'content length')
        length = int(length)
        if length > MAX_REQUEST: raise Failure(413, 'body cap')
        body = stream.read(length)
        if len(body) != length: raise Failure(400, 'incomplete request')
    if request.method not in MUTATING and request.method != 'PROPFIND' and body: raise Failure(400, 'unexpected body')
    request.body = body
    return request


def byte_range(value, size):
    if not value: return 0, size, False
    match = re.fullmatch(r'bytes=([0-9]{0,20})-([0-9]{0,20})', value)
    if not match or size == 0: raise Failure(416, 'range', {'Content-Range': f'bytes */{size}'})
    start, end = match.groups()
    if not start:
        count = int(end or '0')
        if count == 0: raise Failure(416, 'range', {'Content-Range': f'bytes */{size}'})
        offset = max(0, size - count); return offset, size - offset, True
    offset, last = int(start), int(end) if end else size - 1
    if offset >= size or last < offset: raise Failure(416, 'range', {'Content-Range': f'bytes */{size}'})
    return offset, min(last, size - 1) - offset + 1, True


class RequestTreeBuilder(ET.TreeBuilder):
    def __init__(self):
        super().__init__()
        self.depth = 0
        self.elements = 0
        self.namespaces = 0

    def start_ns(self, prefix, uri):
        self.namespaces += 1
        if self.namespaces > MAX_XML_ATTRIBUTES:
            raise ValueError('too many XML namespaces')

    def start(self, tag, attrs):
        self.depth += 1
        self.elements += 1
        if (self.depth > MAX_XML_DEPTH or self.elements > MAX_XML_ELEMENTS
                or len(attrs) > MAX_XML_ATTRIBUTES):
            raise ValueError('XML structure limit')
        return super().start(tag, attrs)

    def end(self, tag):
        self.depth -= 1
        return super().end(tag)


request_xml_helper = None
XML_DECLARATION = re.compile(r'^\ufeff?<\?xml\s[^?]*\?>')
XML_ENCODING = re.compile(r"""\sencoding\s*=\s*(['"])[A-Za-z][A-Za-z0-9._-]*\1""")


def use_native_request_parser(executable):
    global request_xml_helper
    if not executable.is_file() or executable.is_symlink() or not os.access(executable, os.X_OK):
        raise ValueError('bundled DAV parser unavailable')
    request_xml_helper = executable


def native_request_xml(text):
    # The prescan and native parser must see the same characters. A wire
    # encoding declaration cannot reinterpret the canonical UTF-8 bytes.
    text = XML_DECLARATION.sub(lambda match: XML_ENCODING.sub('', match[0], count=1), text, count=1)
    try:
        result = subprocess.run([request_xml_helper], input=text.encode('utf-8'), stdout=subprocess.PIPE,
                                stderr=subprocess.DEVNULL, env={'PATH': '/usr/bin:/bin'},
                                timeout=1, check=True)
        if len(result.stdout) > 1_048_576:
            raise ValueError('oversized DAV parser reply')
        rows = json.loads(result.stdout)
    except (OSError, subprocess.SubprocessError) as error:
        raise ValueError('native XML parse failed') from error
    if not isinstance(rows, list) or not 1 <= len(rows) <= MAX_XML_ELEMENTS:
        raise ValueError('invalid DAV parser reply')
    stack = []
    root = None
    for depth, uri, name in rows:
        position = int(depth)
        if not 0 <= position <= len(stack) or position >= MAX_XML_DEPTH or (position == 0 and root is not None):
            raise ValueError('invalid DAV parser tree')
        node = ET.Element(f'{{{uri}}}{name}' if uri else name)
        if position:
            stack[position - 1].append(node)
        else:
            root = node
        stack[position:] = [node]
    return root


def parse_request_xml(body, *, lock=False):
    deadline = time.monotonic() + XML_PARSE_SECONDS
    if len(body) > MAX_REQUEST:
        raise ValueError('XML body limit')
    # Canonicalize the encoding before checking for declarations.
    encoding = 'utf-16' if body.startswith((b'\xff\xfe', b'\xfe\xff')) else 'utf-8'
    text = body.decode(encoding)
    upper = text.upper()
    if ('\x00' in text or '<!DOCTYPE' in upper or '<!ENTITY' in upper
            or (lock and '<!' in text)):
        raise ValueError('forbidden XML markup')

    if request_xml_helper is not None:
        return native_request_xml(text)

    parser = ET.XMLParser(target=RequestTreeBuilder())
    # Check between feed calls. This does not interrupt a native parser call.
    for start in range(0, len(text), XML_FEED_CHARS):
        if time.monotonic() >= deadline:
            raise ValueError('XML parse deadline')
        parser.feed(text[start:start + XML_FEED_CHARS])
    root = parser.close()
    if time.monotonic() >= deadline:
        raise ValueError('XML parse deadline')
    return root


def prop_request(body):
    if not body: return 'allprop', []
    try:
        root = parse_request_xml(body)
    except (ValueError, ET.ParseError): raise Failure(400, 'invalid XML')
    if root.tag != DAV + 'propfind': raise Failure(400, 'propfind required')
    modes = [c for c in root if c.tag in (DAV+'prop', DAV+'allprop', DAV+'propname')]
    if len(modes) != 1: raise Failure(400, 'one property selection required')
    mode = modes[0].tag.removeprefix(DAV)
    requested = [c.tag for c in modes[0]] if mode == 'prop' else []
    if mode == 'allprop':
        requested = [c.tag for include in root if include.tag == DAV+'include' for c in include]
    if len(requested) > 64: raise Failure(413, 'property cap')
    return mode, requested


def propfind_failure_category(error):
    if error.headers.get('X-MacdroidBridge-Recovery') == 'reconnect':
        return 'reconnect_required'
    return {
        'cancelled': 'client_cancelled',
        'Finder session unavailable': 'session_unavailable',
        'native request failed': 'native_request_failed',
        'invalid streamed directory': 'invalid_directory_stream',
        'directory scratch unavailable': 'directory_scratch',
        'directory response scratch unavailable': 'response_scratch',
        'directory response scratch space unavailable': 'response_space',
        'XML cap': 'response_size',
    }.get(error.reason, 'unclassified')


@dataclass
class Response:
    status: int
    headers: dict = field(default_factory=dict)
    body: bytes = b''
    node: Node | None = None
    offset: int = 0
    count: int = 0
    head: bool = False
    validate: object = None  # Metadata-only reply lease; no content provider involved.
    resource_kind: str | None = None
    diagnostic_stage: str | None = None
    error_category: str | None = None
    mtp_operation: str | None = None
    mtp_response_code: int | None = None
    directory_id: str | None = None
    entry_count: int | None = None
    request_id: str | None = None
    body_file: object = None
    body_length: int = 0
    verified_export: bool = False
    export_sha256: bytes | None = None

class Handler:
    capture_download_digest = False
    verify_members_on_collection_stat = True

    def __init__(self, metadata: MetadataProvider, content: ContentProvider, *, authorization=None, mount_name=None):
        self.metadata, self.content = metadata, content
        self.authorization = authorization
        self.mount_name = mount_name
    def resolve(self, parts):
        node = self.metadata.root()
        for part in parts:
            if not node.directory: raise Failure(404, 'not found')
            matches = [entry for name, entry in complete_children(self.metadata, node) if name == part]
            if len(matches) != 1: raise Failure(404, 'not found')
            node = matches[0]
        if not self.metadata.current(node): raise Failure(409, 'stale identity')
        return node
    def _propfind_children(self, parts, node):
        return complete_children(self.metadata, node)

    def _propfind(self, parts, node, depth, mode, requested):
        entries = [(parts, node, parts[-1] if parts else node.name)]
        if node.directory and (depth == '1' or self.verify_members_on_collection_stat):
            try:
                children = self._propfind_children(parts, node)
            except Failure as error:
                error.resource_kind = 'directory'
                get_dir_id = getattr(self.metadata, 'directory_id', None)
                if callable(get_dir_id): error.directory_id = get_dir_id(node)
                raise
            if depth == '1': entries += [(parts+(name,), child, name) for name, child in children]
        root = ET.Element(DAV+'multistatus')
        for path, item, name in entries:
            root.append(self._property_row(path, item, name, mode, requested))
        body = ET.tostring(root, encoding='utf-8', xml_declaration=True)
        if len(body) > MAX_XML: raise Failure(507, 'XML cap')
        if not all(self.metadata.current(item) for _, item, _ in entries): raise Failure(409, 'stale identity')
        validate = None
        if getattr(self.metadata, 'supports_content', True) is False:
            validator = getattr(self.metadata, 'validate_response', None)
            if callable(validator):
                nodes = tuple(item for _, item, _ in entries)
                validate = lambda: validator(nodes)
        dir_id = None
        if node.directory:
            get_dir_id = getattr(self.metadata, 'directory_id', None)
            if callable(get_dir_id): dir_id = get_dir_id(node)
        return Response(207, {'Content-Type': 'application/xml; charset=utf-8'}, body,
                        validate=validate, directory_id=dir_id,
                        entry_count=len(entries),
                        resource_kind='directory' if node.directory else 'regular_file')

    def _property_row(self, path, item, name, mode, requested):
        response = ET.Element(DAV + 'response')
        item_href = href(path, item.directory)
        if self.mount_name is not None:
            item_href = '/' + quote(self.mount_name, safe='') + item_href
        ET.SubElement(response, DAV+'href').text = item_href
        props = {DAV+'displayname': name, DAV+'resourcetype': None}
        if item.modified is not None: props[DAV+'getlastmodified'] = item.modified
        if not item.directory:
            props[DAV+'getcontenttype'] = 'application/octet-stream'
            if item.size is not None: props[DAV+'getcontentlength'] = str(item.size)
        extra = getattr(self, 'extra_dav_properties', None)
        extensions = extra(path, mode, requested) if extra is not None else {}
        props.update(dict.fromkeys(extensions))
        keys = list(props) + [k for k in requested if k not in props] if mode != 'prop' else requested
        for found in (True, False):
            selected = [k for k in keys if (k in props) == found]
            if not selected: continue
            propstat = ET.SubElement(response, DAV+'propstat'); prop = ET.SubElement(propstat, DAV+'prop')
            for key in selected:
                element = ET.SubElement(prop, key)
                if mode != 'propname' and found:
                    if key in extensions:
                        element.text = extensions[key].text
                        element.extend(extensions[key])
                    else: element.text = props[key]
                    if key == DAV+'resourcetype' and item.directory: ET.SubElement(element, DAV+'collection')
            ET.SubElement(propstat, DAV+'status').text = 'HTTP/1.1 200 OK' if found else 'HTTP/1.1 404 Not Found'
        return response

    def target_classification(self, target):
        if target == '*': return 'asterisk'
        if target == '/': return 'root'
        if self.mount_name is not None:
            prefix = '/' + quote(self.mount_name, safe='')
            if target == prefix or target == prefix + '/': return 'mount_root'
            if target.startswith(prefix + '/'): return 'mount_child'
            return 'other_path'
        return 'child_path' if target.startswith('/') else 'other_path'
    def authentication_failure(self, request):
        if self.authorization is not None and not hmac.compare_digest(
                request.headers.get('authorization', '').encode(), self.authorization.encode()):
            return Response(401, {'WWW-Authenticate': 'Basic realm="MacdroidBridge", charset="UTF-8"',
                                  'DAV': '1', 'Allow': 'OPTIONS, PROPFIND'},
                            head=request.method == 'HEAD', resource_kind='unresolved',
                            diagnostic_stage='authentication' if request.method in ('GET','HEAD') else None)
        return None

    def handle(self, request, cancel=None):
        # Authentication precedes even metadata scope acquisition and path lookup.
        challenge = self.authentication_failure(request)
        if challenge is not None:
            return challenge
        try:
            context = getattr(self.metadata, 'request_context', None)
            with context(cancel) if context else nullcontext():
                if 'x-mountora-export' in request.headers:
                    from verified_export import response_for
                    response = response_for(self, request, cancel)
                else:
                    response = self._handle(request)
            if request.method in ('GET','HEAD') and response.node:
                response.resource_kind = 'directory' if response.node.directory else 'regular_file'
                response.diagnostic_stage = 'response_prepared'
            return response
        except Failure as error:
            kind = getattr(error, 'resource_kind', 'unresolved')
            stage = getattr(error, 'diagnostic_stage', None) or ('path_resolution' if request.method in ('GET','HEAD') else None)
            category = getattr(error, 'error_category', None)
            if category is None and request.method in ('GET','HEAD'):
                category = {404:'not_found', 409:'stale_metadata', 416:'invalid_range',
                            502:'invalid_metadata', 503:'unavailable', 507:'insufficient_space'}.get(error.status, 'request_rejected')
            if request.method == 'PROPFIND' and error.status >= 500:
                category = propfind_failure_category(error)
            dir_id = getattr(error, 'directory_id', None)
            return Response(error.status, error.headers, error.body, head=request.method == 'HEAD',
                            resource_kind=kind, diagnostic_stage=stage, error_category=category,
                            directory_id=dir_id,
                            mtp_operation=getattr(error, 'mtp_operation', None),
                            mtp_response_code=getattr(error, 'mtp_response_code', None))
    def _handle(self, request):
        if request.method in MUTATING: raise Failure(403, 'read-only policy')
        metadata_only = getattr(self.metadata, 'supports_content', True) is False
        if metadata_only and request.method in ('GET', 'HEAD'):
            raise Failure(503, 'MTP content disabled', {'Allow': 'OPTIONS, PROPFIND'})
        target = request.resource_path if request.resource_path is not None else request.target
        if request.method == 'OPTIONS' and target == '*':
            return Response(200, {'Allow': 'OPTIONS, PROPFIND' if metadata_only else ALLOW, 'DAV': '1'})
        if self.mount_name is not None:
            prefix = '/' + quote(self.mount_name, safe='')
            # WebDAVFS may address the mounted collection as the origin root
            # even when NetFS was given a named URL path. Keep this alias within
            # the same authenticated, read-only namespace.
            if target == '/' or target == prefix: target = '/'
            elif target.startswith(prefix + '/'): target = target[len(prefix):]
            else: raise Failure(404, 'not found')
        parts = path_parts(target)
        node = self.resolve(parts)
        if target.endswith('/') and parts and not node.directory: raise Failure(404, 'not collection')
        allowed = 'OPTIONS, PROPFIND' if metadata_only or node.directory or node.content_key is None or node.size is None else ALLOW
        if request.method not in ALLOW.split(', '): raise Failure(405, 'unsupported method', {'Allow': allowed})
        if request.method == 'OPTIONS':
            dir_id = None
            if node.directory:
                get_dir_id = getattr(self.metadata, 'directory_id', None)
                if callable(get_dir_id): dir_id = get_dir_id(node)
            return Response(200, {'Allow': allowed, 'DAV': '1'},
                            directory_id=dir_id,
                            resource_kind='directory' if node.directory else 'regular_file')
        if request.method == 'PROPFIND':
            depth = request.headers.get('depth', 'infinity')
            if depth == 'infinity':
                raise Failure(403, 'finite depth only', {'Content-Type': 'application/xml; charset=utf-8'},
                              b'<D:error xmlns:D="DAV:"><D:propfind-finite-depth/></D:error>')
            if depth not in ('0', '1'): raise Failure(400, 'depth')
            mode, requested = prop_request(request.body)
            return self._propfind(parts, node, depth, mode, requested)
        if node.directory:
            error=Failure(405, 'collection content unsupported', {'Allow': 'OPTIONS, PROPFIND'})
            error.resource_kind='directory'; error.diagnostic_stage='object_validation'; raise error
        if node.size is None or node.content_key is None:
            error=Failure(503, 'metadata only', {'X-Macdroid-Capability':
                'object-size-unavailable' if node.size is None else 'content-unavailable'}); error.resource_kind='regular_file'
            error.diagnostic_stage='object_validation'; raise error
        if not 0 <= node.size <= MAX_OBJECT_SIZE:
            error=Failure(503, 'content cap'); error.resource_kind='regular_file'
            error.diagnostic_stage='object_validation'; raise error
        # HEAD ignores Range. GET must never turn an unsupported/malformed range into a full download.
        if request.method == 'GET' and 'range' in request.headers and not request.headers['range']:
            raise Failure(416, 'empty range', {'Content-Range':f'bytes */{node.size}'})
        range_header = request.headers.get('range') if request.method == 'GET' and 'if-range' not in request.headers else None
        try: offset, count, ranged = byte_range(range_header, node.size)
        except Failure as error:
            error.resource_kind='regular_file'; error.diagnostic_stage='range_validation'; raise
        content_type = mimetypes.guess_type(node.name)[0] or 'application/octet-stream'
        node_ranges = getattr(self.content, 'supports_ranges_for_node', None)
        range_support = (node_ranges(node) if callable(node_ranges) else
                         getattr(self.content, 'supports_ranges_for', lambda size: True)(node.size))
        if request.method == 'GET' and request.headers.get('range') and ('if-range' in request.headers or not range_support):
            raise Failure(501, 'device cannot provide requested range',
                          {'Accept-Ranges':'none', 'X-Macdroid-Capability':'partial-object-unavailable'})
        headers = {'Content-Type': content_type, 'Accept-Ranges': 'bytes' if range_support else 'none', 'Content-Length': str(count)}
        if ranged: headers['Content-Range'] = f'bytes {offset}-{offset+count-1}/{node.size}'
        if request.method == 'GET' and request.headers.get('x-mountora-edit-copy') == '1':
            if ranged or self.authorization is None:
                raise Failure(400, 'edit copy requires an authenticated full read')
            identity = node.identity
            def evidence(values):
                return hashlib.sha256(json.dumps(values, separators=(',', ':')).encode()).hexdigest()

            # These are observations associated with the streamed node. They
            # do not give the backend a version-conditional write capability.
            headers['X-Mountora-Source'] = evidence([
                identity.generation, identity.namespace, identity.storage, identity.handle,
            ]) + '.' + evidence([node.content_key, node.size, node.modified, node.format])
        return Response(206 if ranged else 200, headers, node=node, offset=offset, count=count,
                        head=request.method=='HEAD', resource_kind='regular_file',
                        diagnostic_stage='response_prepared', request_id=request.request_id)

@dataclass
class Delivery:
    status: int
    committed: bool = False
    sent: int = 0
    content_sha256: str | None = None
    complete: bool = False  # Server output only, never proof of client receipt.
    failure: str | None = None
    failure_http_status: int | None = None
    headers: dict = field(default_factory=dict)
    failure_stage: str | None = None
    failure_category: str | None = None
    resource_kind: str | None = None
    directory_id: str | None = None
    entry_count: int | None = None
    mtp_operation: str | None = None
    mtp_response_code: int | None = None
    request_id: str | None = None


def write_all(sink, data, cancel, on_write=None):
    view = data if isinstance(data, memoryview) else memoryview(data)
    while view:
        cancel.check()
        written = sink.write(view)
        available = len(view)
        if written is None or not 0 < written <= available:
            raise OSError('short/invalid sink write')
        if on_write is not None:
            on_write(written)
        if written == available:
            return
        view = view[written:]


def valid_stream_chunk(chunk, limit):
    if isinstance(chunk, bytes):
        return 0 < len(chunk) <= limit
    return (isinstance(chunk, memoryview) and isinstance(chunk.obj, bytes)
            and chunk.ndim == 1 and chunk.itemsize == 1 and chunk.c_contiguous
            and 0 < chunk.nbytes <= limit)


def checked_stream(source, count, cancel, validate):
    """Finish source checks before a client can see Content-Length bytes.

    Small GETs and ranges can fail before even sending success headers. For a
    larger request, retain just the last fragment until EOF and final checks.
    The loopback server admits at most four concurrent requests.
    """
    staged = bytearray(count) if 0 < count <= MAX_RESPONSE else None
    tail = None
    received = 0
    for chunk in source:
        cancel.check()
        if not valid_stream_chunk(chunk, min(CHUNK, count - received)):
            raise Failure(502, 'invalid streamed body chunk')
        end = received + len(chunk)
        if staged is not None:
            staged[received:end] = chunk
        elif end == count:
            tail = bytes(chunk)
        else:
            yield chunk
        received = end
        del chunk
    if received != count:
        raise Failure(502, 'short streamed body')
    cancel.check()
    validate()
    if staged is not None:
        view = memoryview(staged)
        for start in range(0, count, CHUNK):
            yield view[start:start + CHUNK]
    elif tail is not None:
        yield tail


def _send_unleased(handler, response, sink, cancel=None, close=False, *, prepare_stage=True):
    """Blocking writes provide backpressure; content buffers are bounded by chunk size.

    First chunk validated before headers. No second response or success record after
    a committed transfer fails. abort() must close the transport, not append data.
    """
    cancel = cancel or Cancel()
    result = Delivery(response.status)
    result.request_id = response.request_id
    result.resource_kind = response.resource_kind
    result.directory_id = response.directory_id
    result.entry_count = response.entry_count
    source = body_stream = None
    def record_write(amount):
        result.sent += amount
    stage_lease = None
    digest = (hashlib.sha256()
              if prepare_stage and getattr(handler, 'capture_download_digest', False) and response.node and not response.head
              and response.status == 200 and response.offset == 0 and response.count == response.node.size
              else None)

    def write_content(data):
        write_all(sink, data, cancel, on_write=record_write)
        if digest is not None:
            digest.update(data)

    streaming_content = bool(getattr(handler.content, 'supports_streaming', False)) and callable(
        getattr(handler.content, 'stream_with_request_id', None))

    def read(offset, count):
        cancel.check()
        if not handler.metadata.current(response.node): raise Failure(409, 'stale identity')
        correlated_read = getattr(handler.content, 'read_with_request_id', None)
        data = (correlated_read(response.node, offset, count, cancel, response.request_id)
                if callable(correlated_read) else handler.content.read(response.node, offset, count, cancel))
        if len(data) != count: raise Failure(502, 'source byte count')
        digest = getattr(handler.content, 'digest', None)
        if digest is not None and hashlib.sha256(data).hexdigest() != digest(response.node, offset, count):
            raise Failure(502, 'source digest')
        # At the representation boundary, independently require EOF before
        # committing its last chunk (or the empty response headers).
        if offset + count == response.node.size:
            if handler.content.read(response.node, response.node.size, 1, cancel) != b'':
                raise Failure(502, 'source did not reach EOF')
        cancel.check()
        if not handler.metadata.current(response.node): raise Failure(409, 'stale identity')
        return data
    try:
        # Verify framing before reading content or committing any success bytes.
        # A correct stream with a wrong header can otherwise look complete to
        # an HTTP client before our internal byte-count check runs.
        expected_length = (response.count if response.node else
                           response.body_length if response.body_file is not None else len(response.body))
        if response.verified_export:
            expected_length += 32
        declared = response.headers.get('Content-Length', str(expected_length))
        if (not isinstance(declared, str) or not re.fullmatch(r'[0-9]{1,20}', declared) or
                int(declared) != expected_length or
                any(name.lower() == 'transfer-encoding' or
                    (name.lower() == 'content-length' and name != 'Content-Length')
                    for name in response.headers)):
            raise Failure(500, 'response framing')
        cancel.check()
        if response.validate: response.validate()
        first = b''
        if response.node:
            if not handler.metadata.current(response.node): raise Failure(409, 'stale identity')
            if not response.head:
                stages = getattr(handler, 'download_stages', None) if (prepare_stage and not response.verified_export
                          and "X-Mountora-Source" not in response.headers) else None
                if stages is not None and stages.eligible(response.node):
                    from download_staging import staged_chunks
                    headers = dict(response.headers, **{'Content-Length': str(response.node.size)})
                    headers.pop('Content-Range', None)
                    headers.pop('X-Mountora-Export', None)
                    whole = replace(response, status=200, headers=headers, offset=0, count=response.node.size,
                                    verified_export=False, export_sha256=None)
                    with_stage = stages.open(response.node, cancel, lambda writer: _send_unleased(
                        handler, whole, writer, cancel, close, prepare_stage=False))
                    file = with_stage.__enter__()
                    stage_lease = with_stage
                    if not handler.metadata.current(response.node):
                        raise Failure(409, 'stale identity')
                    source = staged_chunks(file, response.offset, response.count, cancel)
                elif streaming_content:
                    source = handler.content.stream_with_request_id(
                        response.node,response.offset,response.count,cancel,response.request_id)

                if source is not None:
                    streaming_content = True
                    def validate_source():
                        if not handler.metadata.current(response.node):
                            raise Failure(409, 'stale identity')
                        if response.validate:
                            response.validate()

                    body_stream = checked_stream(source, response.count, cancel, validate_source)
                    first = next(body_stream, b'')
                else:
                    first = read(response.offset, min(CHUNK, response.count)) # zero-count validates exact empty EOF
        headers = {'Date': formatdate(usegmt=True), 'Server': 'MacdroidSynthetic/0.1',
                   'Cache-Control': 'no-store', 'Connection': 'close' if close else 'keep-alive', **response.headers}
        headers.setdefault('Content-Length', str(expected_length))
        result.headers = headers.copy()
        if 'Transfer-Encoding' in headers: raise Failure(500, 'response framing')
        wire = f'HTTP/1.1 {response.status} {HTTPStatus(response.status).phrase}\r\n'
        wire += ''.join(f'{key}: {value}\r\n' for key, value in headers.items()) + '\r\n'
        result.committed = True # Any partial header write is already committed.
        write_all(sink, wire.encode('ascii'), cancel)
        if not response.head:
            if response.node:
                if streaming_content and body_stream is not None:
                    write_content(first)
                    first = b''
                    for data in body_stream:
                        write_content(data)
                        del data
                else:
                    data = first
                    del first
                    while result.sent < response.count:
                        write_content(data)
                        if result.sent < response.count:
                            data = read(response.offset + result.sent, min(CHUNK, response.count-result.sent))
            else:
                if response.validate: response.validate()
                if response.body_file is None:
                    write_all(sink, response.body, cancel, on_write=record_write)
                while response.body_file is not None and result.sent < expected_length:
                    if response.validate: response.validate()
                    data = os.pread(response.body_file.fileno(), min(CHUNK, expected_length-result.sent), result.sent)
                    if not data: raise Failure(502, 'short metadata spool')
                    write_all(sink, data, cancel, on_write=record_write)
        cancel.check()
        sink.flush()
        cancel.check()
        # Checked streams validate the source before releasing the complete body.
        if body_stream is None:
            if response.node and not handler.metadata.current(response.node):
                raise Failure(409, 'stale identity')
            if response.validate:
                response.validate()
        if response.verified_export:
            if digest is None:
                raise Failure(502, 'missing verified export checksum')
            if response.export_sha256 is not None and not hmac.compare_digest(digest.digest(), response.export_sha256):
                raise Failure(502, 'download differs from Android source SHA-256')
            # A client can publish only after receiving this footer. Native
            # EOF, exact byte counts and final identity checks precede it.
            write_all(sink, digest.digest(), cancel)
            sink.flush()
        result.complete = True
        if digest is not None:
            result.content_sha256 = digest.hexdigest()
    except Exception as error:
        result.failure = error.reason if isinstance(error, Failure) else type(error).__name__
        if isinstance(error, Failure):
            result.failure_http_status = error.status
        result.failure_stage = getattr(error, 'stage', None) or ('content_transfer' if response.node else response.diagnostic_stage or 'response_write')
        result.failure_category = getattr(error, 'category', None) or (
            'client_disconnect' if isinstance(error, (BrokenPipeError, ConnectionResetError)) else
            'http_failure' if isinstance(error, Failure) else 'transportFailure')
        result.mtp_operation = getattr(error, 'operation', None) or response.mtp_operation
        result.mtp_response_code = getattr(error, 'response_code', None) or response.mtp_response_code
        short_body = result.committed and response.node and not response.head and (response.verified_export or result.sent < response.count)
        if not result.committed and not cancel.event.is_set():
            failure = Response(error.status if isinstance(error, Failure) else 502, head=response.head)
            delivered = send(handler, failure, sink, cancel, close=True)
            result.status, result.committed, result.headers = delivered.status, delivered.committed, delivered.headers
        # WebDAVFS can treat an orderly FIN after a partial 200/206 as EOF.
        abort = getattr(sink, 'abort_incomplete', None) if short_body else None
        (abort or sink.abort)()
    finally:
        if body_stream is not None:
            body_stream.close()
        close_source = getattr(source, 'close', None)
        if callable(close_source):
            close_source()
        if stage_lease is not None:
            try:
                if not result.complete:
                    stages.discard(response.node.identity)
            finally:
                stage_lease.__exit__(None, None, None)
    return result


def send(handler, response, sink, cancel=None, close=False):
    """Keep the selected object stable for the duration of one GET."""
    if response.node is not None and not response.head and hasattr(handler, 'object_lease'):
        with handler.object_lease(response.node, cancel):
            return _send_unleased(handler, response, sink, cancel, close)
    lease = getattr(handler.metadata, 'content_lease', None)
    if response.node is not None and not response.head and lease is not None:
        with lease(cancel):
            return _send_unleased(handler, response, sink, cancel, close)
    return _send_unleased(handler, response, sink, cancel, close)


def serve_connection(handler, source, sink, cancel=None, max_requests=32, log=lambda event: None,
                     close_after_response=False, expected_host='127.0.0.1:18765'):
    """Transport-neutral connection loop, used by tests and the unlaunched runner."""
    cancel = cancel or Cancel()
    for index in range(max_requests):
        # Diagnostic provenance only. Include buffered pipeline bytes and bytes
        # received inside a readline that times out before returning a line.
        input_start = getattr(source, 'input_position', None)
        line_state = {'parsed':False}
        auth_state = {'present':None}
        def request_line_event(event):
            line_state['parsed'] = event['parsed']
            log({'event':'request_line', 'request':index, **event})
        def authorization_event(present):
            auth_state['present'] = present
            log({'event':'request_authorization', 'request':index, 'present':present})
        try: request = read_request(source, expected_host=expected_host, on_request_line=request_line_event,
                                    on_authorization=authorization_event)
        except (Failure, OSError) as error:
            received = getattr(source, 'received_bytes', None)
            request_bytes = received-input_start if type(received) is int and type(input_start) is int else None
            result = send(handler, Response(error.status if isinstance(error, Failure) else 400), sink, cancel, close=True)
            reason = error.reason if isinstance(error, Failure) else type(error).__name__
            close_reason = ('server_cancelled' if cancel.event.is_set() else
                            'socket_timeout' if isinstance(error, TimeoutError) else
                            'parse_error' if isinstance(error, Failure) else 'socket_error')
            log({'event':'parse_error', 'request':index, 'status':result.status,
                 'reason':reason[:128], 'request_line_parsed':line_state['parsed'],
                 'authorization_present':auth_state['present'],
                 'request_bytes_received':request_bytes,
                 'first_bytes_received':getattr(source, 'first_bytes_received', False),
                 'close_reason':close_reason})
            sink.abort(); return close_reason
        if request is None:
            return 'peer_closed_without_request' if index == 0 else 'peer_closed'
        close = request.close or index == max_requests-1 or close_after_response
        request_started = time.monotonic()
        request.request_id = secrets.token_hex(16)
        response = handler.handle(request, cancel)
        response.request_id = request.request_id
        try: response_size = int(response.headers.get('Content-Length','0'))
        except (TypeError,ValueError): response_size = 0
        log({'event':'request_start','request':index,'method':request.method,
             'request_id':request.request_id,'status':response.status,
             'transfer_size':response_size,'resource_kind':response.resource_kind,
             'request_kind':('content_requested' if request.method == 'GET' else 'metadata_only' if request.method in ('OPTIONS','HEAD','PROPFIND') else 'unsupported'),
             'content_scope':('range_requested' if request.method == 'GET' and 'range' in request.headers
                              else 'full_object' if request.method == 'GET' else 'none')})
        result = send(handler, response, sink, cancel, close)
        try: transfer_size = int(result.headers.get('Content-Length', '0'))
        except (TypeError, ValueError): transfer_size = 0
        target_diagnostics = classify_request_target(
            request.target, getattr(handler, 'mount_name', None), expected_host)
        log({'event':'request', 'request':index, 'request_line_parsed':True,
             'first_bytes_received':getattr(source, 'first_bytes_received', True),
             'method':request.method,
             'request_kind':('content_requested' if request.method == 'GET' else 'metadata_only' if request.method in ('OPTIONS','HEAD','PROPFIND') else 'unsupported'),
             'content_scope':('range_requested' if request.method == 'GET' and 'range' in request.headers
                              else 'full_object' if request.method == 'GET' else 'none'),
             'target':_log_target(request.target),
             'user_agent':_log_user_agent(request.headers.get('user-agent', '')),
             'authorization_present':auth_state['present'],
             'authentication_result':(
                 'not_required' if getattr(handler, 'authorization', None) is None else
                 'rejected' if auth_state['present'] and result.status == 401 else
                 'accepted' if auth_state['present'] else
                 'challenge_issued' if result.status == 401 else 'missing'),
             **target_diagnostics,
             'request_id':request.request_id,
             'depth':request.headers.get('depth'), 'range':request.headers.get('range'),
             'response_headers':result.headers, 'status':result.status, 'sent':result.sent,
             'transfer_size':transfer_size,
             'transfer_status':('complete' if result.complete else
                                'cancelled' if cancel.event.is_set() else 'failed'),
             'complete':result.complete, 'response_committed':result.committed,
             'failure':result.failure, 'close':close,
             'resource_kind':result.resource_kind or response.resource_kind,
             'directory_id':result.directory_id or response.directory_id,
             'entry_count':result.entry_count or response.entry_count,
             'failure_stage':result.failure_stage or response.diagnostic_stage,
             'failure_category':result.failure_category or response.error_category,
             'mtp_operation':result.mtp_operation or response.mtp_operation,
             'mtp_response_code':result.mtp_response_code or response.mtp_response_code,
             'elapsed_ms':int((time.monotonic()-request_started)*1000)})
        if close or not result.complete:
            sink.abort()
            if cancel.event.is_set(): return 'server_cancelled'
            if request.close: return 'peer_requested_close'
            if close_after_response: return 'server_requested_close'
            if index == max_requests-1: return 'request_limit'
            return 'response_incomplete'
    return 'request_limit'
