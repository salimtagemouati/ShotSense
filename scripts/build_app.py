#!/usr/bin/env python3
"""Build and verify the staging app before atomically publishing it."""
import ctypes
import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
BUILD = ROOT / 'build'
APP = BUILD / 'ShotSense.app'
PREVIEW = '--preview' in sys.argv
BUNDLE_ID = 'local.shotsense.source.preview' if PREVIEW else 'local.shotsense.library.staging'
TEAM_ID = '497VKRWC9S'
SIGNING_IDENTITY = '15A5630018D8A972C56B607DD8D195423AA88159'
LSREGISTER = Path('/System/Library/Frameworks/CoreServices.framework/Frameworks/'
                  'LaunchServices.framework/Support/lsregister')


def build_bundle(directory):
    app = directory / APP.name
    contents = app / 'Contents'
    binary = contents / 'MacOS' / 'ShotSense'
    resources = contents / 'Resources'
    binary.parent.mkdir(parents=True)
    resources.mkdir()
    icon = ROOT / 'assets/ShotSense-icon.png'
    shutil.copy2(icon, resources / icon.name)
    shutil.copytree(ROOT / 'screenshot_manager', resources / 'backend/screenshot_manager',
                    ignore=shutil.ignore_patterns('__pycache__'))

    info = {
        'CFBundleIdentifier': BUNDLE_ID, 'CFBundleName': 'ShotSense',
        'CFBundleExecutable': binary.name, 'CFBundlePackageType': 'APPL',
        'CFBundleShortVersionString': '0.6.10', 'CFBundleVersion': '32',
        'CFBundleURLTypes': [{'CFBundleURLName': 'ShotSense automation', 'CFBundleURLSchemes': ['shotsense']}],
        'LSMinimumSystemVersion': '27.0', 'NSHighResolutionCapable': True,
        'NSMicrophoneUsageDescription': 'ShotSense includes microphone audio when you enable it for a screen recording.',
        'ShotSensePython': sys.executable,
        'ShotSensePreviewConfig': str(BUILD / 'capture-demo/config.json'),
        'NSPrincipalClass': 'NSApplication', 'CFBundleIconFile': 'AppIcon',
    }
    (contents / 'Info.plist').write_bytes(plistlib.dumps(info))

    iconset = directory / 'AppIcon.iconset'
    iconset.mkdir()
    master = directory / 'AppIcon.png'
    subprocess.run(['/usr/bin/sips', '-z', '1024', '1024', icon, '--out', master],
                   check=True, stdout=subprocess.DEVNULL)
    for size in (16, 32, 128, 256, 512):
        for scale in (1, 2):
            suffix = '@2x' if scale == 2 else ''
            output = iconset / f'icon_{size}x{size}{suffix}.png'
            pixels = str(size * scale)
            subprocess.run(['/usr/bin/sips', '-z', pixels, pixels, master, '--out', output],
                           check=True, stdout=subprocess.DEVNULL)
    subprocess.run(['/usr/bin/iconutil', '-c', 'icns', iconset, '-o', resources / 'AppIcon.icns'],
                   check=True)

    sources = sorted((ROOT / 'native/App').glob('*.swift'))
    subprocess.run(['xcrun', 'swiftc', '-swift-version', '5', '-O', '-parse-as-library',
                    '-target', 'arm64-apple-macos27.0', *sources, '-o', binary], check=True)
    if PREVIEW:
        subprocess.run(['codesign', '--force', '--sign', '-', app], check=True)
        subprocess.run(['codesign', '--verify', '--deep', '--strict', app], check=True)
        return app
    subprocess.run(['/usr/bin/codesign', '--force', '--sign', SIGNING_IDENTITY, app], check=True)
    requirement = (f'identifier "{BUNDLE_ID}" and anchor apple generic '
                   f'and certificate leaf[subject.OU] = "{TEAM_ID}"')
    subprocess.run(['/usr/bin/codesign', '--verify', '--strict', '--deep',
                    '-R', '=' + requirement, app], check=True)
    return app


def publish(candidate):
    if APP.exists():
        # Both bundles are on the same volume. A failed swap leaves APP intact.
        libc = ctypes.CDLL('/usr/lib/libSystem.B.dylib', use_errno=True)
        rename_swap = 0x00000002  # RENAME_SWAP from <sys/stdio.h>
        if libc.renamex_np(os.fsencode(candidate), os.fsencode(APP), rename_swap) != 0:
            error = ctypes.get_errno()
            raise OSError(error, os.strerror(error), APP)
    else:
        candidate.rename(APP)
    if not PREVIEW:
        subprocess.run([LSREGISTER, '-f', APP], check=True)


def main():
    BUILD.mkdir(exist_ok=True)
    if not PREVIEW:
        identities = subprocess.check_output(
            ['/usr/bin/security', 'find-identity', '-v', '-p', 'codesigning'], text=True)
        if SIGNING_IDENTITY not in identities.split():
            raise SystemExit('The configured Apple Development identity is unavailable. '
                             'Check security find-identity -v -p codesigning.')
    with tempfile.TemporaryDirectory(dir=BUILD, prefix='.staging-') as directory:
        candidate = build_bundle(Path(directory))
        if not (BUILD / 'capture-demo').exists():
            subprocess.run([sys.executable, ROOT / 'scripts/make_demo.py', '--capture-demo'],
                           check=True)
        publish(candidate)
    print(APP)


if __name__ == '__main__':
    main()
