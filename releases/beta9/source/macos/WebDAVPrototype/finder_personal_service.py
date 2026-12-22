"""Private menu-to-Agent session. The bundled executable is the only USB provider."""
import base64
from collections import Counter, OrderedDict, deque
from concurrent.futures import Future, TimeoutError as FutureTimeout
from contextlib import contextmanager
from contextvars import ContextVar
from dataclasses import dataclass, replace
from datetime import datetime, timezone
from email.utils import format_datetime
import hmac
import ipaddress
import json
import os
from pathlib import Path
import re
import secrets
import select
import shutil
import socket
import sqlite3
import subprocess
import sys
from tempfile import TemporaryFile, gettempdir
from threading import Event, Lock, RLock, Thread
from time import monotonic
import unicodedata
from urllib.parse import quote
from xml.etree import ElementTree as ET

from beta_session_state import StopReason
from finder_ordinary_streaming import FinderOrdinaryUSBHandler, FinderOrdinaryUSBServer, OrdinaryFinderFiles
from directory_spool import DISK_RESERVE, DirectoryRows, DirectorySpool
from download_staging import DownloadStages
from finder_write_dav import FinderLocalFiles, name_key
from native_mock_dav import MAX_PAYLOAD, MAX_UPLOAD, GuardedUSBDevice
from webdav import CHUNK, ALLOW, DAV, MUTATING, Failure, Identity, Listing, Node, Response, State, display_children, safe_name, use_native_request_parser


sidecar_request = ContextVar("sidecar_request", default=False)
put_path = ContextVar("put_path", default=())
large_upload_approved = ContextVar("large_upload_approved", default=False)
upload_stat = ContextVar("upload_stat", default=None)
directory_cancel = ContextVar("directory_cancel", default=None)


def device_display_name(model):
    # Manufacturer-published model identifiers. CPH2603 has multiple
    # commercial names, so the identifier alone cannot resolve its region.
    normalized = model.upper()
    if normalized in ('SM-S721B', 'SM-S721B/DS'):
        return 'Galaxy S24 FE'
    if normalized == 'CPH2603':
        return 'OPPO CPH2603'
    return model


def modified_date(value):
    # Without a device zone a local MTP timestamp cannot be mapped to GMT.
    if not isinstance(value, str) or not re.fullmatch(
            r'[0-9]{8}T[0-9]{6}(?:\.[0-9]+)?(?:Z|[+-][0-9]{4})', value):
        return None
    try:
        return format_datetime(datetime.fromisoformat(value).astimezone(timezone.utc), usegmt=True)
    except (ValueError, OverflowError):
        return None


@dataclass(frozen=True)
class DirectoryPage:
    expires: float
    entries: dict
    listing: Listing
    names: dict
    spool: DirectorySpool | None = None


