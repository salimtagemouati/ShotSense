"""Regression tests for post-reboot identities, multilingual names and safe templates."""
import importlib.util,json,os,shutil,subprocess,tempfile,time,unittest
from pathlib import Path
from unittest.mock import patch
from screenshot_manager.engine import DEFAULTS,Store,identity,sha256,exclusive_rename
from screenshot_manager.naming import filename,slugify,app_name,validate_template,evidence
from screenshot_manager.cli import search
from screenshot_manager import backfill

ROOT=Path(__file__).resolve().parents[1]
class NativeStub:
    def analyze(self,path,event_app=''):
        return {'app':'TextEdit','slug':'ملاحظات-الاجتماع','category':'Work','method':'rules','ocr':'ملاحظات الاجتماع Projet Boréal'}
    def frontmost(self):return 'TextEdit'
    def call(self,*args,**kwargs):return {'tags':[]}

class RebootFixtures(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.tmp=tempfile.TemporaryDirectory();cls.sample=Path(cls.tmp.name)/'sample.png'
        subprocess.run([str(ROOT/'native/screenshot-helper'),'render',str(cls.sample)],input=json.dumps({'text':'Projet Boreal'}),text=True,capture_output=True,check=True,timeout=15)
    @classmethod
    def tearDownClass(cls):cls.tmp.cleanup()
    def setUp(self):
        self.tmp=tempfile.TemporaryDirectory();self.base=Path(self.tmp.name);self.folder=self.base/'screens';self.folder.mkdir()
        self.config=DEFAULTS|{'folder':str(self.folder),'state_dir':str(self.base/'state'),'helper':str(ROOT/'native/screenshot-helper'),'tags':False,'grace_seconds':0,'stable_seconds':0}
        self.s=Store(self.config,NativeStub());self.s.baseline()
    def tearDown(self):self.s.close();self.tmp.cleanup()
    def capture(self):
        path=self.folder/'Screenshot 2026-10-27 at 12.34.56.png';shutil.copyfile(self.sample,path);self.s.scan('TextEdit');row=self.s.db.execute('select * from files').fetchone();return path,row
    def legacy_device(self,row):
        old='999999:'+row['identity'].split(':',1)[1]
        self.s.db.execute('update files set identity=? where id=?',(old,row['id']));self.s.db.execute('update journal set identity=? where file_id=?',(old,row['id']))
        return old
    def test_done_file_after_device_change_is_not_processed_twice_and_undo_works(self):
        original,row=self.capture();self.s.accept(row,self.s.analysis_job(dict(row)));jid=self.s.rename(self.s.row(row['id']));row=self.s.row(row['id']);target=Path(row['current_path']);digest=sha256(target);self.legacy_device(row)
        self.s.close();self.s=Store(self.config,NativeStub());self.s.reconcile_intents();self.s.recover();self.s.scan();row=self.s.row(row['id'])
        self.assertEqual(row['identity'],identity(target.stat()));self.assertEqual(row['state'],'done');self.assertEqual(self.s.db.execute('select count(*) from files').fetchone()[0],1)
        self.assertEqual(len(search(self.s,'الاجتماع')),1);self.assertEqual(sha256(target),digest);self.s.undo(jid);self.assertTrue(original.exists())
    def test_pending_capture_rebinds_and_can_finish(self):
        original,row=self.capture();self.legacy_device(row);self.s.scan();row=self.s.row(row['id']);self.assertEqual(row['identity'],identity(original.stat()))
        self.s.accept(row,self.s.analysis_job(dict(row)));self.s.finalize();self.assertEqual(self.s.row(row['id'])['state'],'done')
    def test_changed_known_file_is_never_reprocessed(self):
        original,row=self.capture();self.s.accept(row,self.s.analysis_job(dict(row)));self.s.rename(self.s.row(row['id']));row=self.s.row(row['id']);path=Path(row['current_path']);self.legacy_device(row)
        path.write_bytes(path.read_bytes()+b'changed');self.s.scan();self.assertEqual(self.s.db.execute('select count(*) from files').fetchone()[0],1);self.s.finalize();self.assertTrue(path.exists())
    def test_manual_move_during_restart_is_not_new_capture(self):
        original,row=self.capture();self.s.accept(row,self.s.analysis_job(dict(row)));self.s.rename(self.s.row(row['id']));row=self.s.row(row['id']);old=Path(row['current_path']);self.legacy_device(row);new=self.folder/'user-name.png';old.rename(new)
        self.s.scan();self.assertEqual(self.s.row(row['id'])['current_path'],str(new));self.assertEqual(self.s.db.execute('select count(*) from files').fetchone()[0],1);self.assertTrue(search(self.s,'الاجتماع'))
    def test_restart_recovers_interrupted_rename_after_device_change(self):
        original,row=self.capture();self.s.accept(row,self.s.analysis_job(dict(row)));row=self.s.row(row['id']);target=self.s.target_for(row)
        self.s.db.execute("insert into journal(file_id,direction,source,target,identity,hash,status,created_at) values(?,?,?,?,?,?,?,?)",(row['id'],'rename',str(original),str(target),row['identity'],row['hash'],'intent',time.time()))
        exclusive_rename(original,target);self.legacy_device(row);self.s.reconcile_intents();self.s.recover();self.assertTrue(target.exists());self.assertEqual(self.s.row(row['id'])['state'],'done');self.assertEqual(self.s.db.execute('select status from journal').fetchone()[0],'applied')
    def test_replaced_path_is_not_mistaken_for_original(self):
        original,row=self.capture();self.legacy_device(row);original.unlink();shutil.copyfile(self.sample,original);self.s.scan();self.assertEqual(self.s.db.execute('select count(*) from files').fetchone()[0],1);self.assertTrue(original.exists())
    def test_status_remains_available_when_folder_disappears(self):
        import contextlib,io,sys
        from screenshot_manager import cli
        shutil.rmtree(self.folder);config=self.base/'config.json';config.write_text(json.dumps(self.config));output=io.StringIO()
        with patch.object(sys,'argv',['screenshots','--config',str(config),'status']),contextlib.redirect_stdout(output):self.assertEqual(cli.main(),0)
        self.assertFalse(json.loads(output.getvalue())['folder_available'])
    def correction_fixture(self):
        path,row=self.capture();text='ChatGPT File Edit View Window Help\nShotSense\nCodex v If the update is approved\nTailor CVs for Moroccan jobs\nOther sidebar\nMore body\nReview an application'
        self.s.accept(row,{'hash':sha256(path),'ocr':text,'app':'ChatGPT','category':'Career','slug':'codex-v-if-update-is','method':'rules'})
        jid=self.s.rename(self.s.row(row['id']));self.s.db.execute('update journal set tag_before=?,tag_added=?,tags_done=1 where id=?',(json.dumps(['UserTag']),json.dumps(['ChatGPT','Career']),jid))
        class Tags(NativeStub):
            values={'UserTag','ChatGPT','Career'}
            def call(self,mode,path,data=None,timeout=None):
                if data:self.values=(self.values-set(data.get('remove',[])))|set(data.get('add',[]))
                return {'tags':list(self.values)}
        self.s.native=Tags();self.s.config['tags']=True;self.s.update(row['id'],event_app='ChatGPT');row=self.s.row(row['id'])
        target=filename(row['capture_time'],'ChatGPT','shotsense',self.config['naming_template'],'Other',Path(row['current_path']).suffix)
        plan={'file_id':row['id'],'current_path':row['current_path'],'identity':row['identity'],'sha256':row['hash'],'source_journal':jid,'proposed_filename':target,'new_category':'Other'}
        spec=importlib.util.spec_from_file_location('correct_capture',ROOT/'scripts/correct_capture.py');module=importlib.util.module_from_spec(spec);spec.loader.exec_module(module)
        return row,plan,module
    def test_approved_correction_is_journaled_and_preserves_user_tags(self):
        row,plan,module=self.correction_fixture();result=module.apply(self.s,plan);target=Path(result['path'])
        self.assertTrue(target.exists());self.assertEqual(sha256(target),plan['sha256']);self.assertEqual(self.s.row(row['id'])['category'],'Other')
        self.assertEqual(self.s.native.values,{'UserTag','ChatGPT','Other'});self.assertEqual(self.s.db.execute("select count(*) from journal where status='applied'").fetchone()[0],2)
    def test_correction_dry_run_never_changes_metadata_or_files(self):
        row,plan,module=self.correction_fixture();self.s.config['dry_run']=True
        with self.assertRaises(ValueError):module.apply(self.s,plan)
        self.assertEqual(self.s.row(row['id'])['category'],'Career');self.assertTrue(Path(row['current_path']).exists())
    def test_correction_refuses_occupied_destination_before_changes(self):
        row,plan,module=self.correction_fixture();target=self.folder/plan['proposed_filename'];target.write_bytes(b'existing')
        with self.assertRaises(ValueError):module.apply(self.s,plan)
        self.assertEqual(target.read_bytes(),b'existing');self.assertEqual(self.s.row(row['id'])['category'],'Career');self.assertTrue(Path(row['current_path']).exists())
    def test_correction_refuses_changed_source(self):
        row,plan,module=self.correction_fixture();source=Path(row['current_path']);source.write_bytes(source.read_bytes()+b'changed')
        with self.assertRaises(ValueError):module.apply(self.s,plan)
        self.assertTrue(source.exists());self.assertEqual(self.s.row(row['id'])['category'],'Career')
    def test_backfill_planning_reserves_case_variant_existing_name(self):
        p,row=self.capture();self.s.update(row['id'],state='historical');result=self.s.native.analyze(p,'TextEdit')
        intended=filename(row['capture_time'],result['app'],result['slug'],self.config['naming_template'],result['category'],p.suffix)
        occupied=self.folder/intended.upper();occupied.write_bytes(b'keep')
        plan=backfill.plan(self.s,self.base/'plan.json');self.assertTrue(plan['entries'][0]['new_name'].endswith('_2.png'))
        backfill.apply(self.s,plan['path'],plan['digest']);self.assertEqual(occupied.read_bytes(),b'keep')
    def test_backfill_preserves_original_png_extension_and_template(self):
        p,row=self.capture();self.s.update(row['id'],state='historical');self.config['naming_template']='{date}_{time}_{slug}'
        plan=backfill.plan(self.s,self.base/'plan.json');expected=plan['entries'][0]['new_name'];self.assertIn('ملاحظات-الاجتماع',expected)
        backfill.apply(self.s,plan['path'],plan['digest']);self.assertTrue((self.folder/expected).exists())

class NamingFixtures(unittest.TestCase):
    def test_chat_sidebar_terms_do_not_invent_career_topic(self):
        text='ChatGPT File Edit View Window Help\nShotSense\nCodex v If the update is approved\nTailor CVs for Moroccan jobs\nOther sidebar content\nOther body content\nReview an application'
        result=evidence(text,'ChatGPT')
        self.assertEqual(result['slug'],'shotsense');self.assertEqual(result['category'],'Other');self.assertFalse(result['ambiguous'])
    def test_career_evidence_still_matches_nearby_words(self):
        result=evidence('LinkedIn\nAI Engineer Job Application\nApply today','LinkedIn')
        self.assertEqual(result['category'],'Career')
    def test_unicode_and_accented_titles(self):
        self.assertEqual(slugify('ملاحظات الاجتماع'), 'ملاحظات-الاجتماع')
        self.assertEqual(slugify('Projet Boréal sécurité'), 'projet-boréal-sécurité')
        self.assertEqual(app_name('ملاحظات'), 'ملاحظات')
    def test_timestamp_only_and_custom_templates(self):
        self.assertEqual(filename('2026-10-27T12:34:56','Safari','وثائق عربية','{date}_{time}'),'2026-10-27_1234.png')
        self.assertEqual(filename('2026-10-27T12:34:56','Safari','وثائق عربية','{date}_{time}_{slug}',extension='.PNG'),'2026-10-27_1234_وثائق-عربية.PNG')
    def test_unsafe_templates_are_rejected(self):
        for template in ('{date}/../{time}','{date}_{time}_{app.__class__}','{date}_{time!r}','{date}_{time:5}','{date}','.{date}_{time}','{date}_{time}\u202e'):
            with self.subTest(template=template),self.assertRaises(ValueError):validate_template(template)
    def test_filename_utf8_length_and_collision_headroom(self):
        value=filename('2026-10-27T12:34:56','م'*32,' '.join(['م'*24]*5));self.assertLessEqual(len(value.encode()),224);self.assertTrue(value.endswith('.png'))
if __name__=='__main__':unittest.main()
