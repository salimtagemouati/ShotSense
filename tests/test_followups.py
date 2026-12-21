import contextlib
from datetime import datetime
import io
import json
from pathlib import Path
import plistlib
import shutil
import sqlite3
import struct
import subprocess
import sys
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import patch
from screenshot_manager.app_history import AppHistory
from screenshot_manager.engine import DEFAULTS,Store,sha256
from screenshot_manager.lifecycle import Service
from screenshot_manager.native import Native,Retryable,warmup
from screenshot_manager import cli

ROOT=Path(__file__).resolve().parents[1]

class HistoryTests(unittest.TestCase):
    def test_delayed_creation_resolves_capture_app(self):
        history=AppHistory();history.add(100,'TextEdit');history.add(101,'TextEdit');history.add(102,'ChatGPT');history.add(106,'ChatGPT')
        self.assertEqual(history.resolve(101),'TextEdit');self.assertEqual(history.resolve(106),'ChatGPT')
    def test_no_future_or_stale_guess(self):
        history=AppHistory();history.add(100,'TextEdit')
        self.assertEqual(history.resolve(99),'');self.assertEqual(history.resolve(103),'')
    def test_ring_is_bounded_and_clock_rollback_discards_stale_history(self):
        history=AppHistory(10)
        for t in range(100):history.add(t,'TextEdit')
        self.assertLessEqual(len(history.samples),12);self.assertEqual(history.resolve(50),'')
        history.add(5,'Finder');self.assertEqual(len(history.samples),1)
    def test_missing_app_does_not_reuse_previous(self):
        history=AppHistory();history.add(100,'TextEdit');history.add(101,'')
        self.assertEqual(history.resolve(101),'')

