"""Safety and queue tests: all filesystem mutations are confined to temporary fixtures."""
import errno
import hashlib
import json
import os
import plistlib
import shutil
import sqlite3
import subprocess
import tempfile
import time
import unittest
from pathlib import Path
from unittest.mock import patch
from screenshot_manager.engine import DEFAULTS, Store, Watcher, identity, signature, sha256, eligible, matches, valid_png, exclusive_rename
from screenshot_manager.naming import redact, slugify, evidence, filename, app_name
from screenshot_manager.native import Native, Retryable
from screenshot_manager.cli import search
from screenshot_manager import backfill

ROOT=Path(__file__).resolve().parents[1];HELPER=ROOT/'native/screenshot-helper';SAMPLE=None
class FakeNative:
    def frontmost(self):return 'Visual Studio Code'
    def analyze(self,path,event_app=''):
        return {'app':'VSCode','slug':'python-traceback','category':'Development','method':'rules','ocr':'Python error traceback'}
    def call(self,mode,path,data=None,timeout=None):return {'tags':['UserTag']}

def set_marker(path):
    import ctypes
    lib=ctypes.CDLL('/usr/lib/libSystem.B.dylib',use_errno=True)
    fn=lib.setxattr;fn.argtypes=[ctypes.c_char_p,ctypes.c_char_p,ctypes.c_void_p,ctypes.c_size_t,ctypes.c_uint32,ctypes.c_int];fn.restype=ctypes.c_int
    data=plistlib.dumps(True)
    if fn(os.fsencode(path),b'com.apple.metadata:kMDItemIsScreenCapture',data,len(data),0,0):raise OSError(ctypes.get_errno(),'setxattr failed')

