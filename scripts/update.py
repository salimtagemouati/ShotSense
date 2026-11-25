#!/usr/bin/env python3
"""User-run update transaction. Never baseline/backfill; preserve rename journal on rollback."""
import re,argparse,fcntl,hashlib,json,os,plistlib,shlex,shutil,signal,sqlite3,subprocess,sys,tempfile,time
from datetime import datetime
from pathlib import Path
LABEL='local.screenshot-manager'
def interrupted(*_):raise KeyboardInterrupt
def run(args,**kw):return subprocess.run(list(map(str,args)),check=True,capture_output=True,text=True,**kw)
def atomic(path,data):
 temp=path.with_name(path.name+'.update-tmp')
 with open(temp,'wb') as stream:stream.write(data);stream.flush();os.fsync(stream.fileno())
 os.replace(temp,path)
 fd=None
 try:
  fd=os.open(path.parent,os.O_RDONLY);os.fsync(fd)
 except OSError:pass
 finally:
  if fd is not None:os.close(fd)
def wait_unloaded(domain,label,timeout=20):
 deadline=time.monotonic()+timeout
 while True:
  result=subprocess.run(['/bin/launchctl','print',domain+'/'+label],capture_output=True,text=True,timeout=5)
  if result.returncode==113:return
  if result.returncode!=0:raise RuntimeError('Cannot verify LaunchAgent unload')
  if time.monotonic()>=deadline:raise RuntimeError('LaunchAgent did not unload; refusing replacement')
  time.sleep(.1)
def stop(domain,label):
 result=subprocess.run(['/bin/launchctl','print',domain+'/'+label],capture_output=True,text=True)
 if result.returncode==0:
  pid=re.search(r'\bpid = (\d+)',result.stdout)
  run(['/bin/launchctl','bootout',domain+'/'+label],timeout=20)
  wait_unloaded(domain,label)
  deadline=time.monotonic()+30
  while pid:
   try:os.kill(int(pid.group(1)),0)
   except ProcessLookupError:break
   if time.monotonic()>=deadline:raise RuntimeError('Previous process did not exit; refusing to replace files')
   time.sleep(.1)
 elif result.returncode!=113:raise RuntimeError('Cannot inspect job; refusing mutation')
def set_pause(database,value):
 with sqlite3.connect(database) as db:db.execute("INSERT INTO settings(key,value) VALUES('paused',?) ON CONFLICT(key) DO UPDATE SET value=excluded.value",(value,))
def restore(backup):
 info=json.loads((backup/'transaction.json').read_text());base=Path(info['base']);app=base/'app';plist=Path(info['plist']);domain=f'gui/{os.getuid()}'
 stop(domain,LABEL)
 candidate=base/('.restore-'+str(time.time_ns()));shutil.copytree(backup/'app',candidate)
 displaced=base/('.failed-'+str(time.time_ns()))
 if app.exists():os.replace(app,displaced)
 os.replace(candidate,app)
 atomic(base/'config.json',(backup/'config.json').read_bytes());atomic(plist,(backup/'agent.plist').read_bytes())
 if info.get('fixture'):
  fixture=Path(info['fixture'])
  if info.get('had_fixture'):atomic(fixture,(backup/'previous-warmup.png').read_bytes());fixture.chmod(0o400)
  else:fixture.unlink(missing_ok=True)
 # Never replace the live journal: new renames after installation must remain undoable.
 set_pause(Path(info['database']),info['paused'])
 if info['loaded']:run(['/bin/launchctl','bootstrap',domain,plist],timeout=20)
 if displaced.exists():shutil.rmtree(displaced)
 for temporary in backup.glob('real-warmup-*'):
  if temporary.is_dir() and not temporary.is_symlink():shutil.rmtree(temporary)
 (base/'update-in-progress.json').unlink(missing_ok=True)
 print('Restored previous app, helper, config and LaunchAgent. Current screenshot journal preserved.')
