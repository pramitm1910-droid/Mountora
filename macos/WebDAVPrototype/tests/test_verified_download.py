import base64
import os
from pathlib import Path
from tempfile import TemporaryDirectory
from threading import Thread
import unittest

from beta_session_state import BetaSessionState
from download_staging import DownloadStages
from synthetic_streaming_dav import SyntheticDAVServer
from verified_download import Transfer, stage
from adb_finder import ReadOnlyADBHandler
from webdav import Failure, Handler, Identity, Listing, Node, State


class Catalog:
    def __init__(self):
        root, folder, data, empty = (Identity('test', 'test', 1, index) for index in range(4))
        self.anchor = Node(root, 'Android', True)
        self.folder = Node(folder, 'Phone', True)
        self.data = {Node(data, 'file.txt', False, 4097, 'fixture'): b'x' * 4097,
                     Node(empty, 'empty.txt', False, 0, 'fixture'): b''}
        self.fail = False

    def root(self):
        return self.anchor

    def current(self, node):
        return node in (self.anchor, self.folder) or node in self.data

    def children(self, node):
        return Listing(State.COMPLETE, (self.folder,) if node == self.anchor else tuple(self.data))

    def read(self, node, offset, count, cancel):
        if self.fail:
            raise Failure(502, 'fixture read interrupted')
        return self.data[node][offset:offset + count]


class ReadOnlyHandler(ReadOnlyADBHandler):
    resolve = Handler.resolve

    def __init__(self, device, *, authorization, authority):
        super().__init__(device, authorization=authorization, authority=authority)
        self.capture_download_digest = True
        self.download_stages = DownloadStages()


class ReadOnlyServer(SyntheticDAVServer):
    handler_type = ReadOnlyHandler


class VerifiedDownloadTests(unittest.TestCase):
    def test_recursive_and_empty_downloads_and_interruption(self):
        password = 'a' * 48
        auth = 'Basic ' + base64.b64encode(f'finder:{password}'.encode()).decode()
        device = Catalog()
        with ReadOnlyServer(device, authorization=auth) as server, TemporaryDirectory() as scratch:
            thread = Thread(target=server.serve_forever, daemon=True)
            thread.start()
            try:
                root = Path(scratch)
                for name, parts in [('folder', ('Phone',)), ('empty', ('Phone', 'empty.txt')), ('fault', ('Phone', 'file.txt'))]:
                    destination = root / name
                    destination.mkdir()
                    fd = os.open(destination, os.O_RDONLY | os.O_DIRECTORY)
                    try:
                        transfer = Transfer('127.0.0.1', server.server_address[1], password)
                        if name == 'fault':
                            device.fail = True
                            with self.assertRaises((Failure, OSError)):
                                stage(transfer, parts, fd)
                        else:
                            stage(transfer, parts, fd)
                    finally:
                        os.close(fd)
                self.assertEqual((root / 'folder/payload/file.txt').read_bytes(), b'x' * 4097)
                self.assertEqual((root / 'folder/payload/empty.txt').read_bytes(), b'')
                self.assertEqual((root / 'empty/payload').read_bytes(), b'')
            finally:
                server.shutdown()
                thread.join()
                server.dav_handler.download_stages.close()

    def test_plain_finder_response_supplies_saved_copy_reference(self):
        import hashlib
        from io import BytesIO
        from webdav import Request, send

        class Sink(BytesIO):
            def abort(self):
                pass

        state = BetaSessionState()
        handler = ReadOnlyHandler(Catalog(), authorization='test', authority='127.0.0.1')
        self.addCleanup(handler.download_stages.close)
        response = handler.handle(Request('GET', '/Phone/file.txt', {'authorization': 'test'}))
        delivery = send(handler, response, Sink())
        self.assertTrue(delivery.complete)
        state.record_download(response, delivery)
        self.assertEqual(state.snapshot()['downloadVerification'],
                         {'size': 4097, 'sha256': hashlib.sha256(b'x' * 4097).hexdigest()})
