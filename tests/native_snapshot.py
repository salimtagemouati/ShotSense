#!/usr/bin/env python3
"""Compile/run the real native snapshot/export code with synthetic temporary PNGs."""
from pathlib import Path
import subprocess
import tempfile

root = Path(__file__).resolve().parents[1]
with tempfile.TemporaryDirectory(prefix='shotsense-native-tests-') as temporary:
    binary = Path(temporary) / 'snapshot-tests'
    subprocess.run([
        'xcrun', 'swiftc', '-swift-version', '5', '-O', '-parse-as-library',
        str(root / 'native/App/CaptureSnapshot.swift'), str(root / 'tests/SnapshotHarness.swift'),
        '-o', str(binary),
    ], check=True, timeout=120)
    subprocess.run([str(binary)], check=True, timeout=30)