class PersonalUSBDevice(GuardedUSBDevice):
    """Fetch one complete directory at a time, with a bounded metadata cache."""
    directory_limit = 10_000
    cache_row_limit = 20_000
    trace_trial_upload = staticmethod(lambda _stage, _status: None)

    def __init__(self, process, *, token, output, attachment_id=None):
        self._identity_namespace = ('personal-usb' if attachment_id is None else
                                    f'personal-usb:{attachment_id}')
        self._reply_events = None
        self._reply_event_lock = Lock()
        self._admission_stopped = False
        if attachment_id is not None:
            self._reply_events = select.poll()
            self._reply_events.register(output.fileno(), select.POLLHUP | select.POLLERR)
        self._retain_usb_on_close_timeout = attachment_id is not None
        self._pages = OrderedDict()
        self._cache_lock = RLock()
        self._pending = {}
        self._expected_list_parent = None
        self._stream_listings = False
        self._owners = {}
        self._row_count = 0
        self._epoch = 0
        self._dav_response = None
        self._dav_pending = {}
        self._nodes = {}
        self._anchors = {}
        self._refresh_lock = Lock()
        self._refresh = deque(maxlen=16)
        self.device_name = 'Android'
        self.usb_rate = None
        self._volumes = ()
        self._volume_sample = 0
        self._storage_dirty = False
        self._listing_waiters = 0
        self._active_read = None
        self.hybrid = None
        self._upload_pages = None
        self._upload_path = ()
        self.writable = False
        self._qualified_bytes = None
        super().__init__(process, session_token=token, control_output=output)
        # Only the token-bound personal worker can raise either admission limit.
        self.finder_upload_limit = self._upload_limit = self._verified_upload_limit

    def _apply(self, reply):
        generation, revision = reply['generation'], reply['revision']
        if self._generation not in (None, generation) or revision < self._revision:
            raise ValueError('stale personal USB generation')
        self._generation, self._revision = generation, revision
        if reply['quarantined']:
            self.stop_admission(StopReason.WORKER_EXIT)
            return
        with self._cache_lock:
            if self._quarantined:
                return
            if self._root_handle is None:
                root, storage = reply['rootHandle'], reply['storage']
                if reply.get('personalStorage') is not True or root != 0xFFFFFFFF or not 0 < storage < 0xFFFFFFFF:
                    raise ValueError('unexpected ordinary Android storage')
                self._lock = RLock()
                self._root_handle, self._storage = root, storage
                label = reply['deviceName']
                if not isinstance(label, str) or not 1 <= len(label) <= 48 or not label.isprintable():
                    raise ValueError('invalid Android display name')
                self.device_name = label
                rate = reply.get('usbBitsPerSecond')
                self.usb_rate = rate if type(rate) is int and 0 < rate < 1 << 63 else None
                self.writable = reply['writable'] is True
                self._stream_listings = reply.get('directoryStream') is True
                limit = reply.get('verifiedLargeUploadLimit', MAX_UPLOAD)
                if type(limit) is not int or not MAX_UPLOAD <= limit <= MAX_PAYLOAD:
                    raise ValueError('invalid verified upload limit')
                if not self.writable and limit != MAX_UPLOAD:
                    raise ValueError('read-only Android storage advertised large uploads')
                self._verified_upload_limit = limit
                self._anchors = {0: Node(self._id(0), 'Android', True), root: Node(self._id(root), 'Phone', True)}
                self._nodes = dict(self._anchors)
            if 'largeUploadQualifiedBytes' in reply:
                qualified = reply['largeUploadQualifiedBytes']
                if type(qualified) is not int or not 0 <= qualified <= MAX_PAYLOAD:
                    raise ValueError('invalid large-upload qualification')
                self._qualified_bytes = qualified
            if 'volumes' in reply:
                values = reply['volumes']
                if type(values) is not list or len(values) > 16 or any(
                        not isinstance(row.get('name'), str) or len(row['name']) > 32
                        or type(row.get('primary')) is not bool
                        or ((row.get('total') is not None or row.get('free') is not None) and
                            (type(row.get('total')) is not int or type(row.get('free')) is not int or
                             not 0 <= row['free'] <= row['total'] < (1 << 64) - 1))
                        for row in values):
                    raise ValueError('invalid storage information')
                self._volumes = tuple(values)
                self._volume_sample = monotonic()
                self._storage_dirty = False
        if 'objects' not in reply or reply['status'] != 200:
            return
        parent = reply['directory']
        if self._expected_list_parent is not None and parent != self._expected_list_parent:
            raise ValueError('listing response belongs to another directory')
        with self._cache_lock:
            node = self._lookup_node(parent)
        if (type(reply['objects']) is not list or len(reply['objects']) > self.directory_limit
                or node is None or not node.directory):
            raise ValueError('invalid Android directory listing')
        entries, dates = {}, {}
        for item in reply['objects']:
            handle = item['handle']
            if type(handle) is not int or not 0 < handle < 0xFFFFFFFF or handle in entries or item['parent'] != parent:
                raise ValueError('invalid Android object relationship')
            directory = item['format'] == 0x3001
            size = None if directory else item['size']
            if size is not None and (type(size) is not int or not 0 <= size < (1 << 64)):
                raise ValueError('invalid Android object size')
            readable = item.get('readable') is True and size is not None
            raw_date = item.get('modified')
            if raw_date not in dates:
                dates[raw_date] = modified_date(raw_date)
            entries[handle] = Node(self._id(handle), safe_name(item['name']), directory, size,
                                   'personal-usb' if readable else None,
                                   modified=dates[raw_date], format=item['format'])
        self._set_page(parent, entries)

    def _changed(self):
        self._epoch += 1
        self._dav_response = None

    def _remove_page(self, parent):
        page = self._pages.pop(parent, None)
        if page is not None:
            self._row_count -= len(page.entries)
            for handle in page.entries:
                if self._owners.get(handle) == parent:
                    self._owners.pop(handle)
                    self._nodes.pop(handle, None)
        return page

    def _invalidate_tree(self, parent):
        pending = [parent]
        while pending:
            page = self._remove_page(pending.pop())
            if page is not None:
                if page.spool is not None:
                    pending.extend(handle for handle in self._pages if page.spool.get(handle) is not None)
                else:
                    pending.extend(handle for handle, node in page.entries.items() if node.directory)

    def _set_page(self, parent, entries, expires=None):
        nodes = tuple(entries.values())
        listing = Listing(State.COMPLETE if nodes else State.EMPTY_SUCCESS, nodes)
        names = {}
        for display, node in display_children(nodes):
            names.setdefault(name_key(display), []).append(node)
        with self._cache_lock:
            if self._quarantined:
                raise self._recovery_failure()
            old = self._pages.get(parent)
            if any(handle == parent for handle in entries):
                raise ValueError('invalid Android directory cycle')
            if old is not None:
                if old.spool is None:
                    for handle, node in old.entries.items():
                        if node.directory and entries.get(handle) != node:
                            self._invalidate_tree(handle)
                else:
                    for handle in tuple(self._pages):
                        previous = old.spool.get(handle)
                        if previous is not None and entries.get(handle) != previous:
                            self._invalidate_tree(handle)
            # A handle discovered under a new parent invalidates the old
            # page before either path can report the same moved object.
            other_parents = {self._owners[h] for h in entries
                             if h in self._owners and self._owners[h] != parent}
            other_parents.update(owner for owner, page in self._pages.items()
                                 if owner != parent and page.spool is not None
                                 and any(page.spool.get(handle) is not None for handle in entries))
            if other_parents:
                # Re-resolve ancestry after a cross-parent conflict. A device
                # may have relocated the current directory or its ancestor.
                for owner in other_parents:
                    self._invalidate_tree(owner)
                self._changed()
                raise Failure(409, 'Android object moved during enumeration')
            self._remove_page(parent)
            page = DirectoryPage(monotonic() + 3 if expires is None else expires, entries, listing, names)
            self._pages[parent] = page
            self._nodes.update(entries)
            self._owners.update(dict.fromkeys(entries, parent))
            self._row_count += len(entries)
            while len(self._pages) > 16 or self._row_count > self.cache_row_limit:
                self._remove_page(next(iter(self._pages)))
            self._changed()
            return page

    def _id(self, handle):
        return Identity(self._generation, self._identity_namespace, self._storage, handle)

    def root(self):
        self._check_available()
        with self._cache_lock:
            if self._quarantined:
                raise self._recovery_failure()
            return self._anchors[0]

    def current(self, node):
        with self._cache_lock:
            return not self._quarantined and self._lookup_node(node.identity.handle) == node

    def current_identity(self, identity):
        with self._cache_lock:
            node = self._lookup_node(identity.handle)
            return not self._quarantined and node is not None and node.identity == identity

    def _lookup_node(self, handle):
        node = self._nodes.get(handle)
        if node is not None:
            return node
        for page in self._pages.values():
            if page.spool is not None and (node := page.spool.get(handle)) is not None:
                return node
        return None

    def _cached_page(self, parent):
        page = self._pages.get(parent)
        if page is not None and page.expires > monotonic():
            self._pages.move_to_end(parent)
            return page
        return None

    def _join_directory(self, pending):
        # A slow, active listing is not a conflict. Only the producer issues
        # USB commands and enforces their deadlines. A waiting HTTP client
        # may disconnect without cancelling another client's work.
        return self._wait_for_producer(pending, directory_cancel.get())

    def _wait_for_producer(self, pending, cancel):
        def check():
            self._check_available()
            if cancel is not None:
                cancel.check()

        check()
        while True:
            try:
                result = pending.result(timeout=.1)
            except FutureTimeout:
                check()
                if not pending.done():
                    continue
                # A finished producer may itself have raised TimeoutError.
                result = pending.result()
            check()
            return result

    def upload_stat_pages(self, parts):
        # Only a stat of the in-flight path or an ancestor may use this
        # transaction's verified metadata. Never answer a listing from it.
        with self._cache_lock:
            if parts and self._upload_path[:len(parts)] == parts:
                return self._upload_pages
        return None

    def _page(self, node, *, fresh=False):
        self._check_available()
        parent = node.identity.handle
        with self._cache_lock:
            if not node.directory or not self.current(node):
                raise Failure(409, 'stale Android directory')
            if not fresh and (page := self._cached_page(parent)):
                return page
            # Finder can wait for a stat before completing the PUT body.
            # The active SendObject owns the only USB command stream.
            pages = self._upload_pages
            if pages is not None:
                if sidecar_request.get() or upload_stat.get() is pages:
                    snapshot = pages.get(parent)
                    if snapshot is not None and self._pages.get(parent) is snapshot:
                        return snapshot
                raise Failure(503, 'directory refresh pending', {'Retry-After': '1'})
            pending = self._pending.get(parent)
            self._listing_waiters += 1
        try:
            if pending is None and not self._lock.acquire(timeout=.75):
                # Another caller can become the producer between our cache
                # lookup and worker admission. Never queue unrelated work.
                with self._cache_lock:
                    pending = self._pending.get(parent)
                if pending is None:
                    raise Failure(409, 'native transaction active')
            if pending is not None:
                page = self._join_directory(pending)
                with self._cache_lock:
                    if not self.current(node) or self._cached_page(parent) is not page:
                        raise Failure(409, 'Android directory changed')
                return page
            try:
                with self._cache_lock:
                    if not self.current(node):
                        raise Failure(409, 'stale Android directory')
                    if not fresh and (page := self._cached_page(parent)):
                        return page
                    pending = self._pending[parent] = Future()
                try:
                    if self._stream_listings:
                        self._stream_page(node)
                    else:
                        self._rpc('list', parent=parent)
                    with self._cache_lock:
                        page = self._pages.get(parent)
                        if page is None or self._quarantined:
                            raise self._recovery_failure()
                    pending.set_result(page)
                    return page
                except Exception as error:
                    pending.set_exception(error)
                    raise
                finally:
                    with self._cache_lock:
                        self._pending.pop(parent, None)
            finally:
                self._lock.release()
        finally:
            with self._cache_lock:
                self._listing_waiters -= 1

    def children(self, node):
        if node.identity.handle == 0 and self.current(node):
            with self._cache_lock:
                if not self._quarantined:
                    return Listing(State.COMPLETE, (self._anchors[self._root_handle],))
        page = self._page(node)
        if page.spool is not None:
            raise Failure(507, 'operation requires a bounded directory snapshot')
        return page.listing

    def export_children(self, node):
        if node.identity.handle == 0:
            return iter(display_children(self.children(node).entries))
        page = self._page(node, fresh=True)
        if page.spool is not None:
            return page.spool.listing()
        if page.listing.state not in (State.COMPLETE, State.EMPTY_SUCCESS):
            raise Failure(409, 'export requires a complete directory')
        return iter(display_children(page.listing.entries))

    def path_matches(self, parent, key):
        if parent.identity.handle == 0:
            return [node for node in self.children(parent).entries if name_key(node.name) == key]
        page = self._page(parent)
        return page.spool.matches(key) if page.spool is not None else page.names.get(key, ())

    @contextmanager
    def request_context(self, cancel):
        token = directory_cancel.set(cancel)
        try:
            yield
        finally:
            directory_cancel.reset(token)

    def destination(self, parent, name):
        if parent.identity.handle == 0:
            return super().destination(parent, name)
        page = self._page(parent)
        if page.spool is None:
            return super().destination(parent, name)
        matches = page.spool.matches(name_key(safe_name(name)), displayed=False)
        if len(matches) > 1:
            raise Failure(409, 'ambiguous native name')
        return matches[0] if matches else None

    def _require_child(self, parent, node):
        page = self._page(parent)
        if page.spool is None:
            return super()._require_child(parent, node)
        if page.spool.get(node.identity.handle) != node:
            raise Failure(409, 'stale native object')

    def _stream_page(self, node):
        parent = node.identity.handle
        try:
            spool = DirectorySpool(node, name_key, modified_date)
        except (OSError, sqlite3.Error) as error:
            raise Failure(507, 'directory scratch unavailable') from error
        seq = 0
        committed = False

        def receive(reply):
            nonlocal seq
            if (reply.get('sequence') != seq or reply.get('directory') != parent
                    or reply.get('generation') != node.identity.generation
                    or type(reply['rows']) is not list or not 0 < len(reply['rows']) <= 128):
                raise ValueError('invalid listing batch')
            self._check_available()
            if (cancel := directory_cancel.get()) is not None:
                cancel.check()
            spool.append(reply['rows'])
            seq += 1

        try:
            reply = super()._rpc('list', parent=parent, stream=True, listing_batch=receive)
            if reply.get('directory') != parent:
                raise ValueError('invalid listing terminator')
            spool.finish(reply.get('streamCount'))
            if spool.rows < 128:
                self._set_page(parent, {item.identity.handle: item for _, item in spool.listing()})
                return
            with self._cache_lock:
                if not self.current(node):
                    raise Failure(409, 'stale Android directory')
                old = self._pages.get(parent)
                for child in tuple(self._pages):
                    if child != parent and old is not None:
                        previous = old.spool.get(child) if old.spool is not None else old.entries.get(child)
                        if previous is not None and previous != spool.get(child):
                            self._invalidate_tree(child)
                for handle, owner in self._owners.items():
                    if owner != parent and spool.get(handle) is not None:
                        raise Failure(409, 'Android object moved during enumeration')
                for other, page in self._pages.items():
                    if other != parent and page.spool is not None and spool.overlaps(page.spool):
                        raise Failure(409, 'Android object moved during enumeration')
                self._remove_page(parent)
                page = DirectoryPage(monotonic() + 3, {}, None, {}, spool)
                self._pages[parent] = page
                while len(self._pages) > 16:
                    self._remove_page(next(iter(self._pages)))
                self._changed()
                committed = True
        except (ValueError, sqlite3.IntegrityError) as error:
            raise Failure(502, 'invalid streamed directory') from error
        except (OSError, sqlite3.OperationalError) as error:
            raise Failure(507, 'directory scratch unavailable') from error
        finally:
            if not committed:
                spool.close()

    def stop_admission(self, reason):
        if reason == StopReason.WORKER_EXIT and self._reply_pipe_closed():
            reason = StopReason.USB_LOST
        with self._cache_lock:
            super().stop_admission(reason)
            if self._admission_stopped:
                return
            self._admission_stopped = True
            self._pages.clear()
            self._nodes.clear()
            self._anchors.clear()
            self._owners.clear()
            self._row_count = 0
            self._volumes = ()
            self._dav_pending.clear()
            self._changed()
        if getattr(self, 'hybrid', None) is not None:
            self.hybrid.stop()
        with self._refresh_lock:
            self._refresh.clear()

    def close(self):
        self.stop_admission(StopReason.CLOSED)
        super().close()

    def dav_stamp(self, node):
        with self._cache_lock:
            if self._cached_page(node.identity.handle) is None or not self.current(node):
                raise Failure(409, 'stale Android directory')
            return self._epoch, self.volume_stamp()

    def volume_stamp(self):
        return tuple((row['primary'], row['total'], row['free']) for row in self.volumes())

    def render_directory(self, key, stamp, render, validate):
        # Retain one complete response, file-backed for streamed listings.
        # The server's request slots also bound pending renders.
        with self._cache_lock:
            if self._dav_response is not None and self._dav_response[0] == key:
                return self._dav_response[1]
            pending = self._dav_pending.get(key)
            leader = pending is None
            if leader:
                pending = self._dav_pending[key] = Future()
        if not leader:
            response = self._join_directory(pending)
            validate()
            return response
        try:
            response = render()
            validate()
            with self._cache_lock:
                if not self._quarantined and self._epoch == stamp[0]:
                    self._dav_response = key, response
            pending.set_result(response)
            return response
        except Exception as error:
            pending.set_exception(error)
            raise
        finally:
            with self._cache_lock:
                self._dav_pending.pop(key, None)

    def _object_identity(self, handle):
        node = self._lookup_node(handle)
        parent = self._owners.get(handle)
        if node is not None and parent is None:
            parent = next((owner for owner, page in self._pages.items()
                           if page.spool is not None and page.spool.get(handle) == node), None)
        if node is None or parent is None:
            raise Failure(409, 'missing Android object identity')
        return dict(parent=parent, storage=node.identity.storage, name=node.name, format=node.format, size=node.size)

    def _rpc(self, method, **fields):
        with self._cache_lock:
            if method in ('read', 'delete', 'move'):
                fields['identity'] = self._object_identity(fields['handle'])
            if method in ('put', 'delete', 'move', 'mkdir'):
                for key in ('parent', 'destination'):
                    if key in fields and fields[key] != self._root_handle:
                        fields[key + 'Identity'] = self._object_identity(fields[key])
            if method == 'put':
                fields['approveLargeUpload'] = large_upload_approved.get()
                now = monotonic()
                self._upload_path = put_path.get()
                self._upload_pages = {key: page for key, page in self._pages.items() if page.expires > now}
        published = False
        try:
            if method == 'list':
                self._expected_list_parent = fields['parent']
                try:
                    reply = super()._rpc(method, **fields)
                finally:
                    self._expected_list_parent = None
            else:
                if method == 'put':
                    self.trace_trial_upload('worker_dispatch', 0)
                reply = super()._rpc(method, **fields)
            if method == 'list' and (reply.get('directory') != fields['parent']
                                     or type(reply.get('objects')) is not list):
                self.stop_admission(StopReason.WORKER_EXIT)
                raise self._recovery_failure()
            if method == 'put':
                try:
                    self._publish_upload(fields, reply['uploaded'])
                except (KeyError, TypeError, ValueError, Failure) as error:
                    self.reconnect_required = True
                    self.stop_admission(StopReason.UNCERTAIN_WRITE)
                    raise self._recovery_failure() from error
                published = True
            if method in ('mkdir', 'put', 'move', 'delete'):
                self._storage_dirty = True
            return reply
        finally:
            if method == 'put':
                with self._cache_lock:
                    self._upload_pages = None
                    self._upload_path = ()
            if method in ('mkdir', 'put', 'move', 'delete') and not published:
                with self._cache_lock:
                    for handle in {fields.get('parent'), fields.get('destination')}:
                        if (page := self._pages.get(handle)) is not None:
                            self._pages[handle] = replace(page, expires=0)
                    if method in ('delete', 'move'):
                        self._invalidate_tree(fields['handle'])
                    self._changed()

    def _publish_upload(self, request, item):
        parent, handle = item['parent'], item['handle']
        name, size = safe_name(item['name']), item['size']
        object_format = item['format']
        if (type(handle) is not int or not 0 < handle < 0xFFFFFFFF or parent != request['parent']
                or name != safe_name(request['name']) or type(size) is not int or size != request['size']
                or type(object_format) is not int or not 0 < object_format <= 0xFFFF
                or object_format == 0x3001 or type(item['readable']) is not bool):
            raise ValueError('invalid Android upload completion')
        page = self._pages[parent]
        if page.spool is not None:
            with self._cache_lock:
                self._invalidate_tree(parent)
                self._changed()
            return
        entries = page.entries
        if (handle in self._nodes
                or any(name_key(node.name) == name_key(name) for node in entries.values())):
            raise ValueError('Android upload conflicts with cached directory')
        uploaded = Node(self._id(handle), name, False, size,
                        'personal-usb' if item['readable'] else None,
                        modified=modified_date(item.get('modified')), format=object_format)
        # Make the device-verified object visible as soon as PUT completes.
        self._set_page(parent, {**entries, handle: uploaded}, expires=page.expires)

    def directory_waiting(self):
        with self._cache_lock:
            return self._listing_waiters > 0

    def _join_read(self, node, offset, count, cancel):
        # A whole-file GET and a range GET can overlap. Join only a USB
        # read already in progress, never a previously delivered window.
        with self._cache_lock:
            if self._active_read is None:
                return None
            source, start, end, epoch, pending = self._active_read
            if (node != source or self._epoch != epoch
                    or not start <= offset < offset + count <= end):
                return None
        block = self._wait_for_producer(pending, cancel)
        with self._cache_lock:
            if not self.current(node):
                raise Failure(409, 'stale shared read')
            if self._epoch != epoch:
                return None
        if count == len(block):
            return block
        # Share large overlaps without copying. Copy small ranges so a slow
        # reader cannot pin a much larger native window for a tiny preview.
        if count * 2 >= len(block):
            return memoryview(block)[offset-start:offset-start+count]
        return block[offset-start:offset-start+count]

    def _read_locked(self, node, offset, count, cancel):
        if cancel is not None:
            cancel.check()
        if not self._binary_read or not count or node.size is None or offset + count > node.size:
            return super().read(node, offset, count, cancel)
        pending = Future()
        with self._cache_lock:
            self._active_read = node, offset, offset + count, self._epoch, pending
        try:
            # The native transaction owns the worker lock, never a socket
            # writer. Each recipient separately checks its cancellation.
            data = super().read(node, offset, count, None)
            if len(data) != count:
                raise Failure(502, 'native read window length')
        except Exception as error:
            pending.set_exception(error)
            raise
        finally:
            with self._cache_lock:
                self._active_read = None
        pending.set_result(data)
        if cancel is not None:
            cancel.check()
        return data

    def read(self, node, offset, count, cancel=None):
        if (data := self._join_read(node, offset, count, cancel)) is not None:
            return data
        if self._listing_waiters:
            raise Failure(409, 'directory listing pending')
        with self._exclusive(wait=.5):
            return self._read_locked(node, offset, count, cancel)

    def resume_read(self, node, offset, count, cancel):
        if (data := self._join_read(node, offset, count, cancel)) is not None:
            return data
        # A listing may take the native worker between windows of an already
        # committed GET. Rejoin the serialized worker before reading again.
        while not self._lock.acquire(timeout=.1):
            self._check_available()
            if cancel is not None:
                cancel.check()
        try:
            return self._read_locked(node, offset, count, cancel)
        finally:
            self._lock.release()

    def volumes(self):
        return self._volumes if monotonic() - self._volume_sample <= 45 else ()

    def read_storage_snapshot(self):
        # The event-driven worker serves this from its local snapshot. This
        # runs only on the UI's existing STATUS request and never sends MTP.
        if self._listing_waiters or not self._lock.acquire(blocking=False):
            return
        try:
            self._check_available()
            self._rpc('storage')
        except Failure:
            self._volume_sample = 0
        finally:
            self._lock.release()

    def poll_storage(self, stop):
        while True:
            # Downloads cannot mark capacity dirty through a local write.
            # Sleep until the next sample is due, but stay interruptible on eject.
            delay = 2 if self.writable else max(2, 30 - (monotonic() - self._volume_sample))
            if stop.wait(delay):
                return
            age = monotonic() - self._volume_sample
            if (self._listing_waiters or age < (5 if self._storage_dirty else 30)
                    or self.session_state.snapshot()['state'] != 'ready'):
                continue
            if self._lock.acquire(blocking=False):
                try:
                    if not self._listing_waiters:
                        self._check_available()
                        self._rpc('storage')
                except Failure:
                    self._volume_sample = 0
                finally:
                    self._lock.release()

    def queue_directory_refresh(self, parts):
        if sum(len(part.encode('utf-8')) + 1 for part in parts) > 768:
            return
        with self._refresh_lock:
            if parts not in self._refresh:
                self._refresh.append(parts)

    def invalidate_external_delete(self, nodes):
        # ADB modified storage outside the read-only MTP worker. Expire the
        # containing page rather than patching a potentially concurrent list.
        parent = nodes[-2].identity.handle if len(nodes) > 1 else self._root_handle
        self.invalidate_external_directory(parent)

    def invalidate_external_directory(self, handle):
        with self._cache_lock:
            self._invalidate_tree(handle)
            self._changed()

    def hybrid_key(self, node, *, directory=False):
        # The primary MTP tree is authoritative. Never translate a displayed
        # alias, a virtual object or an evicted ancestor into an Android path.
        with self._cache_lock:
            if self.writable or not self.current(node) or node.identity != self._id(node.identity.handle):
                return None
            if directory:
                # Native directories have an association format and no content key.
                if not node.directory or node.format != 0x3001 or node.content_key is not None:
                    return None
            elif node.directory or node.content_key != 'personal-usb':
                return None
            primary = [row for row in self.volumes() if row['primary']]
            if len(primary) != 1 or not primary[0]['total']:
                return None
            parts, seen = [], set()
            while node.identity.handle != self._root_handle:
                handle = node.identity.handle
                if handle in seen or node.name in ('', '.', '..') or '/' in node.name or not node.name.isprintable():
                    return None
                seen.add(handle)
                parts.append(node)
                try:
                    parent = self._object_identity(handle)['parent']
                except Failure:
                    return None
                node = self._lookup_node(parent)
                if node is None or not node.directory:
                    return None
            return (primary[0]['total'], tuple(reversed(parts))) if parts else None

    def session_report(self):
        status = self.snapshot_status()
        if getattr(self, 'hybrid', None) is not None:
            status['readBackend'] = self.hybrid.backend
        status['volumes'] = self.volumes()
        if status['state'] == 'ready':
            with self._refresh_lock:
                if self._refresh:
                    status['refreshDirectory'] = self._refresh.popleft()
        return status

    def _recovery_failure(self):
        if self.session_state.snapshot()['state'] in (StopReason.USB_LOST, StopReason.USB_MODE, StopReason.WORKER_EXIT):
            message = 'This Android attachment has disconnected. Eject the old Finder volume.'
            return Failure(410, message, {'X-MacdroidBridge-Recovery': 'reconnect',
                                          'Content-Type': 'text/plain; charset=utf-8'}, message.encode())
        return super()._recovery_failure()

    def _reply_pipe_closed(self):
        if self._reply_events is None:
            return False
        # NetFS probes directories in parallel. A poll object cannot be
        # reused concurrently, even for a nonblocking readiness check.
        with self._reply_event_lock:
            return not self._control_output.closed and bool(self._reply_events.poll(0))

    def snapshot_status(self):
        # A terminated interface closes the reply pipe even when the native
        # worker still owns a pending USB callback. Do not serve cached pages.
        if self._process.poll() == 44 or (not self._quarantined and self._reply_pipe_closed()):
            self.stop_admission(StopReason.USB_LOST)
        status = dict(super().snapshot_status(), deviceName=device_display_name(self.device_name), writable=self.writable)
        if status['deviceName'] != self.device_name:
            status['deviceModel'] = self.device_name
        if self.usb_rate:
            status['usbBitsPerSecond'] = self.usb_rate
        return status


