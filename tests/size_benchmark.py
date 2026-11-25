"""Reproduce first measured/repeat OCR timings without changing the source PNG."""
import argparse
import hashlib
import json
from pathlib import Path
import struct
import subprocess
import time

p=argparse.ArgumentParser();p.add_argument('--image',required=True);p.add_argument('--helper',required=True);p.add_argument('--work',required=True);p.add_argument('--synthetic-warmup',action='store_true');args=p.parse_args()
base=Path(args.work).absolute();base.mkdir(parents=True,mode=0o700)
image=Path(args.image).absolute();helper=Path(args.helper).absolute();before=hashlib.sha256(image.read_bytes()).hexdigest()
prepare=base/'prepare';source=Path(__file__).with_name('SizeFixtures.swift')
subprocess.run(['swiftc',str(source),'-o',str(prepare)],check=True)
subprocess.run([str(prepare),str(image),str(base)],check=True)
results={'helper_sha256':hashlib.sha256(helper.read_bytes()).hexdigest(),'first_measured_is_not_guaranteed_cache_cold':True,'runs':[]}
if args.synthetic_warmup:
    synthetic=base/'synthetic.png'
    subprocess.run([str(helper),'render',str(synthetic)],input=json.dumps({'text':'Python Traceback\nModuleNotFoundError: example'}),text=True,capture_output=True,check=True,timeout=15)
    started=time.monotonic();subprocess.run([str(helper),'ocr',str(synthetic)],capture_output=True,check=True,timeout=180)
    results['synthetic_warmup_seconds']=time.monotonic()-started
for dimensions in ('2938x1912','3102x1914','3440x1440','1914x3102'):
    for suffix in ('','-1600','-square'):
        path=base/f'{dimensions}{suffix}.png';row={'name':path.name,'dimensions':struct.unpack('>II',path.read_bytes()[16:24]),'times':[]}
        for attempt in range(3):
            started=time.monotonic()
            try:
                process=subprocess.run([str(helper),'ocr',str(path)],capture_output=True,text=True,check=True,timeout=180)
                value=json.loads(process.stdout);item={'attempt':attempt+1,'wall_seconds':time.monotonic()-started,'vision_seconds':value['seconds'],'characters':len(value['text'])}
            except subprocess.TimeoutExpired:item={'attempt':attempt+1,'wall_seconds':time.monotonic()-started,'timeout':True}
            row['times'].append(item);print(json.dumps({'name':path.name,**item}),flush=True)
        results['runs'].append(row);(base/'results.json').write_text(json.dumps(results,indent=2)+'\n')
assert hashlib.sha256(image.read_bytes()).hexdigest()==before,'Source PNG changed'
