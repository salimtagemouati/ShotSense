"""Race the same logical app lease from two executable paths."""
from pathlib import Path
import shutil
import subprocess
import tempfile

root = Path(__file__).resolve().parents[1]
with tempfile.TemporaryDirectory(prefix="shotsense-instances-") as folder:
    folder = Path(folder)
    source = folder / "Harness.swift"
    source.write_text("""
import Foundation
@main enum Harness {
    static func main() throws {
        let directory = URL(fileURLWithPath: CommandLine.arguments[1])
        let lease = try SingleInstanceLease.acquire(in: directory, identifier: "local.shotsense.fixture")
        guard let lease else { exit(3) }
        print("READY")
        fflush(stdout)
        withExtendedLifetime(lease) { _ = readLine() }
    }
}
""")
    first, other = folder / "first", folder / "second"
    subprocess.run(["xcrun", "swiftc", "-swift-version", "5", "-parse-as-library",
                    root / "native/App/SingleInstance.swift", source, "-o", first], check=True, timeout=60)
    shutil.copy2(first, other)
    lock = folder / "locks"
    with subprocess.Popen([first, lock], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True) as active:
        try:
            assert active.stdout.readline().strip() == "READY"
            assert subprocess.run([other, lock], timeout=5).returncode == 3
        finally:
            active.communicate("exit\n", timeout=5)
    assert subprocess.run([other, lock], input="exit\n", text=True, capture_output=True, timeout=5).returncode == 0
print("PASS: competing bundle paths share one lease and the next launch can recover it after quit")
