"""Scan a disposable folder of synthetic recordings; ~/Movies is never read."""
from pathlib import Path
import subprocess
import tempfile

root = Path(__file__).resolve().parents[1]
with tempfile.TemporaryDirectory(prefix="shotsense-recording-library-") as temp:
    binary = Path(temp) / "recording-library-tests"
    sources = sorted(path for path in (root / "native/App").glob("*.swift") if path.name != "ShotSenseApp.swift")
    subprocess.run(["xcrun", "swiftc", "-swift-version", "5", "-parse-as-library", *map(str, sources),
                    str(root / "tests/RecordingLibraryHarness.swift"), "-o", str(binary)], check=True, timeout=300)
    subprocess.run([str(binary)], check=True, timeout=30)
