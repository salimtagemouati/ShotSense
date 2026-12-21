"""Build a separate signed personal staging candidate. Run with the packaging venv's Python."""
import argparse
from pathlib import Path
import importlib.metadata
import os
import plistlib
import sysconfig
import shutil
import subprocess
import sys
import tempfile

import build_app
from daily_release import ORGANIZER_MODULES


def main():
    root=build_app.ROOT
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--output", type=Path, default=build_app.BUILD / "0.6.4-staging",
                        help="Destination directory for a new signed staging app")
    output = parser.parse_args().output.resolve()
    output.mkdir(parents=True, exist_ok=True)
    destination = output / "ShotSense.app"
    if destination.exists() or destination.is_symlink():
        parser.error(f"A candidate already exists at {destination}. Choose a new output directory.")
    with tempfile.TemporaryDirectory(dir=output,prefix='.package-') as temp:
        work=Path(temp)
        app=build_app.build_bundle(work)
        contents=app/'Contents'
        helpers=contents/'Helpers'
        helpers.mkdir()
        dist=work/'dist'
        subprocess.run([sys.executable,'-m','PyInstaller','--noconfirm','--clean','--windowed',
                        '--onedir','--name','ShotSenseOrganizer','--osx-bundle-identifier',
                        build_app.BUNDLE_ID+'.organizer','--codesign-identity',build_app.SIGNING_IDENTITY,
                        '--paths',root,'--workpath',work/'freeze','--distpath',dist,'--specpath',work,
                        root/'scripts/bundled_backend.py'],cwd=work,check=True,
                       env=os.environ | {'PYINSTALLER_CONFIG_DIR':str(work/'pyinstaller-cache')})
        shutil.move(dist/'ShotSenseOrganizer.app',helpers/'ShotSenseOrganizer.app')
        native=helpers/'screenshot-helper'
        subprocess.run(['xcrun','swiftc','-swift-version','5','-O','-parse-as-library',
                        '-target','arm64-apple-macos27.0',root/'native/Helper.swift','-o',native],check=True)
        subprocess.run(['codesign','--force','--sign',build_app.SIGNING_IDENTITY,native],check=True)
        shutil.rmtree(contents/'Resources/backend')
        upgrade = contents/'Resources/OrganizerUpdate'
        upgrade.mkdir()
        for name in ORGANIZER_MODULES:
            shutil.copy2(root/'screenshot_manager'/name,upgrade/name)
        # Notices for the CPython/Homebrew runtime used by this build recipe.
        notices = contents / 'Resources' / 'Licenses'
        notices.mkdir()
        shutil.copyfile(Path(sysconfig.get_path('stdlib'))/'LICENSE.txt', notices/'Python.txt')
        freezer = importlib.metadata.distribution('pyinstaller')
        license_file = next(path for path in freezer.files if str(path).endswith('/licenses/COPYING.txt'))
        shutil.copyfile(freezer.locate_file(license_file), notices/'PyInstaller.txt')
        for formula, files in [('openssl@3', ['LICENSE.txt']), ('mpdecimal', ['COPYRIGHT.txt']), ('xz', ['COPYING', 'COPYING.0BSD'])]:
            prefix = Path(subprocess.check_output(['brew', '--prefix', formula], text=True).strip())
            for file in files:
                shutil.copyfile(prefix/file, notices/f'{formula}-{file}')
        (notices/'SQLite.txt').write_text('SQLite is in the public domain. https://sqlite.org/copyright.html\n')
        info=contents/'Info.plist'
        values=plistlib.loads(info.read_bytes())
        del values['ShotSensePython'],values['ShotSensePreviewConfig']
        values['ShotSenseBundledOrganizer']=True
        info.write_bytes(plistlib.dumps(values))
        subprocess.run(['codesign','--force','--sign',build_app.SIGNING_IDENTITY,app],check=True)
        subprocess.run(['codesign','--verify','--strict','--deep',app],check=True)
        # Reserve the path without replacing a previous release or changing LaunchServices.
        destination.mkdir()
        app.rename(destination)
        print(destination)


if __name__=='__main__':
    main()
