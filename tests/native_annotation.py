"""Run production rendering code against synthetic pixels; no screen access."""
from pathlib import Path
import subprocess,tempfile
root=Path(__file__).resolve().parents[1]
with tempfile.TemporaryDirectory(prefix='shotsense-annotation-tests-') as temp:
 binary=Path(temp)/'annotation-tests'
 subprocess.run(['xcrun','swiftc','-swift-version','5','-parse-as-library',str(root/'native/App/AnnotationDocument.swift'),str(root/'native/App/AnnotationEffects.swift'),str(root/'tests/AnnotationHarness.swift'),'-o',str(binary)],check=True,timeout=120)
 subprocess.run([str(binary),str(root/'reports/evolution-redaction-fixture.png')],check=True,timeout=30)
