"""Private, bounded-memory store for a verified directory generation."""
from functools import lru_cache
from pathlib import Path
import shutil
import sqlite3
from threading import RLock
from tempfile import mkdtemp
from urllib.parse import quote
from weakref import finalize
from xml.etree import ElementTree as ET

from webdav import DAV, Failure, Identity, Node, href, safe_name

DISK_RESERVE = 1024 ** 3


class DirectoryRows:
    """Serialize one PROPFIND projection with a bounded set of child row shapes."""
    apple_binding = b' xmlns:ns1="http://www.apple.com/webdav_fs/props/"'
    header = b'<?xml version="1.0" encoding="utf-8"?><D:multistatus xmlns:D="DAV:"' + apple_binding + b'>'

    def __init__(self, handler, mode, requested, parent):
        self.handler, self.mode, self.requested = handler, mode, requested
        self.parent = parent
        self.parent_href = href(parent, True).encode('ascii')
        self.shapes = {}

    @classmethod
    def _serialize(cls, row):
        head, separator, content = ET.tostring(row, encoding='utf-8').partition(b'>')
        dav = b'<D:response xmlns:D="DAV:"'
        if head in (dav, dav + cls.apple_binding):
            head = b'<D:response'
        # WebDAVFS scans from the href buffer for an ampersand. CDATA
        # bounds the percent-encoded URI without changing its XML value.
        prefix, href_start, remainder = content.partition(b'<D:href>')
        uri, href_end, suffix = remainder.partition(b'</D:href>')
        if href_start and href_end and b'&' not in uri and b']]>' not in uri:
            content = prefix + href_start + b'<![CDATA[' + uri + b']]>' + href_end + suffix
        return head + separator + content

    def encode(self, path, item, label):
        return self._serialize(self.handler._property_row(path, item, label, self.mode, self.requested))

    def child(self, item, label):
        # Only direct device children below a volume. Quota, mount aliases
        # and locks can vary by path and need the full property builder.
        if (not self.parent or self.handler.mount_name is not None
                or getattr(self.handler, '_published_leases', ())):
            return self.encode(self.parent + (label,), item, label)
        shape = (item.directory, item.size is not None, item.modified is not None)
        if shape not in self.shapes:
            row = self.handler._property_row(self.parent + (label,), item, label, self.mode, self.requested)
            fields = []
            for element in row.iter():
                if element.text is not None and element.tag in (
                        DAV+'href', DAV+'displayname', DAV+'getcontentlength', DAV+'getlastmodified'):
                    fields.append(element.tag)
                    # NUL cannot occur in an XML request or a validated name.
                    element.text = '\0'
            pieces = self._serialize(row).split(b'\0')
            if len(pieces) != len(fields) + 1:
                raise Failure(502, 'invalid directory row')
            self.shapes[shape] = pieces[0], tuple(zip(fields, pieces[1:]))

        prefix, fields = self.shapes[shape]
        output = [prefix]
        for tag, suffix in fields:
            if tag == DAV+'href':
                value = self.parent_href + quote(label, safe='').encode('ascii')
                if item.directory:
                    value += b'/'
            elif tag == DAV+'displayname':
                value = label.replace('&', '&amp;').replace('<', '&lt;').replace('>', '&gt;').encode('utf-8')
            elif tag == DAV+'getcontentlength':
                value = str(item.size).encode('ascii')
            else:
                value = item.modified.encode('ascii')  # validated GMT date
            output.extend((value, suffix))
        return b''.join(output)


