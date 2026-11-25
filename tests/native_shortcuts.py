#!/usr/bin/env python3
"""Verify native hotkey registration and dispatch without synthesizing user input."""
from pathlib import Path
import subprocess
import tempfile

root = Path(__file__).resolve().parents[1]
with tempfile.TemporaryDirectory(prefix="shotsense-shortcuts-") as temporary:
    binary = Path(temporary) / "shortcut-tests"
    subprocess.run(["xcrun", "swiftc", "-swift-version", "5", "-parse-as-library",
                    str(root / "native/App/CaptureShortcuts.swift"),
                    str(root / "tests/CaptureShortcutsHarness.swift"), "-o", str(binary)],
                   check=True, timeout=120)
    subprocess.run([str(binary)], check=True, timeout=30)
