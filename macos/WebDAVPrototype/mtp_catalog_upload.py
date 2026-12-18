"""MTP directory listings and Finder Stop signaling shared by upload sessions."""
import re
from threading import RLock

from adb_upload_trial import UploadTrialHandler
from finder_personal_service import PersonalFinderFiles, directory_cancel, spooled_propfind_response
from finder_write_dav import resolve_finder_path
from webdav import Failure, Node

RESERVATION = 'mtp-upload-reservation'


def object_id(node):
    return f'{node.identity.storage}:{node.identity.handle}'


class MTPCatalog(PersonalFinderFiles):
    def __init__(self, device):
        super().__init__(device, RLock())

    def resolve(self, parts):
        return resolve_finder_path(self, parts)

    def connected(self):
        self.device._check_available()
        return True

    def current(self, node):
        if node.content_key == RESERVATION:
            return self.device.current_identity(node.identity)
        return super().current(node)


class MTPCatalogUploadHandler(UploadTrialHandler):
    placeholder_key = RESERVATION
    blocked_outcomes = (*UploadTrialHandler.blocked_outcomes, 'verified')

    def __init__(self, device, **kwargs):
        super().__init__(MTPCatalog(device), **kwargs)
        self._active = None
        self._stop_lock = RLock()

    def status_fields(self):
        status = super().status_fields()
        with self._stop_lock:
            if self._active is not None:
                handle, record, _, _ = self._active
                status.update(uploadAllocatedHandle=handle, uploadAllocatedName=record['name'],
                              uploadDeviceBytes=record.get('first_payload_bytes'))
        return status

    def session_report(self):
        return dict(self.metadata.device.session_report(), **self.status_fields(), readBackend='mtp')

    def _propfind(self, parts, node, depth, mode, requested):
        if not node.directory or not parts:
            return super()._propfind(parts, node, depth, mode, requested)
        device = self.metadata.device
        page = device._page(node)
        if page.spool is None:
            return super()._propfind(parts, node, depth, mode, requested)
        with device._cache_lock:
            stamp = device._epoch
        reservation = self._placeholder

        def validate():
            device._check_available()
            with device._cache_lock:
                if (device._epoch != stamp or device._pages.get(node.identity.handle) is not page
                        or not device.current(node) or self._placeholder is not reservation):
                    raise Failure(409, 'Finder directory changed')

        def extras():
            if reservation is not None and reservation[:-1] == parts:
                yield Node(node.identity, reservation[-1], False, 0, self.placeholder_key)

        return spooled_propfind_response(self, parts, node, page, depth, mode, requested,
                                         validate, extras, directory_cancel.get())

    def finder_stop(self, command):
        match = re.fullmatch(rb'FINDER_STOP ([0-9]{1,10})\n', command)
        if match is None:
            return False
        with self._stop_lock:
            active = self._active
            if active is not None and active[0] == int(match[1]):
                handle, record, cancel, _ = active
                self._active = (handle, record, cancel, True)
                cancel.cancel()
        return True
