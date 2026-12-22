"""Bounded HTTP/1.1 uploads for an authenticated synthetic loopback fixture."""
import re
from contextvars import ContextVar
from io import BufferedReader, RawIOBase
from select import select
from socket import MSG_DONTWAIT, MSG_PEEK, SHUT_RDWR, SOL_SOCKET, SO_LINGER
import struct
from socketserver import StreamRequestHandler, ThreadingTCPServer
from threading import BoundedSemaphore
from time import monotonic

from synthetic_write_dav import SyntheticWriteHandler
from webdav import (CHUNK, Cancel, Failure, Response, propfind_failure_category,
                    read_chunk_size, read_request_body, read_request_head, send)


UPLOAD_LENGTH = re.compile(r'[0-9]{1,20}')


def upload_chunks(stream, size):
    while size:
        try:
            chunk = stream.read1(min(size, CHUNK))
        except OSError as error:
            raise Failure(400, 'interrupted upload') from error
        if not chunk:
            raise Failure(400, 'incomplete upload')
        size -= len(chunk)
        yield chunk


def chunked_upload(stream):
    try:
        for _ in range(1024):
            size = read_chunk_size(stream)
            if size == 0:
                if stream.readline(3) != b'\r\n':
                    raise Failure(400, 'trailers unsupported')
                return
            yield from upload_chunks(stream, size)
            if stream.read(2) != b'\r\n':
                raise Failure(400, 'incomplete chunk')
        raise Failure(413, 'chunk count')
    except OSError as error:
        raise Failure(400, 'interrupted upload') from error


class StreamingWriteHandler(SyntheticWriteHandler):
    def __init__(self, device, *, authorization, authority):
        super().__init__(device, authorization=authorization, authority=authority)
        self._body = ContextVar('streaming_upload_body')

    def dispatch(self, stream, cancel=None, *, allow_upload_streaming=None, on_request_line=None):
        request = read_request_head(stream, self.authority, on_request_line)
        if request is None:
            return None
        challenge = self.authentication_failure(request)
        if challenge is not None:
            return challenge
        if request.method == 'PUT' and allow_upload_streaming is not None:
            allow_upload_streaming()
        return self.dispatch_request(stream, request, cancel)

    def dispatch_request(self, stream, request, cancel):
        if request.method != 'PUT':
            return self.handle(read_request_body(stream, request), cancel)
        length = request.headers.get('content-length')
        encoding = request.headers.get('transfer-encoding')
        if encoding is not None:
            if length is not None or encoding.lower() != 'chunked':
                raise Failure(400, 'ambiguous transfer framing')
            body = (chunked_upload(stream), None)
        else:
            if length is None or not UPLOAD_LENGTH.fullmatch(length):
                raise Failure(400, 'invalid upload content length')
            size = int(length)
            body = (upload_chunks(stream, size), size)
        token = self._body.set(body)
        try:
            return self.handle(request, cancel)
        finally:
            self._body.reset(token)

    def _put(self, request, parent, name, no_replace, cancel):
        body = self._body.get(None)
        if body is None:
            return super()._put(request, parent, name, no_replace, cancel)
        chunks, size = body
        return self._upload(parent, name, no_replace, cancel, chunks, size)


class _RequestReader(RawIOBase):
    def __init__(self, connection, timeout):
        super().__init__()
        self.connection = connection
        self.idle_timeout = timeout
        self.deadline = monotonic() + timeout
        self.upload_cancel = None

    def readable(self):
        return True

    def readinto(self, target):
        if self.upload_cancel is not None:
            deadline = monotonic() + self.idle_timeout
            while True:
                self.upload_cancel.check()
                remaining = deadline - monotonic()
                if remaining <= 0:
                    raise TimeoutError('upload client idle')
                if select([self.connection], [], [], min(remaining, .1))[0]:
                    return self.connection.recv_into(target)
        if self.deadline is not None:
            remaining = self.deadline - monotonic()
            if remaining <= 0:
                raise TimeoutError('request deadline')
            self.connection.settimeout(remaining)
        return self.connection.recv_into(target)

    def allow_upload_streaming(self, cancel=None):
        self.deadline = None
        self.upload_cancel = cancel
        self.connection.settimeout(self.idle_timeout)


class _MetadataClientCancel(Cancel):
    def __init__(self, connection):
        super().__init__()
        self.connection = connection

    def check(self):
        super().check()
        if select([self.connection], [], [], 0)[0]:
            try:
                if not self.connection.recv(1, MSG_PEEK | MSG_DONTWAIT):
                    self.cancel()
                    super().check()
            except BlockingIOError:
                pass


