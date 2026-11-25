#!/usr/bin/env python3
"""Simulate a mount-device change across a real isolated launchd restart."""
import hashlib,json,os,plistlib,shutil,sqlite3,subprocess,sys,tempfile,time
from pathlib import Path
root=Path(__file__).resolve().parents[1];sys.path.insert(0,str(root));from test_core import set_marker
workspace=root.parents[1]
with tempfile.TemporaryDirectory(prefix='shotsense-reboot-',dir=workspace/'work') as temporary:
 base=Path(temporary);folder=base/'screens';folder.mkdir();state=base/'state';helper=root/'native/screenshot-helper'
 label='local.screenshot-manager.reboot-fixture-'+str(os.getpid());domain=f'gui/{os.getuid()}';target=f'{domain}/{label}';plist=base/'job.plist';config=base/'config.json'
 config.write_text(json.dumps({'folder':str(folder),'state_dir':str(state),'helper':str(helper),'launchagent_label':label,'launchagent_plist':str(plist),'foundation_models':False,'tags':False,'grace_seconds':1,'stable_seconds':0.25}))
 cmd=[sys.executable,str(root/'screenshots'),'--config',str(config)];plist.write_bytes(plistlib.dumps({'Label':label,'ProgramArguments':cmd+['watch'],'RunAtLoad':True,'StandardOutPath':str(base/'out'),'StandardErrorPath':str(base/'err')}))
 def cli(*args):return subprocess.run(cmd+list(args),capture_output=True,text=True,check=True,timeout=20)
 def data(sql,args=()):
  with sqlite3.connect(state/'metadata.sqlite') as db:
   db.row_factory=sqlite3.Row;return [dict(r) for r in db.execute(sql,args)]
 def wait(f,seconds=150):
  deadline=time.monotonic()+seconds
  while time.monotonic()<deadline:
   result=f()
   if result:return result
   time.sleep(.1)
  raise TimeoutError('isolated job did not complete')
 def done(original):
  rows=data('select * from files where original_path=? and state=?',(str(original),'done'));return rows[0] if rows else None
 def start():subprocess.run(['/bin/launchctl','bootstrap',domain,str(plist)],check=True,capture_output=True);wait(lambda:json.loads(cli('status').stdout)['service']['pid'],15)
 def stop():
  from screenshot_manager.lifecycle import Service
  if subprocess.run(['/bin/launchctl','print',target],capture_output=True).returncode==0:
   subprocess.run(['/bin/launchctl','bootout',target],check=True,capture_output=True)
   Service(config,json.loads(config.read_text())).wait_unloaded()
 report={}
 try:
  sample=base/'sample.png';subprocess.run([str(helper),'render',str(sample)],input=json.dumps({'text':'TextEdit\nAtlas deployment guide\nPython Traceback\nModuleNotFoundError: requests'}),text=True,capture_output=True,check=True,timeout=15)
  cli('baseline');start();original=folder/'Screenshot 2026-10-27 at 12.00.01.png';shutil.copyfile(sample,original);set_marker(original);first=wait(lambda:done(original));current=Path(first['current_path']);digest=hashlib.sha256(current.read_bytes()).hexdigest();stop()
  real_identity=first['identity'];old_identity='999999:'+real_identity.split(':',1)[1]
  with sqlite3.connect(state/'metadata.sqlite') as db:
   db.execute('update files set identity=? where id=?',(old_identity,first['id']));db.execute('update journal set identity=? where file_id=?',(old_identity,first['id']))
  start();wait(lambda:data('select identity from files where id=?',(first['id'],))[0]['identity']==real_identity,20);time.sleep(2)
  assert current.exists() and hashlib.sha256(current.read_bytes()).hexdigest()==digest
  assert len(data('select id from files where id=?',(first['id'],)))==1
  assert len(data("select id from journal where file_id=? and direction='rename' and status='applied'",(first['id'],)))==1
  report['device_change_reconciled']=True;report['processed_once_after_restart']=True;report['bytes_unchanged']=True
  originals=[]
  for n in range(2,5):
   path=folder/f'Screenshot 2026-10-27 at 12.00.{n:02}.png';shutil.copyfile(sample,path);set_marker(path);originals.append(path)
  for path in originals:wait(lambda p=path:done(p))
  rows=data("select file_id,count(*) n from journal where direction='rename' and status='applied' group by file_id");assert len(rows)==4 and all(r['n']==1 for r in rows)
  report['rapid_captures']=3;report['each_renamed_once']=True;report['pending']=json.loads(cli('status').stdout)['pending_count'];assert report['pending']==0
  (root/'reports/reboot-launchd.json').write_text(json.dumps(report,indent=2)+'\n');print(json.dumps(report))
 finally:stop()
