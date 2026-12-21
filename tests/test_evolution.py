"""Presentation characterization and retrieval regression tests; isolated files only."""
import json
import tempfile
import unittest
from pathlib import Path
from test_product import LocalNative, png
from screenshot_manager import library
from screenshot_manager.engine import DEFAULTS, Store, sha256

class Evolution(unittest.TestCase):
    def setUp(self):
        self.tmp=tempfile.TemporaryDirectory();base=Path(self.tmp.name);self.folder=base/'shots';self.folder.mkdir()
        self.config=DEFAULTS|{'folder':str(self.folder),'state_dir':str(base/'state'),'helper':'/missing','tags':False}
        self.s=Store(self.config,LocalNative());self.s.baseline()
        self.p=self.folder/'Screenshot 2026-10-30 at 17.01.00.png';self.p.write_bytes(png())
        self.r=self.s.observe(self.p,event_app='TextEdit')
    def tearDown(self):self.s.close();self.tmp.cleanup()
    def test_inspect_excerpt_remains_bounded(self):
        self.s.update(self.r['id'],ocr='notes '*500)
        self.assertEqual(len(library.inspect(self.config,self.r['id'])['snippet']),1000)
    def test_custom_template_title_from_metadata(self):
        self.s.update(self.r['id'],filename='2026-10-30_1701_Documents.png',slug='projet-atlas',analysis_method='rules',state='done')
        self.assertEqual(library.listing(self.config)['items'][0]['display_title'],'projet atlas')
        self.assertEqual(library.inspect(self.config,self.r['id'])['display_title'],'projet atlas')
    def test_historical_and_pending_title_are_filename(self):
        for state in ('historical','pending'):
            self.s.update(self.r['id'],state=state,slug='',analysis_method='')
            self.assertEqual(library.inspect(self.config,self.r['id'])['display_title'],self.p.name)
    def test_full_text_readonly_and_not_excerpt(self):
        text='projet réunion '*700
        self.s.update(self.r['id'],ocr=text,hash=sha256(self.p))
        before=self.s.db.execute('PRAGMA schema_version').fetchone()[0]
        value=library.recognized_text(self.config,self.r['id'])
        self.assertEqual(value['text'],text)
        self.assertEqual(value['identity'],self.r['identity'])
        self.assertEqual(self.s.db.execute('PRAGMA schema_version').fetchone()[0],before)
    def test_copy_text_refuses_changed_or_symlink_source(self):
        self.s.update(self.r['id'],ocr='historical secret')
        self.p.write_bytes(b'changed')
        with self.assertRaises(ValueError):library.recognized_text(self.config,self.r['id'])
        self.p.unlink();self.p.symlink_to(self.folder/'missing')
        with self.assertRaises(ValueError):library.recognized_text(self.config,self.r['id'])
    def test_copy_text_missing_id_refused(self):
        with self.assertRaises(ValueError):library.recognized_text(self.config,9999)
