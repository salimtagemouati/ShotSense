#!/usr/bin/env python3
"""Real disposable launchd: durable controls and observer crash recovery."""
import json,os,plistlib,shutil,signal,sqlite3,subprocess,sys,tempfile,time
from pathlib import Path
root=Path(__file__).resolve().parents[1];sys.path.insert(0,str(root))
from screenshot_manager.engine import Store,load_config,sha256
from screenshot_manager.lifecycle import Service
with tempfile.TemporaryDirectory(prefix='shotsense-controls-') as tmp:
 base=Path(tmp);folder=base/'shots';folder.mkdir();config=base/'config.json';plist=base/'job.plist';label=f'local.screenshot-manager.controls-{os.getpid()}'
 config.write_text(json.dumps({'folder':str(folder),'state_dir':str(base/'state'),'helper':str(root/'native/screenshot-helper'),'launchagent_label':label,'launchagent_plist':str(plist),'foundation_models':False,'tags':False,'grace_seconds':1}))
 cmd=[sys.executable,str(root/'screenshots'),'--config',str(config)]
 def cli(*args):return subprocess.run(cmd+list(args),capture_output=True,text=True,check=True,timeout=15)
 def wait(fn,timeout=30):
  end=time.monotonic()+timeout
  while time.monotonic()<end:
   value=fn()
   if value:return value
   time.sleep(.15)
  raise TimeoutError('Isolated control did not finish')
 def row():
  with sqlite3.connect(base/'state/metadata.sqlite') as db:
   db.row_factory=sqlite3.Row;return dict(db.execute('SELECT * FROM files WHERE id=1').fetchone())
 cli('baseline');path=folder/'Screenshot 2026-10-29 at 12.01.02.png'
 subprocess.run([str(root/'native/screenshot-helper'),'render',str(path)],input=json.dumps({'text':'TextEdit\nAtlas research notes\nSynthetic isolated fixture'}),text=True,capture_output=True,check=True)
 cfg=load_config(config);s=Store(cfg);r=s.observe(path,event_app='TextEdit');s.update(r['id'],next_attempt=time.time()+3600,error='ocr-timeout');digest=sha256(path);s.close()
 # Persist a request before a watcher exists.
 cli('cancel','1')
 plist.write_bytes(plistlib.dumps({'Label':label,'ProgramArguments':cmd+['watch'],'RunAtLoad':True,'StandardOutPath':str(base/'out'),'StandardErrorPath':str(base/'err')}))
 service=Service(config,cfg);report={}
 try:
  subprocess.run(['/bin/launchctl','bootstrap',service.domain,str(plist)],check=True)
  wait(lambda:row()['state']=='cancelled');assert path.exists() and sha256(path)==digest;report['durable_cancel_preserved_original']=True
  wait(lambda:json.loads(cli('status').stdout)['app_history_ready'])
  pid=json.loads(cli('status').stdout)['service']['pid']
  def observer():
   r=subprocess.run(['/bin/ps','-axo','pid=,ppid=,command='],capture_output=True,text=True,check=True)
   for line in r.stdout.splitlines():
    bits=line.strip().split(None,2)
    if len(bits)==3 and bits[1]==str(pid) and bits[2]==str(root/'native/screenshot-helper')+' apps':return int(bits[0])
  old=wait(observer);os.kill(old,signal.SIGTERM)
  new=wait(lambda:(p if (p:=observer()) and p!=old else None),40)
  wait(lambda:json.loads(cli('status').stdout)['app_history_ready']);report['observer_restarted_after_exit']=True
  cli('retry','1');wait(lambda:row()['state']=='done',180)
  final=row();assert sha256(final['current_path'])==digest
  with sqlite3.connect(base/'state/metadata.sqlite') as db:
   assert db.execute("SELECT count(*) FROM journal WHERE direction='rename' AND status='applied'").fetchone()[0]==1
   assert db.execute("SELECT count(*) FROM controls WHERE status='applied'").fetchone()[0]==2
  report['retry_completed_once']=True;report['bytes_preserved']=True
 finally:
  subprocess.run(['/bin/launchctl','bootout',service.target],capture_output=True);service.wait_unloaded()
 report['job_unloaded']=not service.status()['loaded']
 (root/'reports/controls-launchd.json').write_text(json.dumps(report,indent=2));print(json.dumps(report))
