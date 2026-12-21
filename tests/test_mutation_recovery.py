"""Disposable-library tests for journal interruption and mutation authority."""

import contextlib
import os
from pathlib import Path
import sqlite3
import tempfile
import unittest
from unittest.mock import patch
import zlib

from screenshot_manager import engine, mutations
from screenshot_manager.naming import evidence
from scripts.correct_capture import apply


class Interrupted(BaseException):
    """Interrupt without taking an ordinary operation error path."""


def fixture_png():
    def chunk(kind, data):
        return (
            len(data).to_bytes(4, 'big')
            + kind
            + data
            + zlib.crc32(kind + data).to_bytes(4, 'big')
        )

    return (
        b'\x89PNG\r\n\x1a\n'
        + chunk(b'IHDR', bytes.fromhex('00000001000000010802000000'))
        + chunk(b'IDAT', zlib.compress(b'\x00\x30\x80\xb0'))
        + chunk(b'IEND', b'')
    )


@contextlib.contextmanager
def opened(path):
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW)
    try:
        yield fd
    finally:
        os.close(fd)


def tags_at(path):
    with opened(path) as fd:
        return set(mutations.read_finder_tags(fd))


def add_tag(path, tag):
    with opened(path) as fd:
        before = mutations.read_finder_tags(fd)
        mutations.write_finder_tags(fd, before, [*before, tag])


USER_TAG = 'UserTag\n6'
OLD_TAGS = {USER_TAG, 'ChatGPT\n0', 'Career\n0'}
CORRECTED_TAGS = {USER_TAG, 'ChatGPT\n0', 'Other\n0'}


class MutationRecoveryTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.base = Path(temp.name).resolve()
        self.parent = self.base / 'volume'
        self.folder = self.parent / 'screens'
        self.folder.mkdir(parents=True)
        self.config = engine.DEFAULTS | {
            'folder': str(self.folder),
            'state_dir': str(self.base / 'state'),
            'helper': '/usr/bin/true',
        }
        self.store = engine.Store(self.config)
        self.addCleanup(lambda: self.store.close())
        screenshot = self.folder / 'Screenshot 2026-11-28 at 09.15.01.png'
        screenshot.write_bytes(fixture_png())
        add_tag(screenshot, USER_TAG)
        self.row = self.store.observe(screenshot, event_app='ChatGPT')
        self.file_id = self.row['id']
        self.digest = engine.sha256(screenshot)
        text = (
            'ChatGPT File Edit View Window Help\nFixtureOrion\n'
            'Generated pixels and synthetic text'
        )
        self.store.accept(self.row, {
            'hash': self.digest,
            'ocr': text,
            'app': 'ChatGPT',
            'category': 'Career',
            'slug': 'legacy-job-application',
            'method': 'rules',
        })
        self.prior = self.store.rename(self.store.row(self.file_id))
        self.row = self.store.row(self.file_id)
        self.source = Path(self.row['current_path'])
        proposal = evidence(text, 'ChatGPT')
        self.target = self.folder / engine.filename(
            self.row['capture_time'], proposal['app'], proposal['slug'],
            self.config['naming_template'], proposal['category'], self.source.suffix,
        )
        self.plan = {
            'file_id': self.file_id,
            'current_path': str(self.source),
            'identity': self.row['identity'],
            'sha256': self.digest,
            'source_journal': self.prior,
            'proposed_filename': self.target.name,
            'new_category': proposal['category'],
        }
        self.history = dict(self.journal()[0])

    def journal(self):
        return self.store.db.execute('SELECT * FROM journal ORDER BY id').fetchall()

    def restart_and_recover_twice(self):
        self.store.close()
        self.store = engine.Store(self.config)
        for _ in range(2):
            self.store.recover()

    def assert_applied(self, extra_tags=()):
        self.assertFalse(self.source.exists())
        self.assertEqual(engine.sha256(self.target), self.digest)
        self.assertEqual(tags_at(self.target), CORRECTED_TAGS.union(extra_tags))
        current = self.store.row(self.file_id)
        self.assertEqual(current['category'], 'Other')
        self.assertEqual(current['current_path'], str(self.target))
        self.assertEqual(len(self.journal()), 2)
        self.assertEqual(dict(self.journal()[0]), self.history)
        self.assertEqual(self.journal()[1]['status'], 'applied')
        self.assertEqual(self.journal()[1]['tags_done'], 1)

    def assert_pending_metadata(self):
        row = self.store.row(self.file_id)
        self.assertEqual(row['category'], 'Career')
        self.assertEqual(row['current_path'], str(self.source))

    def assert_conflict(self):
        self.assert_pending_metadata()
        self.assertEqual(len(self.journal()), 2)
        self.assertEqual(dict(self.journal()[0]), self.history)
        entry = self.journal()[1]
        self.assertIn(entry['status'], {'conflict', 'collision'})
        self.assertTrue(entry['conflict_reason'])

    @contextlib.contextmanager
    def interrupt_rename(self, after=False, category='Career'):
        real_rename = engine.exclusive_rename

        def interrupt(*args, **kwargs):
            database = Path(self.config['state_dir']) / 'metadata.sqlite'
            with contextlib.closing(sqlite3.connect(database)) as reader:
                pending = reader.execute("SELECT COUNT(*) FROM journal WHERE status='intent'").fetchone()
                stored_category = reader.execute("SELECT category FROM files WHERE id=?", (self.file_id,)).fetchone()
            self.assertEqual(pending, (1,))
            self.assertEqual(stored_category, (category,))
            if after:
                real_rename(*args, **kwargs)
            raise Interrupted()

        with (
            patch.object(engine, 'exclusive_rename', side_effect=interrupt),
            self.assertRaises(Interrupted),
        ):
            yield

    def test_no_metadata_update_before_durable_intent(self):
        self.store.db.executescript("""
            CREATE TEMP TRIGGER reject_intent BEFORE INSERT ON journal
            BEGIN SELECT RAISE(ABORT, 'intent interrupted'); END;
            CREATE TEMP TRIGGER require_intent BEFORE UPDATE OF category ON files
            WHEN new.category != old.category AND NOT EXISTS
                (SELECT 1 FROM journal WHERE file_id=old.id AND status='intent')
            BEGIN SELECT RAISE(ABORT, 'metadata preceded intent'); END;
        """)
        with self.assertRaisesRegex(sqlite3.IntegrityError, 'intent interrupted'):
            apply(self.store, self.plan)
        self.restart_and_recover_twice()
        self.assert_pending_metadata()
        self.assertEqual(engine.sha256(self.source), self.digest)
        self.assertFalse(self.target.exists())
        self.assertEqual(len(self.journal()), 1)
        apply(self.store, self.plan)
        self.assert_applied()

    def test_interruption_after_intent_before_rename(self):
        with self.interrupt_rename():
            apply(self.store, self.plan)
        self.assert_pending_metadata()
        self.assertEqual(self.journal()[1]['status'], 'intent')
        self.assertFalse(self.target.exists())
        self.restart_and_recover_twice()
        self.assert_applied()

    def test_interruption_after_rename_before_metadata_transaction(self):
        with self.interrupt_rename(after=True):
            apply(self.store, self.plan)
        self.assert_pending_metadata()
        self.assertEqual(self.journal()[1]['status'], 'intent')
        self.assertEqual(engine.sha256(self.target), self.digest)
        self.restart_and_recover_twice()
        self.assert_applied()

    def test_failed_sqlite_commit_after_rename(self):
        def authorize(action, detail, *_):
            if action == sqlite3.SQLITE_TRANSACTION and detail == 'COMMIT':
                return sqlite3.SQLITE_DENY
            return sqlite3.SQLITE_OK

        self.store.db.set_authorizer(authorize)
        with self.assertRaises(sqlite3.DatabaseError):
            apply(self.store, self.plan)
        self.assert_pending_metadata()
        self.assertEqual(self.journal()[1]['status'], 'intent')
        self.assertEqual(engine.sha256(self.target), self.digest)
        self.restart_and_recover_twice()
        self.assert_applied()

    def test_interruption_after_sqlite_commit_before_tag_application(self):
        with (
            patch.object(self.store, 'apply_tags', side_effect=Interrupted()),
            self.assertRaises(Interrupted),
        ):
            apply(self.store, self.plan)
        self.assertEqual(self.journal()[1]['status'], 'applied')
        self.assertEqual(self.journal()[1]['tags_done'], 0)
        self.assertEqual(tags_at(self.target), OLD_TAGS)
        add_tag(self.target, 'LateUserTag\n3')
        self.restart_and_recover_twice()
        self.assert_applied(extra_tags={'LateUserTag\n3'})

    def test_interruption_after_tag_write_before_journal_acknowledgement(self):
        def interrupt(fd, before, after):
            mutations.write_finder_tags(fd, before, after)
            raise Interrupted()

        with (
            patch.object(engine, 'write_finder_tags', side_effect=interrupt),
            self.assertRaises(Interrupted),
        ):
            apply(self.store, self.plan)
        self.assertEqual(self.journal()[1]['status'], 'applied')
        self.assertEqual(self.journal()[1]['tags_done'], 0)
        self.assertEqual(tags_at(self.target), CORRECTED_TAGS)
        self.restart_and_recover_twice()
        self.assert_applied()

    def test_occupied_destination_preserved_on_replay(self):
        with self.interrupt_rename():
            apply(self.store, self.plan)
        self.target.write_bytes(b'occupied')
        self.restart_and_recover_twice()
        self.assert_conflict()
        self.assertEqual(self.target.read_bytes(), b'occupied')
        self.assertEqual(engine.sha256(self.source), self.digest)

    def test_same_bytes_at_replaced_source_do_not_authorize_rename(self):
        with self.interrupt_rename():
            apply(self.store, self.plan)
        saved = self.base / 'original.png'
        self.source.rename(saved)
        self.source.write_bytes(saved.read_bytes())
        self.restart_and_recover_twice()
        self.assert_conflict()
        self.assertFalse(self.target.exists())
        self.assertEqual(engine.sha256(self.source), self.digest)
        self.assertEqual(engine.sha256(saved), self.digest)

    def test_manual_rename_conflicts_without_renaming_the_new_name(self):
        with self.interrupt_rename():
            apply(self.store, self.plan)
        renamed = self.folder / 'my-name.png'
        self.source.rename(renamed)
        self.restart_and_recover_twice()
        self.assert_conflict()
        self.assertFalse(self.source.exists())
        self.assertFalse(self.target.exists())
        self.assertEqual(engine.sha256(renamed), self.digest)

    def test_replay_refuses_endpoints_outside_configured_root(self):
        with self.interrupt_rename():
            apply(self.store, self.plan)
        outside = self.base / 'outside'
        outside.mkdir()
        outside_source = outside / self.source.name
        outside_target = outside / self.target.name
        self.source.rename(outside_source)
        self.store.db.execute(
            "UPDATE journal SET source=?, target=? WHERE status='intent'",
            (str(outside_source), str(outside_target)),
        )
        self.restart_and_recover_twice()
        self.assert_conflict()
        self.assertEqual(engine.sha256(outside_source), self.digest)
        self.assertFalse(outside_target.exists())

    def test_root_swap_between_intent_and_rename_refuses_the_move(self):
        real_rename = engine.exclusive_rename
        moved = self.base / 'moved'

        def swap_then_rename(*args, **kwargs):
            self.folder.rename(moved)
            self.folder.mkdir()
            self.source.write_bytes(b'replacement')
            return real_rename(*args, **kwargs)

        with (
            patch.object(engine, 'exclusive_rename', side_effect=swap_then_rename),
            self.assertRaises((OSError, ValueError)),
        ):
            apply(self.store, self.plan)
        self.restart_and_recover_twice()
        self.assert_conflict()
        self.assertEqual(engine.sha256(moved / self.source.name), self.digest)
        self.assertEqual(self.source.read_bytes(), b'replacement')
        self.assertFalse((moved / self.target.name).exists())
        self.assertFalse(self.target.exists())

    def test_recreated_root_does_not_authorize_even_original_inode(self):
        with self.interrupt_rename():
            apply(self.store, self.plan)
        moved = self.base / 'moved'
        self.folder.rename(moved)
        self.folder.mkdir()
        (moved / self.source.name).rename(self.source)
        self.assertEqual(engine.identity(self.source.stat()), self.row['identity'])
        self.restart_and_recover_twice()
        self.assert_conflict()
        self.assertEqual(engine.sha256(self.source), self.digest)
        self.assertFalse(self.target.exists())

    def test_new_symlink_ancestor_does_not_authorize_replay(self):
        with self.interrupt_rename():
            apply(self.store, self.plan)
        moved = self.base / 'redirected'
        self.parent.rename(moved)
        self.parent.symlink_to(moved, target_is_directory=True)
        self.restart_and_recover_twice()
        self.assert_conflict()
        self.assertEqual(engine.sha256(moved / 'screens' / self.source.name), self.digest)
        self.assertFalse((moved / 'screens' / self.target.name).exists())

    def test_offline_root_waits_for_same_directory(self):
        with self.interrupt_rename():
            apply(self.store, self.plan)
        offline = self.base / 'offline'
        self.folder.rename(offline)
        self.restart_and_recover_twice()
        self.assert_pending_metadata()
        self.assertEqual(len(self.journal()), 2)
        self.assertEqual(self.journal()[1]['status'], 'intent')
        self.assertTrue(self.journal()[1]['conflict_reason'])
        offline.rename(self.folder)
        self.restart_and_recover_twice()
        self.assert_applied()

    def test_replaced_target_is_never_tagged(self):
        with (
            patch.object(self.store, 'apply_tags', side_effect=Interrupted()),
            self.assertRaises(Interrupted),
        ):
            apply(self.store, self.plan)
        saved = self.base / 'original.png'
        self.target.rename(saved)
        self.target.write_bytes(saved.read_bytes())
        add_tag(self.target, 'ReplacementTag\n1')
        self.restart_and_recover_twice()
        self.assertEqual(len(self.journal()), 2)
        self.assertEqual(dict(self.journal()[0]), self.history)
        entry = self.journal()[1]
        self.assertEqual(entry['status'], 'applied')
        self.assertEqual(entry['tags_done'], 0)
        self.assertTrue(entry['tag_error'])
        self.assertEqual(tags_at(self.target), {'ReplacementTag\n1'})
        self.assertEqual(tags_at(saved), OLD_TAGS)
        self.assertEqual(engine.sha256(saved), self.digest)

    def test_deferred_tags_refuse_recreated_root_even_with_original_file(self):
        with (
            patch.object(self.store, 'apply_tags', side_effect=Interrupted()),
            self.assertRaises(Interrupted),
        ):
            apply(self.store, self.plan)
        moved = self.base / 'moved'
        self.folder.rename(moved)
        self.folder.mkdir()
        (moved / self.target.name).rename(self.target)
        self.restart_and_recover_twice()
        self.assertEqual(len(self.journal()), 2)
        self.assertEqual(dict(self.journal()[0]), self.history)
        entry = self.journal()[1]
        self.assertEqual(entry['status'], 'applied')
        self.assertEqual(entry['tags_done'], 0)
        self.assertTrue(entry['tag_error'])
        self.assertEqual(tags_at(self.target), OLD_TAGS)
        self.assertEqual(engine.sha256(self.target), self.digest)

    def test_interrupted_correction_undo_restores_metadata_and_tags(self):
        correction = apply(self.store, self.plan)['journal_id']
        self.assert_applied()
        correction_entry = dict(self.journal()[1])
        add_tag(self.target, 'SecondUserTag\n2')
        with self.interrupt_rename(after=True, category='Other'):
            self.store.undo(correction)
        self.restart_and_recover_twice()
        self.assertFalse(self.target.exists())
        self.assertEqual(engine.sha256(self.source), self.digest)
        self.assertEqual(tags_at(self.source), OLD_TAGS | {'SecondUserTag\n2'})
        current = self.store.row(self.file_id)
        for key in ('current_path', 'app', 'category', 'slug', 'analysis_method'):
            self.assertEqual(current[key], self.row[key])
        self.assertEqual(current['state'], 'undone')
        initial, corrected, undone = self.journal()
        self.assertEqual(dict(initial), self.history)
        self.assertEqual(dict(corrected), correction_entry)
        self.assertEqual(undone['status'], 'applied')
        self.assertEqual(undone['direction'], 'undo')
        self.assertEqual(undone['tags_done'], 1)

    def test_legacy_intent_without_root_binding_is_kept_as_conflict(self):
        with self.interrupt_rename():
            apply(self.store, self.plan)
        self.store.db.execute("UPDATE journal SET mutation_plan=NULL WHERE status='intent'")
        self.store.db.execute("DELETE FROM settings WHERE key IN ('mutation_root', 'legacy_journal_cutoff')")
        self.restart_and_recover_twice()
        self.assert_conflict()
        self.assertIn('binding', self.journal()[1]['conflict_reason'])
        self.assertEqual(engine.sha256(self.source), self.digest)
        self.assertEqual(tags_at(self.source), OLD_TAGS)
        self.assertFalse(self.target.exists())

    def test_first_binding_cannot_authorize_legacy_applied_undo(self):
        self.store.db.execute('UPDATE journal SET mutation_plan=NULL WHERE id=?', (self.prior,))
        self.store.db.execute("DELETE FROM settings WHERE key IN ('mutation_root','legacy_journal_cutoff')")
        moved = self.base / 'detached-root'
        self.folder.rename(moved)
        self.folder.mkdir()
        (moved / self.source.name).rename(self.source)
        self.store.scan()
        row = self.store.row(self.file_id)
        self.store.accept(row, self.store.analysis_job(dict(row)))
        with self.assertRaisesRegex(ValueError, 'binding'):
            self.store.undo(self.prior)
        self.assertEqual(len(self.journal()), 1)
        self.assertEqual(engine.sha256(self.source), self.digest)
        self.assertEqual(tags_at(self.source), OLD_TAGS)

    def test_directory_sync_failure_remains_pending_until_replay_flushes(self):
        import errno
        with patch('os.fsync', side_effect=OSError(errno.EIO, 'fixture sync failure')):
            with self.assertRaisesRegex(ValueError, 'sync'):
                self.store.undo(self.prior)
            self.store.recover()
            entry = self.journal()[-1]
            self.assertEqual(entry['status'], 'intent')
            self.assertIn('sync', entry['conflict_reason'])
            self.assertFalse(entry['tags_done'])
            self.assertEqual(self.store.row(self.file_id)['current_path'], str(self.source))
        self.restart_and_recover_twice()
        entry = self.journal()[-1]
        self.assertEqual(entry['status'], 'applied')
        self.assertTrue(entry['tags_done'])
        self.assertEqual(engine.sha256(Path(entry['target'])), self.digest)
        self.assertEqual(tags_at(Path(entry['target'])), {USER_TAG})

    def test_undo_refuses_recreated_root(self):
        moved = self.base / 'moved'
        self.folder.rename(moved)
        self.folder.mkdir()
        (moved / self.source.name).rename(self.source)
        with self.assertRaises((OSError, ValueError)):
            self.store.undo(self.prior)
        self.assertEqual(len(self.journal()), 1)
        self.assertEqual(dict(self.journal()[0]), self.history)
        self.assertEqual(engine.sha256(self.source), self.digest)
        self.assertFalse(Path(self.row['original_path']).exists())