class PersonalFinderFiles(OrdinaryFinderFiles):
    def stream_with_request_id(self, node, offset, count, cancel, request_id):
        mtp = super().stream_with_request_id(node, offset, count, cancel, request_id)
        router = getattr(self.device, 'hybrid', None)
        if router is None or offset or count != node.size or not count:
            return mtp
        return router.stream(node, cancel, mtp)

    def has_local_files(self, parent=None):
        return any((parent is None or item.parent == parent) and self._active(item)
                   for item in tuple(self._files.values()))

    def path_matches(self, parent, key):
        native = self.device.path_matches(parent, key)
        if native:
            return native
        item = self._files.get(self.key(parent, key))
        return (item.node,) if item is not None and self._active(item) else ()

    def destination(self, parent, name):
        page = self.device._page(parent) if parent.identity.handle else None
        if page is None or page.spool is None:
            return super().destination(parent, name)
        matches = page.spool.matches(name_key(name), displayed=False)
        if len(matches) > 1:
            raise Failure(409, 'ambiguous Finder destination')
        item = self._files.get(self.key(parent, name))
        return matches[0] if matches else item.node if item and self._active(item) else None


def spooled_propfind_response(handler, parts, node, page, depth, mode, requested,
                              validate, extras, cancel):
    try:
        output = TemporaryFile()
    except OSError as error:
        raise Failure(507, 'directory response scratch unavailable') from error
    try:
        limit = shutil.disk_usage(gettempdir()).free - DISK_RESERVE
        count = 1
        rows = DirectoryRows(handler, mode, requested, parts)
        output.write(rows.header)
        output.write(rows.encode(parts, node, parts[-1]))
        if depth == '1':
            for display, item in page.spool.listing():
                output.write(rows.child(item, display))
                count += 1
                if count % 256 == 0:
                    if cancel is not None:
                        cancel.check()
                    validate()
                    if output.tell() > limit:
                        raise Failure(507, 'directory response scratch space unavailable')
            for item in extras():
                if not page.spool.matches(name_key(item.name), displayed=False):
                    output.write(rows.encode((*parts, item.name), item, item.name))
                    count += 1
        output.write(b'</D:multistatus>')
        if output.tell() > limit:
            raise Failure(507, 'directory response scratch space unavailable')
        output.flush()
        validate()
        return Response(207, {'Content-Type': 'application/xml; charset=utf-8'}, validate=validate,
                        resource_kind='directory', entry_count=count, body_file=output, body_length=output.tell())
    except OSError as error:
        output.close()
        raise Failure(507, 'directory response scratch unavailable') from error
    except BaseException:
        output.close()
        raise


