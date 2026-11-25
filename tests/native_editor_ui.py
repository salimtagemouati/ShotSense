"""Build a separately identified Apple Development-signed GUI fixture with synthetic images."""
import argparse
from pathlib import Path
import plistlib
import shutil
import subprocess
import tempfile

root = Path(__file__).resolve().parents[1]
parser = argparse.ArgumentParser()
parser.add_argument("output", type=Path)
parser.add_argument("--interactive", action="store_true")
args = parser.parse_args()
output = args.output.resolve()
output.mkdir(parents=True, exist_ok=True)

with tempfile.TemporaryDirectory(prefix="shotsense-editor-gui-") as temporary:
    app = Path(temporary) / "ShotSense Editor QA.app"
    binary = app / "Contents/MacOS/EditorQA"
    binary.parent.mkdir(parents=True)
    (app / "Contents/Info.plist").write_bytes(plistlib.dumps(dict(
        CFBundleIdentifier="local.shotsense.annotation.qa", CFBundleExecutable=binary.name,
        CFBundleName="ShotSense Editor QA", CFBundlePackageType="APPL")))
    sources = sorted(path for path in (root / "native/App").glob("*.swift") if path.name != "ShotSenseApp.swift")
    subprocess.run(["xcrun", "swiftc", "-swift-version", "5", "-O", "-parse-as-library",
                    "-target", "arm64-apple-macos27.0", *sources, root / "tests/AnnotationInteractionHarness.swift",
                    "-o", binary], check=True, timeout=120)
    subprocess.run(["codesign", "--force", "--sign", "15A5630018D8A972C56B607DD8D195423AA88159", app], check=True)
    subprocess.run(["codesign", "--verify", "--strict", app], check=True)
    if args.interactive:
        print(app, flush=True)
        subprocess.run(["open", "-n", "-W", app, "--args", output, "--interactive"], check=True, timeout=600)
    else:
        for theme in ("dark", "light"):
            run = Path(temporary) / theme
            run.mkdir()
            option = ["--light"] if theme == "light" else []
            subprocess.run(["open", "-n", "-W", app, "--args", run, *option], check=True, timeout=45)
            outcome = (run / "result.txt").read_text()
            if not outcome.startswith("PASS "):
                raise SystemExit(outcome)
            for image in run.glob("*.png"):
                shutil.copy2(image, output)
            print(f"{theme}: {outcome}")
