"""Offline #15 and #17 reference model. SQLite owns the entire synthetic namespace.

A database indexing Android paths cannot serialize third-party filesystem
changes. Run equivalent conflicts against each proposed device backend.
"""
from contextlib import closing
from dataclasses import astuple, dataclass, replace
from hashlib import sha256
import json
from pathlib import Path
import sqlite3
from tempfile import TemporaryDirectory
import unicodedata
import unittest
from uuid import uuid4


@dataclass(frozen=True)
class Intent:
    # Versions represent opaque, non-reusable identity tokens from confirmation.
    parent: str
    parent_version: int
    name: str
    version: int | str
    original: str
    edit_sha: str | None = None
    destination: tuple[str, int, str] | None = None  # None means delete or edit

    def digest(self):
        return sha256(json.dumps(astuple(self)).encode()).hexdigest()


def fingerprint(data):
    return sha256(data).hexdigest()


def evidence(db, parent, name):
    row = db.execute('SELECT p.version, f.version, f.data FROM parents p '
                     'LEFT JOIN files f ON f.parent=p.name AND f.name=? WHERE p.name=?',
                     (name, parent)).fetchone()
    if row is None:
        return None
    return [row[0], row[1], fingerprint(row[2]) if row[1] is not None else None]


def retained(db, ticket):
    row = db.execute('SELECT version, data FROM quarantine WHERE ticket=?', (ticket,)).fetchone()
    return [row[0], fingerprint(row[1])] if row else None


def alias_key(name):
    return unicodedata.normalize('NFC', name.casefold())


def aliases(db, parent, name):
    # Include spelling and version even when the exact name is absent.
    key = alias_key(name)
    rows = db.execute('SELECT name, version, data FROM files WHERE parent=? ORDER BY name', (parent,))
    return [[other, version, fingerprint(data)] for other, version, data in rows
            if other != name and alias_key(other) == key]


def unchanged(db, ticket, checks, prior):
    return (all(evidence(db, p, n) == expected and aliases(db, p, n) == variants
                for p, n, expected, variants in json.loads(checks))
            and retained(db, ticket) == json.loads(prior))


def apply(db, ticket, intent, edit):
    current = evidence(db, intent.parent, intent.name)
    if not current or current[:2] != [intent.parent_version, intent.version]:
        return 'conflict'
    if aliases(db, intent.parent, intent.name):
        return 'conflict'
    source = intent.parent, intent.name, intent.version
    if intent.destination:
        target, parent_version, name = intent.destination
        if (current[2] != intent.original or
                evidence(db, target, name) != [parent_version, None, None]):
            return 'conflict'
        if aliases(db, target, name):
            return 'conflict'
        db.execute('UPDATE files SET parent=?, name=? WHERE parent=? AND name=? AND version=?',
                   (target, name, *source))
        return 'committed'

    if edit is not None and current[2] != intent.original:
        return 'conflict'
    # Both tables belong to this authoritative store. No external pathname IO.
    db.execute('INSERT INTO quarantine SELECT ?, version, data, ? FROM files '
               'WHERE parent=? AND name=? AND version=?', (ticket, intent.original, *source))
    db.execute('DELETE FROM files WHERE parent=? AND name=? AND version=?', source)
    if retained(db, ticket) != [intent.version, intent.original]:
        return 'quarantined-conflict'
    if edit is not None:
        db.execute('INSERT INTO files VALUES (?,?,?,?)',
                   (intent.parent, intent.name, uuid4().hex, edit))
    return 'committed'


def purge(store, ticket, approved_version, approved_sha):
    # Separate user action. A changed or mismatched quarantine is never purged.
    with closing(sqlite3.connect(store)) as db, db:
        db.execute('BEGIN IMMEDIATE')
        receipt = db.execute("SELECT checks, prior FROM receipts WHERE ticket=? AND result='committed'",
                             (ticket,)).fetchone()
        if (not receipt or not unchanged(db, ticket, *receipt)
                or retained(db, ticket) != [approved_version, approved_sha]):
            return False
        return bool(db.execute('DELETE FROM quarantine WHERE ticket=? AND expected=?',
                               (ticket, approved_sha)).rowcount)


def check_edit(intent, edit):
    if ((edit is not None and intent.destination is not None) or
            (fingerprint(edit) if edit is not None else None) != intent.edit_sha):
        raise ValueError('invalid staged edit')


