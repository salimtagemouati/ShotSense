"""Measure a test-only, release-optimized app copy beside a synthetic readiness_bridge fixture."""
import argparse
from pathlib import Path
import json
import os
import sqlite3
from contextlib import closing
import plistlib
import subprocess
import sys
import tempfile
import time
import uuid

ROOT = Path(__file__).resolve().parents[1]
parser = argparse.ArgumentParser()
for arg in ('app', 'sources', 'fixture', 'output'):
    parser.add_argument(arg, type=lambda s: Path(s).resolve())
parser.add_argument('--launches',type=int,default=4)
parser.add_argument('--preview-cycles',type=int,default=8,choices=range(8,101),metavar='8–100')
parser.add_argument('--soak-seconds',type=int,default=5,choices=range(5,601),metavar='5–600')
args = parser.parse_args()
base = args.fixture.parent
if args.fixture.name != 'capture-demo' or not (args.fixture/'Screenshots/Atlas-1999.png').is_file() or not base.is_relative_to(Path(tempfile.gettempdir()).resolve()):
    sys.exit('Use a disposable system temporary directory with a generated Atlas library')
# The fixture creates these indexed rows by construction. Stamp their known synthetic images
# before startup so the test measures browsing and lifecycle without a 2,000-image OCR backlog.
with closing(sqlite3.connect(args.fixture/'state/metadata.sqlite')) as db, db:
    if 'revision' in {row[1] for row in db.execute('PRAGMA table_info(files)')}:
        for row_id,path in db.execute('SELECT id,current_path FROM files').fetchall():
            db.execute('UPDATE files SET revision=? WHERE id=?',(str(Path(path).stat().st_ctime_ns),row_id))
args.output.mkdir()
dest = base/'ShotSense.app'
if dest == args.app or dest.exists():
    sys.exit('Test app path must be empty')
phase = args.output/'phase'
phase.write_text('startup')
subprocess.run(['ditto', args.app, dest], check=True)
info_path = dest/'Contents/Info.plist'
info = plistlib.loads(info_path.read_bytes())
info['CFBundleIdentifier'] = 'local.shotsense.hardening.qa.'+uuid.uuid4().hex
info['CFBundleName'] = 'ShotSense Engineering QA'
info_path.write_bytes(plistlib.dumps(info))
with tempfile.TemporaryDirectory(dir=base) as scratch:
    main = Path(scratch)/'ShotSenseApp.swift'
    source = (args.sources/main.name).read_text()
    marker = '        .searchable(text:$model.query,placement:.toolbar,prompt:"Search screenshots")'
    assert source.count(marker) == 1
    main.write_text(source.replace(marker, marker+'\n        .onAppear { ReadinessProbe.start(model) }'))
    sources = []
    for path in sorted(args.sources.glob('*.swift')):
        if path.name == main.name:
            continue
        text = path.read_text()
        if path.name == 'CaptureWorkspace.swift':
            key = '        item.expandedInterfaceDelegate = self'
            assert text.count(key)==1
            text = text.replace(key,key+'\n        ReadinessProbe.menuReadyAt = ProcessInfo.processInfo.systemUptime')
        elif path.name == 'AnnotationEditor.swift':
            text = text.replace('@State private var draft','@ViewState private var draft')
        elif path.name == 'AppLifecycle.swift':
            # The disposable axes are scoped to the adjacent fixture and QA bundle.
            text = text.replace('TemporaryCaptureAssets.shared.prune()', 'ReadinessProbe.assetStore.prune()')
            marker = '        CaptureWorkspace.shared.startCaptureServices(model: .shared)'
            assert text.count(marker)==1
            text = text.replace(marker,marker+'\n        ReadinessProbe.ensureWindow()')
        target = Path(scratch)/path.name
        target.write_text(text)
        sources.append(target)
    flags = ['-D','HARDENING_QA'] if (args.sources/'TemporaryCaptureAssets.swift').is_file() else []
    subprocess.run(['xcrun','swiftc',*flags,'-swift-version','5','-O','-target','arm64-apple-macos27.0','-parse-as-library',
                    *sources,main,ROOT/'tests/ReadinessProbe.swift','-o',dest/'Contents/MacOS/ShotSense'],check=True)
identity = '15A5630018D8A972C56B607DD8D195423AA88159'
subprocess.run(['codesign','--force','--sign',identity,dest],check=True)
subprocess.run(['codesign','--verify','--strict','--deep',dest],check=True)
binary = dest/'Contents/MacOS/ShotSense'
launches = []
for index in range(args.launches):
    output = args.output if index == 0 else args.output/f'warm-{index}'
    output.mkdir(exist_ok=True)
    (output/'phase').write_text('startup')
    (output/'go').touch()
    (output/'launch').write_text(str(time.monotonic()))
    arguments = ['--fixture','--measure',output,'--soak-seconds',str(args.soak_seconds),
                 '--preview-cycles',str(args.preview_cycles)] + (['--launch-only'] if index else [])
    subprocess.run(['open','-n',dest,'--args',*arguments],check=True,timeout=10)
    pid = None
    try:
        for _ in range(200):
            rows = subprocess.check_output(['ps','-axo','pid=,comm='],text=True).splitlines()
            pid = next((int(row.split(None,1)[0]) for row in rows if row.strip().endswith(str(binary))),None)
            if pid is not None:
                break
            time.sleep(.025)
        if pid is None:
            sys.exit('Isolated signed QA app did not launch')
        subprocess.run([sys.executable,ROOT/'tests/readiness_sample.py',str(pid),output/'phase',output/'samples.jsonl'],
                       check=True,timeout=75+args.soak_seconds)
    finally:
        if pid is not None:
            for _ in range(50):
                try:
                    os.kill(pid,0)
                except ProcessLookupError:
                    break
                time.sleep(.05)
            else:
                os.kill(pid,15)
    evidence = json.loads((output/'evidence.json').read_text())
    if 'failure' in evidence:
        sys.exit(evidence['failure'])
    launches.append(evidence)
(args.output/'launches.json').write_text(json.dumps(launches,indent=2))
print(json.dumps(launches,indent=2))
