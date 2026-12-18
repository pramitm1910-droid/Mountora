"""Finder browsing by MTP with publication through the pinned ADB helper."""
from functools import partial
from hashlib import sha256

from adb_delete_trial import OWNER_USER
from adb_upload_trial import UploadTrialHandler, UploadTrialServer, identity
from finder_ordinary_streaming import OrdinaryFinderFiles
from finder_personal_service import directory_cancel
from mtp_catalog_upload import MTPCatalogUploadHandler, object_id
from webdav import Failure


# Only literal codes leave the worker. Do not send request paths, header
# values, Android shell output or HTTP error text to the diagnostic logger.
_REJECTIONS = {
    'Download is not an exact primary shared-storage folder': 'mtp_parent_unmapped',
    'MTP or ADB Download identity changed while receiving the file': 'parent_identity_changed',
    'MTP destination identity differs; inspect Download': 'mtp_parent_replaced',
    'another Finder reservation is active': 'provisional_reservation_conflict',
    'one upload reservation at a time': 'lock_reservation_conflict',
    'one upload at a time': 'upload_in_progress',
    'previous transfer requires inspection; check the phone and eject': 'session_requires_inspection',
    'previous upload requires inspection': 'journal_requires_inspection',
    'target parent is not a directory': 'adb_parent_wrong_type',
    'target parent could not be verified': 'adb_parent_unconfirmed',
    'ADB source unavailable or changed': 'adb_path_or_owner_changed',
    'authorized ADB on the selected USB phone is unavailable': 'adb_authorization_or_binding_lost',
    'authorized upload transport is no longer available': 'transport_unavailable',
    'authorized device or Download identity changed': 'adb_parent_or_transport_changed',
    'upload destination identity or size differs; inspect the phone': 'adb_destination_identity_changed',
    'no verified destination identity; inspect without changing the phone': 'adb_destination_unverified',
    'the destination already exists': 'adb_destination_collision',
    'the destination already exists on MTP': 'mtp_destination_collision',
    'destination exists': 'adb_exclusive_create_collision',
    'ambiguous Finder path': 'mtp_path_ambiguous',
    'ambiguous native name': 'mtp_destination_ambiguous',
    'ambiguous Finder destination': 'mtp_destination_ambiguous',
    'native transaction active': 'mtp_worker_busy',
    'directory listing pending': 'mtp_listing_pending',
    'Android directory changed': 'mtp_directory_changed',
    'Android object moved during enumeration': 'mtp_object_moved',
    'stale Android directory': 'mtp_directory_stale',
    'Finder directory changed': 'finder_directory_changed',
    'stale identity': 'object_identity_stale',
    'stale or duplicate identity': 'object_identity_stale',
    'stale Finder identity': 'finder_identity_stale',
    'stale shared read': 'mtp_read_identity_stale',
    'stale native object': 'mtp_object_identity_stale',
    'missing Android object identity': 'mtp_object_identity_missing',
    'lock token did not match': 'unlock_token_mismatch',
    'lock condition did not match': 'lock_condition_mismatch',
    'an exact Finder lock is required': 'lock_required',
    'ADB created a file that MTP has not listed; inspect Download': 'mtp_readback_missing',
    'ADB result is not visible as the exact MTP destination': 'mtp_readback_identity_mismatch',
    'MTP readback or identity did not match the ADB result': 'mtp_readback_mismatch',
    'use a uniquely named Mountora upload fixture directly in Phone/Download': 'fixture_path_out_of_scope',
    'only disposable fixture upload is enabled': 'write_method_disabled',
    'cancelled': 'cancelled',
}


def rejection_code(error):
    return _REJECTIONS.get(error.reason, {
        400: 'request_invalid', 401: 'dav_authorization_missing', 403: 'request_denied',
        404: 'resource_missing', 409: 'unclassified_conflict', 411: 'upload_length_missing',
        412: 'precondition_failed', 413: 'upload_limit', 423: 'lock_conflict',
        502: 'verification_failed', 503: 'transport_or_transfer_unconfirmed',
        507: 'storage_or_directory_limit',
    }.get(error.status, 'request_rejected'))


