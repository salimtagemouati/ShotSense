"""Render synthetic window captures through every background and padding choice."""
from pathlib import Path
import subprocess
import tempfile

root = Path(__file__).resolve().parents[1]
with tempfile.TemporaryDirectory(prefix="shotsense-window-style-") as temp:
    binary = Path(temp) / "window-style-tests"
    sources = sorted(path for path in (root / "native/App").glob("*.swift") if path.name != "ShotSenseApp.swift")
    subprocess.run(["xcrun", "swiftc", "-swift-version", "5", "-parse-as-library", *map(str, sources),
                    str(root / "tests/WindowStyleHarness.swift"), "-o", str(binary)], check=True, timeout=300)
    subprocess.run([str(binary)], check=True, timeout=60)
