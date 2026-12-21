"""Exercise the signed workspace capture routes using only a disposable library."""
from pathlib import Path
import argparse
import json
import os
import plistlib
import shutil
import sqlite3
import subprocess
import sys
import tempfile
import time

root = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(root/'scripts'))
from build_app import SIGNING_IDENTITY

parser = argparse.ArgumentParser()
parser.add_argument('--helper',type=Path,default=root/'native/screenshot-helper')
parser.add_argument('--fullscreen',action='store_true')
args = parser.parse_args()
with tempfile.TemporaryDirectory(prefix='shotsense-workspace-qa-') as temp:
    app = Path(temp).resolve()/'ShotSense Capture QA.app'
    binary = app/'Contents/MacOS/Harness'
    binary.parent.mkdir(parents=True)
    info = dict(CFBundleIdentifier='local.shotsense.capture.qa', CFBundleExecutable=binary.name,
                CFBundleName='ShotSense Capture QA', ShotSensePython=sys.executable, CFBundlePackageType='APPL', LSUIElement=True)
    (app/'Contents/Info.plist').write_bytes(plistlib.dumps(info))
    backend = app/'Contents/Resources/backend/screenshot_manager'
    shutil.copytree(root/'screenshot_manager',backend,ignore=shutil.ignore_patterns('__pycache__'))
    base = app.parent/'capture-demo'
    folder = base/'Screenshots'
    folder.mkdir(parents=True)
    config = base/'config.json'
    config.write_text(json.dumps(dict(folder=str(folder),state_dir=str(base/'state'),helper=str(args.helper.resolve(strict=True)),
                                     foundation_models=False,tags=False,grace_seconds=0,stable_seconds=0,
                                     launchagent_label='local.screenshot-manager.fixture-workspace',launchagent_plist=str(base/'qa.plist'))))
    subprocess.run([sys.executable,root/'screenshots','--config',config,'baseline'],check=True)
    sources = sorted(p for p in (root/'native/App').glob('*.swift') if p.name!='ShotSenseApp.swift')
    subprocess.run(['xcrun','swiftc','-swift-version','5','-O','-parse-as-library',*sources,
                    root/'tests/WorkspaceCaptureHarness.swift','-o',binary],check=True)
    subprocess.run(['codesign','--force','--sign',SIGNING_IDENTITY,app],check=True)
    if args.fullscreen:
        from workspace_fullscreen import verify
        verify(root,base,app,binary)
    else:
        result = subprocess.run([binary,'--fixture'],timeout=210)
        if result.returncode:
            with sqlite3.connect(base/'state/metadata.sqlite') as db:
                print('Fixture processing state:', db.execute('SELECT state,error,attempts FROM files').fetchall())
            result.check_returncode()
        with sqlite3.connect(base/'state/metadata.sqlite') as db:
            assert db.execute('SELECT count(*) FROM files').fetchone() == (1,)
            assert db.execute("SELECT count(*) FROM journal WHERE direction='rename' AND status='applied'").fetchone() == (1,)
            assert len(list(folder.glob('*.png'))) == 1
            print("PASS exactly one organized row and one applied rename across all four workspace commands")
