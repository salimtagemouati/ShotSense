"""Test uninstall safety and install warm-up gating in a disposable home."""
import fcntl
import importlib.util
import plistlib
import subprocess
import sys
import tempfile
from pathlib import Path
from types import SimpleNamespace
import unittest
from unittest.mock import patch

ROOT=Path(__file__).resolve().parents[1]

def script(name):
    spec=importlib.util.spec_from_file_location(name,ROOT/'scripts'/f'{name}.py')
    module=importlib.util.module_from_spec(spec);spec.loader.exec_module(module)
    return module

class DeploymentTests(unittest.TestCase):
    def setUp(self):
        self.temp=tempfile.TemporaryDirectory();self.home=Path(self.temp.name)
        self.base=self.home/'Library/Application Support/ScreenshotManager'
        self.app=self.base/'app';self.app.mkdir(parents=True)
        self.cli=self.home/'.local/bin/screenshots';self.cli.parent.mkdir(parents=True)
        self.cli.write_text(f'Owned launcher {self.app}\n')
        self.plist=self.home/'Library/LaunchAgents/local.screenshot-manager.plist'
        self.plist.parent.mkdir(parents=True)
        self.plist.write_bytes(plistlib.dumps({'Label':'local.screenshot-manager','ProgramArguments':['python',str(self.app/'screenshots')]}))
        self.state=self.base/'state';self.state.mkdir();(self.state/'metadata.sqlite').write_bytes(b'fixture history')
        (self.base/'config.json').write_text('{}')
        self.capture=self.home/'Pictures/Screenshots/keep.png';self.capture.parent.mkdir(parents=True);self.capture.write_bytes(b'fixture screenshot')
    def tearDown(self):self.temp.cleanup()
    def uninstall(self,returncodes):
        module=script('uninstall');results=[SimpleNamespace(returncode=c) for c in returncodes]
        with patch.object(Path,'home',return_value=self.home),patch.object(sys,'argv',['uninstall','--apply']),patch.object(module.subprocess,'run',side_effect=results) as run:
            module.main()
            return run.call_args_list
    def retained(self):
        self.assertEqual((self.state/'metadata.sqlite').read_bytes(),b'fixture history')
        self.assertTrue((self.base/'config.json').exists())
        self.assertEqual(self.capture.read_bytes(),b'fixture screenshot')
    @unittest.skipUnless(sys.platform == 'darwin', 'Uses the macOS Swift interpreter')
    def test_release_quit_passes_bundle_directory_as_argument(self):
        module = script('daily_release')
        bundle = (self.home / 'Staged Builds' / 'ShotSense.app').resolve()
        bundle.mkdir(parents=True)
        executable = str(bundle / 'Contents/MacOS/ShotSense')
        # Simulate the process inventory, but exercise the real Swift command line.
        # The temporary path cannot match any user's running app.
        with patch.object(module.subprocess, 'check_output', side_effect=[executable, '', '']):
            module.stop_app(bundle)

    def test_daily_deployment_refuses_concurrent_and_interrupted_updates(self):
        release = script('daily_release')
        with patch.object(release, 'ORGANIZER', self.base), patch.object(release, 'run_command') as perform:
            with patch.object(sys, 'argv', ['daily_release', 'backup', str(self.home/'new')]):
                with (self.base/'update.lock').open('a') as lock:
                    fcntl.flock(lock, fcntl.LOCK_EX)
                    with self.assertRaises(BlockingIOError):
                        release.main()
                for marker, message in [('daily-deployment.json', 'Resume'), ('update-in-progress.json', 'Recover')]:
                    path = self.base/marker
                    path.write_text('{}')
                    with self.assertRaisesRegex(ValueError, message):
                        release.main()
                    path.unlink()
            perform.assert_not_called()

    def test_loaded_job_is_unloaded_before_removal(self):
        calls=self.uninstall([0,113])
        self.assertEqual(calls[0].args[0][1],'bootout')
        self.assertEqual(calls[1].args[0][1],'print')
        for p in (self.cli,self.plist,self.app):self.assertFalse(p.exists())
        self.retained()
    def test_still_loaded_job_preserves_executable_and_plist(self):
        with self.assertRaisesRegex(SystemExit,'still loaded'):self.uninstall([1,0])
        for p in (self.cli,self.plist,self.app):self.assertTrue(p.exists())
        self.retained()
    def test_already_unloaded_job_can_be_removed(self):
        self.uninstall([5,113])
        for p in (self.cli,self.plist,self.app):self.assertFalse(p.exists())
        self.retained()
    def test_uninstall_unknown_launchctl_error_preserves_app(self):
        with self.assertRaisesRegex(SystemExit,'Unable to verify'):self.uninstall([1,1])
        for p in (self.cli,self.plist,self.app):self.assertTrue(p.exists())
        self.retained()
    def test_missing_plist_cannot_remove_running_executable(self):
        self.plist.unlink()
        with self.assertRaisesRegex(SystemExit,'not confirmed unloaded'):self.uninstall([0])
        self.assertTrue(self.app.exists());self.assertTrue(self.cli.exists())
    def test_unowned_cli_aborts_without_unloading(self):
        self.cli.write_text('other application')
        with self.assertRaisesRegex(SystemExit,'not owned'):self.uninstall([])
        for p in (self.cli,self.plist,self.app):self.assertTrue(p.exists())
    def test_failed_warmup_does_not_expose_cli_or_load_job(self):
        # A separate prepared project and empty home exercise the install boundary.
        with tempfile.TemporaryDirectory() as temporary:
            home=Path(temporary)/'home';project=Path(temporary)/'project'
            (project/'scripts').mkdir(parents=True);(project/'native').mkdir()
            (project/'native/Helper.swift').write_text('// fixture')
            folder=home/'Pictures/Screenshots';folder.mkdir(parents=True)
            (home/'Documents').mkdir();(home/'Documents/screenshot-warmup.png').write_bytes(b'\x89PNG\r\n\x1a\nfixture')
            module=script('install');module.__file__=str(project/'scripts/install.py')
            def run(args,**kwargs):
                if 'warmup' in args:raise subprocess.CalledProcessError(1,args)
                return SimpleNamespace(returncode=0)
            with patch.object(Path,'home',return_value=home),patch.object(sys,'argv',['install','--folder',str(folder),'--approve-launchagent']),patch.object(module.subprocess,'run',side_effect=run) as mocked:
                with self.assertRaises(subprocess.CalledProcessError):module.main()
                self.assertFalse(any('bootstrap' in c.args[0] for c in mocked.call_args_list))
            self.assertFalse((home/'.local/bin/screenshots').exists())
            self.assertFalse((home/'Library/LaunchAgents/local.screenshot-manager.plist').exists())

if __name__=='__main__':unittest.main()
