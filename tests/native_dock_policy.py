"""Check that ShotSense shows a Dock icon only while a regular window is open, unless Show in Dock is on."""
from pathlib import Path
import subprocess
import tempfile

root = Path(__file__).resolve().parents[1]
with tempfile.TemporaryDirectory(prefix="shotsense-dock-policy-") as folder:
    binary = Path(folder) / "dock-policy-tests"
    sources = sorted(p for p in (root / "native/App").glob("*.swift") if p.name != "ShotSenseApp.swift")
    subprocess.run(["xcrun", "swiftc", "-swift-version", "5", "-parse-as-library", *sources,
                    root / "tests/DockPolicyHarness.swift", "-o", binary], check=True, timeout=300)
    subprocess.run([binary], check=True, timeout=30)
