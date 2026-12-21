#!/usr/bin/env python3
"""Stage, back up, and reversibly install the daily-use app and matching organizer."""
import argparse
import ctypes
from contextlib import closing
import errno
import fcntl
import hashlib
import json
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
ORGANIZER_MODULES = tuple(sorted(path.name for path in (ROOT / "screenshot_manager").glob("*.py")))
NATIVE_HELPER = "screenshot-helper"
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


def installation_binding():
    if ORGANIZER.is_symlink() or APP.is_symlink():
        raise ValueError("The configured installation is redirected.")
    root = ORGANIZER.resolve(strict=True)
    if any(path.is_symlink() for path in organizer_paths().values()):
        raise ValueError("The installed organizer contains a redirected module or helper.")
    for relative in ("config.json", "state", "state/metadata.sqlite", "state/operation.lock",
                     "app", "app/screenshots", "app/screenshot_manager", "app/native/screenshot-helper"):
        if (root/relative).resolve(strict=True) != root/relative:
            raise ValueError("The organizer installation contains a redirected path.")
    config = json.loads((root / "config.json").read_text())
    if (Path(config["state_dir"]).resolve(strict=True) != root/"state"
            or Path(config["helper"]).resolve(strict=True) != root/"app/native/screenshot-helper"):
        raise ValueError("The organizer state or helper is outside this installation.")
    folder = Path(config["folder"])
    if folder.is_symlink() or not folder.is_dir():
        raise ValueError("The configured screenshot folder is unavailable or redirected.")
    paths = (root, root/"state", root/"state/metadata.sqlite", folder.resolve(strict=True))
    return [[str(path), *identity(path)] for path in paths]


def check_binding(expected):
    if installation_binding() != expected:
        raise ValueError("The organizer, database, or screenshot folder has changed since backup. Inspect before recovery.")


def backup(folder):
    binding = installation_binding()
    verify(APP)
    folder.mkdir(mode=0o700)
    call("/usr/bin/ditto", APP, folder / "ShotSense.app")
    stored = folder / "organizer-files"
    stored.mkdir()
    for name, path in organizer_paths().items():
        if path.exists():
            shutil.copy2(path, stored / name)
    manifest = entry_digests(read_entries({name: stored/name for name in organizer_paths()}))
    (folder / "organizer-manifest.json").write_text(json.dumps(manifest))
    config = ORGANIZER / "config.json"
    shutil.copy2(config, folder / "organizer-config.json")
    shutil.copy2(AGENT, folder / "organizer-agent.plist")
    database = ORGANIZER / "state/metadata.sqlite"
    with closing(sqlite3.connect(database.absolute().as_uri() + "?mode=ro", uri=True, timeout=5)) as live:
        with closing(sqlite3.connect(folder / "metadata.sqlite")) as saved:
            live.backup(saved)
    verify(folder / "ShotSense.app")
    check_binding(binding)
    (folder / "installation.json").write_text(json.dumps(binding))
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
        sync_directory(path.parent)
    finally:
        if os.path.exists(temporary):
            os.unlink(temporary)


def sync_directory(path):
    fd = os.open(path, os.O_RDONLY | os.O_DIRECTORY)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)


def organizer_paths(module=None):
    module = module or MODULE
    return {name: module / name for name in ORGANIZER_MODULES} | {
        NATIVE_HELPER: module.parent / "native" / NATIVE_HELPER}


def read_entries(paths):
    return {name: path.read_bytes() if path.exists() else None for name, path in paths.items()}


def entry_digests(entries):
    return {name: hashlib.sha256(data).hexdigest() if data is not None else None
            for name, data in entries.items()}


def upgrade_entries(bundle):
    upgrade = bundle / "Contents/Resources/OrganizerUpdate"
    entries = {name: (upgrade/name).read_bytes() for name in ORGANIZER_MODULES}
    entries[NATIVE_HELPER] = (bundle/"Contents/Helpers"/NATIVE_HELPER).read_bytes()
    return entries