class HybridUploadTrialHandler(MTPCatalogUploadHandler):
    parent_identity = staticmethod(identity)
    _new_journal = staticmethod(UploadTrialHandler._new_journal)
    _journal_key = UploadTrialHandler._journal_key

    def __init__(self, mtp, *, adb_device, **kwargs):
        super().__init__(mtp, **kwargs)
        self._adb_device = adb_device
        self._mapped_parent = None

    @property
    def upload_device(self):
        return self._adb_device

    def session_report(self):
        return dict(self.metadata.device.session_report(), **self.status_fields())

    def _mtp_parent(self, parts):
        device = self.metadata.device
        parent = self.metadata.resolve(parts)
        key = device.hybrid_key(parent, directory=True)
        if not parent.directory or key is None or tuple(item.name for item in key[1]) != ('Download',):
            raise Failure(409, 'Download is not an exact primary shared-storage folder')
        return parent

    def _target(self, path):
        parent = self._mtp_parent(path[:-1])
        if self.metadata.device.destination(parent, path[-1]) is not None:
            raise Failure(412, 'the destination already exists on MTP')
        if not self.upload_device.connected():
            raise Failure(503, 'authorized ADB on the selected USB phone is unavailable')
        with self.upload_device.request_context(directory_cancel.get()):
            self.upload_device._remote(OWNER_USER, 0)
            adb_parent = UploadTrialHandler._target(self, path)
        self._mapped_parent = parent
        return adb_parent

    def _helper_command(self, path, record):
        return OWNER_USER + super()._helper_command(path, record)

    def _publish(self, path, source, record, cancel):
        selected = self._mapped_parent
        parent = self._target(path)
        if self._mapped_parent != selected or identity(parent) != record['parent']:
            raise Failure(409, 'MTP or ADB Download identity changed while receiving the file')
        record.update(transport='hybrid-adb', mtp_parent=object_id(selected))
        with self._stop_lock:
            self._active = (selected.identity.handle, record, cancel, False)
        try:
            with self.upload_device.request_context(cancel):
                UploadTrialHandler._publish(self, path, source, record, cancel)
        except (Failure, OSError):
            if record['phase'] in ('creating', 'streaming', 'verifying'):
                with self._stop_lock:
                    if self._active[3]:
                        self.journal.save(record, record['phase'], interruption='finder-stop')
            raise
        finally:
            with self._stop_lock:
                self._active = None

    def _verify(self, path, record, cancel):
        UploadTrialHandler._verify(self, path, record, cancel)
        parent = self._mtp_parent(path[:-1])
        if record.get('transport') != 'hybrid-adb' or object_id(parent) != record.get('mtp_parent'):
            raise Failure(409, 'MTP destination identity differs; inspect Download')
        device = self.metadata.device
        device.invalidate_external_directory(parent.identity.handle)
        device.queue_directory_refresh(path[:-1])
        try:
            node = self.metadata.resolve(path)
        except Failure as error:
            if error.status != 404:
                raise
            raise Failure(503, 'ADB created a file that MTP has not listed; inspect Download') from error
        key = device.hybrid_key(node)
        if (node.directory or node.size != record['size'] or key is None
                or key[1] != (parent, node) or node.name != path[-1]):
            raise Failure(502, 'ADB result is not visible as the exact MTP destination')
        digest = sha256()
        count = 0
        for chunk in OrdinaryFinderFiles.stream_with_request_id(self.metadata, node, 0, node.size, cancel, None):
            cancel.check()
            count += len(chunk)
            digest.update(chunk)
        if (count != node.size or digest.hexdigest() != record['sha256']
                or self.metadata.resolve(path) != node or self._mtp_parent(path[:-1]) != parent
                or not self.upload_device.connected()):
            raise Failure(502, 'MTP readback or identity did not match the ADB result')
        cancel.check()


class HybridUploadTrialServer(UploadTrialServer):
    handler_type = HybridUploadTrialHandler

    def __init__(self, mtp, *, adb_device, **kwargs):
        self.handler_type = partial(type(self).handler_type, adb_device=adb_device)
        super().__init__(mtp, **kwargs)
