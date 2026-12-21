"""Read-only session parity, invalidation, bounded recent reads and child lifecycle."""
import json
from pathlib import Path
import struct
import subprocess
import sys
import tempfile
import unittest

from screenshot_manager import library
from screenshot_manager.engine import DEFAULTS, Store
from test_product import LocalNative, png


class LibraryReadSession(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        base = Path(temporary.name)
        self.folder = base/'screens'
        self.folder.mkdir()
        self.config = DEFAULTS | {'folder':str(self.folder),'state_dir':str(base/'state'),
                                  'helper':str(Path(__file__).resolve()),'tags':False,
                                  'launchagent_label':'local.screenshot-manager.read-test',
                                  'launchagent_plist':str(base/'absent.plist')}
        self.config_path = base/'config.json'
        self.config_path.write_text(json.dumps(self.config))
        self.writer = Store(self.config,LocalNative())
        self.addCleanup(self.writer.close)
        self.writer.baseline()
        for index in range(12):
            self.add_file(f'Fixture-{index:03}.png')

    def add_file(self, name):
        (self.folder/name).write_bytes(png())

    def test_recent_uses_directory_membership_and_refreshes_after_burst(self):
        db = library.connect(self.config)
        self.addCleanup(db.close)
        view = library.LiveFolderView()
        def recent():
            return library.listing(self.config,limit=5,live_only=True,db=db,view=view)
        first = recent()
        self.assertEqual(recent(),first)
        self.assertEqual(view.enumerations,1)
        self.add_file('New arrival.png')
        self.assertIn('New arrival.png',[item['filename'] for item in recent()['items']])
        self.assertEqual(view.enumerations,2)
        (self.folder/'New arrival.png').unlink()
        self.assertEqual(recent(),first)
        self.assertEqual(view.enumerations,3)
        view.rescan_at = 0
        self.assertEqual(recent(),first)
        self.assertEqual(view.enumerations,4)

    def test_protocol_only_accepts_reads_and_exits_when_parent_closes_pipe(self):
        args = [sys.executable,'-m','screenshot_manager.cli','--config',str(self.config_path),'read-session']
        with subprocess.Popen(args,stdin=subprocess.PIPE,stdout=subprocess.PIPE) as reader:
            def request(command):
                reader.stdin.write(json.dumps(command).encode()+b'\n')
                reader.stdin.flush()
                size = struct.unpack('>I',reader.stdout.read(4))[0]
                return json.loads(reader.stdout.read(size))
            result = request(['library','--live-only','--query=fixture','--limit','4','--offset','8','--include-status'])
            self.assertEqual(result['page']['total'],12)
            self.assertEqual(len(result['page']['items']),4)
            self.assertFalse(result['page']['has_more'])
            self.assertIn('error',request(['pause']))
            self.assertFalse(request(['status'])['paused'])
            reader.stdin.close()
            self.assertEqual(reader.wait(timeout=5),0)
