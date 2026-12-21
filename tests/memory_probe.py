"""Measure app and organizer memory in a disposable, uniquely identified QA copy of ShotSense.

Usage: python3 tests/memory_probe.py <ShotSense.app> <native/App sources> <output directory>
       [--images N] [--selections N] [--diagnose <phase>]

The runner builds a synthetic library of Retina-sized PNGs in a fresh system temporary
directory, compiles the given sources with tests/MemoryProbe.swift into a signed copy of the
app beside that library, and records `footprint` for the app and its descendants at each probe
checkpoint. It never reads the installed library or configuration.
"""
import argparse
import ctypes as C
import json
from pathlib import Path
import plistlib
import re
import shutil
import subprocess
import sys
import tempfile
import time
import uuid

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT))
from screenshot_manager.engine import DEFAULTS, REDACTION_VERSION, Store, identity, revision, signature

parser = argparse.ArgumentParser()
for name in ('app', 'sources', 'output'):
    parser.add_argument(name, type=lambda s: Path(s).resolve())
parser.add_argument('--images', type=int, default=400)
parser.add_argument('--selections', type=int, default=40)
parser.add_argument('--diagnose', default='', help='Phase at which to save heap and malloc_history output (enables MallocStackLogging)')
args = parser.parse_args()
if args.output.exists():
    sys.exit('Output directory must not exist')
args.output.mkdir(parents=True)
base = Path(tempfile.mkdtemp(prefix='shotsense-memory-')).resolve()
fixture = base / 'capture-demo'
folder = fixture / 'Screenshots'
folder.mkdir(parents=True)
helper = ROOT / 'native/screenshot-helper'
config = DEFAULTS | dict(folder=str(folder), state_dir=str(fixture / 'state'), helper=str(helper),
                         launchagent_label='local.screenshot-manager.memory-probe',
                         launchagent_plist=str(fixture / 'uninstalled.plist'), foundation_models=False)
(fixture / 'config.json').write_text(json.dumps(config))
store = Store(config)
store.baseline()
template = base / 'template.png'
subprocess.run([helper, 'render', template], input=json.dumps(dict(text='Synthetic memory fixture', width=2940, height=1912)),
               text=True, capture_output=True, check=True)
store.db.execute('BEGIN')
for i in range(args.images):
    path = folder / f'Memory-{i:04d}.png'
    shutil.copyfile(template, path)
    st = path.stat()
    store.db.execute("""INSERT INTO files(identity,original_path,current_path,filename,capture_time,observed_at,state,signature,
                        stable_since,ocr,app,category,revision,redaction_version)
                        VALUES(?,?,?,?,?,0,'done',?,0,'Synthetic memory fixture','Fixture','Documents',?,?)""",
                     (identity(st), str(path), str(path), path.name, f'2026-01-01T12:{i % 60:02d}:00', signature(st),
                      revision(st), REDACTION_VERSION))
store.db.execute('COMMIT')
store.close()

dest = base / 'ShotSense.app'
subprocess.run(['ditto', args.app, dest], check=True)
info_path = dest / 'Contents/Info.plist'
info = plistlib.loads(info_path.read_bytes())
info['CFBundleIdentifier'] = 'local.shotsense.memory.qa.' + uuid.uuid4().hex
info['CFBundleName'] = 'ShotSense Memory QA'
info_path.write_bytes(plistlib.dumps(info))
scratch = base / 'sources'
scratch.mkdir()
sources = []
for path in sorted(args.sources.glob('*.swift')):
    text = path.read_text()
    if path.name == 'AppLifecycle.swift':
        marker = '        CaptureWorkspace.shared.startCaptureServices(model: .shared)'
        assert text.count(marker) == 1
        text = text.replace(marker, marker + '\n        MemoryProbe.start()')
    target = scratch / path.name
    target.write_text(text)
    sources.append(target)
flags = ['-D', 'MEMORY_PROBE_PURGE'] if 'func purge()' in (args.sources / 'Models.swift').read_text() else []
subprocess.run(['xcrun', 'swiftc', *flags, '-swift-version', '5', '-O', '-target', 'arm64-apple-macos27.0', '-parse-as-library',
                *sources, ROOT / 'tests/MemoryProbe.swift', '-o', dest / 'Contents/MacOS/ShotSense'], check=True)
subprocess.run(['codesign', '--force', '--sign', '15A5630018D8A972C56B607DD8D195423AA88159', dest], check=True)
binary = str(dest / 'Contents/MacOS/ShotSense')