class PersonalUSBHandler(FinderOrdinaryUSBHandler):
    device_type = PersonalUSBDevice
    files_type = PersonalFinderFiles
    explicit_empty_creation = True
    allow_named_loopback = True
    metadata_only = False

    def __init__(self, *args, **kwargs):
        super().__init__(*args, **kwargs)
        self._unique_upload_key = secrets.token_bytes(32)
        self._presentation_lock = Lock()
        self._presentation_revision = 0
        self._presentation_writers = 0
        self._reader_lock = Lock()
        self._readers = 0
        self.delete_trial = None

    @contextmanager
    def object_lease(self, node, cancel):
        # Multiple independent range GETs may be active. Serialize individual
        # MTP windows in the device, and keep native mutations out until the
        # last GET finishes. Local sidecars still use the Finder lease gate.
        if node.identity.handle > 0xFFFFFFFF:
            with self.metadata.content_lease(cancel):
                yield
            return
        if cancel is not None:
            cancel.check()
        with self._reader_lock:
            if not self._readers and not self._native_mutation.acquire(blocking=False):
                raise Failure(409, 'another Finder mutation is active')
            self._readers += 1
        try:
            yield
        finally:
            with self._reader_lock:
                self._readers -= 1
                if not self._readers:
                    self._native_mutation.release()

    def _presentation_stamp(self):
        with self._presentation_lock:
            if (self._presentation_writers or self.metadata.has_local_files()
                    or any(lease.expires > monotonic() for lease in self._published_leases)):
                return None
            return self._presentation_revision

    def extra_dav_properties(self, path, mode, requested):
        result = super().extra_dav_properties(path, mode, requested)
        # A nonzero reply to WebDAVFS's combined root statfs probe stalls NetFS
        # while opening the mount. Standard quota queries still use live MTP data.
        if not path and mode == 'prop' and set(requested) == {
                DAV + 'quota-available-bytes', DAV + 'quota-used-bytes', DAV + 'quota', DAV + 'quotaused'}:
            return result
        if path in ((), ('Phone',)):
            for volume in self.metadata.volumes():
                if volume['primary'] and volume['free'] is not None:
                    for name, value in (('quota-available-bytes', volume['free']),
                                        ('quota-used-bytes', volume['total'] - volume['free'])):
                        element = ET.Element(DAV + name)
                        element.text = str(value)
                        result[element.tag] = element
        return result

    def _spooled_propfind(self, parts, node, page, depth, mode, requested):
        device = self.metadata.device
        with device._cache_lock:
            stamp = device._epoch
        stat_pages = upload_stat.get() if depth == '0' else None
        render_cancel = directory_cancel.get()
        with self._presentation_lock:
            presentation = self._presentation_revision

        def validate():
            device._check_available()
            with device._cache_lock:
                if device._pages.get(node.identity.handle) is not page or not device.current(node) or device._epoch != stamp:
                    raise Failure(409, 'Finder directory changed')
            with self._presentation_lock:
                if ((self._presentation_writers and stat_pages is None)
                        or self._presentation_revision != presentation):
                    raise Failure(409, 'Finder directory changed')

        def extras():
            for item in tuple(self.metadata._files.values()):
                if item.parent == node and self.metadata._active(item):
                    yield item.node

        def render():
            return spooled_propfind_response(self, parts, node, page, depth, mode, requested,
                                             validate, extras, render_cancel)

        # A one-row stat must not evict the full Depth 1 response.
        if depth != '1' or self._presentation_stamp() is None:
            return render()
        # Capacity samples may change independently of directory contents.
        quota = device.volume_stamp() if parts == ('Phone',) else ()
        key = ('spool', stamp, presentation, parts, depth, mode, tuple(requested), quota)
        return device.render_directory(key, (stamp,), render, validate)

    def _propfind(self, parts, node, depth, mode, requested):
        presentation = self._presentation_stamp()
        render = super()._propfind
        if not node.directory or node.identity.handle == 0:
            return render(parts, node, depth, mode, requested)
        device = self.metadata.device
        page = device._page(node)
        if page.spool is not None:
            return self._spooled_propfind(parts, node, page, depth, mode, requested)
        if depth != '1' or presentation is None:
            return render(parts, node, depth, mode, requested)
        stamp = device.dav_stamp(node)

        def validate():
            device._check_available()
            if device.dav_stamp(node) != stamp or self._presentation_stamp() != presentation:
                raise Failure(409, 'Finder directory changed')

        key = (stamp, presentation, parts, mode, tuple(requested))
        response = device.render_directory(key, stamp, lambda: render(parts, node, depth, mode, requested), validate)
        validate()
        return replace(response, headers=response.headers.copy(), validate=validate)

    def dispatch_request(self, stream, request, cancel):
        if request.method == 'DELETE' and self.delete_trial is not None:
            if not self._native_mutation.acquire(blocking=False):
                raise Failure(409, 'another Finder transfer or deletion is active')
            try:
                return self.delete_trial.delete_request(request, cancel)
            finally:
                self._native_mutation.release()
        if request.method in MUTATING and (self.metadata_only or not self.metadata.writable):
            # The dispatcher has checked auth. Avoid reading or framing the
            # body before rejecting a write to read-only storage.
            return self.handle(request)
        return super().dispatch_request(stream, request, cancel if request.method == 'PROPFIND' else None)

    def _handle(self, request):
        self.metadata.device._check_available()
        metadata_methods = 'OPTIONS, PROPFIND'
        if self.metadata_only and request.method in ('GET', 'HEAD'):
            # WebDAVFS treats 403 as a permanent permission denial.
            raise Failure(403, 'file content is disabled in this session', {'Allow': metadata_methods})
        if self.metadata_only or not self.metadata.writable:
            if request.method in MUTATING:
                raise Failure(403, 'read-only Android storage')
            response = super()._handle(request)
            if request.method == 'OPTIONS' and response.status == 200:
                methods = metadata_methods if self.metadata_only else ALLOW
                response.headers.update({'Allow': methods, 'DAV': '1'})
                if self.delete_trial is not None and self.delete_trial.can_delete:
                    response.headers.update({'Allow': ALLOW + ', DELETE', 'DAV': '1, 2'})
            return response
        if request.method in ('GET', 'HEAD', 'PROPFIND'):
            parts = self._parts(request.resource_path or request.target)
            if request.method == 'PROPFIND' and request.headers.get('depth') == '0':
                pages = self.metadata.device.upload_stat_pages(parts)
                if pages is not None:
                    token = upload_stat.set(pages)
                    try:
                        response = super()._handle(request)
                    finally:
                        upload_stat.reset(token)
                    prior = response.validate

                    def validate():
                        device = self.metadata.device
                        device._check_available()
                        if device.upload_stat_pages(parts) is not pages:
                            raise Failure(409, 'upload changed')
                        if prior is not None:
                            prior()

                    validate()
                    return replace(response, validate=validate)
            if parts and FinderLocalFiles.sidecar(parts[-1]):
                token = sidecar_request.set(True)
                try:
                    return super()._handle(request)
                finally:
                    sidecar_request.reset(token)
        if request.method not in ('PUT', 'MKCOL', 'MOVE', 'DELETE', 'LOCK', 'UNLOCK'):
            return super()._handle(request)
        with self._presentation_lock:
            self._presentation_revision += 1
            self._presentation_writers += 1
        try:
            return self._handle_write(request)
        finally:
            with self._presentation_lock:
                self._presentation_writers -= 1

    def _handle_write(self, request):
        parts = self._parts(request.resource_path or request.target)
        local = bool(parts and FinderLocalFiles.sidecar(parts[-1]) and
                     request.method in ('PUT', 'DELETE', 'LOCK', 'UNLOCK'))
        refresh = request.method == 'LOCK' and not request.body and not local
        pages = self.metadata.device.upload_stat_pages(parts) if refresh else None
        token = sidecar_request.set(local)
        stat_token = upload_stat.set(pages)
        try:
            response = super()._handle(request)
        finally:
            upload_stat.reset(stat_token)
            sidecar_request.reset(token)
        if request.method in ('MKCOL', 'MOVE', 'DELETE') and response.status in (201, 204):
            target = self._parts(request.resource_path or request.target)
            destination = self._parts(request.headers['destination']) if request.method == 'MOVE' else None
            if (not FinderLocalFiles.sidecar(target[-1]) and
                    (destination is None or not FinderLocalFiles.sidecar(destination[-1]))):
                self.metadata.queue_directory_refresh(target[:-1])
                if destination is not None and destination[:-1] != target[:-1]:
                    self.metadata.queue_directory_refresh(destination[:-1])
        return response

    def session_report(self):
        if self.delete_trial is not None:
            # Confirmation polling must never block behind a directory
            # refresh. Finder refreshes its view on successful DELETE.
            device = self.metadata.device
            backend = getattr(getattr(device, 'hybrid', None), 'backend', 'mtp')
            status = dict(device.snapshot_status(), volumes=device.volumes(), readBackend=backend)
            status.update(self.delete_trial.status_fields())
            return status
        status = self.metadata.device.session_report()
        # A zero-length Finder open does not imply the phone has a file.
        # Never stage a name, a lock token or a path in menu diagnostics.
        if status['state'] == 'ready' and 'uploadSize' not in status:
            status['pendingEmpty'] = any(
                not entry.data and not FinderLocalFiles.sidecar(entry.node.name) and self.metadata._active(entry)
                for entry in tuple(self.metadata._files.values()))
        return status

    def _put(self, request, parent, name, no_replace, cancel):
        body = self._body.get(None)
        ticket = request.headers.get('x-mountora-unique-upload')
        unique = ticket is not None
        if unique:
            if not re.fullmatch(r'[0-9a-f]{32}', ticket) or not body or not body[1] or no_replace != '*' or not re.fullmatch(
                    r'Mountora-upload(?:\.[A-Za-z0-9]{1,16})?', name):
                raise Failure(400, 'invalid safe upload request')
            suffix = name[len('Mountora-upload'):]
            # A retried request addresses the same private name. If the first
            # request committed, If-None-Match prevents a second copy.
            identifier = hmac.digest(self._unique_upload_key, ticket.encode('ascii'), 'sha256')[:16].hex()
            name = 'Mountora-' + identifier + suffix
            parts = self._parts(request.resource_path or request.target)
            destination = '/' + '/'.join(quote(part, safe='') for part in (*parts[:-1], name))
            request = replace(request, resource_path=destination)
        elif body and body[1] is not None and body[1] > MAX_UPLOAD and not FinderLocalFiles.sidecar(name):
            reason = 'Use Upload a Verified Copy in the Mountora menu.'
            raise Failure(428, reason, {'Content-Type': 'text/plain; charset=utf-8'}, reason.encode())
        approval = large_upload_approved.set(unique)
        try:
            response = self._stage_put(request, parent, name, no_replace, cancel, body)
            if unique and response.status == 201:
                response.headers['Location'] = destination
            return response
        finally:
            large_upload_approved.reset(approval)

    def _stage_put(self, request, parent, name, no_replace, cancel, body):
        if (not body or not body[1] or FinderLocalFiles.sidecar(name)
                or 'transfer-encoding' not in request.headers):
            return self._commit_put(request, parent, name, no_replace, cancel)
        # Finder can terminate a sparse copy with a legal zero chunk long
        # before its declared length. Verify framing before SendObjectInfo.
        self._require_new_native_destination(parent, name, no_replace)
        fragments, size = body
        if len(name.encode('utf-16-le')) > 508:
            raise Failure(400, 'filename exceeds MTP string encoding')
        if shutil.disk_usage(gettempdir()).free - DISK_RESERVE < size:
            raise Failure(507, 'insufficient local space to validate Finder upload')
        with TemporaryFile() as stage:
            self._lease_gate.release()
            try:
                received = 0
                for block in fragments:
                    self.metadata.device._check_available()
                    if cancel is not None:
                        cancel.check()
                    if len(block) > size - received:
                        raise Failure(400, 'excess Finder payload')
                    if stage.write(block) != len(block):
                        raise Failure(507, 'short validation write')
                    received += len(block)
                if received != size:
                    raise Failure(400, 'short Finder payload')
                stage.flush()
                stage.seek(0)
            except OSError as error:
                raise Failure(507, 'local validation storage unavailable') from error
            finally:
                self._lease_gate.acquire()
            token = self._body.set((iter(lambda: stage.read(CHUNK), b''), size))
            try:
                return self._commit_put(request, parent, name, no_replace, cancel)
            finally:
                self._body.reset(token)

    def _commit_put(self, request, parent, name, no_replace, cancel):
        if not FinderLocalFiles.sidecar(name) and len(name.encode('utf-16-le')) > 254 * 2:
            raise Failure(400, 'filename exceeds MTP string encoding')
        token = put_path.set(self._parts(request.resource_path or request.target))
        try:
            response = super()._put(request, parent, name, no_replace, cancel)
        finally:
            put_path.reset(token)
        stream = self._body.get(None)
        if (response.status in (201, 204) and stream and (stream[1] or no_replace == '*')
                and not FinderLocalFiles.sidecar(name)):
            directory = self._parts(request.resource_path or request.target)[:-1]
            self.metadata.queue_directory_refresh(directory)
        return response


