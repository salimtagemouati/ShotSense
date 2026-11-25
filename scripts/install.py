#!/usr/bin/env python3
"""Install only after explicit approval. No sudo, API keys, or security changes."""
import argparse
import json
import os
import plistlib
import shutil
import subprocess
import sys
from pathlib import Path

LABEL='local.screenshot-manager'

def main():
    p=argparse.ArgumentParser();p.add_argument('--folder',default=str(Path.home()/'Pictures/Screenshots'));p.add_argument('--approve-launchagent',action='store_true');p.add_argument('--preview',action='store_true');a=p.parse_args()
    root=Path(__file__).resolve().parents[1];base=Path.home()/'Library/Application Support/ScreenshotManager';app=base/'app';state=base/'state';cli=Path.home()/'.local/bin/screenshots';plist=Path.home()/f'Library/LaunchAgents/{LABEL}.plist'
    config=base/'config.json';python=Path(sys.executable).absolute()
    job={'Label':LABEL,'ProgramArguments':[str(python),str(app/'screenshots'),'--config',str(config),'watch'],'RunAtLoad':True,'KeepAlive':{'SuccessfulExit':False},'ThrottleInterval':15,'Umask':0o077,'ProcessType':'Background','Nice':10,'LowPriorityIO':True,'StandardOutPath':str(state/'launchd.out.log'),'StandardErrorPath':str(state/'launchd.err.log')}
    preview={'folder':str(Path(a.folder).expanduser().absolute()),'app':str(app),'state':str(state),'config':str(config),'cli':str(cli),'launchagent':str(plist),'job':job,'python':str(python)}
    print(json.dumps(preview,indent=2))
    if a.preview:return 0
    if not a.approve_launchagent:raise SystemExit('Installation requires --approve-launchagent after reviewing --preview.')
    if app.exists() or config.exists() or cli.exists() or cli.is_symlink() or plist.exists():raise SystemExit('An installation or destination already exists; refusing to overwrite it.')
    folder=Path(a.folder).expanduser().absolute()
    if not folder.is_dir() or folder.is_symlink():raise SystemExit('Use an existing screenshots folder.')
    fixture_source=Path.home()/'Documents/screenshot-warmup.png'
    if fixture_source.is_symlink() or not fixture_source.is_file() or not fixture_source.read_bytes().startswith(b'\x89PNG\r\n\x1a\n'):raise SystemExit('Provide a non-private PNG at ~/Documents/screenshot-warmup.png first.')
    os.umask(0o077);base.mkdir(parents=True,exist_ok=True,mode=0o700);os.chmod(base,0o700)
    state.mkdir(mode=0o700)
    shutil.copytree(root,app,ignore=shutil.ignore_patterns('__pycache__','reports','build'))
    helper=app/'native/screenshot-helper'
    subprocess.run(['swiftc','-O','-parse-as-library',str(app/'native/Helper.swift'),'-o',str(helper)],check=True)
    subprocess.run(['/usr/bin/codesign','--force','--sign','-',str(helper)],check=True)
    fixture=base/'fixtures/screenshot-warmup.png';fixture.parent.mkdir(mode=0o700,exist_ok=True);shutil.copyfile(fixture_source,fixture);fixture.chmod(0o400)
    config.write_text(json.dumps({'folder':str(folder),'state_dir':str(state),'helper':str(helper),'ocr_profile':'pinned','ocr_long_side':0,'warmup_fixture':str(fixture)},indent=2)+'\n')
    run=[str(python),str(app/'screenshots'),'--config',str(config)]
    subprocess.run(run+['baseline'],check=True)
    # Complete first-use initialization before exposing the CLI or loading the job.
    # On failure, leave the prepared app/state for diagnosis; never report success.
    subprocess.run(run+['warmup','--timeout','180'],check=True,timeout=600)
    cli.parent.mkdir(parents=True,exist_ok=True)
    # os.open EXCL avoids replacing someone else's CLI.
    fd=os.open(cli,os.O_WRONLY|os.O_CREAT|os.O_EXCL,0o700)
    launcher=f'#!{python}\nimport sys\nsys.path.insert(0,{str(app)!r})\nfrom screenshot_manager.cli import main\nraise SystemExit(main())\n'
    with os.fdopen(fd,'w') as stream:stream.write(launcher)
    plist.parent.mkdir(parents=True,exist_ok=True)
    with open(plist,'xb') as stream:plistlib.dump(job,stream)
    subprocess.run(['/bin/launchctl','bootstrap',f'gui/{os.getuid()}',str(plist)],check=True)
    print(f'Installed. CLI: {cli}. Add {cli.parent} to PATH manually if needed; no shell profile was edited.')
    return 0
if __name__=='__main__':raise SystemExit(main())