proc = C.CDLL('/usr/lib/libproc.dylib')
def children(pid):
    ids = (C.c_int * 64)()
    n = proc.proc_listchildpids(pid, ids, C.sizeof(ids))
    return [child for child in ids[:max(0, n)] if child > 0]
def tree(pid):
    seen, stack = [], [pid]
    while stack:
        p = stack.pop()
        if p not in seen:
            seen.append(p)
            stack.extend(children(p))
    return seen
def footprint(pid):
    text = subprocess.run(['footprint', '-p', str(pid)], capture_output=True, text=True).stdout
    match = re.search(r'^(\S+) \[\d+\].*Footprint: ([\d.]+) (KB|MB|GB)', text, re.M)
    if not match:
        return None
    scale = {'KB': 1 / 1024, 'MB': 1, 'GB': 1024}[match.group(3)]
    categories = {}
    for line in text.splitlines():
        row = re.match(r'\s*([\d.]+) (B|KB|MB|GB)\s+[\d.]+ (?:B|KB|MB|GB)\s+[\d.]+ (?:B|KB|MB|GB)\s+\d+\s+(.+)$', line)
        if row:
            mb = float(row.group(1)) * {'B': 1 / 1048576, 'KB': 1 / 1024, 'MB': 1, 'GB': 1024}[row.group(2)]
            if mb >= 1:
                categories[row.group(3).strip()] = round(mb, 1)
    return dict(name=match.group(1), footprint_mb=round(float(match.group(2)) * scale, 1), dirty_mb=categories)

subprocess.run(['open', '-n', '--env', f'MEMORY_PROBE_SELECTIONS={args.selections}', *(['--env', 'MallocStackLogging=lite'] if args.diagnose else []), dest, '--args', '--fixture', '--memory-probe', args.output], check=True, timeout=10)
pid = None
for _ in range(200):
    rows = subprocess.check_output(['ps', '-axo', 'pid=,comm='], text=True).splitlines()
    pid = next((int(r.split(None, 1)[0]) for r in rows if r.strip().endswith(binary)), None)
    if pid:
        break
    time.sleep(.05)
if pid is None:
    sys.exit('QA app did not launch')
phase_file, results, done = args.output / 'phase', {}, set()
deadline = time.monotonic() + 300
while time.monotonic() < deadline:
    phase = phase_file.read_text().strip() if phase_file.exists() else ''
    if phase == 'stop':
        break
    if phase and phase not in done:
        results[phase] = [f for f in map(footprint, tree(pid)) if f]
        if phase == 'library_browsed':
            window = (args.output / 'window-id').read_text().strip()
            subprocess.run(['screencapture', '-x', '-o', '-l', window, args.output / 'library.png'])
        if phase == args.diagnose:
            listing = subprocess.run(['heap', '-addresses', 'all', str(pid)], capture_output=True, text=True, timeout=240).stdout
            (args.output / f'heap-{phase}.txt').write_text(listing)
            large = [m.group(1) for m in re.finditer(r'^(0x[0-9a-f]+): .*?\((\d+) bytes\)', listing, re.M)
                     if int(m.group(2)) >= 1 << 20]
            with open(args.output / f'history-{phase}.txt', 'w') as out:
                for address in large[:4]:
                    subprocess.run(['malloc_history', str(pid), address], stdout=out, stderr=subprocess.STDOUT, timeout=120)
            if large:
                # ptr_refs lists the blocks that point at each retained image.
                commands = ['command script import lldb.macosx.heap'] + [f'ptr_refs {a}' for a in large[:6]]
                with open(args.output / f'refs-{phase}.txt', 'w') as out:
                    subprocess.run(['lldb', '-b', '-p', str(pid), *sum((['-o', c] for c in commands), [])],
                                   stdout=out, stderr=subprocess.STDOUT, timeout=300)
        done.add(phase)
        (args.output / f'ack-{phase}').touch()
    time.sleep(.1)
else:
    subprocess.run(['kill', str(pid)])
    sys.exit('Probe timed out')
time.sleep(1)
evidence = json.loads((args.output / 'evidence.json').read_text())
report = dict(images=args.images, evidence=evidence, phases=results)
(args.output / 'memory.json').write_text(json.dumps(report, indent=2))
for phase, procs in results.items():
    total = sum(p['footprint_mb'] for p in procs)
    print(f'{phase:22} total {total:7.1f} MB  ' + '  '.join(f"{p['name']} {p['footprint_mb']}" for p in procs))
print(json.dumps(evidence))
shutil.rmtree(base)
if 'failure' in evidence:
    sys.exit(evidence['failure'])
