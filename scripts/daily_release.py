#!/usr/bin/env python3
"""Stage, back up, and reversibly install the daily-use app and provenance patch."""
import argparse
import ctypes
import errno
import os
import shutil
import sqlite3
import stat
import subprocess
import sys
import tempfile
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT))
from screenshot_manager.lifecycle import Service

HOME = Path.home()
APP = HOME / "Applications/ShotSense.app"
ORGANIZER = HOME / "Library/Application Support/ScreenshotManager"
MODULE = ORGANIZER / "app/screenshot_manager"
AGENT = HOME / "Library/LaunchAgents/local.screenshot-manager.plist"
IDENTITY = 'identifier "local.shotsense.library.staging" and anchor apple generic and certificate leaf[subject.OU] = "497VKRWC9S"'
PROVENANCE = "capture_provenance.py"
ENGINE = "engine.py"
QUIT = """
import AppKit
let path = CommandLine.arguments.last!
for app in NSRunningApplication.runningApplications(withBundleIdentifier: "local.shotsense.library.staging") {
    if app.bundleURL?.resolvingSymlinksInPath().path == path && !app.isTerminated {
        if !app.terminate() { exit(2) }
    }
}
"""


def call(*args, **options):
    return subprocess.run(args, check=True, timeout=45, **options)


def verify(bundle):
    call("/usr/bin/codesign", "--verify", "--deep", "--strict", "-R", "=" + IDENTITY, bundle)


def patched_engine(engine):
    import_line = "from .app_history import AppHistory\n"
    new_import = "from .capture_provenance import apply_capture_context\n"
    anchor = "        chosen=trace['chosen_app'];source=trace['chosen_source']\n"
    inserted = "        trace=apply_capture_context(trace,path,st,state)\n"
    if engine.count(new_import) == engine.count(inserted) == 1:
        return engine
    if engine.count(import_line) != 1 or engine.count(anchor) != 1 or new_import in engine or inserted in engine:
        raise ValueError("Organizer source differs from the supported installed version.")
    return engine.replace(import_line, import_line + new_import).replace(anchor, inserted + anchor)


def backup(folder):
    verify(APP)
    folder.mkdir(mode=0o700)
    call("/usr/bin/ditto", APP, folder / "ShotSense.app")
    for name in (ENGINE, PROVENANCE):
        if (MODULE / name).exists():
            shutil.copy2(MODULE / name, folder / name)
    config = ORGANIZER / "config.json"
    shutil.copy2(config, folder / "organizer-config.json")
    shutil.copy2(AGENT, folder / "organizer-agent.plist")
    database = ORGANIZER / "state/metadata.sqlite"
    with sqlite3.connect(database.absolute().as_uri() + "?mode=ro", uri=True, timeout=5) as live:
        with sqlite3.connect(folder / "metadata.sqlite") as saved:
            live.backup(saved)
    verify(folder / "ShotSense.app")
    print(f"Backup: {folder}")


def atomic_write(path, data):
    fd, temporary = tempfile.mkstemp(prefix=".shotsense-", dir=path.parent)
    try:
        if path.exists():
            os.fchmod(fd, stat.S_IMODE(path.stat().st_mode))
        with os.fdopen(fd, "wb") as stream:
            stream.write(data)
            stream.flush()
            os.fsync(stream.fileno())
        os.replace(temporary, path)
    finally:
        if os.path.exists(temporary):
            os.unlink(temporary)


def change_organizer(engine, provenance, service):
    path = MODULE / PROVENANCE
    if (MODULE / ENGINE).read_bytes() == engine and (not path.exists() if provenance is None else
                                                     path.exists() and path.read_bytes() == provenance):
        return
    with service.stopped_for_operation():
        if provenance is not None:
            atomic_write(path, provenance)
        atomic_write(MODULE / ENGINE, engine)
        if provenance is None and path.exists():
            retained = Path(tempfile.mkdtemp(prefix=".shotsense-provenance-", dir=MODULE.parent))
            path.rename(retained / PROVENANCE)


