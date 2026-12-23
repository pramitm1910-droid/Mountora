"""Private status and fail-closed lifecycle for one Finder worker generation."""
from enum import Enum
from threading import Lock

from webdav import Failure


class StopReason(str, Enum):
    UNCERTAIN_WRITE = 'uncertain-write'
    SLEEP = 'sleep'
    LOCKED = 'phone-locked'
    USB_MODE = 'usb-mode-changed'
    USB_LOST = 'usb-lost'
    WORKER_EXIT = 'worker-exited'
    CLOSED = 'closed'


class BetaSessionState:
    def __init__(self):
        self._lock = Lock()
        self._reason = None
        self._upload = None
        self._sent = 0
        self._download_interrupted = False
        self._download = None

    def stop(self, reason):
        with self._lock:
            if self._reason is None:
                self._reason = reason
            if reason == StopReason.UNCERTAIN_WRITE:
                self._reason = reason

    def check(self):
        with self._lock:
            if self._reason is not None:
                raise Failure(503, 'Finder session stopped')

    def begin_upload(self, size):
        with self._lock:
            if self._reason is not None or self._upload is not None:
                raise Failure(503, 'Finder session unavailable')
            self._upload = (0, size)

    def forwarded(self, count):
        with self._lock:
            if self._upload is not None:
                sent, total = self._upload
                self._upload = (sent + count, total)

    def finish_upload(self):
        with self._lock:
            self._upload = None

    def record_delivery(self, delivery):
        with self._lock:
            if delivery.status in (200, 206):
                self._sent += delivery.sent
            # A range can be cancelled by Finder during a normal preview.
            # Keep source failures visible even if a later range succeeds.
            if (not getattr(delivery, 'complete', True)
                    and getattr(delivery, 'failure_category', None) != 'client_disconnect'
                    and getattr(delivery, 'failure', None) != 'cancelled'):
                self._download_interrupted = True

    def record_download(self, response, delivery):
        if (not getattr(response, 'verified_export', False) and response.node is not None
                and 'X-Mountora-Source' not in response.headers and delivery.complete
                and delivery.content_sha256 is not None):
            with self._lock:
                self._download = {'size': response.count, 'sha256': delivery.content_sha256}

    def snapshot(self):
        with self._lock:
            status = {'state': self._reason or 'ready', 'sentToFinder': self._sent}
            if self._download is not None:
                status['downloadVerification'] = dict(self._download)
            if self._download_interrupted:
                status['downloadInterrupted'] = True
            if self._upload is not None:
                status['uploadForwarded'], status['uploadSize'] = self._upload
            return status