class PersonalUSBServer(FinderOrdinaryUSBServer):
    handler_type = PersonalUSBHandler
    watch_metadata_disconnect = True


@contextmanager
def personal_device(worker, expected_interface=None, lease=None):
    token = secrets.token_hex(24)
    reader, writer = os.pipe()
    with os.fdopen(reader, 'rb') as output:
        try:
            args = [str(worker), '--serve', token, str(writer)]
            if expected_interface is not None:
                args.append(str(expected_interface))
            inherited = (writer,)
            if lease is not None:
                args.append(str(lease))
                inherited += (lease,)
            process = subprocess.Popen(args,
                stdin=subprocess.PIPE, stdout=subprocess.DEVNULL, pass_fds=inherited)
        finally:
            os.close(writer)
        try:
            device = PersonalUSBDevice(process, token=token, output=output,
                                       attachment_id=expected_interface)
        except (Failure, ValueError, OSError):
            startup_exit = process.poll()
            if startup_exit is not None:
                raise SystemExit(startup_exit)
            raise
        try:
            yield device
        finally:
            device.close()
        if process.returncode is None:
            raise SystemExit(56)  # The native worker still owns the closing session.
        if process.returncode != 0:
            raise SystemExit(process.returncode)


def diagnose(stage, outcome, **counts):
    # Only fixed vocabulary and bounded numeric counters are logged.
    try:
        subprocess.run(['/usr/bin/logger', '-t', 'MacdroidBridgePersonal',
                        json.dumps(dict(stage=stage, outcome=outcome, **counts), separators=(',', ':'))],
                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=2, check=False)
    except (OSError, subprocess.TimeoutExpired):
        pass


