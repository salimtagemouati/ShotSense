"""Compile the complete native modules and check quit/export lifecycle transitions."""
from pathlib import Path
import subprocess
import tempfile

root = Path(__file__).resolve().parents[1]
with tempfile.TemporaryDirectory(prefix="shotsense-lifecycle-") as temp:
    binary = Path(temp) / "lifecycle-tests"
    sources = sorted(p for p in (root / "native/App").glob("*.swift") if p.name != "ShotSenseApp.swift")
    subprocess.run(["xcrun", "swiftc", "-swift-version", "5", "-parse-as-library",
                    *map(str, sources), str(root / "tests/LifecycleHarness.swift"),
                    "-o", str(binary)], check=True, timeout=120)
    subprocess.run([str(binary)], check=True, timeout=30)
