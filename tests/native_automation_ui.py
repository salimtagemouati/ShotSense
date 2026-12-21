"""Render Settings › Automation against a disposable synthetic library (never the configured one)."""
import json
import os
import plistlib
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT))
from screenshot_manager import rules  # noqa: E402
from screenshot_manager.engine import DEFAULTS, Store  # noqa: E402

HELPER = ROOT / 'native/screenshot-helper'
output = Path(sys.argv[1]).resolve()
output.mkdir(parents=True, exist_ok=True)


class Native:
    apps = ['ChatGPT', 'BraveBrowser', 'Xcode', 'Slack', 'Claude']

    def __init__(self):
        self.index = 0

    def frontmost(self):
        return ''

    def analyze(self, path, event_app=''):
        app = self.apps[self.index % len(self.apps)]
        self.index += 1
        text = 'Order confirmation subtotal' if app == 'BraveBrowser' else 'Roadmap sprint error traceback'
        return {'app': app, 'slug': 'synthetic-' + app.lower(), 'category': 'AI' if app in ('ChatGPT', 'Claude') else 'Development',
                'method': 'rules', 'ocr': text}

    def call(self, mode, path, data=None, timeout=None):
        return {}


with tempfile.TemporaryDirectory(prefix='shotsense-automation-ui-') as temp:
    base = Path(temp)
    folder = base / 'Screenshots'
    folder.mkdir()
    config = DEFAULTS | {'folder': str(folder), 'state_dir': str(base / 'state'), 'helper': str(HELPER), 'tags': True,
                         'grace_seconds': 0, 'stable_seconds': 0}
    (base / 'config.json').write_text(json.dumps(config))
    sample = base / 'sample.png'
    subprocess.run([str(HELPER), 'render', str(sample)], input=json.dumps({'text': 'Synthetic'}), text=True,
                   capture_output=True, check=True, timeout=15)
    store = Store(config, Native())
    store.baseline()
    rules.save(config, {'version': 2, 'rules': rules.BUILT_IN})
    for index in range(10):
        path = folder / f'Screenshot 2026-12-{index + 1:02} at 10.00.00.png'
        shutil.copyfile(sample, path)
        store.scan()
        row = store.db.execute('SELECT * FROM files WHERE original_path=?', (str(path),)).fetchone()
        store.accept(row, store.analysis_job(dict(row)))
        store.finalize()
    custom = [{'id': 'ai-folders', 'name': 'AI chats by month', 'match': 'any',
               'conditions': [{'field': 'app', 'op': 'is', 'value': ['ChatGPT', 'Claude']}],
               'actions': {'move': 'AI/{app}/{yyyy}-{mm}', 'tags': ['AI Chats']}},
              {'id': 'orders', 'name': 'Orders into Finance', 'stop': True,
               'conditions': [{'field': 'text', 'op': 'contains_any', 'value': ['subtotal']}],
               'actions': {'move': 'Finance/{yyyy}', 'rename': '{date} order'}}]
    rules.save(config, {'version': 2, 'rules': custom + rules.BUILT_IN})
    planned = rules.plan(store)
    first = dict(planned)
    data = json.loads(Path(planned['path']).read_text())
    # Apply only the AI move so Run Now still has work to show and history has entries.
    data['entries'] = [e for e in data['entries'] if (e.get('target') or '').startswith('AI/')]
    partial = base / 'state/partial-plan.json'
    partial.write_text(json.dumps(data))
    import hashlib
    rules.apply(store, partial, hashlib.sha256(partial.read_bytes()).hexdigest())
    store.close()
    tree_before = sorted(str(p.relative_to(folder)) for p in folder.rglob('*'))

    work = base / 'harness'
    work.mkdir()
    (work / 'backend').symlink_to(ROOT)
    info = work / 'Info.plist'
    info.write_bytes(plistlib.dumps({'CFBundleIdentifier': 'local.shotsense.automation-ui-fixture',
                                     'ShotSensePython': sys.executable}))
    binary = work / 'harness'
    sources = sorted(p for p in (ROOT / 'native/App').glob('*.swift') if p.name != 'ShotSenseApp.swift')
    subprocess.run(['xcrun', 'swiftc', '-O', '-swift-version', '5', '-parse-as-library', '-target', 'arm64-apple-macos27.0',
                    *sources, ROOT / 'tests/AutomationUIHarness.swift', '-o', binary,
                    '-Xlinker', '-sectcreate', '-Xlinker', '__TEXT', '-Xlinker', '__info_plist', '-Xlinker', info],
                   check=True, timeout=180)
    subprocess.run([binary, output, '--config', str(base / 'config.json'), '--allow-controls'], check=True, timeout=90)
    tree_after = sorted(str(p.relative_to(folder)) for p in folder.rglob('*'))
    if tree_before != tree_after:
        sys.exit('FAIL: rendering the Automation page changed the fixture library')
    print('PASS: rendering and dry runs left the fixture library unchanged')
