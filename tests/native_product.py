"""Compile the native feature modules together and exercise non-UI behavior."""
from pathlib import Path
import subprocess,tempfile
root=Path(__file__).resolve().parents[1]
with tempfile.TemporaryDirectory(prefix='shotsense-product-tests-') as temp:
 binary=Path(temp)/'product-tests'
 sources=sorted(p for p in (root/'native/App').glob('*.swift') if p.name!='ShotSenseApp.swift')
 subprocess.run(['xcrun','swiftc','-swift-version','5','-parse-as-library',*map(str,sources),str(root/'tests/NativeProductHarness.swift'),'-o',str(binary)],check=True,timeout=120)
 subprocess.run([str(binary)],check=True,timeout=30)