class Core(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        global SAMPLE
        cls.samples=tempfile.TemporaryDirectory();SAMPLE=Path(cls.samples.name)/'sample.png'
        subprocess.run([str(HELPER),'render',str(SAMPLE)],input=json.dumps({'text':'Python Traceback'}),text=True,capture_output=True,check=True,timeout=15)
    @classmethod
    def tearDownClass(cls):cls.samples.cleanup()
    def setUp(self):
        self.temp=tempfile.TemporaryDirectory();self.base=Path(self.temp.name);self.folder=self.base/'Screenshots';self.folder.mkdir()
        self.config=DEFAULTS|{'folder':str(self.folder),'state_dir':str(self.base/'state'),'helper':str(HELPER),'tags':False,'grace_seconds':0,'stable_seconds':0}
        self.s=Store(self.config,FakeNative());self.s.baseline()
    def tearDown(self):self.s.close();self.temp.cleanup()
    def capture(self,name='Screenshot 2026-10-12 at 15.30.22.png'):
        path=self.folder/name;shutil.copyfile(SAMPLE,path);self.s.scan('Visual Studio Code');return path,self.s.db.execute('SELECT * FROM files WHERE current_path=?',(str(path),)).fetchone()
    def analyzed(self,name='Screenshot 2026-10-12 at 15.30.22.png'):
        path,row=self.capture(name);self.s.accept(row,self.s.analysis_job(dict(row)));return path,self.s.row(row['id'])
    def test_native_filename_time(self):
        _,row=self.analyzed();self.assertEqual(self.s.target_for(row).name,'2026-10-12_1530_VSCode_python-traceback.png');self.assertIn('15:30:22',row['capture_time'])
    def test_baseline_never_auto_renames(self):
        self.s.close();shutil.rmtree(self.base/'state');old=self.folder/'Screenshot 2020-01-01 at 10.20.30.png';shutil.copyfile(SAMPLE,old)
        self.s=Store(self.config,FakeNative());self.s.baseline();self.s.scan();self.s.finalize();self.assertTrue(old.exists());self.assertEqual(self.s.row(1)['state'],'historical')
    def test_baseline_replacement_remains_historical(self):
        self.s.close();shutil.rmtree(self.base/'state');old=self.folder/'Screenshot 2020-01-01 at 10.20.30.png';shutil.copyfile(SAMPLE,old)
        self.s=Store(self.config,FakeNative());self.s.baseline();old.unlink();shutil.copyfile(SAMPLE,old);self.s.scan();self.assertEqual(self.s.db.execute('SELECT state FROM files ORDER BY id DESC LIMIT 1').fetchone()[0],'historical')
    def test_invalid_historical_capture_date(self):
        self.s.close()
        shutil.rmtree(self.base/'state')
        image=self.folder/'Screenshot 2026-02-30 at 10.00.00.png'
        shutil.copyfile(SAMPLE,image)
        self.s=Store(self.config,FakeNative())
        self.s.baseline()
        self.assertEqual(self.s.row(1)['state'],'historical')
        self.assertFalse(eligible(image))

    def test_identifier_and_personal_labels(self):
        for line in ('DB_PASSWORD=fixture','authToken: fixture','STRIPE_SECRET_KEY=fixture',
                     'IBAN FR76 3000','Tel +212 6 12 34 56 78','SSN 123-45-6789','Carte 4111 1111 1111 1111'):
            self.assertEqual(redact(line+'\nUseful header'),'[redacted]\nUseful header')
        self.assertEqual(redact('tokenizer config'),'tokenizer config')

    def test_punctuation_search(self):
        from screenshot_manager.library import listing
        self.capture()
        self.assertEqual(listing(self.config,'?')['total'],0)
        self.assertEqual(listing(self.config,'  ')['total'],1)

    def test_eligibility(self):
        plain=self.folder/'photo.png';shutil.copyfile(SAMPLE,plain);self.assertFalse(eligible(plain))
        set_marker(plain);self.assertTrue(eligible(plain))
        link=self.folder/'Screenshot 2026-10-12 at 01.02.03.png';link.symlink_to(plain);self.assertFalse(eligible(link))
        hidden=self.folder/'.Screenshot 2026-10-12 at 01.02.03.png';shutil.copyfile(SAMPLE,hidden);self.assertFalse(eligible(hidden))
        invalid=self.folder/'Screenshot 2026-99-99 at 01.02.03.png';shutil.copyfile(SAMPLE,invalid);self.assertFalse(eligible(invalid))
    def test_duplicate_identity_once_distinct_pixels_twice(self):
        _,row=self.capture();self.s.scan();self.assertEqual(self.s.db.execute('SELECT count(*) FROM files').fetchone()[0],1)
        self.capture('Screenshot 2026-10-12 at 15.30.23.png');self.assertEqual(self.s.db.execute('SELECT count(*) FROM files').fetchone()[0],2)
    def test_atomic_no_overwrite(self):
        a=self.folder/'a';b=self.folder/'b';a.write_bytes(b'first');b.write_bytes(b'second')
        with self.assertRaises(OSError) as e:exclusive_rename(a,b)
        self.assertEqual(e.exception.errno,errno.EEXIST);self.assertEqual(b.read_bytes(),b'second');self.assertEqual(a.read_bytes(),b'first')
    def test_collision_integrity_undo(self):
        original,row=self.analyzed();digest=sha256(original);target=self.s.target_for(row);target.write_bytes(b'existing')
        journal=self.s.rename(row);new=Path(self.s.row(row['id'])['current_path']);self.assertTrue(new.name.endswith('_2.png'));self.assertEqual(sha256(new),digest);self.assertEqual(target.read_bytes(),b'existing')
        self.s.undo(journal);self.assertTrue(original.exists());self.assertEqual(sha256(original),digest)
    def test_undo_refuses_overwrite(self):
        original,row=self.analyzed();j=self.s.rename(row);original.write_bytes(b'different')
        with self.assertRaises(FileExistsError):self.s.undo(j)
        self.assertEqual(original.read_bytes(),b'different')
    def test_undo_refuses_changed_content(self):
        _,row=self.analyzed();j=self.s.rename(row);Path(self.s.row(row['id'])['current_path']).write_bytes(b'changed')
        with self.assertRaises(ValueError):self.s.undo(j)
    def test_changed_during_analysis_stays_original(self):
        path,row=self.capture()
        def alter(*args):path.write_bytes(path.read_bytes()+b'x');return FakeNative().analyze(*args)
        self.s.native.analyze=alter
        with self.assertRaises(Retryable):self.s.analysis_job(dict(row))
        self.assertTrue(path.exists())
    def test_partial_png_not_processed(self):
        path,row=self.capture();path.write_bytes(path.read_bytes()[:-12]);self.s.scan();self.assertFalse(valid_png(path))
        with self.assertRaises(Retryable):self.s.analysis_job(dict(self.s.row(row['id'])))
    def test_corrupt_crc_rejected(self):
        path,_=self.capture();data=bytearray(path.read_bytes());data[20]^=1;path.write_bytes(data);self.assertFalse(valid_png(path))
    def test_timeout_pending_survives_restart(self):
        path,row=self.capture();self.s.retry(row,'ocr-timeout');self.s.close();self.s=Store(self.config,FakeNative());self.s.scan()
        current=self.s.row(row['id']);self.assertEqual(current['state'],'pending');self.assertEqual(current['error'],'ocr-timeout');self.assertGreater(current['next_attempt'],time.time());self.s.finalize();self.assertTrue(path.exists())
    def intent(self,row,target):
        self.s.db.execute("INSERT INTO journal(file_id,direction,source,target,identity,hash,status,created_at) VALUES(?,?,?,?,?,?,?,?)",(row['id'],'rename',row['current_path'],str(target),row['identity'],row['hash'],'intent',time.time()))
    def test_recovery_before_syscall(self):
        _,row=self.analyzed();target=self.s.target_for(row);self.intent(row,target);self.s.recover();self.assertTrue(target.exists());self.assertEqual(self.s.row(row['id'])['state'],'done')
    def test_recovery_after_syscall(self):
        source,row=self.analyzed();target=self.s.target_for(row);self.intent(row,target);exclusive_rename(source,target);self.s.recover();self.assertEqual(self.s.row(row['id'])['state'],'done');self.assertEqual(self.s.db.execute('SELECT status FROM journal').fetchone()[0],'applied')
    def test_recovery_collision_conflict(self):
        source,row=self.analyzed();target=self.s.target_for(row);target.write_bytes(b'unrelated');self.intent(row,target);self.s.recover();self.assertTrue(source.exists());self.assertEqual(target.read_bytes(),b'unrelated');self.assertEqual(self.s.db.execute('SELECT status FROM journal').fetchone()[0],'conflict')
    def test_dry_run_does_not_recover_rename(self):
        source,row=self.analyzed();self.intent(row,self.s.target_for(row));self.s.config['dry_run']=True;self.s.recover();self.s.finalize();self.assertTrue(source.exists())
    def test_grace_and_pause_gate_single_rename(self):
        source,row=self.analyzed();self.s.config['grace_seconds']=5;self.s.finalize();self.assertTrue(source.exists());self.s.update(row['id'],observed_at=time.time()-6)
        self.s.pause(True);self.s.finalize();self.assertTrue(source.exists());self.s.pause(False);self.s.finalize();self.assertFalse(source.exists());self.assertEqual(self.s.db.execute("SELECT count(*) FROM journal WHERE direction='rename'").fetchone()[0],1)
    def test_offline_catchup(self):
        self.s.close();path=self.folder/'Screenshot 2026-10-12 at 14.01.02.png';shutil.copyfile(SAMPLE,path);self.s=Store(self.config,FakeNative());self.s.scan();self.assertEqual(self.s.db.execute('SELECT state FROM files').fetchone()[0],'pending')
    def test_search_and_permissions(self):
        _,row=self.analyzed();self.s.rename(row);hits=search(self.s,'python error');self.assertEqual(len(hits),1);self.assertIn('2026-10-12',hits[0]['capture_time']);self.assertEqual((self.base/'state').stat().st_mode&0o777,0o700);self.assertEqual((self.base/'state/metadata.sqlite').stat().st_mode&0o777,0o600)
    def make_plan(self):
        path,row=self.capture();self.s.update(row['id'],state='historical');output=self.base/'plan.json';return path,row,backfill.plan(self.s,output)
    def test_backfill_plan_is_readonly_no_rename_then_apply(self):
        path,row,plan=self.make_plan();self.assertTrue(path.exists());self.assertEqual(Path(plan['path']).stat().st_mode&0o777,0o400);self.assertEqual(self.s.row(row['id'])['state'],'historical')
        backfill.apply(self.s,plan['path'],plan['digest']);self.assertFalse(path.exists())
    def test_backfill_changed_identity_or_hash_rejected(self):
        path,_,plan=self.make_plan();path.write_bytes(path.read_bytes()+b'changed')
        with self.assertRaises(ValueError):backfill.apply(self.s,plan['path'],plan['digest'])
        self.assertTrue(path.exists())
    def test_tampered_plan_rejected(self):
        path,_,plan=self.make_plan();file=Path(plan['path']);file.chmod(0o600);file.write_bytes(file.read_bytes()+b' ')
        with self.assertRaises(ValueError):backfill.apply(self.s,file,plan['digest'])
        self.assertTrue(path.exists())
    def test_tags_preserve_and_undo_only_added(self):
        self.s.config['tags']=True
        source,row=self.analyzed()
        def tags(path, data=None):
            return Native(self.config).call('tags',path,data)['tags']
        tags(source,{'add':['UserTag','VSCode']})
        journal=self.s.rename(row)
        target=Path(self.s.row(row['id'])['current_path'])
        self.assertEqual(set(tags(target)),{'UserTag','VSCode','Development'})
        tags(target,{'add':['LaterUserTag']})
        self.s.undo(journal)
        self.assertEqual(set(tags(source)),{'UserTag','VSCode','LaterUserTag'})
    def test_paused_recovery_keeps_original(self):
        source,row=self.analyzed();self.intent(row,self.s.target_for(row));self.s.pause(True);self.s.recover();self.assertTrue(source.exists())
    def test_paused_restart_resume_recovers_once(self):
        import threading
        source,row=self.analyzed();target=self.s.target_for(row);self.intent(row,target);self.s.pause(True)
        ready=threading.Event();holder={};errors=[]
        def worker():
            service=Store(self.config,FakeNative());watcher=Watcher(service);holder['watcher']=watcher
            try:
                with service.lock():watcher.run(ready.set)
            except Exception as exc:errors.append(exc)
            finally:service.close()
        thread=threading.Thread(target=worker);thread.start();self.assertTrue(ready.wait(3));self.assertTrue(source.exists());self.s.pause(False)
        start=time.monotonic()
        while not target.exists() and time.monotonic()-start<3:time.sleep(0.02)
        holder['watcher'].stopping=True;self.s.wake();thread.join(3)
        self.assertFalse(thread.is_alive());self.assertFalse(errors);self.assertTrue(target.exists());self.assertEqual(self.s.db.execute('SELECT count(*) FROM journal').fetchone()[0],1)
    def test_existing_intent_blocks_second_journal(self):
        source,row=self.analyzed();self.intent(row,self.s.target_for(row))
        with self.assertRaises(ValueError):self.s.rename(row)
        self.assertTrue(source.exists());self.assertEqual(self.s.db.execute('SELECT count(*) FROM journal').fetchone()[0],1)
    def test_undo_recovery_after_syscall(self):
        original,row=self.analyzed();self.s.rename(row);current=self.s.row(row['id'])
        self.s.db.execute("INSERT INTO journal(file_id,direction,source,target,identity,hash,status,created_at) VALUES(?,?,?,?,?,?,?,?)",(row['id'],'undo',current['current_path'],str(original),row['identity'],row['hash'],'intent',time.time()))
        exclusive_rename(current['current_path'],original);self.s.recover();self.assertEqual(self.s.row(row['id'])['state'],'undone');self.assertTrue(original.exists())
    def test_backfill_requires_matching_digest(self):
        path,_,plan=self.make_plan()
        with self.assertRaises(ValueError):backfill.apply(self.s,plan['path'],'0'*64)
        self.assertTrue(path.exists())
    def test_backfill_all_preflight_before_mutation(self):
        a,row=self.capture();self.s.update(row['id'],state='historical')
        b,second=self.capture('Screenshot 2026-10-12 at 16.01.02.png');self.s.update(second['id'],state='historical')
        proposal=backfill.plan(self.s,self.base/'multiple.json');b.write_bytes(b'changed')
        with self.assertRaises(ValueError):backfill.apply(self.s,proposal['path'],proposal['digest'])
        self.assertTrue(a.exists());self.assertTrue(b.exists())
    def test_tags_deferred_retried_from_journal(self):
        self.s.config['tags']=True
        _,row=self.analyzed()
        with patch('screenshot_manager.engine.write_finder_tags',side_effect=OSError('fixture interruption')):
            self.s.rename(row)
        self.assertEqual(self.s.db.execute('SELECT tags_done FROM journal').fetchone()[0],0)
        self.s.recover()
        self.assertEqual(self.s.db.execute('SELECT tags_done FROM journal').fetchone()[0],1)
    def test_native_timeout_does_not_generate_label(self):
        n=Native(self.config)
        with patch('screenshot_manager.native.Native._worker_call',side_effect=subprocess.TimeoutExpired('ocr',1)):
            with self.assertRaisesRegex(Retryable,'ocr-timeout'):n.analyze(SAMPLE)
    def test_model_routing_and_event_app(self):
        n=Native(self.config);calls=[]
        def call(mode,path=None,data=None,timeout=None):
            calls.append(mode)
            if mode=='ocr':return {'text':'An ambiguous topic with enough text for a language model'}
            return {'app':'Fake','slug':'useful-specific-topic','category':'Work'}
        n.call=call;value=n.analyze(SAMPLE,'Brave');self.assertEqual(value['app'],'Brave');self.assertEqual(calls,['ocr','text'])
        n.config['foundation_model_pixels']=True
        calls.clear();n.call=lambda mode,path=None,data=None,timeout=None: (calls.append(mode) or ({'text':''} if mode=='ocr' else {'app':'Unknown','slug':'connected-boxes','category':'Other'}))
        n.analyze(SAMPLE);self.assertEqual(calls,['ocr','image'])
    def test_app_name_idempotence_and_leading_digit(self):
        for name in ('1Password','VSCode','Brave','ChatGPT','Unknown'):
            self.assertEqual(app_name(name),name);self.assertEqual(app_name(app_name(name)),name)
        self.assertEqual(app_name('Password: value'),'Unknown')
    def test_rules_do_not_invent_python_or_architecture(self):
        self.assertIn('typeerror',evidence('JavaScript TypeError')['slug']);self.assertNotIn('python',evidence('JavaScript TypeError')['slug'])
        self.assertEqual(evidence('Retrieval Augmented Generation')['slug'],'retrieval-augmented-generation')
    def test_bare_url_query_redaction(self):
        safe=redact('example.com/settings?account=2345#value\nftp://example.com/file?code=123')
        self.assertNotIn('account=',safe);self.assertNotIn('code=',safe);self.assertNotIn('#value',safe)
    def test_unavailable_model_keeps_successful_ocr_and_pixels_require_opt_in(self):
        native=Native(self.config)
        calls=[]
        def call(mode,*args,**kwargs):
            calls.append(mode)
            if mode=='ocr':
                return {'text':'', 'uniform':False}
            raise Retryable('model-unavailable')
        native.call=call
        default=native.analyze(SAMPLE)
        self.assertEqual(calls,['ocr'])
        self.assertEqual(default['slug'],'visual-content')
        native.config['foundation_model_pixels']=True
        opted_in=native.analyze(SAMPLE)
        self.assertEqual(calls,['ocr','ocr','image'])
        self.assertEqual(opted_in['method'],'ocr-fallback')
        self.assertEqual(opted_in['slug'],default['slug'])

    def test_rules_skip_models(self):
        n=Native(self.config);modes=[]
        n.call=lambda mode,*a,**kw:(modes.append(mode) or {'text':'Python Traceback'})
        self.assertEqual(n.analyze(SAMPLE)['method'],'rules');self.assertEqual(modes,['ocr'])
    def test_redaction_and_useful_denylist(self):
        text='Python error\nEmail user@example.com\nPassword: SuperSecret123\nhttps://example.com/settings?account=123#private\n123456789\nsk-proj-ABC1234567890123456789\n'
        safe=redact(text)
        for value in ('user@example.com','SuperSecret123','account=123','private','123456789','sk-proj'):self.assertNotIn(value,safe)
        self.assertIn('Python error',safe);self.assertEqual(slugify('quantum rendering pipeline failure'),'quantum-rendering-pipeline-failure');self.assertEqual(slugify(slugify('quantum rendering pipeline failure')),'quantum-rendering-pipeline-failure')
        self.assertNotIn('password',slugify('password SecretThing'))
    def test_manual_rename_respected(self):
        original,row=self.capture();manual=self.folder/'manual.png';exclusive_rename(original,manual);set_marker(manual);self.s.scan();self.assertEqual(self.s.row(row['id'])['state'],'undone');self.s.finalize();self.assertTrue(manual.exists())
if __name__=='__main__':unittest.main()