def commit(store, ticket, intent, edit=None):
    check_edit(intent, edit)
    with closing(sqlite3.connect(store)) as db, db:
        db.execute('BEGIN IMMEDIATE')
        receipt = db.execute('SELECT digest, result FROM receipts WHERE ticket=?', (ticket,)).fetchone()
        if receipt:
            if receipt[0] != intent.digest():
                raise ValueError('ticket bound to another intent')
            return receipt[1]
        result = apply(db, ticket, intent, edit)
        paths = [(intent.parent, intent.name)]
        if intent.destination:
            paths.append((intent.destination[0], intent.destination[2]))
        checks = [[p, n, evidence(db, p, n), aliases(db, p, n)] for p, n in paths]
        if result == 'committed' and edit is not None and checks[0][2][2] != intent.edit_sha:
            raise ValueError('publication verification failed')
        db.execute('INSERT INTO receipts VALUES (?,?,?,?,?)',
                   (ticket, intent.digest(), result, json.dumps(checks), json.dumps(retained(db, ticket))))
        return result


def prepare(journal, intent, edit=None, opened=None):
    if edit is not None and (opened is None or fingerprint(opened) != intent.original):
        raise ValueError('opened bytes do not match')
    check_edit(intent, edit)
    ticket = uuid4().hex
    with closing(sqlite3.connect(journal)) as db, db:
        db.execute('CREATE TABLE IF NOT EXISTS pending(slot INTEGER PRIMARY KEY, ticket, digest)')
        db.execute('CREATE TABLE IF NOT EXISTS stages(ticket TEXT PRIMARY KEY, data BLOB, original BLOB)')
        db.execute('INSERT INTO pending VALUES (1,?,?)', (ticket, intent.digest()))
        if edit is not None:
            db.execute('INSERT INTO stages VALUES (?,?,?)', (ticket, edit, opened))
    return ticket


def recover(journal, store):
    # Reopen both databases. Never retry a mutation to discover its result.
    with closing(sqlite3.connect(journal)) as db, db:
        db.execute('BEGIN IMMEDIATE')
        row = db.execute('SELECT ticket, digest FROM pending').fetchone()
        if not row:
            return 'idle'
        with closing(sqlite3.connect(store)) as backend:
            backend.execute('BEGIN')
            receipt = backend.execute('SELECT result, checks, prior FROM receipts '
                                      'WHERE ticket=? AND digest=?', row).fetchone()
            if not receipt or receipt[0] not in ('committed', 'conflict', 'quarantined-conflict'):
                return 'unknown'
            if not unchanged(backend, row[0], *receipt[1:]):
                return 'changed'
            if receipt[0] == 'quarantined-conflict':
                return receipt[0]
        db.execute('DELETE FROM pending WHERE slot=1')
        return receipt[0]