def diagnose_upload_publication(event):
    # The diagnostic envelope already owns the "stage" key.
    diagnose('upload_publication', event['category'], command=event['command'],
             phase=event['state'], exit_status=event['exit_status'], stderr=event['stderr'],
             staged_file=event['stage'], destination=event['destination'])


class MetadataHTTPCounts:
    methods = frozenset({'OPTIONS', 'GET', 'HEAD', 'PROPFIND', 'PUT', 'MKCOL',
                         'MOVE', 'COPY', 'DELETE', 'LOCK', 'UNLOCK', 'PROPPATCH'})

    def __init__(self):
        self.lock = Lock()
        self.counts = Counter()
        self.first_propfind_failure = False

    def record(self, method, status):
        key = f'{method if method in self.methods else "OTHER"}/{status // 100}xx'
        with self.lock:
            self.counts[key] = min(self.counts[key] + 1, 1_000_000)

    def record_propfind_failure(self, target, status, category):
        with self.lock:
            if self.first_propfind_failure:
                return
            self.first_propfind_failure = True
        # Classify the request without logging its URL, headers or body.
        path = (target or '').partition('?')[0]
        if '://' in path:
            path = '/' + path.split('://', 1)[1].partition('/')[2]
        scope = 'root' if path == '/' else 'phone' if path.rstrip('/') == '/Phone' else 'child'
        diagnose('metadata_acceptance_propfind', 'first_failure', status=status,
                 scope=scope, reason=category or 'unclassified')

    def report(self):
        with self.lock:
            return dict(self.counts)


class TransferDiagnostics:
    """Sample fixed, low-cardinality events after the response, never request data."""
    def __init__(self):
        self.lock = Lock()
        self.counts = Counter()
        self.remaining = 64

    def _sample(self, stage, method, status, **counts):
        with self.lock:
            if not self.remaining:
                return
            key = (stage, method, status)
            n = self.counts[key] = min(1_000_000, self.counts[key] + 1)
            if n > 2 and n & (n - 1):
                return
            self.remaining -= 1
        diagnose(stage, method, status=status, occurrence=n, **counts)

    def http(self, method, status):
        if method in MetadataHTTPCounts.methods and status in (400, 403, 409, 411, 412, 413, 423, 501, 502, 503, 507):
            self._sample('webdav', method, status)

    def mtp_upload(self, stage, status):
        self._sample('mtp_upload', stage, status)

    def response(self, response, delivery):
        stage_ms = getattr(delivery, 'stage_ms', None)
        if stage_ms is not None:
            self._sample('download_snapshot', 'GET', delivery.status, prepareMilliseconds=round(stage_ms))
        if response.node and not response.head and response.node.content_key != 'local' and not delivery.complete:
            self._sample('download', 'GET', delivery.status, expected=response.count, sent=delivery.sent)


def finder_location_host(device_name):
    # Use a DNS-safe name for Finder Locations without advertising a LAN service.
    ascii_name = unicodedata.normalize('NFKD',device_name).encode('ascii','ignore').decode().lower()
    label = re.sub(r'[^a-z0-9]+','-',ascii_name).strip('-')[:48].rstrip('-')
    host = (label or 'mountora') + '.localhost'
    try:
        addresses = {ipaddress.ip_address(item[4][0]) for item in socket.getaddrinfo(
            host,None,type=socket.SOCK_STREAM)}
    except (OSError,ValueError):
        return '127.0.0.1'
    if ipaddress.ip_address('127.0.0.1') not in addresses or not all(ip.is_loopback for ip in addresses):
        return '127.0.0.1'
    return host