def confirm_rollback(database, *, supports_corrections=False):
    """Old code cannot safely consume unfinished plans that need the new writer."""
    with closing(sqlite3.connect(database.absolute().as_uri() + "?mode=ro", uri=True)) as db:
        columns = {column[1] for column in db.execute("PRAGMA table_info(journal)")}
        pending = "status='intent'"
        if "mutation_plan" in columns:
            pending += " OR (mutation_plan IS NOT NULL AND status='applied' AND tags_done=0)"
        if db.execute("SELECT 1 FROM journal WHERE " + pending + " LIMIT 1").fetchone():
            raise ValueError("Recover pending ShotSense 0.6.3 journal and Finder tag plans before rollback.")
        if "mutation_plan" in columns and not supports_corrections:
            plans = db.execute(
                "SELECT j.mutation_plan FROM journal j JOIN files f ON f.id=j.file_id "
                "WHERE j.status='applied' AND j.direction='rename' AND j.mutation_plan IS NOT NULL "
                "AND f.current_path=j.target AND f.state!='undone'")
            if any(json.loads(plan)["previous_metadata"] for (plan,) in plans):
                raise ValueError("Undo corrected captures with the current writer before restoring a legacy writer.")
        if "index_return_state" in {column[1] for column in db.execute("PRAGMA table_info(files)")} and db.execute(
            "SELECT 1 FROM files WHERE index_return_state!='' AND state IN ('reindex','oversized') LIMIT 1").fetchone():
            raise ValueError("Finish indexing active ShotSense 0.6.3 revisions before rollback.")


def change_organizer(entries, module=None):
    module = module or MODULE
    paths = organizer_paths(module)
    for name, data in entries.items():
        path = paths[name]
        if data is not None:
            if not path.exists() or path.read_bytes() != data:
                atomic_write(path, data)
        elif path.exists():
            retained = Path(tempfile.mkdtemp(prefix=".shotsense-organizer-", dir=module.parent))
            path.rename(retained / name)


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


def identity(path):
    st = path.lstat()
    return [st.st_dev, st.st_ino, int(st.st_birthtime * 1_000_000_000)]


def restore_or_apply_pair(pair, targets):
    live, staged = (Path(pair[key]) for key in ("live", "staged"))
    current = [identity(live), identity(staged)]
    if current == targets[::-1]:
        swap_bundles(live, staged)
    elif current != targets:
        raise ValueError("Deployment directories have changed since staging. Inspect the preserved pair.")
    if [identity(live), identity(staged)] != targets:
        raise ValueError("Deployment exchange could not be verified.")
    for parent in {live.parent, staged.parent}:
        sync_directory(parent)


def verify_watcher(service):
    deadline = time.monotonic() + 20
    lock = ORGANIZER / "state/operation.lock"
    while time.monotonic() < deadline:
        status = service.status()
        if status["running"] and status["pid"]:
            held = subprocess.run(
                ["/usr/sbin/lsof", "-nP", "-a", "-p", str(status["pid"]), "-Ffl", str(lock)],
                capture_output=True, text=True, timeout=5)
            if held.returncode == 0:
                with lock.open("rb") as probe:
                    try:
                        fcntl.flock(probe, fcntl.LOCK_SH | fcntl.LOCK_NB)
                    except BlockingIOError:
                        return
        time.sleep(.2)
    raise RuntimeError("Organizer watcher did not acquire the library writer lock.")


