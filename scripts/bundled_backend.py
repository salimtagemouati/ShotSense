"""Entrypoint for the embedded personal staging organizer."""
import json
import os
from pathlib import Path
import sys
import tempfile
from screenshot_manager.cli import main
from screenshot_manager.engine import DEFAULTS, Store


def prepare(config):
    base = Path.home() / 'Library/Application Support/local.shotsense.library.staging/Library'
    if config != base / 'config.json' or not os.environ.get('SHOTSENSE_STAGING_HELPER'):
        raise ValueError('First launch requires the private staging library')
    if base.resolve() != base:
        raise ValueError('The staging library path contains a symbolic link')
    if config.is_file():
        return
    if base.exists():
        raise ValueError('An existing staging folder has no configuration')
    base.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
    # Publish the config, empty folder and initialized SQLite database together.
    with tempfile.TemporaryDirectory(dir=base.parent) as scratch:
        candidate = Path(scratch) / 'Library'
        folder = candidate / 'Screenshots'
        folder.mkdir(parents=True)
        settings = DEFAULTS | dict(folder=str(base/'Screenshots'), state_dir=str(base/'state'),
            helper='screenshot-helper', foundation_models=False,
            launchagent_label='local.screenshot-manager.personal-staging',
            launchagent_plist=str(base/'uninstalled.plist'))
        store = Store(settings | dict(folder=str(folder),state_dir=str(candidate/'state')))
        try:
            store.baseline()
            # The private database moves with its empty folder in the atomic publish.
            store.set_setting('folder', settings['folder'])
            key, _ = json.loads(store.setting('mutation_root'))
            store.set_setting('mutation_root', json.dumps([key, settings['folder']]))
        finally:
            store.close()
        (candidate/'config.json').write_text(json.dumps(settings,indent=2))
        try: candidate.rename(base)
        except OSError:
            if not config.is_file(): raise


if __name__ == '__main__':
    if len(sys.argv)==4 and sys.argv[1]=='--config' and sys.argv[3]=='prepare-staging':
        prepare(Path(sys.argv[2]))
    else:
        raise SystemExit(main())