def adb_finder_route(*, delete_trial=False, upload_trial=False, rename_trial=False,
                     large_trial=False, mkdir_trial=False, tree_source=None, copy_approval=None):
    """Select one handler for the already validated worker session."""
    from adb_finder import ADBFinderServer

    if sum((delete_trial, upload_trial, rename_trial, mkdir_trial, copy_approval is not None)) > 1 or (
            large_trial and not upload_trial) or (tree_source is not None and not mkdir_trial):
        raise Failure(503, 'write sessions must be enabled independently')
    server_type = ADBFinderServer
    if delete_trial:
        from adb_delete_trial import DeleteTrialServer
        server_type = DeleteTrialServer
    if upload_trial:
        from adb_upload_trial import UploadTrialServer
        server_type = UploadTrialServer
    if large_trial:
        from adb_large_upload import LargeUploadTrialServer
        server_type = LargeUploadTrialServer
    if rename_trial:
        from adb_rename_trial import RenameTrialServer
        server_type = RenameTrialServer
    if mkdir_trial:
        from adb_mkdir_trial import MkdirTrialServer
        server_type = MkdirTrialServer
    options = {}
    if tree_source is not None:
        from adb_tree_trial import TreeTrialServer
        server_type = TreeTrialServer
        options['source'] = tree_source
    if copy_approval is not None:
        from adb_copy_trial import CopyServer
        server_type = CopyServer
        options['approval'] = copy_approval
    return server_type, options


def validate_adb_upload_launch(worker, adb, upload_trial, large_trial, delete_trial):
    if upload_trial is not None and (not adb or upload_trial != '1' or delete_trial is not None
            or (worker.with_name('adb_mkdir_trial.py').is_file() and large_trial != '1')):
        raise Failure(503, 'invalid upload trial launch')
    if large_trial is not None and (large_trial != '1' or not adb or upload_trial != '1'
            or not worker.with_name('adb_large_upload.py').is_file()
            or (worker.with_name('adb_mkdir_trial.py').is_file() and
                not worker.with_name('mountora-exclusive-upload-probe').is_file())):
        raise Failure(503, 'invalid private large upload launch')


