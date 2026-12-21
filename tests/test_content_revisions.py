"""Changed screenshots remain actionable while OCR follows verified content revisions."""
import contextlib
import os
import tempfile
import unittest
from pathlib import Path

from screenshot_manager import library
from screenshot_manager.cli import search
from screenshot_manager.engine import DEFAULTS, Store
import struct
import zlib


def png(red, blue):
    def chunk(kind, data):
        return struct.pack('>I',len(data)) + kind + data + struct.pack('>I',zlib.crc32(kind+data))
    return (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR",struct.pack('>IIBBBBB',1,1,8,2,0,0,0))
            + chunk(b"IDAT",zlib.compress(bytes((0,red,0,blue)),level=0)) + chunk(b"IEND",b""))


class ContentRevisionTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        root = Path(temporary.name)
        self.folder = root / 'captures'
        self.folder.mkdir()
        self.config = DEFAULTS | {'folder':str(self.folder), 'state_dir':str(root/'state'),
                                  'helper':'/unused', 'tags':False}
        self.calls = []
        self.store = Store(self.config, self)
        self.addCleanup(self.store.close)
        self.store.baseline()

    def analyze(self, path, event_app):
        label = 'OriginalBoreal' if path.read_bytes() == png(2, 3) else 'RevisedMagma'
        self.calls.append(label)
        return dict(ocr=label, app='TextEdit', category='Work', slug=label.lower(), method='rules')

    def recognize(self, row):
        self.store.accept(row, self.store.analysis_job(dict(row)))

    def indexed(self):
        source = self.folder/'Screenshot 2026-11-28 at 12.00.00.png'
        source.write_bytes(png(2, 3))
        row = self.store.observe(source)
        self.recognize(row)
        journal = self.store.rename(self.store.row(row['id']))
        row = self.store.row(row['id'])
        return source, Path(row['current_path']), row, journal

    def changed_bytes(self, path):
        before = path.stat()
        candidate = png(3, 2)
        self.assertEqual(len(candidate),before.st_size)
        path.write_bytes(candidate)
        os.utime(path, ns=(before.st_atime_ns,before.st_mtime_ns))

    def test_same_size_restored_mtime_hides_old_text_and_refreshes_same_name(self):
        _, path, row, journal = self.indexed()
        before = library.listing(self.config,live_only=True)['items'][0]
        self.changed_bytes(path)
        after = library.listing(self.config,live_only=True)['items'][0]
        self.assertTrue(after['available'])
        self.assertEqual(before['signature'],after['signature'])
        self.assertNotEqual(before['file_revision'],after['file_revision'])
        self.assertFalse(after['metadata_current'])
        self.assertEqual(after['snippet'],'')
        self.assertEqual(search(self.store,'OriginalBoreal'),[])
        with self.assertRaises(ValueError):
            library.recognized_text(self.config,row['id'])
        self.store.scan()
        self.recognize(self.store.row(row['id']))
        self.assertEqual(library.recognized_text(self.config,row['id'])['text'],'RevisedMagma')
        self.assertEqual(self.store.row(row['id'])['current_path'],str(path))
        self.assertEqual(self.store.journal_entry(journal)['status'],'applied')
        self.assertEqual(self.store.db.execute('SELECT count(*) FROM journal').fetchone()[0],1)

    def test_recognition_helper_receives_original_descriptor(self):
        source = self.folder/'Screenshot 2026-11-28 at 12.00.00.png'
        readable = png(2,3)
        source.write_bytes(readable)
        row = self.store.observe(source)
        def analyze_file(descriptor,event_app):
            self.assertEqual(os.pread(descriptor,len(readable),0),readable)
            return dict(ocr='Test',app='TextEdit',category='Work',slug='test',method='rules')
        self.analyze_file = analyze_file
        self.recognize(row)
        self.assertEqual(self.store.row(row['id'])['ocr'],'Test')

    def test_legacy_ocr_is_private_before_and_after_migration(self):
        _, path, row, _ = self.indexed()
        secret = 'SyntheticFixturePassphrase'
        self.store.db.execute('UPDATE files SET ocr=? WHERE id=?', ('DB_PASSWORD='+secret,row['id']))
        self.assertFalse(library.inspect(self.config,row['id'])['metadata_current'])
        self.assertEqual(library.listing(self.config,query=secret)['items'], [])
        with self.assertRaises(ValueError):
            library.recognized_text(self.config,row['id'])
        with contextlib.closing(Store(self.config,self)) as writer:
            os.utime(path)
            writer.scan()
            job = writer.row(row['id'])
            writer.accept(job,writer.analysis_job(dict(job)))
            self.assertEqual(search(writer,secret), [])
        self.assertEqual(library.recognized_text(self.config,row['id'])['text'],'[redacted]')
        self.assertEqual(self.calls,['OriginalBoreal'])

    def test_atomic_replacement_before_first_hash_enters_normal_queue(self):
        from screenshot_manager.engine import Watcher
        source = self.folder/'Screenshot 2026-11-28 at 12.00.00.png'
        source.write_bytes(png(2,3))
        self.store.scan()
        first = self.store.db.execute('SELECT id FROM files').fetchone()[0]
        replacement = self.folder.parent/'replacement.png'
        replacement.write_bytes(png(3,2))
        replacement.replace(source)
        self.store.config.update(stable_seconds=0, grace_seconds=0)
        watcher = Watcher(self.store)
        for _ in range(3):
            self.store.scan()
            job, _ = watcher.next_analysis()
            if job:
                self.recognize(job)
            self.store.finalize()
        self.assertEqual(self.store.row(first)['state'],'missing')
        fresh = self.store.db.execute("SELECT * FROM files WHERE state='done'").fetchone()
        self.assertIsNotNone(fresh)
        self.assertEqual(fresh['ocr'],'RevisedMagma')
        self.assertEqual(Path(fresh['current_path']).read_bytes(),png(3,2))
        self.assertEqual(self.store.db.execute('SELECT count(*) FROM journal').fetchone()[0],1)

    def test_inflight_result_for_a_replaced_file_cannot_attach(self):
        _, path, row, _ = self.indexed()
        self.changed_bytes(path)
        self.store.scan()
        job = self.store.row(row['id'])
        result = self.store.analysis_job(dict(job))
        parked = self.folder.parent/'parked.png'
        path.rename(parked)
        path.write_bytes(png(2, 3))
        self.store.accept(job,result)
        self.assertEqual(self.store.row(row['id'])['ocr'],'OriginalBoreal')
        self.store.scan()
        fresh = next(candidate for candidate in self.store.db.execute('SELECT * FROM files')
                     if candidate['id'] != row['id'])
        self.recognize(fresh)
        self.assertEqual(self.store.row(fresh['id'])['filename'],path.name)
        self.assertEqual(library.recognized_text(self.config,fresh['id'])['text'],'OriginalBoreal')
        self.assertEqual(parked.read_bytes(),png(3, 2))

    def test_manual_rename_delete_restore_and_undo_keep_history(self):
        original, path, row, journal = self.indexed()
        manual = self.folder/'User-selected.png'
        path.rename(manual)
        self.store.scan()
        self.assertEqual(self.store.row(row['id'])['filename'],manual.name)
        self.assertEqual(library.recognized_text(self.config,row['id'])['text'],'OriginalBoreal')
        parked = self.folder.parent/'parked.png'
        manual.rename(parked)
        self.assertFalse(library.inspect(self.config,row['id'])['available'])
        self.store.scan()
        parked.rename(path)
        self.store.scan()
        self.assertEqual(self.store.undo(journal),journal+1)
        self.assertEqual(original.read_bytes(),png(2, 3))
        self.assertEqual(self.calls,['OriginalBoreal'])

    def test_unindexed_file_has_authorized_reference_without_ocr(self):
        file = self.folder/'Unreconciled.png'
        file.write_bytes(png(2, 3))
        item = library.listing(self.config,live_only=True)['items'][0]
        self.assertLess(item['id'],0)
        self.assertTrue(item['available'])
        self.assertFalse(item['metadata_current'])
        self.assertEqual(Path(item['root_path']),self.folder.resolve())
        self.assertEqual(item['current_path'],str(file))
