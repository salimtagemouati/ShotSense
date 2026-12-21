"""Full-screen status menu QA with a separate foreground surface and identifiable status item."""
import os
from pathlib import Path
import plistlib
import subprocess
import time


def wait_for(path, process, seconds=15):
    deadline = time.monotonic()+seconds
    while not path.exists():
        if process.poll() is not None or time.monotonic()>deadline:
            raise RuntimeError('QA surface did not become ready')
        time.sleep(.05)


def verify(root,base,app,binary):
    surface = base.parent/'Synthetic Fullscreen QA.app'
    executable = surface/'Contents/MacOS/Surface'
    executable.parent.mkdir(parents=True)
    (surface/'Contents/Info.plist').write_bytes(plistlib.dumps(dict(CFBundleIdentifier='local.shotsense.qa.fullscreen-surface',
        CFBundleExecutable='Surface',CFBundleName='Synthetic Fullscreen QA',CFBundlePackageType='APPL')))
    source = base/'Surface.swift'
    source.write_text('''import AppKit
let app = NSApplication.shared
app.setActivationPolicy(.regular)
let window = NSWindow(contentRect:NSRect(x:140,y:200,width:900,height:600),styleMask:[.titled,.closable,.resizable],
                      backing:.buffered,defer:false)
window.title = "Synthetic Fullscreen QA"
window.collectionBehavior = [.fullScreenPrimary]
window.makeKeyAndOrderFront(nil)
app.activate()
let marker = URL(fileURLWithPath: CommandLine.arguments[1])
let observer = NotificationCenter.default.addObserver(forName: NSWindow.didEnterFullScreenNotification,object:window,queue:.main) { _ in
    try? Data().write(to:marker)
}
DispatchQueue.main.asyncAfter(deadline:.now()+0.25) { window.toggleFullScreen(nil) }
app.run()
''')
    subprocess.run(['xcrun','swiftc',source,'-o',executable],check=True)
    subprocess.run(['codesign','--force','--sign','-',surface],check=True)
    with subprocess.Popen([binary,'--fixture','--fullscreen']) as qa:
        try:
            wait_for(base/'menu-ready',qa)
            with subprocess.Popen([executable,base/'surface-ready']) as foreground:
                try:
                    wait_for(base/'surface-ready',foreground)
                    env = dict(os.environ,SHOTSENSE_TEST_BUNDLE=str(app),SHOTSENSE_TEST_STATUS_LABEL='ShotSense QA Capture')
                    subprocess.run(['xcrun','swift',root/'tests/status_menu_click.swift'],check=True,env=env,timeout=18)
                finally:
                    foreground.terminate()
            (base/'menu-complete').touch()
            if qa.wait(timeout=5):
                raise RuntimeError('QA process failed')
        finally:
            if qa.poll() is None:
                qa.terminate()