class DirectorySpool:
    def __init__(self, node, name_key, date):
        self.node, self.name_key, self.date = node, name_key, lru_cache(maxsize=128)(date)
        self.path = Path(mkdtemp(prefix='macdroid-directory-')) / 'listing.sqlite'
        self.lock = RLock()
        self.rows = 0
        self.check_disk_at = 0
        try:
            self.db = sqlite3.connect(self.path, check_same_thread=False)
        except BaseException:
            shutil.rmtree(self.path.parent)
            raise
        self.close = finalize(self, self._dispose, self.db, self.path.parent)
        try:
            self.db.execute('PRAGMA cache_size=-2048')
            self.db.execute('PRAGMA temp_store=FILE')
            self.db.execute('PRAGMA trusted_schema=OFF')
            self.db.execute('PRAGMA journal_mode=OFF')
            self.db.execute('PRAGMA synchronous=OFF')
            free = shutil.disk_usage(self.path.parent).free - DISK_RESERVE
            if free < 4096:
                raise Failure(507, 'directory scratch space unavailable')
            page_bytes, = self.db.execute('PRAGMA page_size').fetchone()
            self.db.execute(f'PRAGMA max_page_count={free // page_bytes}')
            self.db.executescript('''
                CREATE TABLE rows (handle INTEGER PRIMARY KEY, name TEXT NOT NULL, key TEXT NOT NULL,
                    display TEXT, display_key TEXT, format INTEGER NOT NULL, size TEXT,
                    readable INTEGER NOT NULL, modified TEXT);
            ''')
        except BaseException:
            self.close()
            raise

    @staticmethod
    def _dispose(db, directory):
        try:
            db.close()
        finally:
            shutil.rmtree(directory)

    def append(self, rows):
        def record(item):
            handle = item['handle']
            kind = item['format']
            size = item['size'] if kind != 0x3001 else None
            if (type(handle) is not int or not 0 < handle < 0xffffffff or handle == self.node.identity.handle
                    or item['parent'] != self.node.identity.handle or type(kind) is not int
                    or not 0 <= kind <= 0xffff or (size is not None and
                        (type(size) is not int or not 0 <= size < 1 << 64))):
                raise ValueError('invalid streamed directory row')
            name = safe_name(item['name'])
            key = self.name_key(name)
            modified = item.get('modified')
            return (handle, name, key, name, key, kind, None if size is None else str(size),
                    item.get('readable') is True, self.date(modified) if isinstance(modified, str) else None)

        if self.rows >= self.check_disk_at:
            if shutil.disk_usage(self.path.parent).free <= DISK_RESERVE:
                raise Failure(507, 'directory scratch space unavailable')
            self.check_disk_at = self.rows + 4096
        self.db.executemany('INSERT INTO rows(handle,name,key,display,display_key,format,size,readable,modified) '
                            'VALUES (?,?,?,?,?,?,?,?,?)', map(record, rows))
        self.rows += len(rows)

    def finish(self, count):
        if type(count) is not int or count != self.rows:
            raise ValueError('incomplete streamed directory')
        # Build indexes once per completed scan. The common unique names
        # already have their final display names, only collisions need edits.
        self.db.execute('CREATE INDEX rows_name ON rows(name)')
        self.db.execute('UPDATE rows SET display=NULL, display_key=NULL WHERE name IN '
                        '(SELECT name FROM rows GROUP BY name HAVING COUNT(*)>1)')
        self.db.execute('CREATE UNIQUE INDEX rows_display ON rows(display)')
        cursor = self.db.execute('SELECT handle,name FROM rows WHERE display IS NULL ORDER BY handle')
        for handle, name in cursor:
            stem = f'{name} [MTP-{self.node.identity.storage:x}-{handle:x}]'
            display, suffix = stem, 2
            while self.db.execute('SELECT 1 FROM rows WHERE display=?', (display,)).fetchone():
                display = f'{stem} ({suffix})'
                suffix += 1
            safe_name(display)
            self.db.execute('UPDATE rows SET display=?,display_key=? WHERE handle=?',
                            (display, self.name_key(display), handle))
        self.db.execute('CREATE INDEX rows_key ON rows(key)')
        self.db.execute('CREATE INDEX rows_display_key ON rows(display_key)')
        self.db.commit()

    def _node(self, row):
        handle, name, kind, size, readable, modified = row
        identity = self.node.identity
        return Node(Identity(identity.generation, identity.namespace, identity.storage, handle),
                    name, kind == 0x3001, None if size is None else int(size),
                    'personal-usb' if readable and size is not None else None, modified=modified, format=kind)

    def get(self, handle):
        with self.lock:
            value = self.db.execute('SELECT handle,name,format,size,readable,modified FROM rows WHERE handle=?',
                                    (handle,)).fetchone()
        return self._node(value) if value else None

    def matches(self, key, *, displayed=True):
        column = 'display_key' if displayed else 'key'
        with self.lock:
            values = self.db.execute(f'SELECT handle,name,format,size,readable,modified FROM rows WHERE {column}=? LIMIT 2',
                                     (key,)).fetchall()
        return tuple(map(self._node, values))

    def listing(self):
        with self.lock:
            cursor = self.db.execute('SELECT display,handle,name,format,size,readable,modified FROM rows ORDER BY handle')
        try:
            while True:
                with self.lock:
                    chunk = cursor.fetchmany(256)
                if not chunk:
                    return
                for display, *value in chunk:
                    yield display, self._node(value)
        finally:
            with self.lock:
                cursor.close()

    def overlaps(self, other):
        with self.lock:
            self.db.execute('ATTACH DATABASE ? AS previous', (str(other.path),))
            try:
                return self.db.execute('SELECT 1 FROM rows JOIN previous.rows USING(handle) LIMIT 1').fetchone() is not None
            finally:
                self.db.execute('DETACH DATABASE previous')
