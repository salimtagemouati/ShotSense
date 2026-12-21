#!/usr/bin/env python3
"""Representative synthetic corpus: actual OCR, naming, model routing and redaction."""
import json
import pathlib
import subprocess
import sys
import time
ROOT=pathlib.Path(__file__).resolve().parents[1];sys.path.insert(0,str(ROOT))
from screenshot_manager.native import Native
from screenshot_manager.engine import DEFAULTS
from screenshot_manager.naming import filename
base=pathlib.Path(sys.argv[1]).absolute();base.mkdir(parents=True,exist_ok=False)
helper=ROOT/'native/screenshot-helper';native=Native(DEFAULTS|{'helper':str(helper)})
# Original pixels reach the model only with the explicit opt-in.
pixels=Native(DEFAULTS|{'helper':str(helper),'foundation_model_pixels':True})
cases=[
 ('python','Visual Studio Code\nPython Traceback\nModuleNotFoundError: requests','rules','Development'),
 ('brave','Brave Privacy Settings\nBlock fingerprinting','rules','Personal'),
 ('rag','ChatGPT\nRAG Architecture\nRetrieval Augmented Generation','rules','AI'),
 ('career','LinkedIn\nAI Engineer Job Application\nApply today','rules','Career'),
 ('finder','Finder\nScreenshot Preview','rules','macOS'),
 ('private','Visual Studio Code\nPython Traceback\nPassword: SuperSecret123\nuser@example.com\n123456789\nhttps://example.com/?account=123','rules','Development'),
 ('ambiguous','Project Milestones\nSchedule Delivery Retrospective','foundation-text','Work'),
 ('diagram','','foundation-image','Other'),
 ('blank',' ','rules','Other')]
results=[]
for key,text,method,category in cases:
 path=base/f'{key}.png'
 subprocess.run([str(helper),'render',str(path)],input=json.dumps({'text':text}),text=True,capture_output=True,check=True,timeout=15)
 start=time.monotonic();result=(pixels if method=='foundation-image' else native).analyze(path);seconds=time.monotonic()-start
 assert result['method'] in ({'foundation-text','ocr-fallback'} if method=='foundation-text' else {method}),(key,result)
 if method=='rules':assert result['category']==category,(key,result)
 if key=='private':
  for value in ('SuperSecret123','user@example.com','123456789','account=123'):assert value not in result['ocr'] and value not in result['slug']
 results.append({'case':key,'seconds':round(seconds,3),'method':result['method'],'category':result['category'],'app':result['app'],'slug':result['slug'],'proposed_name':filename('2026-10-12T15:30:22',result['app'],result['slug']),'redacted_ocr':result['ocr']})
 print(json.dumps(results[-1]),flush=True)
(base/'results.json').write_text(json.dumps(results,indent=2))