def warm(helper,paths,output,long_side=0,profile='pinned',languages=('en-US','fr-FR')):
 rows=[]
 with tempfile.TemporaryDirectory(prefix='real-warmup-',dir=output.parent) as temp:
  for i,path in enumerate(paths):
   if path.is_symlink() or not path.is_file():raise ValueError('Warm-up source must be a regular file')
   before=hashlib.sha256(path.read_bytes()).hexdigest();copy=Path(temp)/f'{i}.png';shutil.copyfile(path,copy);copy.chmod(0o400);start=time.monotonic()
   print('Starting real warm-up',i+1,'of',len(paths),flush=True)
   try:result=run([helper,'ocr',copy,str(long_side),profile,','.join(languages)],timeout=180)
   except Exception as exc:
    print('Warm-up image',i+1,'failed:',type(exc).__name__,file=sys.stderr,flush=True);raise
   value=json.loads(result.stdout)
   if not value.get('text','').strip():raise RuntimeError('Real warm-up produced no text')
   if hashlib.sha256(path.read_bytes()).hexdigest()!=before:raise RuntimeError('Warm-up source changed during measurement')
   rows.append({'sha256':before,'seconds':time.monotonic()-start,'characters':len(value['text']),'input_dimensions':[value.get('width'),value.get('height')],'ocr_dimensions':[value.get('ocr_width'),value.get('ocr_height')]});output.write_text(json.dumps(rows,indent=2));print('Warm-up',i+1,'completed:',round(rows[-1]['seconds'],3),'seconds',rows[-1]['input_dimensions'],'->',rows[-1]['ocr_dimensions'],flush=True)
 return rows

