"""Create an isolated synthetic library and time the UI's read-only subprocess workloads."""
import argparse
import concurrent.futures
import json
import os
from pathlib import Path
import resource
import shutil
import statistics
import subprocess
import sys
import time

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT))
from screenshot_manager.engine import DEFAULTS, Store, identity, signature
from screenshot_manager import library


def fixture(base):
    # Match the resolved bundle path used by the signed QA app, including /var on macOS.
    base = base.resolve()
    base.mkdir(parents=True, exist_ok=False)
    folder = base / 'Screenshots'
    folder.mkdir()
    helper = ROOT / 'native/screenshot-helper'
    config = DEFAULTS | dict(folder=str(folder), state_dir=str(base / 'state'), helper=str(helper),
                             launchagent_label='local.screenshot-manager.performance',
                             launchagent_plist=str(base / 'uninstalled.plist'), foundation_models=False)
    (base / 'config.json').write_text(json.dumps(config))
    store = Store(config)
    store.baseline()
    template = base / 'small.png'
    subprocess.run([helper, 'render', template], input=json.dumps(dict(text='Atlas sample',width=320,height=200)), text=True, capture_output=True, check=True)
    store.db.execute('BEGIN')
    for i in range(2000):
        name = f'Atlas-{i:04d}.png'
        path = folder / name
        if i >= 1996:
            subprocess.run([helper, 'render', path], input=json.dumps(dict(text=f'Atlas large sample {i}',width=3840,height=2160)), text=True,capture_output=True, check=True)
        else:
            shutil.copyfile(template,path)
        st=path.stat()
        store.db.execute("""INSERT INTO files(identity,original_path,current_path,filename,capture_time,observed_at,state,signature,stable_since,ocr,app,category)
                          VALUES(?,?,?,?,?,0,'done',?,0,'Atlas sample notes','Fixture','Documents')""",
                         (identity(st),str(path),str(path),name,'2026-01-01T12:00:00',signature(st)))
    store.db.execute('COMMIT')
    store.close()


def timings(config, backend, executable, bundled, combined):
    prefix = [executable] if bundled else [executable,'-m','screenshot_manager.cli']
    env=os.environ | {'PYTHONPATH':str(backend),'PYTHONDONTWRITEBYTECODE':'1'}
    def call(args):
        return json.loads(subprocess.check_output([*prefix,'--config',config,*args], cwd=backend, env=env))
    def cpu():
        usage=resource.getrusage(resource.RUSAGE_CHILDREN)
        return usage.ru_utime+usage.ru_stime
    def measure(fn):
        samples=[]; cpus=[]
        for _ in range(13):
            start=time.perf_counter(); before=cpu()
            fn()
            samples.append(round(1000*(time.perf_counter()-start),2))
            cpus.append(round(1000*(cpu()-before),2))
        return {'first_ms':samples[0], 'warm_wall_ms':samples[1:], 'warm_child_cpu_ms':cpus[1:],
                'warm_median_ms':round(statistics.median(samples[1:]),2),'median_child_cpu_ms':round(statistics.median(cpus[1:]),2)}
    result={}
    if not bundled:
        result['python_pass']=measure(lambda:subprocess.run([executable,'-c','pass'],check=True))
    result['list']=measure(lambda:call(['library']))
    result['search']=measure(lambda:call(['library','--query','Atlas']))
    result['inspect']=measure(lambda:call(['inspect','1']))
    result['status']=measure(lambda:call(['status']))
    with concurrent.futures.ThreadPoolExecutor(2) as pool:
        def refresh():
            if combined:
                data=call(['library','--include-status'])
                assert data['page']['total']>=2000 and 'service' in data['health']
            else:
                futures=[pool.submit(call,[cmd]) for cmd in ['library','status']]
                assert futures[0].result()['total']>=2000 and 'service' in futures[1].result()
        result['refresh']=measure(refresh)
    cfg=json.loads(config.read_text())
    result['in_process_listing']=measure(lambda:library.listing(cfg))
    return result


if __name__=='__main__':
    p=argparse.ArgumentParser()
    p.add_argument('directory',type=Path)
    p.add_argument('--create',action='store_true')
    p.add_argument('--backend',type=Path,default=ROOT)
    p.add_argument('--executable',default=sys.executable)
    p.add_argument('--bundled',action='store_true')
    p.add_argument('--combined',action='store_true')
    args=p.parse_args()
    base=args.directory.resolve()
    if args.create: fixture(base)
    print(json.dumps(timings(base/'config.json',args.backend.resolve(),args.executable,args.bundled,args.combined),indent=2))
