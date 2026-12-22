"""Stage a verified file or directory from the app-owned loopback service."""
import base64
from contextlib import contextmanager
import hashlib
from http.client import HTTPConnection, HTTPException
import json
import os
import re
import socket
import stat
import sys
from threading import Event, Lock, Thread
from urllib.parse import quote

if __name__ == '__main__':
    # The -I launcher omits even the signed app's script directory.
    sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

from verified_export import CATALOG_LIMIT, ENTRY_LIMIT, IDENTITY, MODE, TRAILER, reference_timeout
from webdav import Failure, safe_name

DIR = os.O_RDONLY | os.O_NOFOLLOW | os.O_DIRECTORY
NEW = os.O_RDWR | os.O_NOFOLLOW | os.O_CREAT | os.O_EXCL
CHUNK = 256 * 1024
MAX_DEPTH = 128


def identity(info):
    return [info.st_dev, info.st_ino]


class Transfer:
    def __init__(self, host, port, password):
        if (re.fullmatch(r'(?:127\.0\.0\.1|[a-z0-9-]+\.localhost)', host) is None
                or type(port) is not int or not 1024 <= port <= 65535
                or re.fullmatch(r'[a-f0-9]{48}', password) is None):
            raise ValueError('invalid private download endpoint')
        self.host, self.port = host, port
        self.auth = 'Basic ' + base64.b64encode(f'finder:{password}'.encode()).decode()
        self.cancelled = Event()
        self.lock = Lock()
        self.socket = None

    def cancel(self):
        self.cancelled.set()
        with self.lock:
            if self.socket is not None:
                try:
                    self.socket.shutdown(socket.SHUT_RDWR)
                except OSError:
                    pass

    def check(self):
        if self.cancelled.is_set():
            raise InterruptedError('download cancelled')

    @contextmanager
    def get(self, parts, mode, expected=None, *, size=0):
        self.check()
        wire = HTTPConnection('127.0.0.1', self.port, timeout=reference_timeout(size))
        try:
            wire.connect()
            with self.lock:
                self.check()
                self.socket = wire.sock
            headers = {'Authorization': self.auth, 'Host': f'{self.host}:{self.port}', MODE: mode}
            if expected is not None:
                headers[IDENTITY] = expected
            wire.request('GET', '/' + '/'.join(quote(part, safe='') for part in parts), headers=headers)
            response = wire.getresponse()
            try:
                size = response.getheader('Content-Length') or ''
                if (response.status != 200 or response.getheader(MODE) != mode
                        or re.fullmatch(r'[0-9]{1,21}', size) is None):
                    raise OSError('verified download response refused')
                yield response, int(size)
            finally:
                response.close()
        finally:
            with self.lock:
                self.socket = None
            wire.close()

    def catalog(self, parts):
        with self.get(parts, 'catalog-v1') as (response, length):
            if length > CATALOG_LIMIT:
                raise ValueError('catalog too large')
            data = response.read(length)
            if len(data) != length:
                raise OSError('short export catalog')
        record = json.loads(data)
        if (not isinstance(record, dict) or type(record.get('directory')) is not bool
                or re.fullmatch(r'[a-f0-9]{64}', record.get('identity', '')) is None):
            raise ValueError('invalid catalog descriptor')
        safe_name(record['name'])
        if record['directory']:
            if not isinstance(record.get('children'), list) or len(record['children']) > ENTRY_LIMIT:
                raise ValueError('invalid folder inventory')
        elif type(record.get('size')) is not int or not 0 <= record['size'] < (1 << 64):
            raise ValueError('invalid file size')
        return record

    def file(self, parts, descriptor, parent, name):
        expected = descriptor['size']
        disk = os.fstatvfs(parent)
        if expected > disk.f_bavail * disk.f_frsize:
            raise OSError('insufficient local storage')
        with self.get(parts, 'file-v1', descriptor['identity'], size=expected) as (response, size):
            if size != expected + TRAILER:
                raise OSError('verified file length changed')
            with os.fdopen(os.open(name, NEW, 0o600, dir_fd=parent), 'w+b') as file:
                remaining = expected
                while remaining:
                    self.check()
                    data = response.read(min(CHUNK, remaining))
                    if not data:
                        raise OSError('short download')
                    file.write(data)
                    remaining -= len(data)
                digest = response.read(TRAILER)
                if len(digest) != TRAILER:
                    raise OSError('missing verification footer')
                file.flush()
                os.fsync(file.fileno())
                file.seek(0)
                saved = hashlib.file_digest(file, 'sha256')
                if saved.digest() != digest or os.fstat(file.fileno()).st_size != expected:
                    raise OSError('saved copy failed SHA-256 verification')
                return saved.hexdigest()