def verify_advanced_adb_signature(adb):
    from hybrid_read import REQUIREMENT

    try:
        subprocess.run(['/usr/bin/codesign', '--verify', '--strict', '-R=' + REQUIREMENT, adb],
                       check=True, timeout=5, stdin=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    except subprocess.TimeoutExpired:
        diagnose('advanced_adb_signature', 'timeout')
        raise SystemExit(14) from None
    except subprocess.CalledProcessError as error:
        diagnose('advanced_adb_signature', 'rejected', exit_status=error.returncode)
        raise SystemExit(14) from None
    except (OSError, subprocess.SubprocessError):
        diagnose('advanced_adb_signature', 'process_error')
        raise SystemExit(14) from None


def serve_adb(adb, key, lease, *, delete_trial=False, upload_trial=False, rename_trial=False, large_trial=False, mkdir_trial=False, tree_source=None):
    import stat

    root = subprocess.check_output(['/usr/bin/getconf', 'DARWIN_USER_TEMP_DIR'],
                                   text=True, timeout=2).strip()
    named = os.stat(Path(root) / 'macdroid-finder-beta-session.lock', follow_symlinks=False)
    descriptor = os.fstat(lease)
    if (not stat.S_ISREG(named.st_mode) or named.st_uid != os.getuid() or named.st_nlink != 1
            or stat.S_IMODE(named.st_mode) != 0o600
            or (named.st_dev, named.st_ino) != (descriptor.st_dev, descriptor.st_ino)):
        raise Failure(503, 'invalid Finder lease')

    from adb_download import DeviceError
    from adb_finder import ADBFinderDevice

    verify_advanced_adb_signature(adb)
    credential = sys.stdin.buffer.readline(50)
    if not re.fullmatch(rb'[0-9a-f]{48}\n', credential):
        raise Failure(503, 'invalid private startup credential')
    try:
        device = ADBFinderDevice(adb, key)
    except DeviceError as error:
        raise SystemExit(error.result) from None
    auth = 'Basic ' + base64.b64encode(b'finder:' + credential[:-1]).decode('ascii')
    host = finder_location_host('Android ADB')
    server_type, options = adb_finder_route(
        delete_trial=delete_trial, upload_trial=upload_trial, rename_trial=rename_trial,
        large_trial=large_trial, mkdir_trial=mkdir_trial, tree_source=tree_source)
    with server_type(device, authorization=auth, authority_host=host, **options) as server:
        if upload_trial:
            server.dav_handler.report_publication = diagnose_upload_publication
        server.record_delivery = device.session_state.record_delivery
        server.record_response = download_reporter(server.dav_handler, device, TransferDiagnostics())
        thread = Thread(target=server.serve_forever, kwargs={'poll_interval': .05})
        thread.start()
        try:
            print(json.dumps(dict(port=server.server_address[1], host=host)), flush=True)
            while command := sys.stdin.buffer.readline(96 if delete_trial or rename_trial else 32):
                if command == b'STATUS\n':
                    status = dict(device.session_state.snapshot(), deviceName='Android ADB',
                                  writable=False, readBackend='adb')
                    if delete_trial or upload_trial or rename_trial or mkdir_trial:
                        status.update(server.dav_handler.status_fields())
                        if status['state'] == 'ready':
                            refresh = server.dav_handler.take_refresh()
                            if refresh:
                                status['refreshDirectory'] = refresh
                    print(json.dumps(status), flush=True)
                elif (large_trial or tree_source is not None) and server.dav_handler.finder_stop(command):
                    continue
                elif rename_trial and command == b'INSPECT_COPY\n':
                    print(json.dumps(server.dav_handler.inspect_copy()), flush=True)
                elif upload_trial and command == b'INSPECT\n':
                    result = (server.dav_handler.begin_inspection() if large_trial else server.dav_handler.inspect_upload())
                    print(json.dumps(result), flush=True)
                elif command == b'SUSPEND\n':
                    device.session_state.stop(StopReason.SLEEP)
                elif command == b'STOP\n':
                    break
                elif (delete_trial or rename_trial) and command.endswith(b'\n'):
                    print(json.dumps(server.dav_handler.control(command), ensure_ascii=False), flush=True)
                else:
                    raise ValueError('invalid private control command')
        finally:
            device.session_state.stop(StopReason.CLOSED)
            server.shutdown()
            thread.join(timeout=5)


def download_reporter(handler, device, diagnostics):
    handler.capture_download_digest = True
    handler.download_stages = DownloadStages()

    def report(response, delivery):
        device.session_state.record_download(response, delivery)
        diagnostics.response(response, delivery)

    return report


def matched_usb_adb(device, adb, composite):
    from adb_download import DeviceError
    from adb_finder import ADBFinderDevice
    from hybrid_read import REQUIREMENT

    try:
        subprocess.run(['/usr/bin/codesign', '--verify', '--strict', '-R=' + REQUIREMENT, adb],
                       check=True, timeout=2, stdin=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    except (OSError, subprocess.SubprocessError):
        raise SystemExit(14) from None
    try:
        return ADBFinderDevice(adb, None, composite=composite, session_state=device.session_state)
    except DeviceError as error:
        raise SystemExit(error.result) from None
    except (ValueError, OSError):
        raise SystemExit(15) from None


def enable_mtp_delete(handler, adb, composite):
    from adb_delete_trial import MTPBackedDeleteTrialHandler

    target = matched_usb_adb(handler.metadata.device, adb, composite)
    handler.delete_trial = MTPBackedDeleteTrialHandler(target, handler)


def serve(worker, expected_interface=None, lease=None, *, mtp_upload=False):
    if mtp_upload:
        raise Failure(403, 'Standard MTP publication is unqualified')
    credential = sys.stdin.buffer.readline(50)
    if not re.fullmatch(rb'[0-9a-f]{48}\n', credential):
        raise Failure(503, 'invalid private startup credential')
    password = credential[:-1].decode('ascii')
    diagnose('service', 'starting')
    with personal_device(worker, expected_interface, lease) as device:
        if device.writable:
            raise Failure(503, 'USB worker capabilities do not match this session')
        delete_adb = os.environ.pop('MOUNTORA_MTP_DELETE_ADB', None)
        hybrid_adb = os.environ.pop('MOUNTORA_HYBRID_ADB', None)
        hybrid_upload = os.environ.pop('MOUNTORA_HYBRID_UPLOAD_TRIAL', None)
        composite = os.environ.pop('MOUNTORA_COMPOSITE_ID', None)
        adb_capable = (composite and expected_interface and not device.writable
                       and os.environ.get('MOUNTORA_DOWNLOADS_ONLY') == '1')
        server_type = PersonalUSBServer
        if mtp_upload:
            if delete_adb is not None or hybrid_adb is not None or composite is not None:
                raise Failure(503, 'the native MTP upload trial is Standard-only')
            from mtp_upload_trial import MTPUploadTrialServer
            server_type = MTPUploadTrialServer
        server_options = {}
        if hybrid_upload is not None:
            if hybrid_upload != '1' or not hybrid_adb or not adb_capable or mtp_upload or delete_adb is not None or lease is None:
                raise Failure(503, 'Hybrid upload requires a matched authorized ADB and MTP session')
            from hybrid_upload_trial import HybridUploadTrialServer
            server_type = HybridUploadTrialServer
            server_options['adb_device'] = matched_usb_adb(device, hybrid_adb, composite)
        if hybrid_adb and adb_capable:
            from hybrid_read import HybridReader
            device.hybrid = HybridReader(device, hybrid_adb, composite)
        diagnose('service', 'agent_ready')
        auth = base64.b64encode(f'finder:{password}'.encode()).decode()
        host = finder_location_host(device_display_name(device.device_name))
        with server_type(device, authorization='Basic ' + auth, authority_host=host, **server_options) as server:
            server.record_delivery = device.session_state.record_delivery
            events = TransferDiagnostics()
            server.record_http = events.http
            server.record_response = download_reporter(server.dav_handler, device, events)
            if mtp_upload:
                device.trace_trial_upload = events.mtp_upload
            if hybrid_upload:
                from hybrid_upload_trial import rejection_code
                server.dav_handler.report_publication = diagnose_upload_publication
                rejections = TransferDiagnostics()

                def record_upload_rejection(event, error):
                    method = event.get('method')
                    if method in ('PUT', 'LOCK', 'UNLOCK', 'PROPFIND') or event.get('scope') == 'fixture':
                        rejections._sample('hybrid_upload_reject', rejection_code(error), error.status,
                                           dav_method=method if method in MetadataHTTPCounts.methods else 'other',
                                           frame=event.get('upload_frame', 'none'),
                                           scope=event.get('scope', 'other'))

                server.record_upload_rejection = record_upload_rejection
            http = None
            server.dav_handler.metadata_only = os.environ.get('MACDROIDBRIDGE_METADATA_EVIDENCE') == '1'
            if delete_adb is not None:
                if (not delete_adb or not adb_capable or lease is None or server.dav_handler.metadata_only
                        or (hybrid_adb is not None and hybrid_adb != delete_adb)):
                    raise Failure(503, 'ADB-assisted deletion requires a matched downloads-only session')
                enable_mtp_delete(server.dav_handler, delete_adb, composite)
            if server.dav_handler.metadata_only:
                http = MetadataHTTPCounts()
                server.record_http = http.record
                server.record_propfind_failure = http.record_propfind_failure
            thread = Thread(target=server.serve_forever, kwargs={'poll_interval': .05})
            thread.start()
            stop_storage = Event()
            storage_poll = None
            if expected_interface is None:  # Legacy offline fixtures.
                storage_poll = Thread(target=device.poll_storage, args=(stop_storage,), daemon=True)
                storage_poll.start()
            try:
                print(json.dumps(dict(port=server.server_address[1], host=host)), flush=True)
                diagnose('webdav', 'loopback_ready')
                while command := sys.stdin.buffer.readline(96 if delete_adb else 32):
                    if command == b'STATUS\n':
                        if expected_interface is not None:
                            device.read_storage_snapshot()
                        print(json.dumps(server.dav_handler.session_report(), ensure_ascii=False, separators=(',', ':')), flush=True)
                    elif command == b'DETACH\n':
                        device.stop_admission(StopReason.USB_LOST)
                        print(json.dumps(server.dav_handler.session_report(), separators=(',', ':')), flush=True)
                    elif command == b'SUSPEND\n':
                        device.stop_admission(StopReason.SLEEP)
                    elif command == b'STOP\n':
                        break
                    elif (mtp_upload or hybrid_upload) and server.dav_handler.finder_stop(command):
                        continue
                    elif delete_adb and command.endswith(b'\n'):
                        decision = server.dav_handler.delete_trial.control(command)
                        print(json.dumps(decision, ensure_ascii=False), flush=True)
                    else:
                        raise ValueError('invalid private control command')
            finally:
                stop_storage.set()
                if delete_adb:
                    device.stop_admission(StopReason.CLOSED)
                server.shutdown()
                thread.join(timeout=5)
                if storage_poll is not None:
                    storage_poll.join(timeout=6)
        if http is not None:
            diagnose('metadata_acceptance_http', 'closed', counts=http.report())


if __name__ == '__main__':
    sys.modules['finder_personal_service'] = sys.modules[__name__]
    try:
        use_native_request_parser(Path(__file__).resolve().with_name('MacdroidBridgeDAVRequestXML'))
    except ValueError:
        sys.exit('Bundled DAV parser unavailable.')
    if len(sys.argv) not in (1, 2) or (len(sys.argv) == 2 and
            (not sys.argv[1].isascii() or not sys.argv[1].isdigit() or not 0 < int(sys.argv[1]) < 1 << 64)):
        sys.exit('Invalid interface selection.')
    worker = Path(__file__).resolve().with_name('MacdroidBridgePersonalAgent')
    if not worker.is_file() or worker.is_symlink():
        sys.exit('Bundled USB Agent is missing or invalid.')
    try:
        lease = None
        if os.environ.get('MACDROIDBRIDGE_INHERITED_LEASE') == '1':
            lease = os.dup(2)
            with open(os.devnull, 'wb') as stderr:
                os.dup2(stderr.fileno(), 2)
        try:
            adb = os.environ.pop('MOUNTORA_ADVANCED_ADB', None)
            mtp_upload = os.environ.get('MOUNTORA_MTP_UPLOAD_TRIAL')
            if mtp_upload is not None and not worker.with_name('mtp_upload_trial.py').is_file():
                raise Failure(403, 'native MTP uploads are excluded from this package')
            if mtp_upload is not None and (mtp_upload != '1' or adb is not None or lease is None
                                          or len(sys.argv) != 2 or os.environ.get('MOUNTORA_DOWNLOADS_ONLY') != '1'):
                raise Failure(503, 'invalid Standard MTP upload trial launch')
            delete_trial = os.environ.pop('MOUNTORA_ADB_DELETE_TRIAL', None)
            upload_trial = os.environ.pop('MOUNTORA_ADB_UPLOAD_TRIAL', None)
            large_trial = os.environ.pop('MOUNTORA_LARGE_ADB_UPLOAD', None)
            validate_adb_upload_launch(worker, adb, upload_trial, large_trial, delete_trial)
            if delete_trial is not None and (not adb or delete_trial != '1'):
                raise Failure(503, 'invalid deletion trial launch')
            rename_trial = os.environ.pop('MOUNTORA_ADB_RENAME_TRIAL', None)
            if rename_trial is not None and (rename_trial != '1' or not adb or delete_trial is not None
                    or upload_trial is not None or not worker.with_name('adb_rename_trial.py').is_file()):
                raise Failure(503, 'invalid private rename trial launch')
            mkdir_trial = os.environ.pop('MOUNTORA_ADB_MKDIR_TRIAL', None)
            tree_source = os.environ.pop('MOUNTORA_ADB_TREE_SOURCE', None)
            if tree_source is not None and (mkdir_trial != '1' or not tree_source.startswith('/')
                    or not worker.with_name('adb_tree_trial.py').is_file()):
                raise Failure(503, 'invalid private tree launch')
            if mkdir_trial is not None and worker.with_name('adb_tree_trial.py').is_file() and tree_source is None:
                raise Failure(503, 'folder session requires a local source plan')
            if mkdir_trial is not None and (mkdir_trial != '1' or not adb or
                    any(flag is not None for flag in (delete_trial, upload_trial, rename_trial, mtp_upload)) or
                    not worker.with_name('adb_mkdir_trial.py').is_file()):
                raise Failure(503, 'invalid private directory creation launch')
            if adb is not None:
                if os.environ.get('MOUNTORA_HYBRID_UPLOAD_TRIAL') is not None:
                    raise Failure(503, 'invalid Hybrid upload launch')
                key = os.environ.pop('MOUNTORA_ADVANCED_KEY', '')
                if (lease is None or len(sys.argv) != 1 or os.environ.get('MOUNTORA_DOWNLOADS_ONLY') != '1'
                        or not re.fullmatch(r'[0-9a-f]{64}', key)):
                    raise Failure(503, 'invalid ADB launch')
                serve_adb(adb, key, lease, delete_trial=delete_trial is not None,
                          upload_trial=upload_trial is not None, rename_trial=rename_trial is not None, large_trial=large_trial is not None,
                          mkdir_trial=mkdir_trial is not None, tree_source=tree_source)
            else:
                serve(worker, int(sys.argv[1]) if len(sys.argv) == 2 else None, lease,
                      mtp_upload=mtp_upload is not None)
        finally:
            if lease is not None:
                os.close(lease)
    except (Failure, SystemExit, OSError) as error:
        diagnose('service', 'startup_or_session_failed')
        raise
