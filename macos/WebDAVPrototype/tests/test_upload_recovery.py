from hashlib import sha256
from io import BytesIO
from pathlib import Path
from tempfile import TemporaryDirectory
import os
import unittest
from unittest.mock import MagicMock, patch

from adb_upload_trial import UploadTrialHandler
from upload_journal import UploadJournal
from webdav import Failure


class RecoveryTests(unittest.TestCase):
    def setUp(self):
        scratch = TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        self.root = Path(scratch.name)
        self.output = self.root / 'export'
        self.journal = UploadJournal(self.root / 'journal')
        self.body = b'\x00\xffpayload'
        self.device = MagicMock(key='synthetic')
        self.handler = self.start()

    def start(self):
        with patch.object(UploadTrialHandler, '_new_journal', return_value=self.journal):
            handler = UploadTrialHandler(self.device, authorization='Basic fixture', authority='localhost')
        handler._target = MagicMock()
        handler.parent_identity = lambda _: '1:2'
        handler._helper_command = MagicMock(return_value='fixture')
        handler._send = MagicMock(side_effect=OSError('lost reply'))
        handler._verify = MagicMock()
        return handler

    def put(self, handler):
        request = (b'PUT /Phone/Download/Mountora-Upload-0123456789abcdef.bin HTTP/1.1\r\n'
                   b'Host: localhost\r\nAuthorization: Basic fixture\r\n'
                   b'Content-Length: %d\r\n\r\n' % len(self.body))
        handler.dispatch(BytesIO(request + self.body))

    def interrupt(self):
        with self.assertRaisesRegex(OSError, 'lost reply'):
            self.put(self.handler)
        self.assertEqual(self.journal.load()['phase'], 'interrupted')
        return self.journal._payload(self.journal.load())

    def test_export_after_restart_does_not_unlock_or_retry(self):
        stage = self.interrupt()
        receipt = self.journal.load()
        self.assertEqual(stage.stat().st_mode & 0o077, 0)
        reopened = UploadJournal(self.journal.directory)
        self.assertEqual(reopened.export(self.output), sha256(self.body).hexdigest())
        self.assertEqual(self.output.read_bytes(), self.body)
        self.output.write_bytes(b'edited')
        with self.assertRaises(FileExistsError):
            reopened.export(self.output)
        self.assertEqual(self.output.read_bytes(), b'edited')
        self.assertEqual(stage.read_bytes(), self.body)
        self.assertEqual(receipt, reopened.load())
        restarted = self.start()
        with self.assertRaises(Failure) as error:
            self.put(restarted)
        self.assertEqual(error.exception.status, 409)
        restarted._send.assert_not_called()
        self.assertEqual(restarted.inspect_upload()['state'], 'verified')
        restarted._send.assert_not_called()
        self.assertEqual(stage.read_bytes(), self.body)

    def test_corruption_or_symlink_cannot_be_exported(self):
        stage = self.interrupt()
        stage.write_bytes(b'x' * len(self.body))
        with self.assertRaises(OSError):
            self.journal.export(self.output)
        stage.unlink()
        stage.symlink_to(self.journal.path)
        with self.assertRaises(OSError):
            self.journal.export(self.output)
        self.assertFalse(self.output.exists())

    def test_changed_stage_blocks_cleanup_after_phone_verification(self):
        stage = self.interrupt()
        stage.write_bytes(b'x' * len(self.body))
        restarted = self.start()
        self.assertEqual(restarted.inspect_upload()['state'], 'inspect')
        self.assertEqual(self.journal.load()['phase'], 'interrupted')
        self.assertEqual(stage.read_bytes(), b'x' * len(self.body))
        restarted._send.assert_not_called()

    def test_identical_replacement_is_preserved(self):
        stage = self.interrupt()
        stage.rename(self.root / 'prior')
        stage.write_bytes(self.body)
        stage.chmod(0o600)
        with self.assertRaisesRegex(OSError, 'identity changed'):
            self.journal.export(self.output)
        self.assertEqual(self.start().inspect_upload()['state'], 'inspect')
        self.assertEqual(stage.read_bytes(), self.body)

    def test_stage_collision_prevents_dispatch(self):
        with patch('adb_upload_trial.uuid4') as mint:
            mint.return_value.hex = 'a' * 32
            path = self.journal._payload({'id': mint.return_value.hex})
            path.write_bytes(b'prior')
            with self.assertRaises(FileExistsError):
                self.put(self.handler)
            self.assertEqual(path.read_bytes(), b'prior')
            self.handler._send.assert_not_called()

    def test_dispatch_receives_full_payload_after_durable_stage(self):
        def send(command, source, record, cancel):
            self.assertEqual(self.journal.load()['phase'], 'creating')
            self.assertEqual(self.journal._payload(record).read_bytes(), self.body)
            self.assertEqual(source.read(), self.body)
        self.handler._send.side_effect = send
        self.put(self.handler)
        self.handler._verify.assert_called_once()
        self.assertEqual(self.journal.load()['phase'], 'complete')
        self.assertEqual(self.journal._payload(self.journal.load()).read_bytes(), self.body)

    def test_open_writer_during_terminal_receipt_preserves_changed_stage(self):
        stage = self.interrupt()
        replace = os.replace
        changed = b'x' * len(self.body)
        with stage.open('r+b', buffering=0) as writer:
            def replace_then_write(source, target):
                replace(source, target)
                if self.journal.load()['phase'] == 'complete':
                    writer.write(changed)
                    os.fsync(writer.fileno())
            with patch('upload_journal.os.replace', side_effect=replace_then_write):
                self.assertEqual(self.start().inspect_upload()['state'], 'inspect')
        self.assertEqual(stage.read_bytes(), changed)
        self.assertEqual(self.journal.load()['phase'], 'interrupted')
        restarted = self.start()
        with self.assertRaises(Failure) as error:
            self.put(restarted)
        self.assertEqual(error.exception.status, 409)
        restarted._send.assert_not_called()

    def test_replacement_during_receipt_preserves_both_versions(self):
        stage = self.interrupt()
        prior = self.root / 'prior'
        replace = os.replace
        def swap(source, target):
            replace(source, target)
            if not prior.exists():
                stage.rename(prior)
                stage.write_bytes(self.body)
                stage.chmod(0o600)
        with patch('upload_journal.os.replace', side_effect=swap):
            self.assertEqual(self.start().inspect_upload()['state'], 'inspect')
        self.assertEqual(prior.read_bytes(), self.body)
        self.assertEqual(stage.read_bytes(), self.body)
        self.assertEqual(self.journal.load()['phase'], 'interrupted')

    def test_full_archive_never_evicts_or_dispatches(self):
        prior = self.journal._payload({'id': 'b' * 32})
        prior.write_bytes(b'prior')
        with patch('upload_journal.MAX_STAGES', 1):
            with self.assertRaisesRegex(OSError, 'archive full'):
                self.put(self.handler)
        self.assertEqual(prior.read_bytes(), b'prior')
        self.handler._send.assert_not_called()