def stage(transfer, parts, directory, *, progress=lambda: None):
    plan = {}
    stack = [(parts, None, 0)]
    while stack:
        transfer.check()
        path, expected_kind, depth = stack.pop()
        if depth > MAX_DEPTH or len(plan) >= ENTRY_LIMIT:
            raise ValueError('export tree exceeds the inventory limit')
        descriptor = transfer.catalog(path)
        if expected_kind is not None and descriptor['directory'] != expected_kind:
            raise OSError('export entry type changed')
        plan[path] = descriptor
        if descriptor['directory']:
            if len(plan) + len(stack) + len(descriptor['children']) > ENTRY_LIMIT:
                raise ValueError('export tree exceeds the inventory limit')
            seen = set()
            for child in reversed(descriptor['children']):
                name = safe_name(child['name'])
                kind = child.get('directory')
                if type(kind) is not bool or name in seen:
                    raise ValueError('ambiguous folder inventory')
                seen.add(name)
                stack.append(((*path, name), kind, depth + 1))

    with os.fdopen(os.open('receipt.jsonl', NEW, 0o600, dir_fd=directory), 'w') as receipt:
        def record(event, **data):
            receipt.write(json.dumps(dict(state=event, **data), ensure_ascii=True) + '\n')
            receipt.flush()
            os.fsync(receipt.fileno())

        def write(path, parent, name):
            transfer.check()
            descriptor = plan[path]
            if descriptor['directory']:
                os.mkdir(name, mode=0o700, dir_fd=parent)
                fd = os.open(name, DIR, dir_fd=parent)
                try:
                    for child in descriptor['children']:
                        child_name = child['name']
                        write((*path, child_name), fd, child_name)
                    os.fsync(fd)
                finally:
                    os.close(fd)
            else:
                digest = transfer.file(path, descriptor, parent, name)
                record('file_verified', path=list(path), size=descriptor['size'], sha256=digest)
                progress()

        record('staging', source=list(parts))
        try:
            write(parts, directory, 'payload')
            for path, before in plan.items():
                if transfer.catalog(path) != before:
                    raise OSError('Android inventory changed during download')
            transfer.check()
            record('verified_before_publication', entries=len(plan))
            os.fsync(directory)
        except (OSError, ValueError, KeyError, TypeError, Failure, HTTPException):
            record('interrupted')
            raise


def run(config):
    transfer = Transfer(config['host'], config['port'], config['password'])
    parts = tuple(safe_name(part) for part in config['parts'])
    if not parts:
        raise ValueError('select a file or folder in Android storage')
    if re.fullmatch(r'\.mountora-download-[a-f0-9]{32}', config['stage']) is None:
        raise ValueError('invalid private stage')
    parent = os.open(config['parent'], DIR)
    try:
        if identity(os.fstat(parent)) != config['parentId']:
            raise OSError('chosen destination directory changed')
        directory = os.open(config['stage'], DIR, dir_fd=parent)
        try:
            info = os.fstat(directory)
            if identity(info) != config['stageId'] or info.st_uid != os.getuid() or info.st_mode & 0o077:
                raise OSError('private stage changed')
            Thread(target=lambda: (os.read(0, 1), transfer.cancel()), daemon=True).start()
            stage(transfer, parts, directory, progress=lambda: os.write(1, b'v'))
        finally:
            os.close(directory)
    finally:
        os.close(parent)


if __name__ == '__main__':
    try:
        with open(0, 'rb', buffering=0, closefd=False) as control:
            config = json.loads(control.readline(32769))
        run(config)
    except (OSError, ValueError, KeyError, TypeError, Failure, HTTPException):
        sys.exit(1)
