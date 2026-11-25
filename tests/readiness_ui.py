"""Measure a test-only, release-optimized app copy beside a synthetic readiness_bridge fixture."""
import argparse
from pathlib import Path
import json
import subprocess
import sys
import tempfile
import time

ROOT = Path(__file__).resolve().parents[1]
parser = argparse.ArgumentParser()
for arg in ('app', 'sources', 'fixture', 'output'):
    parser.add_argument(arg, type=lambda s: Path(s).resolve())
args = parser.parse_args()
base = args.fixture.parent
if args.fixture.name != 'capture-demo' or not (args.fixture/'Screenshots/Atlas-1999.png').is_file() or not base.is_relative_to(Path(tempfile.gettempdir()).resolve()):
    sys.exit('Use a disposable system temporary directory with a generated Atlas library')
args.output.mkdir()
dest = base/'ShotSense.app'
if dest == args.app or dest.exists():
    sys.exit('Test app path must be empty')
phase = args.output/'phase'
phase.write_text('startup')
subprocess.run(['ditto', args.app, dest], check=True)
with tempfile.TemporaryDirectory(dir=base) as scratch:
    main = Path(scratch)/'ShotSenseApp.swift'
    source = (args.sources/main.name).read_text()
    marker = '        .searchable(text:$model.query,placement:.toolbar,prompt:"Search screenshots")'
    assert source.count(marker) == 1
    main.write_text(source.replace(marker, marker+'\n        .onAppear { ReadinessProbe.start(model) }'))
    sources = sorted(p for p in args.sources.glob('*.swift') if p.name != main.name)
    subprocess.run(['xcrun','swiftc','-swift-version','5','-O','-target','arm64-apple-macos27.0','-parse-as-library',
                    *sources,main,ROOT/'tests/ReadinessProbe.swift','-o',dest/'Contents/MacOS/ShotSense'],check=True)
identity = '15A5630018D8A972C56B607DD8D195423AA88159'
subprocess.run(['codesign','--force','--sign',identity,dest],check=True)
subprocess.run(['open','-n',dest,'--args','--measure',args.output],check=True)
for _ in range(100):
    rows = subprocess.check_output(['ps','-axo','pid=,comm='],text=True).splitlines()
    pid = next((line.split(None,1)[0] for line in rows if line.strip().endswith(str(dest/'Contents/MacOS/ShotSense'))),None)
    if pid: break
    time.sleep(.1)
else: sys.exit('Test copy failed to launch')
(args.output/'go').touch()
subprocess.run([sys.executable,ROOT/'tests/readiness_sample.py',pid,phase,args.output/'samples.jsonl'],check=True,timeout=80)
evidence = json.loads((args.output/'evidence.json').read_text())
print(json.dumps(evidence, indent=2))
if 'failure' in evidence:
    sys.exit(evidence['failure'])
