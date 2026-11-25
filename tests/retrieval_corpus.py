#!/usr/bin/env python3
"""Actual local OCR -> naming -> tags -> FTS; explicit app fixture, no GUI activation."""
import json,subprocess,sys
from pathlib import Path
ROOT=Path(__file__).resolve().parents[1];sys.path.insert(0,str(ROOT))
from screenshot_manager.engine import Store,DEFAULTS,sha256
from screenshot_manager.cli import search
base=Path(sys.argv[1]).absolute();base.mkdir(parents=True,exist_ok=False)
folder=base/'Screenshots';folder.mkdir();helper=ROOT/'native/screenshot-helper'
s=Store(DEFAULTS|{'folder':str(folder),'state_dir':str(base/'state'),'helper':str(helper),'foundation_models':False,'grace_seconds':0,'stable_seconds':0})
cases=[
 ('Terminal','Atlas API deployment\nPython Traceback\nModuleNotFoundError: requests','atlas-api-modulenotfounderror-requests','requests'),
 ('Terminal','Boreal ingestion worker\nPython Traceback\nModuleNotFoundError: pandas','boreal-ingestion-modulenotfounderror-pandas','pandas'),
 ('TextEdit','TextEdit\nProjet Boréal — documentation technique\nConfiguration du serveur','projet-boréal-documentation-technique','boreal docum'),
 ('Safari','Safari File Edit View History Bookmarks Window Help\nAtlas deployment guide','atlas-deployment-guide','atlas guide')]
report={'scope':'Synthetic OCR fixtures, known app injected; not live app attribution','captures':[],'queries':[]}
try:
 s.baseline()
 for i,(app,text,expected,query) in enumerate(cases):
  p=folder/f'Screenshot 2026-10-18 at 12.00.{i:02}.png'
  subprocess.run([str(helper),'render',str(p)],input=json.dumps({'text':text,'width':1800,'height':700,'font_size':30}),capture_output=True,text=True,check=True,timeout=10)
  digest=sha256(p);s.native.call('tags',p,{'add':['UserTag'],'remove':[]})
  row=s.observe(p,event_app=app);s.accept(row,s.analysis_job(dict(row)));row=s.row(row['id'])
  assert row['slug']==expected,(expected,row['slug'])
  s.rename(row);current=s.row(row['id']);target=Path(current['current_path'])
  tags=s.native.call('tags',target)['tags'];assert {'UserTag',app,current['category']}<=set(tags)
  assert sha256(target)==digest
  report['captures'].append({'filename':target.name,'slug':current['slug'],'category':current['category'],'method':current['analysis_method'],'sha256_unchanged':True,'tags':tags})
 for i,(_,_,_,query) in enumerate(cases):
  hits=search(s,query);assert len(hits)==1,(query,len(hits));assert hits[0]['filename']==report['captures'][i]['filename']
  report['queries'].append({'query':query,'hits':len(hits),'filename':hits[0]['filename'],'snippet':hits[0]['snippet']})
 report['passed']=True
finally:
 s.close();(base/'results.json').write_text(json.dumps(report,indent=2,ensure_ascii=False));print(json.dumps(report,indent=2,ensure_ascii=False))
