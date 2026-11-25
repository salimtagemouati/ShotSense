"""Actual CLI undo/warmup lifecycle using an isolated launchd job and captures."""
import hashlib
import json
import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import sys
import time
import tempfile
from datetime import datetime

ROOT=Path(__file__).resolve().parents[1];workspace=ROOT.parents[1]
base=Path(tempfile.mkdtemp(prefix='cli-launchd-',dir=workspace/'work'))
folder=base/'Screenshots';folder.mkdir();state=base/'state'
label='local.screenshot-manager.cli-followups';domain=f'gui/{os.getuid()}'
plist=base/'job.plist';config=base/'config.json'
config.write_text(json.dumps({'folder':str(folder),'state_dir':str(state),'helper':str(ROOT/'native/screenshot-helper'),'launchagent_label':label,'launchagent_plist':str(plist),'foundation_models':False,'warmup_fixture':str(Path.home()/'Library/Application Support/ScreenshotManager/fixtures/screenshot-warmup.png')}))
command=[sys.executable,str(ROOT/'screenshots'),'--config',str(config)]
job={'Label':label,'ProgramArguments':command+['watch'],'RunAtLoad':True,'StandardOutPath':str(base/'out.log'),'StandardErrorPath':str(base/'err.log')}
plist.write_bytes(plistlib.dumps(job));report={}
def run(*args,check=True):return subprocess.run(command+list(args),capture_output=True,text=True,check=check,timeout=60)
def status():return json.loads(run('status').stdout)
def wait_for(predicate,timeout=30):
    deadline=time.monotonic()+timeout
    while time.monotonic()<deadline:
        value=predicate()
        if value:return value
        time.sleep(.05)
    raise TimeoutError('Fixture condition not reached')
try:
    sample=base/'sample.png';helper=ROOT/'native/screenshot-helper'
    subprocess.run([str(helper),'render',str(sample)],input=json.dumps({'text':'TextEdit\nPython Traceback\nModuleNotFoundError: example'}),text=True,capture_output=True,check=True)
    run('baseline');subprocess.run(['/bin/launchctl','bootstrap',domain,str(plist)],check=True)
    initial=wait_for(lambda:status()['service']['pid']);report['initial_pid']=initial
    wait_for(lambda:status()['app_history_ready'])
    # Allow the history observer to record the preceding filename second.
    time.sleep(2.1)
    original=folder/f'Screenshot {datetime.now():%Y-%m-%d at %H.%M.%S}.png'
    digest=hashlib.sha256(sample.read_bytes()).hexdigest();shutil.copyfile(sample,original)
    renamed=wait_for(lambda:status()['last_5_renames'])
    report['rename_duration_seconds']=renamed[0]['duration_seconds']
    import sqlite3
    with sqlite3.connect(state/'metadata.sqlite') as db:
        db.row_factory=sqlite3.Row;row=dict(db.execute('SELECT * FROM files LIMIT 1').fetchone())
    report['app_source']=row['app_source'];assert row['app_source']=='capture-history'
    report['event_app']=row['event_app'];report['creation_app']=row['creation_app']
    target=Path(renamed[0]['target']);assert target.exists() and not original.exists()
    # Undo handles bootout, exclusive mutation and bootstrap itself.
    result=run('undo');report['undo_output']=result.stdout.strip()
    second=wait_for(lambda:status()['service']['pid']);assert second!=initial
    assert original.exists() and not target.exists();assert hashlib.sha256(original.read_bytes()).hexdigest()==digest
    report['undo_restarted_pid']=second;report['undo_bytes_preserved']=True
    assert status()['last_5_renames'][0]['duration_seconds']==report['rename_duration_seconds']
    # Even a refused undo must restart the previously loaded service.
    failed=run('undo',check=False);assert failed.returncode==1
    third=wait_for(lambda:status()['service']['pid']);assert third!=second
    report['failed_undo_restarted_pid']=third
    # Warm-up also coordinates with the running service rather than colliding with its lock.
    warmed=run('warmup');report['warmup_runs']=[json.loads(line) for line in warmed.stdout.splitlines()]
    fourth=wait_for(lambda:status()['service']['pid']);assert fourth!=third
    assert len(report['warmup_runs'])==1
    assert all(r['ocr_width']==r['width'] and r['ocr_height']==r['height'] for r in report['warmup_runs'])
    report['warmup_restarted_pid']=fourth;report['final_status']=status()
    assert report['final_status']['pending_count']==0
    subprocess.run(['/bin/launchctl','bootout',f'{domain}/{label}'],check=True,capture_output=True)
    run('resume');report['resume_started_pid']=wait_for(lambda:status()['service']['pid'])
    assert report['resume_started_pid']!=fourth
finally:
    subprocess.run(['/bin/launchctl','bootout',f'{domain}/{label}'],capture_output=True)
    (ROOT/'reports/cli-launchd.json').write_text(json.dumps(report,indent=2)+'\n')
    print(json.dumps(report,indent=2))
