"""A private staging watcher observes the parent it was launched for."""
import json
import os
from pathlib import Path
import select
import signal
import subprocess
import sys
import tempfile
import time
import unittest

from screenshot_manager.engine import DEFAULTS, Store


class StagingWatcherOwner(unittest.TestCase):
    def test_staging_parent_exit_reaps_the_observer(self):
        root = Path(__file__).resolve().parents[1]
        with tempfile.TemporaryDirectory() as scratch:
            root_path = Path(scratch)
            folder = root_path/'screens'
            folder.mkdir()
            config = DEFAULTS | {'folder':str(folder),'state_dir':str(root_path/'state'),
                                  'helper':str(root/'native/screenshot-helper')}
            config_path = root_path/'config.json'
            config_path.write_text(json.dumps(config))
            store = Store(config)
            store.baseline()
            store.close()
            command = [sys.executable,'-m','screenshot_manager.cli','--config',str(config_path),'watch']
            owner = "import os,subprocess,sys; p=subprocess.Popen(sys.argv[1:]+['--owner-pid',str(os.getpid())]); print(p.pid,flush=True);p.wait()"
            watcher = None
            with subprocess.Popen([sys.executable,'-c',owner,*command],stdout=subprocess.PIPE,text=True) as process:
                try:
                    self.assertTrue(select.select([process.stdout],[],[],8)[0])
                    watcher = int(process.stdout.readline())
                    self.assertEqual(process.stdout.readline().strip(),'READY')
                    observer = subprocess.check_output(['/usr/bin/pgrep','-P',str(watcher)],text=True).strip()
                    process.terminate()
                    process.wait(timeout=3)
                    deadline = time.monotonic()+4
                    while time.monotonic()<deadline:
                        alive = subprocess.check_output(['/bin/ps','-axo','pid='],text=True).split()
                        if str(watcher) not in alive and observer not in alive:
                            break
                        time.sleep(.05)
                    else:
                        self.fail('Staging watcher or helper survived its owner')
                finally:
                    if process.poll() is None:
                        process.terminate()
                    if watcher is not None:
                        try:
                            os.kill(watcher,signal.SIGTERM)
                        except ProcessLookupError:
                            pass

    def test_stop_reaps_running_ocr_and_releases_writer_lock(self):
        from test_content_revisions import png
        root = Path(__file__).resolve().parents[1]
        with tempfile.TemporaryDirectory() as scratch:
            base = Path(scratch)
            folder = base/'screens'
            folder.mkdir()
            pid_file = base/'ocr-pid'
            helper = base/'fixture-helper'
            helper.write_text(f'#!{sys.executable}\nimport os,sys,time\n'
                              f'if sys.argv[1] == "ocr":\n'
                              f'    open({str(pid_file)!r},"w").write(str(os.getpid()))\n'
                              '    time.sleep(30)\n'
                              f'else: os.execv({str(root/"native/screenshot-helper")!r}, sys.argv)\n')
            helper.chmod(0o700)
            config = DEFAULTS | {'folder':str(folder),'state_dir':str(base/'state'),
                                  'helper':str(helper),'stable_seconds':0}
            config_path = base/'config.json'
            config_path.write_text(json.dumps(config))
            store = Store(config)
            try:
                store.baseline()
                (folder/'Screenshot 2026-11-28 at 12.34.56.png').write_bytes(png(2,3))
                watcher = subprocess.Popen([sys.executable,'-m','screenshot_manager.cli','--config',
                                            str(config_path),'watch'],stdout=subprocess.DEVNULL)
                try:
                    deadline = time.monotonic()+8
                    while time.monotonic()<deadline and not pid_file.exists():
                        time.sleep(.025)
                    self.assertTrue(pid_file.exists(), 'Watcher did not enter the slow OCR helper')
                    helper_pid = int(pid_file.read_text())
                    watcher.terminate()
                    self.assertEqual(watcher.wait(timeout=3),0)
                    with self.assertRaises(ProcessLookupError):
                        os.kill(helper_pid,0)
                    with store.lock():
                        self.assertEqual(store.db.execute('SELECT state FROM files').fetchone()[0],'pending')
                finally:
                    if watcher.poll() is None:
                        watcher.kill()
                        watcher.wait()
                    if pid_file.exists():
                        try:
                            os.kill(int(pid_file.read_text()),signal.SIGKILL)
                        except ProcessLookupError:
                            pass
            finally:
                store.close()

    def test_watcher_rejoins_same_directory_and_reconciles_a_missed_edit(self):
        from threading import Event, Thread
        from screenshot_manager.engine import Watcher
        from test_content_revisions import png
        root = Path(__file__).resolve().parents[1]
        with tempfile.TemporaryDirectory() as scratch:
            scratch = Path(scratch)
            folder = scratch/'screens'
            folder.mkdir()
            parked = scratch/'parked'
            config = DEFAULTS | {'folder':str(folder),'state_dir':str(scratch/'state'),
                                  'helper':str(root/'native/screenshot-helper'),'tags':False,
                                  'stable_seconds':0,'grace_seconds':0}
            class FixtureNative:
                def frontmost(self):
                    return 'TextEdit'
                def analyze(self,path,event_app):
                    label = 'First' if path.read_bytes()==png(2,3) else 'Second'
                    return {'app':'TextEdit','category':'Work','slug':label.lower(),'method':'rules','ocr':label}
            reader = Store(config,FixtureNative())
            reader.baseline()
            folder.rename(parked)
            errors = []
            ready = Event()
            def worker():
                store = Store(config,FixtureNative())
                watcher = Watcher(store)
                watcher.reconciliation_seconds = .15
                self.current_watcher = watcher
                try:
                    with store.lock():
                        watcher.run(ready.set)
                except Exception as exc:
                    errors.append(exc)
                finally:
                    store.close()
            thread = Thread(target=worker)
            thread.start()
            try:
                self.assertTrue(ready.wait(5))
                parked.rename(folder)
                source = folder/'Screenshot 2026-11-28 at 12.34.56.png'
                source.write_bytes(png(2,3))
                def wait_for(text):
                    deadline = time.monotonic()+5
                    while time.monotonic()<deadline:
                        row = reader.db.execute("SELECT * FROM files WHERE state='done' AND ocr=?", (text,)).fetchone()
                        if row is not None:
                            return row
                        time.sleep(.025)
                    self.fail(f'Watcher never indexed {text}')
                original = wait_for('First')
                path = Path(original['current_path'])
                stamp = path.stat()
                path.write_bytes(png(3,2))
                os.utime(path,ns=(stamp.st_atime_ns,stamp.st_mtime_ns))
                revised = wait_for('Second')
                self.assertEqual(revised['current_path'],original['current_path'])
                self.assertEqual(reader.db.execute('SELECT count(*) FROM journal').fetchone()[0],1)
            finally:
                if hasattr(self,'current_watcher'):
                    self.current_watcher.stopping = True
                    reader.wake()
                thread.join(5)
                reader.close()
            self.assertFalse(thread.is_alive())
            self.assertFalse(errors)