class Fixture(unittest.TestCase):
    def setUp(self):
        self.temp=tempfile.TemporaryDirectory();self.base=Path(self.temp.name);self.folder=self.base/'Screenshots';self.folder.mkdir()
        self.config=DEFAULTS|{'folder':str(self.folder),'state_dir':str(self.base/'state'),'helper':str(ROOT/'native/screenshot-helper'),'tags':False,'grace_seconds':0,'stable_seconds':0}
        self.config_path=self.base/'config.json';self.config_path.write_text(json.dumps(self.config))
        self.store=Store(self.config);self.store.baseline()
        self.image=self.folder/'Screenshot 2026-10-12 at 03.43.52.png'
        subprocess.run([self.config['helper'],'render',str(self.image)],input=json.dumps({'text':'Python Traceback'}),text=True,capture_output=True,check=True)
    def tearDown(self):self.store.close();self.temp.cleanup()
    def test_history_app_persisted_separately_from_creation_app(self):
        timestamp=datetime(2026,10,12,3,43,52).timestamp();history=AppHistory();history.add(timestamp-1,'TextEdit');history.add(timestamp+1,'ChatGPT')
        self.store.scan('ChatGPT',timestamp+6,history.resolve);row=self.store.row(1)
        self.assertEqual((row['event_app'],row['creation_app'],row['app_source']),('TextEdit','ChatGPT','capture-history'))
        self.store.close();self.store=Store(self.config);self.assertEqual(self.store.row(1)['event_app'],'TextEdit')
    def test_missing_history_uses_creation_then_ocr(self):
        self.store.scan('ChatGPT',app_at_capture=lambda _: '');self.assertEqual(self.store.row(1)['app_source'],'creation-event')
        other=self.folder/'Screenshot 2026-10-12 at 03.43.53.png';shutil.copyfile(self.image,other)
        self.store.scan();self.assertEqual(self.store.row(2)['app_source'],'ocr');self.assertEqual(self.store.row(2)['event_app'],'')
    def test_rename_duration_survives_undo(self):
        self.store.scan('TextEdit');row=self.store.row(1)
        self.store.accept(row,{'hash':sha256(self.image),'ocr':'Python Traceback','app':'TextEdit','slug':'python-error','category':'Development','method':'rules'})
        journal=self.store.rename(self.store.row(1));duration=self.store.db.execute('SELECT duration_seconds FROM journal WHERE id=?',(journal,)).fetchone()[0]
        self.store.undo(journal);self.assertEqual(self.store.db.execute('SELECT duration_seconds FROM journal WHERE id=?',(journal,)).fetchone()[0],duration)
    def test_slow_success_and_timeout_log_dimensions_without_content(self):
        native=Native(self.config);result=SimpleNamespace(returncode=0,stdout=json.dumps({'text':'private text','width':1200,'height':600,'ocr_width':1600,'ocr_height':1600}))
        with patch('screenshot_manager.native.Native._worker_call',return_value=result),patch('screenshot_manager.native.time.monotonic',side_effect=[0,11]),self.assertLogs(native.log,level='WARNING') as logs:
            native.call('ocr',self.image)
        self.assertIn('input=1200x600 ocr=1600x1600 status=completed',logs.output[0]);self.assertNotIn('private text',logs.output[0])
        with patch('screenshot_manager.native.Native._worker_call',side_effect=subprocess.TimeoutExpired('ocr',150)),patch('screenshot_manager.native.time.monotonic',side_effect=[0,151]),self.assertLogs(native.log,level='WARNING') as logs:
            with self.assertRaises(Retryable):native.call('ocr',self.image)
        self.assertIn('status=timeout',logs.output[0]);self.assertIn('input=1200x600',logs.output[0])
    def test_status_pending_and_last_five_renames(self):
        self.store.scan('TextEdit')
        for i in range(7):
            self.store.db.execute("INSERT INTO journal(file_id,direction,source,target,identity,hash,status,created_at,duration_seconds) VALUES(1,'rename','source','target','identity','hash','applied',?,?)",(i,float(i)))
        stream=io.StringIO()
        with patch.object(sys,'argv',['screenshots','--config',str(self.config_path),'status']),contextlib.redirect_stdout(stream):self.assertEqual(cli.main(),0)
        result=json.loads(stream.getvalue());self.assertEqual(result['pending_count'],1);self.assertEqual(len(result['last_5_renames']),5);self.assertEqual(result['last_5_renames'][0]['duration_seconds'],6)
        self.assertFalse(result['service']['managed'])
    def test_search_open_routes_to_finder_and_quicklook(self):
        self.store.scan('TextEdit');row=self.store.row(1)
        self.store.accept(row,{'hash':sha256(self.image),'ocr':'Python Traceback','app':'TextEdit','slug':'python-error','category':'Development','method':'rules'})
        self.store.rename(self.store.row(1));path=self.store.row(1)['current_path']
        with patch.object(sys,'argv',['screenshots','--config',str(self.config_path),'search','Python','--open']),patch('screenshot_manager.cli.subprocess.run') as run,contextlib.redirect_stdout(io.StringIO()):
            self.assertEqual(cli.main(),0)
        self.assertEqual(run.call_args.args[0],['/usr/bin/open','-R',path])
        with patch.object(sys,'argv',['screenshots','--config',str(self.config_path),'search','Python','--open','quicklook']),patch('screenshot_manager.cli.subprocess.Popen') as popen,contextlib.redirect_stdout(io.StringIO()):
            self.assertEqual(cli.main(),0)
        self.assertEqual(popen.call_args.args[0],['/usr/bin/qlmanage','-p',path])
    def test_uninstall_routes_only_from_installed_cli_without_loading_images(self):
        base=self.base/'Library/Application Support/ScreenshotManager';source=base/'app/screenshot_manager/cli.py';config=base/'config.json'
        for preview in (False,True):
            args=['screenshots','--config',str(config),'uninstall']+(['--preview'] if preview else [])
            with patch.object(Path,'home',return_value=self.base),patch.object(cli,'__file__',str(source)),patch.object(sys,'argv',args),patch('screenshot_manager.cli.subprocess.run') as run:
                self.assertEqual(cli.main(),0)
            self.assertEqual(run.call_args.args[0],[sys.executable,str((base/'app').resolve()/'scripts/uninstall.py')]+([] if preview else ['--apply']))
    def test_warmup_uses_support_fixture_once(self):
        source=self.base/'warmup.png';source.write_bytes(self.image.read_bytes());calls=[]
        class Recorder:
            config={'helper':str(ROOT/'native/screenshot-helper'),'warmup_fixture':str(source)}
            def call(self,mode,path,data=None,timeout=None):
                calls.append((mode,path));assert path.read_bytes()==source.read_bytes();assert path.stat().st_mode&0o777==0o400
                return {'text':'Atlas documentation','width':1200,'height':600,'seconds':.1}
        with contextlib.redirect_stdout(io.StringIO()):results=warmup(Recorder())
        self.assertEqual(len(results),1);self.assertEqual([m for m,_ in calls],['ocr']);self.assertFalse(calls[0][1].exists());self.assertTrue(source.exists())
    def test_version_one_migration_preserves_queue(self):
        # Build the legacy schema independently and verify the additive upgrade.
        schema=(ROOT/'tests/fixtures/schema-v1.sql').read_text()
        config=self.config|{'state_dir':str(self.base/'legacy')};Path(config['state_dir']).mkdir()
        db=sqlite3.connect(Path(config['state_dir'])/'metadata.sqlite');db.executescript(schema)
        db.execute("INSERT INTO files(identity,original_path,current_path,filename,capture_time,observed_at,event_app,state,signature,stable_since) VALUES('legacy','old','old','old','2026-10-12T03:43:52',1,'TextEdit','pending','[]',1)");db.commit();db.close()
        upgraded=Store(config)
        try:
            self.assertEqual(upgraded.row(1)['state'],'pending');self.assertEqual(upgraded.row(1)['creation_app'],'TextEdit');self.assertEqual(upgraded.setting('schema_version'),'3')
        finally:upgraded.close()