def main():
 p=argparse.ArgumentParser();p.add_argument('--rollback',type=Path);a=p.parse_args();os.umask(0o077)
 base=Path.home()/'Library/Application Support/ScreenshotManager'
 if not base.is_dir():raise SystemExit('This command updates an existing installation only.')
 with open(base/'update.lock','a') as lock:
  fcntl.flock(lock,fcntl.LOCK_EX|fcntl.LOCK_NB)
  if a.rollback:
   selected=max((base/'backups').glob('update-*'),key=lambda path:path.stat().st_mtime_ns) if str(a.rollback)=='latest' else a.rollback.resolve()
   restore(selected);return
  marker=base/'update-in-progress.json'
  if marker.exists():restore(Path(json.loads(marker.read_text())['backup']));raise SystemExit('Recovered interrupted update. Review, then rerun to update.')
  root=Path(__file__).resolve().parents[1];app=base/'app';config=base/'config.json';plist=Path.home()/f'Library/LaunchAgents/{LABEL}.plist';domain=f'gui/{os.getuid()}'
  cfg=json.loads(config.read_text());job=plistlib.loads(plist.read_bytes());args=job.get('ProgramArguments',[])
  if job.get('Label')!=LABEL or '--config' not in args or Path(args[args.index('--config')+1])!=config:raise RuntimeError('LaunchAgent ownership check failed')
  database=Path(cfg['state_dir'])/'metadata.sqlite'
  with sqlite3.connect(database.as_uri()+'?mode=ro',uri=True) as db:
   if db.execute("SELECT count(*) FROM journal WHERE status='intent'").fetchone()[0]:raise RuntimeError('Unfinished rename intents: resolve before updating')
   row=db.execute("SELECT value FROM settings WHERE key='paused'").fetchone();paused=row[0] if row else '0'
  fixture=base/'fixtures/screenshot-warmup.png'
  if fixture.is_symlink() or fixture.parent.is_symlink():raise RuntimeError('Refusing a symlink warm-up destination')
  source=Path.home()/'Documents/screenshot-warmup.png'
  if source.is_symlink():raise RuntimeError('Refusing a symlink warm-up source')
  if not source.is_file():source=fixture
  if source.is_symlink() or not source.is_file():raise RuntimeError('Provide a non-private PNG at ~/Documents/screenshot-warmup.png or the support fixture path')
  fixture_bytes=source.read_bytes()
  if not fixture_bytes.startswith(b'\x89PNG\r\n\x1a\n'):raise RuntimeError('Warm-up fixture is not a PNG')
  status=subprocess.run(['/bin/launchctl','print',domain+'/'+LABEL],capture_output=True,text=True)
  if status.returncode not in (0,113):raise RuntimeError('Cannot inspect service')
  backup=base/'backups'/('update-'+datetime.now().strftime('%Y%m%d-%H%M%S')+'-'+str(os.getpid()));backup.mkdir(parents=True,mode=0o700)
  shutil.copytree(app,backup/'app');shutil.copy2(config,backup/'config.json');shutil.copy2(plist,backup/'agent.plist');shutil.copy2(__file__,backup/'update.py')
  if fixture.exists():shutil.copy2(fixture,backup/'previous-warmup.png')
  info={'fixture':str(fixture),'had_fixture':fixture.exists(),'base':str(base),'plist':str(plist),'database':str(database),'paused':paused,'loaded':status.returncode==0};(backup/'transaction.json').write_text(json.dumps(info,indent=2))
  rollback=[sys.executable,str(backup/'update.py'),'--rollback',str(backup)];(backup/'rollback.command').write_text('#!/bin/zsh\nexec '+shlex.join(rollback)+'\n');(backup/'rollback.command').chmod(0o700)
  candidate=base/('.candidate-'+str(os.getpid()));shutil.copytree(root,candidate,ignore=shutil.ignore_patterns('__pycache__','reports','build'))
  # Build before stopping the old service; a compiler failure leaves it untouched.
  try:
   run(['swiftc','-O','-parse-as-library',candidate/'native/Helper.swift','-o',candidate/'native/screenshot-helper'],timeout=180);run(['codesign','--force','--sign','-',candidate/'native/screenshot-helper'],timeout=30)
  except BaseException:
   shutil.rmtree(candidate);raise
  print('Backup:',backup,'\nRollback:',shlex.join(rollback),flush=True)
  atomic(marker,json.dumps({'backup':str(backup)}).encode());signal.signal(signal.SIGTERM,interrupted)
  try:
   stop(domain,LABEL)
   with sqlite3.connect(database) as db,sqlite3.connect(backup/'metadata.sqlite') as destination:db.backup(destination)
   set_pause(database,'1')
   previous=base/('.previous-'+str(os.getpid()));os.replace(app,previous);os.replace(candidate,app)
   cfg.setdefault('ocr_profile','pinned');cfg.setdefault('ocr_long_side',0);cfg['warmup_fixture']=str(fixture);cfg['helper']=str(app/'native/screenshot-helper');atomic(config,(json.dumps(cfg,indent=2)+'\n').encode())
   fixture.parent.mkdir(mode=0o700,exist_ok=True);atomic(fixture,fixture_bytes);fixture.chmod(0o400)
   warm(app/'native/screenshot-helper',[fixture],backup/'warmup-results.json',cfg['ocr_long_side'],cfg['ocr_profile'],cfg.get('ocr_languages',['en-US','fr-FR']))
   run(['/bin/launchctl','bootstrap',domain,plist],timeout=20)
   deadline=time.monotonic()+15
   while True:
    result=run([sys.executable,app/'screenshots','--config',config,'status'],timeout=10);health=json.loads(result.stdout)
    if health['service']['running']:break
    if time.monotonic()>deadline:raise RuntimeError('Updated service failed health check')
    time.sleep(.25)
   set_pause(database,paused)
   atomic(Path(cfg['state_dir'])/'control',str(time.time()).encode())
   marker.unlink();shutil.rmtree(previous)
   health['paused']=paused=='1'
   print('Updated with configured OCR. Previous pause setting preserved.\n'+json.dumps(health,indent=2))
  except BaseException as exc:
   print('Update failed:',type(exc).__name__,'— restoring previous version.',file=sys.stderr)
   try:
    restore(backup)
    if candidate.exists():shutil.rmtree(candidate)
    if 'previous' in locals() and previous.exists():shutil.rmtree(previous)
   except BaseException as recovery:raise RuntimeError('Automatic rollback failed. Run '+shlex.join(rollback)) from recovery
   raise
if __name__=='__main__':main()
