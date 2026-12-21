"""Verify Quick Access with synthetic images. Pass --finder for real, automated Finder drops."""
from pathlib import Path
import plistlib
import subprocess
import sys
import tempfile

root = Path(__file__).resolve().parents[1]
with tempfile.TemporaryDirectory(prefix="shotsense-quick-access-") as scratch:
    folder = Path(scratch)
    bundle = folder / "Quick Access QA.app"
    contents = bundle / "Contents"
    binary = contents / "MacOS" / "QuickAccessQA"
    binary.parent.mkdir(parents=True)
    (contents / "Info.plist").write_bytes(plistlib.dumps({
        "CFBundleIdentifier": "local.shotsense.qa.quickaccess", "CFBundleExecutable": binary.name,
        "CFBundleName": "Quick Access QA", "CFBundlePackageType": "APPL", "LSUIElement": True,
    }))
    sources = sorted(path for path in (root / "native/App").glob("*.swift") if path.name != "ShotSenseApp.swift")
    subprocess.run(["xcrun", "swiftc", "-swift-version", "5", "-parse-as-library", *sources,
                    root / "tests/QuickAccessWorkflowHarness.swift", "-o", binary], check=True, timeout=150)
    subprocess.run(["codesign", "--force", "--sign", "-", bundle], check=True)
    subprocess.run([binary, folder, *sys.argv[1:]], check=True, timeout=90)
