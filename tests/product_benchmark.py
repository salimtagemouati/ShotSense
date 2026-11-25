"""Bounded local-read benchmark with synthetic metadata and absent files."""
import json,sys,tempfile,time,statistics
from pathlib import Path
sys.path.insert(0,str(Path(__file__).resolve().parents[1]))
from screenshot_manager.engine import Store,DEFAULTS
from screenshot_manager import library
report=[]
with tempfile.TemporaryDirectory() as tmp:
 root=Path(tmp);(root/'shots').mkdir();cfg=DEFAULTS|{'folder':str(root/'shots'),'state_dir':str(root/'state'),'helper':'unused'};s=Store(cfg)
 for count in (1000,10000):
  existing=s.db.execute('SELECT count(*) FROM files').fetchone()[0]
  s.db.execute('BEGIN')
  for i in range(existing,count):
   name=f'2026-10-29_1200_TextEdit_project-atlas-{i}.png';path=str(root/'shots'/name)
   s.db.execute("INSERT INTO files(identity,original_path,current_path,filename,capture_time,observed_at,state,signature,stable_since,ocr,app,category) VALUES(?,?,?,?,?,0,'done','[0,0]',0,'Project Atlas research notes','TextEdit','Documents')",(str(i),path,path,name,'2026-10-29T12:00:00'))
  s.db.execute('COMMIT')
  for query in ('','atlas'):
   timings=[]
   for _ in range(5):
    start=time.perf_counter();page=library.listing(cfg,query=query);timings.append((time.perf_counter()-start)*1000)
   assert len(page['items'])==100 and page['total']==count
   report.append({'records':count,'query':query or '(recent)','median_ms':round(statistics.median(timings),2),'max_ms':round(max(timings),2),'file_scenario':'missing paths; metadata and availability-check benchmark, not image decoding'})
 s.close()
print(json.dumps(report,indent=2))
