"""Check shotsense:// parsing with synthetic URLs; no capture is dispatched."""
from pathlib import Path
import subprocess
import tempfile

root = Path(__file__).resolve().parents[1]
with tempfile.TemporaryDirectory(prefix="shotsense-url-") as temp:
    binary = Path(temp) / "url-tests"
    sources = sorted(path for path in (root / "native/App").glob("*.swift") if path.name != "ShotSenseApp.swift")
    subprocess.run(["xcrun", "swiftc", "-swift-version", "5", "-parse-as-library", *map(str, sources),
                    str(root / "tests/AutomationURLHarness.swift"), "-o", str(binary)], check=True, timeout=300)
    subprocess.run([str(binary)], check=True, timeout=30)
