#!/usr/bin/env python3
"""Build/re-sign and warm one non-private real-content fixture. No installation."""
from pathlib import Path
import subprocess
import sys
root=Path(__file__).resolve().parents[1];sys.path.insert(0,str(root))
from screenshot_manager.native import Native,warmup
helper=root/'native/screenshot-helper'
subprocess.run(['xcrun','swiftc','-swift-version','5','-O','-parse-as-library',
                '-target','arm64-apple-macos27.0',str(root/'native/Helper.swift'),'-o',str(helper)],check=True)
subprocess.run(['/usr/bin/codesign','--force','--sign','-',str(helper)],check=True)
fixture=Path.home()/'Documents/screenshot-warmup.png'
if not fixture.exists():fixture=Path.home()/'Library/Application Support/ScreenshotManager/fixtures/screenshot-warmup.png'
warmup(Native({'helper':str(helper),'ocr_long_side':0,'ocr_profile':'pinned','warmup_fixture':str(fixture),'ocr_timeout':150}),180)
