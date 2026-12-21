"""Run the real capture publisher against the unmodified watcher in a disposable library."""
from pathlib import Path
import argparse
import hashlib
import json
import plistlib
import select
import sqlite3
import subprocess
import sys
import tempfile
import time
import uuid

root = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(root))
from screenshot_manager.engine import eligible, screenshot_marker
import ctypes

def provenance(path):
    get = ctypes.CDLL('/usr/lib/libSystem.B.dylib').getxattr
    attr = b'local.shotsense.capture'
    size = get(bytes(path), attr, None, 0, 0, 0)
    assert 0 < size < 4096
    data = ctypes.create_string_buffer(size)
    assert get(bytes(path), attr, data, size, 0, 0) == size
    return plistlib.loads(data.raw)

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument('--helper', type=Path, default=root/'native/screenshot-helper')
helper = parser.parse_args().helper.resolve(strict=True)

with tempfile.TemporaryDirectory(prefix='shotsense-capture-contract-') as temp:
    work = Path(temp)
    folder = work/'Screenshots'
    folder.mkdir()
    config = work/'config.json'
    config.write_text(json.dumps(dict(folder=str(folder), state_dir=str(work/'state'),
        helper=str(helper), foundation_models=False, tags=True, ocr_timeout=150, grace_seconds=5)))
    cli = [sys.executable, str(root/'screenshots'), '--config', str(config)]
    fixture = work/'fixture.png'
    subprocess.run([str(helper), 'render', str(fixture)], input='{"text":"Terminal\\nPython Traceback\\nModuleNotFoundError: requests"}',
        text=True, check=True, stdout=subprocess.DEVNULL)
    app = root/'native/App'
    binary = work/'capture-tests'
    subprocess.run(['xcrun','swiftc','-swift-version','5','-parse-as-library',
                    *sorted(app.glob('NativeCapture*.swift')), app/'CaptureSnapshot.swift',
                    root/'tests/NativeCaptureHarness.swift', '-o', binary], check=True)
    subprocess.run(cli+['baseline'], check=True, stdout=subprocess.DEVNULL)
    watcher = subprocess.Popen(cli+['watch'], stdout=subprocess.PIPE, text=True)
    try:
        assert select.select([watcher.stdout],[],[],20)[0] and watcher.stdout.readline().strip() == 'READY'
        subprocess.run([binary, fixture, folder],check=True)
        incoming = list(folder.glob('*.png'))
        assert len(incoming) == 3 and all(eligible(p) and screenshot_marker(p) for p in incoming)
        assert all(provenance(p)['attribution']=='verified-window-owner' for p in incoming)
        assert all(uuid.UUID(provenance(p)['captureID']) for p in incoming)
        expected = {str(p):hashlib.sha256(p.read_bytes()).digest() for p in incoming}
        with sqlite3.connect(work/'state/metadata.sqlite') as db:
            deadline = time.monotonic()+230
            while time.monotonic() < deadline:
                rows = db.execute("select original_path,current_path from files where state='done'").fetchall()
                if len(rows)==3 and db.execute("select count(*) from journal where direction='rename' and status='applied' and tags_done=1").fetchone()[0]==3:
                    break
                assert watcher.poll() is None
                time.sleep(.15)
            else: raise TimeoutError('Watcher failed to organize three native publications')
            for old,new in rows:
                assert old != new and expected[old] == hashlib.sha256(Path(new).read_bytes()).digest()
                assert provenance(Path(new))['sourceApp']=='ShotSense Fixture'
            assert db.execute("select count(*) from journal where direction='rename'").fetchone()[0] == 3
            assert db.execute("select count(*) from files").fetchone()[0] == 3
            for app, source, trace in db.execute("select app,app_source,decision_trace from files"):
                assert (app, source) == ('ShotSenseFixture', 'shotsense-capture')
                assert uuid.UUID(json.loads(trace)['shotsense_capture_id'])
        search = subprocess.check_output(cli+['search','python traceback'], text=True)
        assert all(Path(new).name in search for _,new in rows)
        print('PASS real watcher: 3 native publisher files → 3 completed renames, tags, FTS, original bytes and capture provenance retained')
    finally:
        watcher.terminate()
        try: watcher.wait(timeout=15)
        except subprocess.TimeoutExpired:
            watcher.kill()
            watcher.wait()