class ConditionalMutationTests(unittest.TestCase):
    def setUp(self):
        scratch = TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        self.store = Path(scratch.name) / 'namespace.db'
        self.journal = Path(scratch.name) / 'client.db'
        self.db = sqlite3.connect(self.store, isolation_level=None)
        self.addCleanup(self.db.close)
        self.db.executescript("""
            CREATE TABLE parents(name TEXT PRIMARY KEY, version INTEGER UNIQUE);
            CREATE TABLE files(parent TEXT, name TEXT, version INTEGER UNIQUE, data BLOB,
                               PRIMARY KEY(parent, name));
            CREATE TABLE receipts(ticket TEXT PRIMARY KEY, digest TEXT, result TEXT, checks TEXT, prior TEXT);
            CREATE TABLE quarantine(ticket TEXT PRIMARY KEY, version INTEGER, data BLOB, expected TEXT);
            INSERT INTO parents VALUES ('A',1), ('B',2);
            INSERT INTO files VALUES ('A','item',3,X'01'), ('B','occupied',4,X'02');
        """)
        self.delete = Intent('A', 1, 'item', 3, fingerprint(b'\x01'))
        self.save = replace(self.delete, edit_sha=fingerprint(b'edit'))
        self.rename = replace(self.delete, destination=('A', 1, 'renamed'))
        self.move = replace(self.delete, destination=('B', 2, 'item'))

    def files(self):
        return self.db.execute('SELECT * FROM files ORDER BY version').fetchall()

    def conflict(self, intent):
        before = self.files()
        ticket = prepare(self.journal, intent)
        self.assertEqual(commit(self.store, ticket, intent), 'conflict')
        self.assertEqual(recover(self.journal, self.store), 'conflict')
        self.assertEqual(self.files(), before)

    def test_same_name_same_bytes_replacement(self):
        self.db.execute('UPDATE files SET version=5 WHERE version=3')
        for intent in (self.delete, self.rename, self.move):
            self.conflict(intent)

    def test_parent_replaced_with_same_children(self):
        self.db.execute("UPDATE parents SET version=6 WHERE name='A'")
        for intent in (self.delete, self.rename, self.move):
            self.conflict(intent)

    def test_destination_parent_replaced(self):
        self.db.execute("UPDATE parents SET version=6 WHERE name='B'")
        self.conflict(self.move)

    def test_destination_created_after_confirmation(self):
        self.db.execute("INSERT INTO files VALUES ('A','renamed',5,X'03'), ('B','item',6,X'04')")
        for intent in (self.rename, self.move):
            self.conflict(intent)

    def test_case_and_unicode_aliases_are_conflicts(self):
        self.db.execute("INSERT INTO files VALUES ('A','RENAMED',5,X'03'), ('B',?,6,X'04')", ('e\u0301',))
        self.conflict(self.rename)
        self.conflict(replace(self.move, destination=('B', 2, '\u00e9')))

    def test_ambiguous_source_refuses_mutations(self):
        self.db.execute("INSERT INTO files VALUES ('A','ITEM',5,X'03')")
        for intent in (self.delete, self.rename, self.move):
            self.conflict(intent)

    def test_case_alias_after_delete_blocks_recovery_and_purge(self):
        ticket = prepare(self.journal, self.delete)
        self.assertEqual(commit(self.store, ticket, self.delete), 'committed')
        self.db.execute("INSERT INTO files VALUES ('A','ITEM',5,X'03')")
        before = self.files()
        self.assertEqual(recover(self.journal, self.store), 'changed')
        self.assertFalse(purge(self.store, ticket, 3, self.delete.original))
        self.assertEqual(retained(self.db, ticket), [3, self.delete.original])
        self.assertEqual(self.files(), before)
        with self.assertRaises(sqlite3.IntegrityError):
            prepare(self.journal, self.move)

    def test_normalized_alias_after_delete_blocks_recovery_and_purge(self):
        intent = replace(self.delete, name='\u00e9')
        self.db.execute('UPDATE files SET name=? WHERE version=3', (intent.name,))
        ticket = prepare(self.journal, intent)
        self.assertEqual(commit(self.store, ticket, intent), 'committed')
        self.db.execute("INSERT INTO files VALUES ('A',?,5,X'03')", ('e\u0301',))
        self.assertEqual(recover(self.journal, self.store), 'changed')
        self.assertFalse(purge(self.store, ticket, 3, intent.original))
        self.assertEqual(retained(self.db, ticket), [3, intent.original])

    def test_alias_at_move_destination_blocks_recovery(self):
        ticket = prepare(self.journal, self.move)
        self.assertEqual(commit(self.store, ticket, self.move), 'committed')
        self.db.execute("INSERT INTO files VALUES ('B','ITEM',5,X'03')")
        self.assertEqual(recover(self.journal, self.store), 'changed')

    def test_failed_receipt_rolls_back_displacement(self):
        ticket = prepare(self.journal, self.save, b'edit', b'\x01')
        self.db.execute("CREATE TRIGGER fail BEFORE INSERT ON receipts "
                        "BEGIN SELECT RAISE(ABORT, 'receipt unavailable'); END")
        before = self.files()
        with self.assertRaises(sqlite3.IntegrityError):
            commit(self.store, ticket, self.save, b'edit')
        self.assertEqual(self.files(), before)
        self.assertIsNone(retained(self.db, ticket))
        self.assertEqual(recover(self.journal, self.store), 'unknown')
        self.assert_stage(ticket)

    def test_successful_rename_and_move(self):
        for intent, name in [(self.rename, ('A', 'renamed')),
                             (replace(self.move, name='renamed'), ('B', 'item'))]:
            ticket = prepare(self.journal, intent)
            self.assertEqual(commit(self.store, ticket, intent), 'committed')
            self.assertEqual(recover(self.journal, self.store), 'committed')
            self.assertEqual(self.files()[0], (*name, 3, b'\x01'))

    def test_no_receipt_blocks_another_request_after_restart(self):
        prepare(self.journal, self.delete)
        self.assertEqual(recover(self.journal, self.store), 'unknown')
        with self.assertRaises(sqlite3.IntegrityError):
            prepare(self.journal, self.rename)
        self.assertEqual(len(self.files()), 2)

    def test_delete_requires_separate_bound_purge(self):
        ticket = prepare(self.journal, self.delete)
        self.assertEqual(commit(self.store, ticket, self.delete), 'committed')
        self.assertEqual(recover(self.journal, self.store), 'committed')
        self.assertFalse(purge(self.store, ticket, 4, self.delete.original))
        self.assertFalse(purge(self.store, ticket, 3, fingerprint(b'other')))
        self.assertEqual(retained(self.db, ticket), [3, self.delete.original])
        self.assertTrue(purge(self.store, ticket, 3, self.delete.original))
        self.assertIsNone(retained(self.db, ticket))

    def test_in_place_change_quarantined_as_conflict(self):
        ticket = prepare(self.journal, self.delete)
        self.db.execute("UPDATE files SET data=X'03' WHERE version=3")
        self.assertEqual(commit(self.store, ticket, self.delete), 'quarantined-conflict')
        self.assertEqual(recover(self.journal, self.store), 'quarantined-conflict')
        self.assertFalse(purge(self.store, ticket, 3, fingerprint(b'\x03')))
        self.assertEqual(retained(self.db, ticket), [3, fingerprint(b'\x03')])

    def test_editor_save_keeps_both_versions_after_lost_reply(self):
        ticket = prepare(self.journal, self.save, b'edit', b'\x01')
        commit(self.store, ticket, self.save, b'edit')
        self.assertEqual(recover(self.journal, self.store), 'committed')
        self.assertEqual(retained(self.db, ticket), [3, self.delete.original])
        current = evidence(self.db, 'A', 'item')
        self.assertNotEqual(current[1], 3)
        self.assertEqual(current[2], fingerprint(b'edit'))
        self.assert_stage(ticket)

    def assert_stage(self, ticket):
        with closing(sqlite3.connect(self.journal)) as db:
            self.assertEqual(db.execute('SELECT original, data FROM stages WHERE ticket=?',
                                        (ticket,)).fetchone(), (b'\x01', b'edit'))

    def test_editor_conflicts_preserve_work(self):
        for change in ("UPDATE files SET data=X'02' WHERE version=3",
                       "UPDATE files SET data=X'01', version=5 WHERE version=3",
                       "UPDATE parents SET version=6 WHERE name='A'"):
            ticket = prepare(self.journal, self.save, b'edit', b'\x01')
            self.db.execute(change)
            before = self.files()
            self.assertEqual(commit(self.store, ticket, self.save, b'edit'), 'conflict')
            self.assertEqual(recover(self.journal, self.store), 'conflict')
            self.assertEqual(self.files(), before)
            self.assert_stage(ticket)
            self.db.execute("UPDATE files SET version=3, data=X'01' WHERE parent='A'")

    def test_changed_edit_never_dispatched(self):
        ticket = prepare(self.journal, self.save, b'edit', b'\x01')
        with self.assertRaises(ValueError):
            commit(self.store, ticket, self.save, b'evil')
        self.assertEqual(recover(self.journal, self.store), 'unknown')
        self.assert_stage(ticket)

    def test_third_version_blocks_recovery(self):
        ticket = prepare(self.journal, self.save, b'edit', b'\x01')
        commit(self.store, ticket, self.save, b'edit')
        self.db.execute("UPDATE files SET data=X'03' WHERE parent='A'")
        self.assertEqual(recover(self.journal, self.store), 'changed')
        with self.assertRaises(sqlite3.IntegrityError):
            prepare(self.journal, self.delete)
        self.assertFalse(purge(self.store, ticket, 3, self.delete.original))
        self.assertEqual(evidence(self.db, 'A', 'item')[2], fingerprint(b'\x03'))
        self.assert_stage(ticket)

    def test_open_writer_changes_quarantined_version(self):
        ticket = prepare(self.journal, self.delete)
        commit(self.store, ticket, self.delete)
        self.db.execute("UPDATE quarantine SET data=X'03'")
        self.assertEqual(recover(self.journal, self.store), 'changed')
        self.assertFalse(purge(self.store, ticket, 3, self.delete.original))

    def test_lost_reply_does_not_delete_a_later_replacement(self):
        ticket = prepare(self.journal, self.delete)
        commit(self.store, ticket, self.delete)  # Drop the reply.
        self.db.execute("INSERT INTO files VALUES ('A','item',5,X'01')")
        before = self.files()
        self.assertEqual(recover(self.journal, self.store), 'changed')
        self.assertEqual(recover(self.journal, self.store), 'changed')
        self.assertEqual(commit(self.store, ticket, self.delete), 'committed')
        with self.assertRaises(ValueError):
            commit(self.store, ticket, self.rename)
        self.assertEqual(self.files(), before)


if __name__ == '__main__':
    unittest.main()
