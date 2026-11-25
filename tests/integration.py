#!/usr/bin/env python3
"""Real native watcher tests and appearance-to-rename timings, isolated under work/."""
import argparse
import hashlib
import json
import os
import pathlib
import select
import shutil
import sqlite3
import subprocess
import sys
import time

ROOT=pathlib.Path(__file__).resolve().parents[1]
p=argparse.ArgumentParser();p.add_argument('--work',required=True);p.add_argument('--helper');p.add_argument('--cold',action='store_true');p.add_argument('--ocr-timeout',type=float,default=150);args=p.parse_args()
base=pathlib.Path(args.work).absolute();base.mkdir(parents=True,exist_ok=False);folder=base/'Screenshots';folder.mkdir();state=base/'state'
helper=pathlib.Path(args.helper).absolute() if args.helper else ROOT/'native/screenshot-helper'
config=base/'config.json';config.write_text(json.dumps({'folder':str(folder),'state_dir':str(state),'helper':str(helper),'grace_seconds':5,'ocr_timeout':args.ocr_timeout,'model_timeout':30,'retry_seconds':[15,30,60],'foundation_models':False,'tags':True}))
cli=[sys.executable,str(ROOT/'screenshots'),'--config',str(config)];report={'cold':args.cold,'ocr_timeout':args.ocr_timeout,'runs':[],'checks':{}};proc=None

def run(*cmd):return subprocess.run(cli+list(cmd),text=True,capture_output=True,check=True,timeout=30)
def rows():
 with sqlite3.connect(state/'metadata.sqlite') as db:
  db.row_factory=sqlite3.Row;return [dict(r) for r in db.execute('SELECT * FROM files ORDER BY id')]
def wait(predicate,timeout=180):
 start=time.monotonic()
 while time.monotonic()-start<timeout:
  value=predicate()
  if value:return value
  if proc is not None and proc.poll() is not None:raise RuntimeError('Watcher exited: '+proc.stderr.read())
  time.sleep(0.05)
 raise TimeoutError('Fixture condition not reached')
def start():
 global proc
 proc=subprocess.Popen(cli+['watch'],text=True,stdout=subprocess.PIPE,stderr=subprocess.PIPE)
 ready,_,_=select.select([proc.stdout],[],[],15)
 if not ready or proc.stdout.readline().strip()!='READY':raise RuntimeError('Watcher readiness failed')
def stop():
 global proc
 if proc:
  proc.terminate()
  try:proc.wait(timeout=35)
  except subprocess.TimeoutExpired:proc.kill();proc.wait()
  if proc.returncode not in (0,-15):raise RuntimeError(proc.stderr.read())
  proc=None

def digest(path):return hashlib.sha256(path.read_bytes()).hexdigest()
try:
 # A baseline image exists before startup and must never be treated as new.
 sample=base/'source.png'
 # Render using the shipped helper, not the cold-under-test binary, to preserve cold OCR.
 subprocess.run([str(ROOT/'native/screenshot-helper'),'render',str(sample)],input=json.dumps({'text':'Visual Studio Code\nPython Traceback\nModuleNotFoundError: requests'}),text=True,capture_output=True,check=True,timeout=15)
 historical=folder/'Screenshot 2020-01-01 at 10.20.30.png';shutil.copyfile(sample,historical)
 run('baseline');start()
 count=1 if args.cold else 3
 for n in range(count):
  old=folder/f'Screenshot 2026-10-12 at 15.30.{22+n:02}.png';started=time.monotonic();shutil.copyfile(sample,old);expected=digest(old)
  row=wait(lambda:next((r for r in rows() if r['original_path']==str(old) and r['state']=='done'),None))
  elapsed=time.monotonic()-started;new=pathlib.Path(row['current_path']);assert digest(new)==expected;assert not old.exists()
  report['runs'].append({'seconds_appearance_to_rename':round(elapsed,3),'database_seconds':round(row['end_to_end_seconds'],3),'name':new.name,'app':row['app'],'event_app':row['event_app'],'attempts':row['attempts'],'method':row['analysis_method']})
 assert historical.exists();report['checks']['baseline_preserved']=True
 # Tag work may finish shortly after rename. Wait for journaling success.
 wait(lambda: sqlite3.connect(state/'metadata.sqlite').execute('SELECT count(*) FROM journal WHERE tags_done=0 AND status="applied"').fetchone()[0]==0,30)
 target=pathlib.Path(rows()[-1]['current_path']);tags=json.loads(subprocess.run([str(helper),'tags',str(target)],capture_output=True,text=True,check=True,timeout=10).stdout)['tags'];assert 'Development' in tags
 report['checks']['native_finder_tags']=tags
 if not args.cold:
  run('pause');old=folder/'Screenshot 2026-10-12 at 16.01.02.png';shutil.copyfile(sample,old);time.sleep(5.5);assert old.exists();run('resume');wait(lambda:next((r for r in rows() if r['original_path']==str(old) and r['state']=='done'),None));report['checks']['pause_resume']=True
  # Stop, capture while offline, restart, then verify catch-up.
  stop();offline=folder/'Screenshot 2026-10-12 at 17.02.03.png';shutil.copyfile(sample,offline);start();wait(lambda:next((r for r in rows() if r['original_path']==str(offline) and r['state']=='done'),None));report['checks']['restart_catchup']=True
  # Existing open descriptor must still read exactly the same bytes after rename.
  opened=folder/'Screenshot 2026-10-12 at 18.03.04.png';shutil.copyfile(sample,opened)
  with open(opened,'rb') as stream:
   wait(lambda:next((r for r in rows() if r['original_path']==str(opened) and r['state']=='done'),None));assert hashlib.sha256(stream.read()).hexdigest()==digest(sample)
  report['checks']['open_descriptor_preserved']=True
  # The worker must not rename a partially written file.
  partial=folder/'Screenshot 2026-10-12 at 19.04.05.png';data=sample.read_bytes();partial.write_bytes(data[:100]);time.sleep(6);assert partial.exists();partial.write_bytes(data)
  wait(lambda:next((r for r in rows() if r['original_path']==str(partial) and r['state']=='done'),None));report['checks']['partial_write_retry']=True
  # Measure idle process, with no pending files: CPU usage via ps snapshot.
  def cpu():
   value=subprocess.run(['/bin/ps','-p',str(proc.pid),'-o','time=,rss='],capture_output=True,text=True,check=True).stdout.split();return value
  before=cpu();time.sleep(5);after=cpu();report['idle']={'before_cpu_time':before[0],'after_cpu_time':after[0],'rss_kib':int(after[1]),'interval_seconds':5}
 stop()
 # CLI search and real undo, fixture only.
 found=run('search','python traceback');assert '2026-10-12_' in found.stdout;report['checks']['cli_search']=True
 last=rows()[-1];renamed=pathlib.Path(last['current_path']);original=pathlib.Path(last['original_path']);expected=digest(renamed);run('undo');assert original.exists() and digest(original)==expected;report['checks']['undo_integrity']=True
 report['checks']['single_rename_per_file']=True
 with sqlite3.connect(state/'metadata.sqlite') as db:
  assert not db.execute("SELECT file_id FROM journal WHERE direction='rename' AND status='applied' GROUP BY file_id HAVING count(*)>1").fetchall()
except Exception:
 report['failure']=__import__('traceback').format_exc();raise
finally:
 try:stop()
 finally:
  (base/'results.json').write_text(json.dumps(report,indent=2));print(json.dumps(report,indent=2),flush=True)
