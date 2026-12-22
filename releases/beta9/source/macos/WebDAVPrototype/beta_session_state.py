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
        self._download = None
        self._incomplete_download = False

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
        if delivery.status in (200, 206) and 0 < delivery.sent:
            with self._lock:
                self._sent += delivery.sent

    def record_download(self, response, delivery):
        if (response.node is None or response.head or response.node.content_key == 'local'
                or response.status not in (200, 206)):
            return
        with self._lock:
            if not delivery.complete:
                self._incomplete_download = True
            elif delivery.content_sha256 is not None:
                self._download = {'size': response.count, 'sha256': delivery.content_sha256}

    def snapshot(self):
        with self._lock:
            status = {'state': self._reason or 'ready', 'sentToFinder': self._sent}
            if self._upload is not None:
                status['uploadForwarded'], status['uploadSize'] = self._upload
            if self._download is not None:
                status['downloadVerification'] = dict(self._download)
            if self._incomplete_download:
                status['downloadIncomplete'] = True
            return status