class LifecycleTests(unittest.TestCase):
    def setUp(self):
        self.temp=tempfile.TemporaryDirectory();self.base=Path(self.temp.name);self.config=self.base/'config.json';self.plist=self.base/'job.plist'
        self.plist.write_bytes(plistlib.dumps({'Label':'local.screenshot-manager.fixture','ProgramArguments':['python','screenshots','--config',str(self.config),'watch']}))
        self.service=Service(self.config,{'launchagent_label':'local.screenshot-manager.fixture','launchagent_plist':str(self.plist)})
    def tearDown(self):self.temp.cleanup()
    def test_resume_restarts_loaded_stopped_job(self):
        with patch.object(self.service,'status',return_value={'managed':True,'loaded':True,'running':False}),patch('screenshot_manager.lifecycle.subprocess.run') as run:self.service.start()
        self.assertEqual(run.call_args.args[0],['/bin/launchctl','kickstart',self.service.target])
    def test_resume_bootstraps_unloaded_owned_job(self):
        with patch.object(self.service,'status',return_value={'managed':True,'loaded':False,'running':False}),patch('screenshot_manager.lifecycle.subprocess.run') as run:self.service.start()
        self.assertEqual(run.call_args.args[0][1],'bootstrap')
    def test_resume_does_not_start_unrelated_service(self):
        with patch.object(self.service,'status',return_value={'managed':False,'loaded':False,'running':False}),patch('screenshot_manager.lifecycle.subprocess.run') as run:self.service.start()
        run.assert_not_called()
    def test_wait_unloaded_retries_loaded_and_stops_on_absence(self):
        states=[SimpleNamespace(returncode=0),SimpleNamespace(returncode=113)]
        with patch('screenshot_manager.lifecycle.subprocess.run',side_effect=states) as run,patch('screenshot_manager.lifecycle.time.sleep'):
            self.service.wait_unloaded()
        self.assertEqual(run.call_count,2)
    def test_restart_on_undo_failure(self):
        result=SimpleNamespace(returncode=0,stdout='state = running\npid = 999999\n')
        with patch('screenshot_manager.lifecycle.subprocess.run',return_value=result) as run,patch.object(self.service,'wait_unloaded'),patch('screenshot_manager.lifecycle.os.kill',side_effect=ProcessLookupError):
            with self.assertRaisesRegex(ValueError,'changed'):
                with self.service.stopped_for_operation():raise ValueError('changed file')
        self.assertEqual([c.args[0][1] for c in run.call_args_list],['print','bootout','bootstrap'])
    def test_stopped_agent_stays_stopped(self):
        with patch('screenshot_manager.lifecycle.subprocess.run',return_value=SimpleNamespace(returncode=113,stdout='')) as run:
            with self.service.stopped_for_operation():pass
        self.assertEqual(len(run.call_args_list),1)
    def test_unrelated_configuration_never_controls_agent(self):
        service=Service(self.base/'other.json',{'launchagent_label':'local.screenshot-manager.fixture','launchagent_plist':str(self.plist)})
        with patch('screenshot_manager.lifecycle.subprocess.run') as run:
            with service.stopped_for_operation():pass
        run.assert_not_called()
    def test_stop_failure_prevents_operation(self):
        result=SimpleNamespace(returncode=0,stdout='state = running')
        with patch('screenshot_manager.lifecycle.subprocess.run',side_effect=[result,subprocess.CalledProcessError(1,'bootout')]):
            with self.assertRaises(subprocess.CalledProcessError):
                with self.service.stopped_for_operation():self.fail('must not execute undo')

if __name__=='__main__':unittest.main()
