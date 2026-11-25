"""Build and run synthetic scroll stitching and GIF regressions on macOS."""
from pathlib import Path
import os
import plistlib
import subprocess
import sys
import tempfile

root = Path(__file__).resolve().parents[1]
with tempfile.TemporaryDirectory(prefix="shotsense-extended-capture-") as folder:
    if "--live" in sys.argv:
        contents = Path(folder) / "ShotSense Capture QA.app" / "Contents"
        binary = contents / "MacOS" / "Harness"
        binary.parent.mkdir(parents=True)
        (contents / "Info.plist").write_bytes(plistlib.dumps(dict(
            CFBundleIdentifier="local.shotsense.capture.qa", CFBundleExecutable=binary.name,
            CFBundleName="ShotSense Capture QA", CFBundlePackageType="APPL", LSUIElement=True,
        )))
    else:
        binary = Path(folder) / "harness"
    sources = sorted(p for p in (root / "native/App").glob("*.swift") if p.name != "ShotSenseApp.swift")
    subprocess.run(
        ["xcrun", "swiftc", "-O", "-swift-version", "5", "-parse-as-library", *sources,
         root / "tests/ExtendedCaptureHarness.swift", "-o", binary],
        check=True,
    )
    env = dict(os.environ, SWIFT_BACKTRACE="enable=no")
    if "--live" in sys.argv:
        sys.path.insert(0, str(root / "scripts"))
        from build_app import SIGNING_IDENTITY
        subprocess.run(["codesign", "--force", "--sign", SIGNING_IDENTITY, contents.parent], check=True)
    subprocess.run([binary, *sys.argv[1:]], check=True, timeout=45, env=env)
