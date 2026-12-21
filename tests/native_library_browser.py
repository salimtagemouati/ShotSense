"""Compile the Library browser helpers with a synthetic-data harness and run it."""
from pathlib import Path
import subprocess
import tempfile

root = Path(__file__).resolve().parents[1]
with tempfile.TemporaryDirectory(prefix="shotsense-library-browser-") as folder:
    binary = Path(folder) / "library-browser-tests"
    sources = sorted(p for p in (root / "native/App").glob("*.swift") if p.name != "ShotSenseApp.swift")
    subprocess.run(["xcrun", "swiftc", "-swift-version", "5", "-parse-as-library", *sources,
                    root / "tests/LibraryBrowserHarness.swift", "-o", binary], check=True, timeout=300)
    subprocess.run([binary], check=True, timeout=30)
