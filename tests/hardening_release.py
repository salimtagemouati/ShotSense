#!/usr/bin/env python3
"""Exercise signed deployment and crash recovery with the installed writer's code in isolation."""
import argparse
from contextlib import closing
import hashlib
import json
import os
from pathlib import Path
import plistlib
import shutil
import sqlite3
import subprocess
import sys
import tempfile
import time
from unittest.mock import patch
import uuid

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / 'scripts'))
import daily_release as release


def test_release(base, baseline, candidate, installed_code):
    organizer = base / 'organizer'
    writer = organizer / 'app'
    module = writer / 'screenshot_manager'
    module.mkdir(parents=True)
    for source in (installed_code / 'screenshot_manager').glob('*.py'):
        shutil.copy2(source, module)
    shutil.copy2(installed_code / 'screenshots', writer)
    helper = writer / 'native/screenshot-helper'
    helper.parent.mkdir()
    shutil.copy2(installed_code / 'native/screenshot-helper', helper)
    app = base / 'ShotSense.app'
    subprocess.run(['ditto', baseline, app], check=True)
    folder = base / 'screenshots'
    folder.mkdir()
    state = organizer / 'state'
    database = state / 'metadata.sqlite'
    config = organizer / 'config.json'
    label = 'local.screenshot-manager.upgrade-' + uuid.uuid4().hex
    agent = base / (label + '.plist')
    config.write_text(json.dumps(dict(folder=str(folder), state_dir=str(state), helper=str(helper),
                                     tags=True, stable_seconds=0, grace_seconds=0, foundation_models=False,
                                     launchagent_label=label, launchagent_plist=str(agent))))
    cmd = [sys.executable, '-B', str(writer / 'screenshots'), '--config', str(config)]
    agent.write_bytes(plistlib.dumps(dict(Label=label, ProgramArguments=cmd + ['watch'], RunAtLoad=True,
                                          StandardOutPath=str(base/'stdout'), StandardErrorPath=str(base/'stderr'))))
    service = release.Service(config, json.loads(config.read_text()))
    saved = base / 'backup'
    hashes = {}

    def capture(number, journal_id):
        temp = base / 'incoming.png'
        subprocess.run([candidate/'Contents/Helpers/screenshot-helper', 'render', temp],
                       input=json.dumps({'text':f'Python Traceback {number}', 'width':640, 'height':320}),
                       check=True, text=True, capture_output=True, timeout=30)
        hashes[journal_id] = hashlib.sha256(temp.read_bytes()).digest()
        temp.rename(folder / f'Screenshot 2026-11-28 at 14.00.{number:02}.png')
        with closing(sqlite3.connect(database)) as db:
            # The shipped writer can wait 150 seconds for a first Vision invocation.
            deadline = time.monotonic() + 210
            while time.monotonic() < deadline:
                rows = db.execute("SELECT id,target FROM journal WHERE status='applied' AND tags_done=1 ORDER BY id").fetchall()
                if len(rows) == journal_id:
                    actual = dict(rows)
                    for index, expected in hashes.items():
                        assert hashlib.sha256(Path(actual[index]).read_bytes()).digest() == expected
                    return
                time.sleep(.1)
        raise RuntimeError(f'Disposable watcher did not finish capture {number}')

    def version(bundle):
        return plistlib.loads((bundle / 'Contents/Info.plist').read_bytes())['CFBundleVersion']

    call = release.call
    def skip_gui(*args, **kwargs):
        # An actual open with the production ID could activate the user's installed copy.
        if args[0] == '/usr/bin/open':
            assert args == ('/usr/bin/open', '-a', app)
        else:
            return call(*args, **kwargs)

    with patch.multiple(release, APP=app, ORGANIZER=organizer, MODULE=module, AGENT=agent, call=skip_gui):
        try:
            subprocess.run(cmd + ['baseline'], check=True, stdout=subprocess.DEVNULL)
            service.start()
            release.verify_watcher(service)
            capture(1, 1)
            old_entries = release.read_entries(release.organizer_paths())
            entries = release.upgrade_entries(candidate)
            assert all(entries[n] == (ROOT/'screenshot_manager'/n).read_bytes() for n in release.ORGANIZER_MODULES)
            marker = organizer / 'daily-deployment.json'
            # Kill the process after the directory swap but before the following sync.
            def interrupt_install(backup):
                pid = os.fork()
                if not pid:
                    try:
                        swap = release.swap_bundles
                        def interrupt(left, right):
                            swap(left, right)
                            os._exit(77)
                        with patch.object(release, 'swap_bundles', interrupt):
                            release.run_command(argparse.Namespace(command='install',bundle=candidate,backup=backup))
                    finally:
                        os._exit(78)
                assert os.waitstatus_to_exitcode(os.waitpid(pid, 0)[1]) == 77
                assert marker.exists() and not service.status()['loaded']

            interrupt_install(base / 'first-backup')
            release.complete_deployment(marker, service, previous=True)
            assert not marker.exists() and version(app) == version(baseline)
            assert release.read_entries(release.organizer_paths()) == old_entries
            swap = release.swap_bundles
            def exchange_error(left, right):
                if left == app:
                    raise OSError("simulated second exchange failure")
                swap(left, right)
            with patch.object(release, 'swap_bundles', exchange_error):
                try:
                    release.run_command(argparse.Namespace(command='install',bundle=candidate,backup=saved))
                except OSError as exc:
                    assert 'simulated' in str(exc)
                else:
                    raise AssertionError('second exchange failure was ignored')
            assert marker.exists() and not service.status()['loaded'], 'mixed deployment restarted the writer'
            release.complete_deployment(marker, service)
            assert not marker.exists() and version(app) == version(candidate)
            assert release.read_entries(release.organizer_paths()) == entries
            capture(2, 2)
            with closing(sqlite3.connect(database)) as db, db:
                db.execute('UPDATE journal SET tags_done=0 WHERE id=2')
                try:
                    db.commit()
                    release.confirm_rollback(database)
                except ValueError as exc:
                    assert 'pending' in str(exc)
                else:
                    raise AssertionError('pending tag plan allowed downgrade')
                db.execute('UPDATE journal SET tags_done=1 WHERE id=2')
            with service.stopped_for_operation():
                # Use the deployed writer's real rename, metadata and Finder tag operations.
                correction = """from screenshot_manager.engine import Store,load_config
import sys
store=Store(load_config(sys.argv[1]))
try:
 with store.lock():
  row=store.db.execute('SELECT * FROM files ORDER BY id DESC LIMIT 1').fetchone()
  prior=store.db.execute('SELECT * FROM journal ORDER BY id DESC LIMIT 1').fetchone()
  print(store.rename(row,store.folder/'Corrected.png',prior=prior,metadata={'category':'Other'},remove_tags=[row['category']]))
finally:store.close()"""
                jid = subprocess.check_output([sys.executable,'-B','-c',correction,str(config)],cwd=writer,text=True).strip()
                try:
                    release.confirm_rollback(database)
                except ValueError as exc:
                    assert 'corrected' in str(exc)
                else:
                    raise AssertionError('active correction allowed downgrade')
                subprocess.run(cmd + ['undo',jid], check=True, stdout=subprocess.DEVNULL)
            # A recreated library at the same configured pathname cannot authorize a downgrade.
            prior_folder = base / 'original-library'
            with service.stopped_for_operation():
                folder.rename(prior_folder)
                folder.mkdir()
                try:
                    release.run_command(argparse.Namespace(command='rollback', folder=saved))
                except ValueError as exc:
                    assert 'changed since backup' in str(exc)
                else:
                    raise AssertionError('replacement library root allowed rollback')
                finally:
                    folder.rmdir()
                    prior_folder.rename(folder)
                assert version(app) == version(candidate) and not marker.exists()
            release.run_command(argparse.Namespace(command='rollback', folder=saved))
            assert release.read_entries(release.organizer_paths()) == old_entries
            assert version(app) == version(baseline)
            output = subprocess.check_output(cmd + ['search','python'], text=True)
            assert 'Python' in output or 'python' in output
            # The correction and its Undo occupy journal entries 3 and 4.
            capture(3, 5)
            return dict(versions=[version(baseline),version(candidate),version(app)], retained_history=5,
                        verified_originals=3, interrupted_upgrade_resumed=True, real_QA_launchagent=True,
                        caught_exchange_error_held_watcher_offline=True, changed_root_rollback_blocked=True,
                        corrected_and_pending_rollback_blocked=True, actual_writer_restored=True)
        finally:
            if service.status()['loaded']:
                subprocess.run(['/bin/launchctl','bootout',service.target], check=True)


if __name__=='__main__':
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument('baseline',type=Path)
    parser.add_argument('candidate',type=Path)
    parser.add_argument('--installed-code',type=Path,default=release.MODULE.parent)
    args=parser.parse_args()
    with tempfile.TemporaryDirectory(prefix='shotsense-release-') as temporary:
        print(json.dumps(test_release(Path(temporary),args.baseline.resolve(),args.candidate.resolve(),args.installed_code)))
