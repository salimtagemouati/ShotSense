#!/usr/bin/env python3
"""Generate an explicitly synthetic library. Never reads the production folder."""
import json
from pathlib import Path
import subprocess
import sys
import time
root=Path(__file__).resolve().parents[1];sys.path.insert(0,str(root))
from screenshot_manager.engine import DEFAULTS,Store,sha256
capture_demo='--capture-demo' in sys.argv
base=root/'build'/('capture-demo' if capture_demo else 'demo');folder=base/'Screenshots';folder.mkdir(parents=True,exist_ok=True)
if (base/'state/metadata.sqlite').exists():raise SystemExit('Demo already exists; refusing to overwrite it')
config=DEFAULTS|{'folder':str(folder),'state_dir':str(base/'state'),'helper':str(root/'native/screenshot-helper'),'tags':capture_demo,'foundation_models':False,'launchagent_label':('local.screenshot-manager.capture-demo' if capture_demo else 'local.screenshot-manager.product-demo'),'launchagent_plist':str(base/'demo.plist')}
(base/'config.json').write_text(json.dumps(config,indent=2))
examples=[
 ('TextEdit','research-notes','Documents','Research Notes\n\nScreenshot retrieval study\n\nFind by subject, not by timestamp.\nKeep the original pixels intact.\nNames should describe what matters.\n\nSynthetic fixture - no personal data'),
 ('Terminal','build-validation','Development','Build Validation\n\n$ python3 -m unittest discover\n\nRan 151 tests\nOK\n\nAll files are isolated fixtures.\nSynthetic fixture - no personal data'),
 ('Preview','design-review','Documents','Design Review\n\nCapture. Understand. Organize. Act.\n\nNative controls and keyboard navigation.\nA quiet library with a generous preview.\n\nSynthetic fixture - no personal data'),
 ('TextEdit','notes-de-reunion','Work','Notes de réunion\n\nProjet Atlas - planning de la semaine\n\nUne recherche simple et locale.\nConserver les captures originales.\n\nSynthetic fixture - no personal data'),
 ('Safari','project-atlas','Work','Project Atlas\n\nDocumentation and release notes\n\nLocal text recognition\nDurable processing queue\nClear, recoverable errors\n\nSynthetic fixture - no personal data'),
 ('TextEdit','pending-capture','Other','Pending Capture\n\nThis synthetic fixture demonstrates a retry.\nThe original file remains in place.\n\nSynthetic fixture - no personal data'),
]
s=Store(config);s.baseline()
for i,(app,slug,category,text) in enumerate(examples):
 if capture_demo and i==5: continue
 p=folder/f'2026-10-29_{14-i:02}30_{app}_{slug}.png'
 subprocess.run([config['helper'],'render',str(p)],input=json.dumps({'text':text,'width':1440 if i%2 else 1200,'height':900,'font_size':32}),text=True,capture_output=True,check=True,timeout=15)
 r=s.observe(p,state='done',event_app=app);s.update(r['id'],capture_time=f'2026-10-29T{14-i:02}:30:00',app=app,slug=slug,category=category,ocr=text,hash=sha256(p),analysis_method='fixture')
 if i==5:s.update(r['id'],state='pending',error='ocr-timeout',attempts=1,next_attempt=time.time()+3600)
s.close();print(base/'config.json')
