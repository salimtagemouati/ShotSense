"""Exercise preview geometry and drag representations with synthetic local images."""
from pathlib import Path
import subprocess
import tempfile

root = Path(__file__).resolve().parents[1]
with tempfile.TemporaryDirectory(prefix="shotsense-overlay-tests-") as temp:
    binary = Path(temp) / "overlay-tests"
    sources = [root / "native/App" / (name + ".swift") for name in (
        "AppLifecycle", "Models", "AnnotationDocument", "AnnotationExport", "AnnotationEditor", "CaptureSnapshot", "QuickActions", "CaptureOverlay")]
    subprocess.run(["xcrun", "swiftc", "-swift-version", "5", "-parse-as-library", *map(str, sources),
                    str(root / "tests/OverlayHarness.swift"), "-o", str(binary)], check=True, timeout=120)
    subprocess.run([str(binary)], check=True, timeout=30)
