"""Exercise deferred exports with synthetic pixels, or benchmark the same fixtures on two revisions."""
import argparse
from pathlib import Path
import subprocess
import tempfile

root = Path(__file__).resolve().parents[1]
parser = argparse.ArgumentParser()
parser.add_argument("--benchmark", action="store_true")
parser.add_argument("--baseline", type=Path, help="Baseline native/App source directory")
args = parser.parse_args()
sources = sorted(path for path in (args.baseline or root / "native/App").glob("*.swift") if path.name != "ShotSenseApp.swift")
with tempfile.TemporaryDirectory(prefix="shotsense-editor-export-") as temporary:
    binary = Path(temporary) / "editor-export-tests"
    defines = ["-D", "BASELINE_EXPORT"] if args.baseline else []
    subprocess.run(["xcrun", "swiftc", "-swift-version", "5", "-O", "-parse-as-library",
                    "-target", "arm64-apple-macos27.0", *defines, *sources, root / "tests/AnnotationExportHarness.swift",
                    "-o", binary], check=True, timeout=120)
    subprocess.run([binary, temporary, *(["--benchmark"] if args.benchmark or args.baseline else [])],
                   check=True, timeout=120)
