"""Render only synthetic ShotSense surfaces in a temporary accessory process."""
from pathlib import Path
import subprocess
import sys
import tempfile

root = Path(__file__).resolve().parents[1]
output = Path(sys.argv[1]).resolve()
output.mkdir(parents=True, exist_ok=True)
with tempfile.TemporaryDirectory(prefix="shotsense-daily-ui-") as folder:
    binary = Path(folder) / "harness"
    sources = sorted(path for path in (root / "native/App").glob("*.swift") if path.name != "ShotSenseApp.swift")
    subprocess.run(["xcrun", "swiftc", "-O", "-swift-version", "5", "-parse-as-library",
                    *sources, root / "tests/DailyUIHarness.swift", "-o", binary], check=True, timeout=100)
    subprocess.run([binary, output], check=True, timeout=20)
