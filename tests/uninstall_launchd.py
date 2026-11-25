"""Actual launchd uninstall lifecycle in an isolated fixture, never the user job."""
import importlib.util
import json
import os
import plistlib
import re
import subprocess
import sys
import time
import tempfile
from pathlib import Path
from unittest.mock import patch

project=Path(__file__).resolve().parents[1]
workspace=project.parents[1]
fixture=Path(tempfile.mkdtemp(prefix='uninstall-launchd-',dir=workspace/'work'))
label='local.screenshot-manager.uninstall-validation'
base=fixture/'Library/Application Support/ScreenshotManager';app=base/'app'
app.mkdir(parents=True);(app/'screenshots').write_text('#!/bin/sh\nexec /bin/sleep 3600\n')
cli=fixture/'.local/bin/screenshots';cli.parent.mkdir(parents=True);cli.write_text(f'fixture launcher {app}\n')
state=base/'state';state.mkdir();(state/'metadata.sqlite').write_bytes(b'fixture-history')
(base/'config.json').write_text('{}')
image=fixture/'Pictures/Screenshots/unchanged.png';image.parent.mkdir(parents=True);image.write_bytes(b'fixture-image')
plist=fixture/f'Library/LaunchAgents/{label}.plist';plist.parent.mkdir(parents=True)
plist.write_bytes(plistlib.dumps({'Label':label,'ProgramArguments':['/bin/sh',str(app/'screenshots')],'RunAtLoad':True}))
domain=f'gui/{os.getuid()}';service=f'{domain}/{label}'
result={'label':label,'fixture':str(fixture)}
try:
    subprocess.run(['/bin/launchctl','bootstrap',domain,str(plist)],check=True)
    for _ in range(50):
        probe=subprocess.run(['/bin/launchctl','print',service],text=True,capture_output=True)
        found=re.search(r'\bpid = (\d+)',probe.stdout)
        if found:break
        time.sleep(.1)
    if not found:raise RuntimeError('Fixture job did not start')
    result['started_pid']=int(found.group(1))
    spec=importlib.util.spec_from_file_location('fixture_uninstall',project/'scripts/uninstall.py')
    module=importlib.util.module_from_spec(spec);spec.loader.exec_module(module);module.LABEL=label
    with patch.object(Path,'home',return_value=fixture),patch.object(sys,'argv',['uninstall','--apply']):module.main()
    probe=subprocess.run(['/bin/launchctl','print',service],capture_output=True)
    result.update(job_absent=probe.returncode==113,launchctl_print_returncode=probe.returncode,plist_absent=not plist.exists(),cli_absent=not cli.exists(),app_absent=not app.exists(),history_retained=(state/'metadata.sqlite').read_bytes()==b'fixture-history',config_retained=(base/'config.json').exists(),screenshot_unchanged=image.read_bytes()==b'fixture-image')
    for _ in range(50):
        try:os.kill(result['started_pid'],0)
        except ProcessLookupError:result['process_exited']=True;break
        time.sleep(.1)
    for key in ('job_absent','plist_absent','cli_absent','app_absent','history_retained','config_retained','screenshot_unchanged','process_exited'):
        assert result.get(key),key
    (project/'reports/uninstall-lifecycle.json').write_text(json.dumps(result,indent=2)+'\n')
    print(json.dumps(result,indent=2))
finally:
    subprocess.run(['/bin/launchctl','bootout',service],capture_output=True)
