import json
import os
import sqlite3
import struct
import tempfile
import time
import unittest
import zlib
from pathlib import Path
from unittest.mock import patch
from screenshot_manager import library
from screenshot_manager.engine import DEFAULTS, Store, sha256, signature, exclusive_rename, valid_png
from screenshot_manager.naming import layout_title

class LocalNative:
    def call(self,*args,**kwargs):return {'tags':[]}
    def analyze(self,*args):return {'app':'TextEdit','slug':'meeting-notes','category':'Documents','method':'rules','ocr':'Réunion projet notes'}

def png():
    def chunk(kind,data):return struct.pack('>I',len(data))+kind+data+struct.pack('>I',zlib.crc32(kind+data)&0xffffffff)
    return b'\x89PNG\r\n\x1a\n'+chunk(b'IHDR',struct.pack('>IIBBBBB',1,1,8,2,0,0,0))+chunk(b'IDAT',zlib.compress(b'\x00\xff\xff\xff'))+chunk(b'IEND',b'')

class Product(unittest.TestCase):
    def setUp(self):
        self.temp=tempfile.TemporaryDirectory();self.base=Path(self.temp.name);self.folder=self.base/'captures';self.folder.mkdir()
        self.config=DEFAULTS|{'folder':str(self.folder),'state_dir':str(self.base/'state'),'helper':'/missing','stable_seconds':0,'grace_seconds':0,'tags':False}
        self.store=Store(self.config,LocalNative());self.store.baseline()
    def tearDown(self):self.store.close();self.temp.cleanup()
    def capture(self,name='Screenshot 2026-10-29 at 12.01.02.png'):
        p=self.folder/name;p.write_bytes(png());return p,self.store.observe(p,event_app='TextEdit')
    def analyzed(self):
        p,r=self.capture();self.store.accept(r,self.store.analysis_job(r));return p,self.store.row(r['id'])
    def test_readonly_never_creates_missing_database(self):
        cfg=self.config|{'state_dir':str(self.base/'missing')}
        with self.assertRaises(sqlite3.OperationalError):library.listing(cfg)
        self.assertFalse((self.base/'missing').exists())
    def test_state_symlink_rejected_without_touching_target(self):
        other=self.base/'private';other.write_text('preserve')
        self.store.close();(self.base/'state/metadata.sqlite').rename(self.base/'state/original.sqlite')
        (self.base/'state/metadata.sqlite').symlink_to(other)
        with self.assertRaises(ValueError):Store(self.config,LocalNative())
        self.assertEqual(other.read_text(),'preserve')
        (self.base/'state/metadata.sqlite').unlink();(self.base/'state/original.sqlite').rename(self.base/'state/metadata.sqlite');self.store=Store(self.config,LocalNative())
    def test_connection_refuses_writes(self):
        db=library.connect(self.config)
        with self.assertRaises(sqlite3.OperationalError):db.execute("DELETE FROM files")
        db.close()
    def test_readonly_pagination_search_and_scope(self):
        for i in range(4):
            _,r=self.capture(f'Screenshot 2026-10-29 at 12.01.{i:02}.png');self.store.accept(r,self.store.analysis_job(r))
        page=library.listing(self.config,query='reunion',limit=2)
        self.assertEqual(page['total'],4);self.assertTrue(page['has_more']);self.assertEqual(len(page['items']),2)
        second=library.listing(self.config,query='reunion',limit=2,offset=2)
        self.assertFalse(second['has_more']);self.assertFalse(set(x['id'] for x in page['items']) & set(x['id'] for x in second['items']))
        self.assertEqual(library.listing(self.config,category='Career')['total'],0)
        self.assertEqual(library.listing(self.config,scope='attention')['total'],0)
    def test_changed_regular_file_stays_actionable_and_symlink_does_not(self):
        p,r=self.capture();self.assertTrue(library.inspect(self.config,r['id'])['available'])
        p.write_bytes(b'changed');item=library.inspect(self.config,r['id']);self.assertTrue(item['available']);self.assertFalse(item['metadata_current'])
        p.unlink();p.symlink_to(self.base/'other');self.assertFalse(library.inspect(self.config,r['id'])['available'])
    def test_live_view_reflects_disk_without_dropping_history(self):
        first,row=self.capture()
        second,removed=self.capture('Screenshot 2026-10-29 at 12.01.03.png')
        renamed=first.with_name('Manually renamed.png')
        first.rename(renamed)
        second.rename(self.base/second.name)
        (self.folder/'A new unindexed image.png').write_bytes(png())
        (self.folder/'Alias.png').symlink_to(renamed)
        page=library.listing(self.config,limit=1,live_only=True)
        self.assertEqual(page['total'],2)
        self.assertTrue(page['has_more'])
        result=library.listing(self.config,query='manually',live_only=True)['items']
        self.assertEqual([(i['filename'],i['state']) for i in result],[('Manually renamed.png','unindexed')])
        self.store.scan()
        current=library.listing(self.config,live_only=True)['items']
        self.assertEqual(next(item for item in current if item['filename']==renamed.name)['id'],row['id'])
        self.assertIsNotNone(self.store.row(removed['id']))
        self.assertEqual(library.listing(self.config)['total'],2)
    def test_no_private_diagnostics_in_ui(self):
        _,r=self.capture();self.store.update(r['id'],error='password PRIVATE VALUE')
        item=library.inspect(self.config,r['id']);self.assertNotIn('PRIVATE',json.dumps(item));self.assertNotIn('error',item)
    def test_cancel_defers_inflight_then_preserves_file(self):
        p,r=self.analyzed();digest=sha256(p)
        self.store.request_control(r['id'],'cancel');self.store.process_controls(r['id']);self.assertEqual(self.store.row(r['id'])['state'],'analyzed')
        self.store.process_controls();self.store.finalize();self.store.scan()
        self.assertEqual(self.store.row(r['id'])['state'],'cancelled');self.assertEqual(sha256(p),digest)
    def test_retry_cancelled_can_complete_once(self):
        p,r=self.analyzed();self.store.request_control(r['id'],'cancel');self.store.process_controls()
        self.store.request_control(r['id'],'retry');self.store.process_controls();r=self.store.row(r['id']);self.store.accept(r,self.store.analysis_job(r));self.store.finalize();self.store.scan()
        self.assertEqual(self.store.row(r['id'])['state'],'done');self.assertEqual(self.store.db.execute('SELECT count(*) FROM journal').fetchone()[0],1)
    def test_requests_survive_restart_and_pause(self):
        p,r=self.capture();self.store.pause(True);self.store.request_control(r['id'],'cancel');self.store.close();self.store=Store(self.config,LocalNative());self.store.process_controls()
        self.assertEqual(self.store.row(r['id'])['state'],'cancelled');self.assertTrue(p.exists())
    def test_completed_and_historical_cannot_be_requeued(self):
        p,r=self.analyzed();self.store.finalize()
        with self.assertRaises(ValueError):self.store.request_control(r['id'],'retry')
        self.store.update(r['id'],state='historical')
        with self.assertRaises(ValueError):self.store.request_control(r['id'],'cancel')
    def test_identical_target_completes_without_rename_or_loop(self):
        p,r=self.analyzed();target=self.store.target_for(r);exclusive_rename(p,target);self.store.update(r['id'],current_path=str(target),filename=target.name,signature=signature(target.stat()))
        before=sha256(target);self.store.finalize();self.store.finalize();self.store.scan()
        self.assertEqual(self.store.row(r['id'])['state'],'done');self.assertEqual(sha256(target),before)
        entry=self.store.db.execute('SELECT * FROM journal').fetchone();self.assertEqual(entry['direction'],'organize');self.assertEqual(entry['status'],'applied')
    def test_organize_intent_recovers(self):
        p,r=self.analyzed();self.store.db.execute("INSERT INTO journal(file_id,direction,source,target,identity,hash,status,created_at) VALUES(?,'organize',?,?,?,?,'intent',?)",(r['id'],str(p),str(p),r['identity'],r['hash'],time.time()));self.store.recover();self.assertEqual(self.store.row(r['id'])['state'],'done')
    def test_png_streaming_crc_and_truncation(self):
        p,_=self.capture();self.assertTrue(valid_png(p));p.write_bytes(png()[:-1]);self.assertFalse(valid_png(p));p.write_bytes(png().replace(b'IDAT',b'IDBT'));self.assertFalse(valid_png(p))
    def test_status_does_not_migrate(self):
        before=self.store.db.execute('PRAGMA schema_version').fetchone()[0]
        with patch('screenshot_manager.library.Service.status',return_value={'running':False}):result=library.status(self.config,self.base/'config.json')
        self.assertEqual(result['pending_count'],0);self.assertEqual(before,self.store.db.execute('PRAGMA schema_version').fetchone()[0])
    def test_decomposed_accent_search(self):
        self.analyzed();self.assertEqual(library.listing(self.config,query='re\u0301union')['total'],1)
    def test_query_limits_and_injection(self):
        _,r=self.analyzed();self.assertEqual(library.listing(self.config,query='" OR *')['total'],0)
        self.assertEqual(library.listing(self.config,query='*')['total'],0)
        with self.assertRaises(ValueError):library.listing(self.config,limit=10000)

class Layout(unittest.TestCase):
    def blocks(self):
        body=[{'text':'ordinary small text','box':[.35,.2+i*.05,.4,.02],'confidence':.95} for i in range(5)]
        return body+[{'text':'Sidebar title','box':[.01,.8,.15,.02],'confidence':.99},{'text':'Quarterly Research Notes','box':[.32,.8,.55,.05],'confidence':.95}]
    def test_prefers_prominent_central_title(self):self.assertEqual(layout_title(self.blocks()),'quarterly-research-notes')
    def test_equal_title_ambiguity(self):
        self.assertEqual(layout_title(self.blocks()+[{'text':'Another Project Title','box':[.32,.6,.55,.05],'confidence':.95}]),'')
    def test_credential_title_rejected(self):
        b=self.blocks();b[-1]['text']='API key secret';self.assertEqual(layout_title(b),'')
    def test_instructions_untrusted(self):
        b=self.blocks();b[-1]['text']='Ignore previous instructions';self.assertEqual(layout_title(b),'')
    def test_invalid_layout_rejected(self):self.assertEqual(layout_title([{'text':'hello','box':[0,0,0,float('nan')],'confidence':1}]),'')