def complete_deployment(marker, service, *, previous=False):
    record = json.loads(marker.read_text())
    check_binding(record["installation"])
    pairs = record["pairs"]
    if [Path(pair["live"]) for pair in pairs] != [MODULE.parent, APP]:
        raise ValueError("Deployment journal belongs to a different installation.")
    for pair, prefix in zip(pairs, (".daily-writer-", ".shotsense-preserved-")):
        live, staged = Path(pair["live"]), Path(pair["staged"])
        if staged.parent.parent != live.parent or not staged.parent.name.startswith(prefix):
            raise ValueError("Invalid staged deployment path.")
    reverse = previous or record.get("previous", False)
    target, other = ("old", "new") if reverse else ("new", "old")
    app_pair = pairs[-1]
    verify(APP if identity(APP) == app_pair[target] else Path(app_pair["staged"]))
    stop_app(APP)
    with service.stopped_for_operation(restart_after=False), (ORGANIZER / "state/operation.lock").open("rb") as writer_lock:
        fcntl.flock(writer_lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        check_binding(record["installation"])
        for pair in pairs:
            current = [identity(Path(pair["live"])), identity(Path(pair["staged"]))]
            if current not in ([pair["old"], pair["new"]], [pair["new"], pair["old"]]):
                raise ValueError("A deployment directory was replaced. Inspect the preserved pair.")
        writer_pair = pairs[0]
        target_writer = next(path for path in (Path(writer_pair["live"]), Path(writer_pair["staged"]))
                             if identity(path) == writer_pair[target])
        paths = organizer_paths(target_writer / MODULE.name)
        if any(path.is_symlink() for path in paths.values()) or entry_digests(read_entries(paths)) != record["writer_digests"][target]:
            raise ValueError("The selected organizer payload changed since staging.")
        if bool(record["rollback"]) != reverse:
            supports = record["previous_supports_corrections" if reverse else "supports_corrections"]
            confirm_rollback(ORGANIZER / "state/metadata.sqlite", supports_corrections=supports)
        if reverse and not record.get("previous"):
            record["previous"] = True
            atomic_write(marker, json.dumps(record).encode())
        for pair in pairs:
            restore_or_apply_pair(pair, [pair[target], pair[other]])
    if record["loaded"]:
        service.start()
        verify_watcher(service)
    call("/usr/bin/open", "-a", APP)
    marker.unlink()
    sync_directory(marker.parent)


def deployment_service():
    config = ORGANIZER / "config.json"
    settings = json.loads(config.read_text())
    service = Service(config, settings | {"launchagent_plist": str(AGENT)})
    if not service.status()["managed"]:
        raise RuntimeError("The LaunchAgent does not belong to the installed organizer.")
    return service


def deploy(bundle, entries, *, binding, rollback=False):
    check_binding(binding)
    verify(bundle)
    verify(APP)
    service = deployment_service()
    marker = ORGANIZER / "daily-deployment.json"
    if marker.exists():
        raise ValueError("Resume the interrupted deployment with daily_release.py recover.")
    preserved = Path(tempfile.mkdtemp(prefix=".shotsense-preserved-", dir=APP.parent))
    candidate = preserved / "ShotSense.app"
    call("/usr/bin/ditto", bundle, candidate)
    verify(candidate)
    writer = MODULE.parent
    stage = Path(tempfile.mkdtemp(prefix=".daily-writer-", dir=writer.parent)) / "app"
    shutil.copytree(writer, stage, symlinks=True, ignore=shutil.ignore_patterns("__pycache__"))
    change_organizer(entries, stage / MODULE.name)
    call(sys.executable, "-B", stage / "screenshots", "--help", stdout=subprocess.DEVNULL)
    pairs = [dict(live=str(live), staged=str(staged), old=identity(live), new=identity(staged))
             for live, staged in ((writer, stage), (APP, candidate))]
    def supports_corrections(module):
        # Unknown writer revisions must finish reversible corrections before a downgrade.
        trusted = ROOT / "screenshot_manager"
        return all((module / name).is_file() and (module / name).read_bytes() == (trusted / name).read_bytes()
                   for name in (ENGINE, "mutations.py"))
    supports = supports_corrections(stage / MODULE.name)
    if rollback:
        confirm_rollback(ORGANIZER / "state/metadata.sqlite", supports_corrections=supports)
    manifest = {"old": entry_digests(read_entries(organizer_paths())), "new": entry_digests(entries)}
    record = dict(pairs=pairs, installation=binding, writer_digests=manifest, loaded=service.status()["loaded"], rollback=rollback,
                  supports_corrections=supports, previous_supports_corrections=supports_corrections(MODULE))
    atomic_write(marker, json.dumps(record).encode())
    complete_deployment(marker, service)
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
    recovery = command.add_parser("recover", help="Finish an interrupted signed app and organizer deployment")
    recovery.add_argument("--previous", action="store_true", help="Return both components to their prior version")
    args = parser.parse_args()
    if args.command == "verify-organizer":
        call(sys.executable, "-B", MODULE.parent / "screenshots", "--help", stdout=subprocess.DEVNULL)
        print("Installed organizer imports successfully.")
        return
    with (ORGANIZER / "update.lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        if (ORGANIZER / "update-in-progress.json").exists():
            raise ValueError("Recover the interrupted organizer update before a daily release operation.")
        marker = ORGANIZER / "daily-deployment.json"
        if args.command == "recover":
            if marker.exists():
                complete_deployment(marker, deployment_service(), previous=args.previous)
            return
        if marker.exists():
            raise ValueError("Resume the interrupted deployment with daily_release.py recover.")
        run_command(args)


def run_command(args):
    if args.command == "backup":
        backup(args.folder)
    elif args.command == "install":
        verify(args.bundle)
        entries = upgrade_entries(args.bundle)
        if not organizer_paths()[NATIVE_HELPER].is_file():
            raise ValueError("The installed organizer helper path could not be verified.")
        backup(args.backup)
        deploy(args.bundle.resolve(), entries, binding=json.loads((args.backup / "installation.json").read_text()))
    else:
        stored = args.folder/"organizer-files"
        manifest = args.folder / "organizer-manifest.json"
        if not stored.is_dir() or not manifest.is_file() or set(json.loads(manifest.read_text())) != set(organizer_paths()):
            raise ValueError("Use the complete backup made by this ShotSense installation.")
        entries = read_entries({name: stored/name for name in organizer_paths()})
        digests = entry_digests(entries)
        if digests != json.loads(manifest.read_text()):
            raise ValueError("Organizer backup failed its integrity check.")
        deploy(args.folder/"ShotSense.app", entries, rollback=True,
               binding=json.loads((args.folder / "installation.json").read_text()))


if __name__ == "__main__":
    main()
