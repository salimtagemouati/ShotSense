"""Exercise selector geometry, native controls and optional frozen screen reads in a signed QA bundle."""
import argparse
import plistlib
from pathlib import Path
import subprocess
import sys
import tempfile

root = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(root/'scripts'))
from build_app import SIGNING_IDENTITY

parser = argparse.ArgumentParser()
parser.add_argument('--timing-baseline', help='Compare AppKit drawing on this git revision and the working tree')
parser.add_argument('--live', action='store_true')
parser.add_argument('--screenshot', type=Path)
args = parser.parse_args()
with tempfile.TemporaryDirectory(prefix='shotsense-selector-') as temporary:
    app = Path(temporary)/'ShotSense Selector QA.app'
    contents = app/'Contents'
    binary = contents/'MacOS/Harness'
    binary.parent.mkdir(parents=True)
    (contents/'Info.plist').write_bytes(plistlib.dumps(dict(
        CFBundleIdentifier='local.shotsense.capture.qa', CFBundleExecutable='Harness',
        CFBundleName='ShotSense Capture QA', CFBundlePackageType='APPL', LSUIElement=True)))
    sources = sorted((root/'native/App').glob('NativeCapture*.swift'))
    if args.timing_baseline:
        import tarfile
        old = Path(temporary)/'baseline'
        old.mkdir()
        with subprocess.Popen(['git','archive',args.timing_baseline,'native/App'],cwd=root,stdout=subprocess.PIPE) as archive:
            with tarfile.open(fileobj=archive.stdout,mode='r|') as files:
                files.extractall(old,filter='data')
            if archive.wait():
                raise RuntimeError('Could not extract comparison revision')
        for label, checkout in [(args.timing_baseline,old),('working-tree',root)]:
            executable = Path(temporary)/'timing'
            app_source = checkout/'native/App'
            subprocess.run(['xcrun','swiftc','-swift-version','5','-O','-parse-as-library','-D','SELECTOR_TIMING',
                            *sorted(app_source.glob('NativeCapture*.swift')),app_source/'CaptureSnapshot.swift',
                            root/'tests/NativeSelectorHarness.swift','-o',executable],check=True)
            print(label,flush=True)
            subprocess.run([executable],check=True,timeout=15)
    subprocess.run(['xcrun','swiftc','-swift-version','5','-O','-strict-concurrency=complete','-warnings-as-errors',
                    '-parse-as-library',*sources,root/'native/App/CaptureSnapshot.swift',
                    root/'tests/NativeSelectorHarness.swift','-o',binary],check=True)
    subprocess.run(['codesign','--force','--sign',SIGNING_IDENTITY,app],check=True)
    command = [binary]
    if args.live:
        command.append('--live')
    if args.screenshot:
        command.extend(['--screenshot',args.screenshot.resolve()])
    subprocess.run(command,check=True,timeout=55)
