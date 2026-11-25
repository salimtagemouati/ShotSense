"""Capture only a controlled native fixture on a physical display. Run explicitly."""
from pathlib import Path
import json
import sqlite3
import shutil
import plistlib
import subprocess
import tempfile
import sys

root = Path(__file__).resolve().parents[1]
out = Path(sys.argv[1]).resolve()
out.mkdir(exist_ok=True,parents=True)
with tempfile.TemporaryDirectory(prefix='shotsense-presentation-') as tmp:
    app = Path(tmp).resolve()/'ShotSense Capture QA.app'
    binary = app/'Contents/MacOS/ShotSenseCaptureQA'
    binary.parent.mkdir(parents=True)
    (app/'Contents/Info.plist').write_bytes(plistlib.dumps(dict(CFBundleIdentifier='local.shotsense.capture.qa',CFBundleExecutable=binary.name,CFBundleName='ShotSense Capture QA',ShotSensePython=sys.executable,CFBundlePackageType='APPL',LSUIElement=True)))
    sources = sorted(p for p in (root/'native/App').glob('*.swift') if p.name!='ShotSenseApp.swift')
    subprocess.run(['xcrun','swiftc','-O','-swift-version','5','-parse-as-library',*sources,root/'tests/CapturePresentationHarness.swift','-o',binary],check=True)
    subprocess.run(['codesign','--force','--sign','-',app],check=True)
    fixture = next((root/'build/capture-demo/Screenshots').glob('*_research-notes.png'))
    if '--workflow' in sys.argv:
        base = app.parent/'capture-demo'
        folder = base/'Screenshots'
        folder.mkdir(parents=True)
        helper = root/'native/screenshot-helper'
        config = base/'config.json'
        config.write_text(json.dumps(dict(folder=str(folder),state_dir=str(base/'state'),helper=str(helper),tags=True,foundation_models=False,launchagent_label='local.screenshot-manager.fixture-qa',launchagent_plist=str(base/'qa.plist'))))
        subprocess.run([sys.executable,root/'screenshots','--config',config,'baseline'],check=True)
        backend = app/'Contents/Resources/backend/screenshot_manager'
        shutil.copytree(root/'screenshot_manager',backend,ignore=shutil.ignore_patterns('__pycache__'))
        subprocess.run(['codesign','--force','--sign','-',app],check=True)
        subprocess.run([binary,out,fixture,'--workflow'],check=True,timeout=120)
        with sqlite3.connect(base/'state/metadata.sqlite') as db:
            assert db.execute("select count(*) from files").fetchone() == (1,)
            assert db.execute("select count(*) from journal where direction='rename' and status='applied' and tags_done=1").fetchone() == (1,)
        print("PASS exactly one capture row and applied rename with completed tags in the disposable database")
    else:
        subprocess.run([binary,out,fixture],check=True,timeout=90)
