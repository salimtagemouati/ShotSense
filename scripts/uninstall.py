#!/usr/bin/env python3
"""Uninstall the owned app only. Retain metadata/history and all screenshots."""
import argparse
import json
import os
import shutil
import subprocess
from pathlib import Path
LABEL='local.screenshot-manager'
def main():
    p=argparse.ArgumentParser();p.add_argument('--apply',action='store_true');a=p.parse_args()
    base=Path.home()/'Library/Application Support/ScreenshotManager';app=base/'app';cli=Path.home()/'.local/bin/screenshots';plist=Path.home()/f'Library/LaunchAgents/{LABEL}.plist'
    print(json.dumps({'remove':[str(app),str(cli),str(plist)],'retain':str(base/'state')},indent=2))
    if not a.apply:return
    # Verify ownership through the installed launch command and CLI signature before removal.
    if cli.exists() and str(app) not in cli.read_text():raise SystemExit('CLI is not owned by ScreenshotManager; aborting.')
    if plist.exists():
        import plistlib
        job=plistlib.loads(plist.read_bytes())
        if job.get('Label')!=LABEL or str(app/'screenshots') not in job.get('ProgramArguments',[]):raise SystemExit('LaunchAgent is not owned by ScreenshotManager; aborting.')
        subprocess.run(['/bin/launchctl','bootout',f'gui/{os.getuid()}',str(plist)],check=False,capture_output=True)
        probe=subprocess.run(['/bin/launchctl','print',f'gui/{os.getuid()}/{LABEL}'],capture_output=True)
        if probe.returncode==0:raise SystemExit('LaunchAgent is still loaded; refusing to remove its executable or plist.')
        if probe.returncode!=113:raise SystemExit('Unable to verify LaunchAgent removal; keeping app and plist.')
        plist.unlink()
    else:
        probe=subprocess.run(['/bin/launchctl','print',f'gui/{os.getuid()}/{LABEL}'],capture_output=True)
        if probe.returncode!=113:raise SystemExit('LaunchAgent absent on disk but not confirmed unloaded; keeping app.')
    if cli.exists():cli.unlink()
    if app.exists() and not app.is_symlink():shutil.rmtree(app)
    print('Removed app and LaunchAgent; retained database, config, history, and screenshots.')
if __name__=='__main__':main()