class _Connection(StreamRequestHandler):
    timeout = 3

    def setup(self):
        super().setup()
        self.rfile.close()
        self.request_reader = _RequestReader(self.connection, self.timeout)
        self.request_reader.idle_timeout = getattr(self.server, 'upload_client_idle_timeout', self.timeout)
        self.rfile = BufferedReader(self.request_reader)

    def write(self, data):
        return self.wfile.write(data)

    def flush(self):
        self.wfile.flush()

    def abort_incomplete(self):
        # Abort only an already committed short object. A shutdown(SHUT_WR)
        # before close would send a normal FIN even with SO_LINGER enabled.
        try:
            self.connection.setsockopt(SOL_SOCKET, SO_LINGER, struct.pack('ii', 1, 0))
            self.rfile.close()
            self.connection.close()
        except OSError:
            self.abort()

    def abort(self):
        try:
            self.connection.shutdown(SHUT_RDWR)
        except OSError:
            pass

    def handle(self):
        handler = self.server.dav_handler
        record_http = getattr(self.server, 'record_http', None)
        record_failure = getattr(self.server, 'record_propfind_failure', None)
        record_rejection = getattr(self.server, 'record_upload_rejection', None)
        event = {}
        try:
            cancel = (_MetadataClientCancel(self.connection)
                      if getattr(self.server, "watch_metadata_disconnect", False) else None)
            upload_cancel = cancel if getattr(self.server, "poll_upload_cancel", False) else None
            response = handler.dispatch(self.rfile, cancel=cancel,
                                        allow_upload_streaming=lambda: self.request_reader.allow_upload_streaming(upload_cancel),
                                        on_request_line=event.update if record_http is not None or record_rejection is not None else None)
        except Failure as error:
            if record_rejection is not None:
                record_rejection(event, error)
            response = Response(error.status, error.headers, error.body,
                                error_category=propfind_failure_category(error))
        except OSError:
            return
        if response is not None:
            if record_rejection is not None and response.status == 401:
                record_rejection(event, Failure(401))
            try:
                try:
                    delivery = send(handler, response, self, cancel=cancel if getattr(
                        self.server, "cancel_content_disconnect", False) else None, close=True)
                except Failure as error:
                    if record_rejection is not None:
                        record_rejection(event, error)
                    # A content lease may reject a request before any reply bytes.
                    send(handler, Response(error.status, error.headers, error.body), self, close=True)
                    if record_http is not None:
                        record_http(event.get('method'), error.status)
                    if record_failure is not None and event.get('method') == 'PROPFIND' and error.status >= 500:
                        record_failure(event.get('target'), error.status, propfind_failure_category(error))
                    return
            except OSError:
                return
            if record_http is not None:
                record_http(event.get('method'), delivery.status)
            if record_failure is not None and event.get('method') == 'PROPFIND' and response.status >= 500:
                record_failure(event.get('target'), response.status, response.error_category)
            record_response = getattr(self.server, 'record_response', None)
            if record_response is not None:
                record_response(response, delivery)
            record_delivery = getattr(self.server, 'record_delivery', None)
            if (record_delivery is not None and response.node is not None
                    and response.node.content_key != 'local' and not response.head):
                record_delivery(delivery)


class SyntheticDAVServer(ThreadingTCPServer):
    """Ephemeral IPv4 loopback, with bounded active requests."""
    handler_type = StreamingWriteHandler

    def __init__(self, device, *, authorization, authority_host='127.0.0.1'):
        self._slots = BoundedSemaphore(4)
        super().__init__(('127.0.0.1', 0), _Connection, bind_and_activate=False)
        try:
            self.server_bind()
            self.dav_handler = self.handler_type(
                device, authorization=authorization, authority=f'{authority_host}:{self.server_address[1]}')
            self.server_activate()
        except BaseException:
            self.server_close()
            raise

    def server_close(self):
        try:
            stages = getattr(getattr(self, 'dav_handler', None), 'download_stages', None)
            if stages is not None:
                stages.close()
        finally:
            super().server_close()

    def process_request(self, request, client_address):
        if not self._slots.acquire(blocking=False):
            self.shutdown_request(request)
            return
        try:
            super().process_request(request, client_address)
        except BaseException:
            self._slots.release()
            raise

    def process_request_thread(self, request, client_address):
        try:
            super().process_request_thread(request, client_address)
        finally:
            self._slots.release()