def stop_app(bundle):
    bundle = bundle.resolve()
    def running():
        output = subprocess.check_output(["/bin/ps", "-axo", "comm="], text=True, timeout=5)
        return str(bundle / "Contents/MacOS/ShotSense") in (line.strip() for line in output.splitlines())
    if running():
        call("/usr/bin/xcrun", "swift", "-", str(bundle), input=QUIT, text=True)
    deadline = time.monotonic() + 12
    while running() and time.monotonic() < deadline:
        time.sleep(0.15)
    if running():
        raise RuntimeError("ShotSense is still open. Finish any export or draft and quit it before retrying.")


def swap_bundles(left, right):
    rename = ctypes.CDLL("/usr/lib/libSystem.B.dylib", use_errno=True).renamex_np
    rename.argtypes = [ctypes.c_char_p, ctypes.c_char_p, ctypes.c_uint32]
    if rename(os.fsencode(left), os.fsencode(right), 0x2) != 0:  # RENAME_SWAP
        code = ctypes.get_errno() or errno.EIO
        raise OSError(code, os.strerror(code))


def deploy(bundle, engine, provenance):
    verify(bundle)
    verify(APP)
    service = Service(ORGANIZER / "config.json", {"launchagent_plist": str(AGENT)})
    state = service.status()
    if not state["managed"]:
        raise RuntimeError("The LaunchAgent does not belong to the installed organizer.")
    prior_engine = (MODULE / ENGINE).read_bytes()
    prior_module = (MODULE / PROVENANCE).read_bytes() if (MODULE / PROVENANCE).exists() else None
    preserved = Path(tempfile.mkdtemp(prefix=".shotsense-preserved-", dir=APP.parent))
    candidate = preserved / "ShotSense.app"
    call("/usr/bin/ditto", bundle, candidate)
    verify(candidate)
    stop_app(bundle)
    stop_app(APP)
    swapped = False
    try:
        swap_bundles(APP, candidate)
        swapped = True
        change_organizer(engine, provenance, service)
        call("/usr/bin/open", "-a", APP)
    except BaseException:
        if swapped:
            swap_bundles(APP, candidate)
            try:
                change_organizer(prior_engine, prior_module, service)
                if state["loaded"] and not service.status()["loaded"]:
                    service.start()
            finally:
                call("/usr/bin/open", "-a", APP)
        raise
    # Keep the displaced signed app, even after a successful rollback.
    print(f"Preserved the prior app at {candidate}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    command = parser.add_subparsers(dest="command", required=True)
    save = command.add_parser("backup")
    save.add_argument("folder", type=Path)
    install = command.add_parser("install")
    install.add_argument("bundle", type=Path)
    install.add_argument("--backup", required=True, type=Path)
    install.add_argument("--apply", required=True, action="store_true")
    undo = command.add_parser("rollback")
    undo.add_argument("folder", type=Path)
    command.add_parser("verify-organizer")
    args = parser.parse_args()
    if args.command == "backup":
        backup(args.folder)
    elif args.command == "verify-organizer":
        compile(patched_engine((MODULE / ENGINE).read_text()), str(MODULE / ENGINE), "exec")
        print("Installed organizer supports the provenance patch. Database schema is untouched.")
    elif args.command == "install":
        engine = patched_engine((MODULE / ENGINE).read_text()).encode()
        provenance = (ROOT / "screenshot_manager" / PROVENANCE).read_bytes()
        backup(args.backup)
        deploy(args.bundle.resolve(), engine, provenance)
    else:
        prior = args.folder / PROVENANCE
        deploy(args.folder / "ShotSense.app", (args.folder / ENGINE).read_bytes(),
               prior.read_bytes() if prior.exists() else None)


if __name__ == "__main__":
    main()
