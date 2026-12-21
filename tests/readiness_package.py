"""Verify every nested Mach-O signature and inspect its runtime search paths."""
import json
from pathlib import Path
import plistlib
import subprocess
import sys

app = Path(sys.argv[1]).resolve()
team = '497VKRWC9S'
identifier = 'local.shotsense.library.staging'
def run(*args):
    return subprocess.check_output(args, stderr=subprocess.STDOUT, text=True)
def system(path):
    return path.startswith(('/System/Library/', '/usr/lib/', '/System/iOSSupport/', '/Library/Apple/System/'))

run('codesign','--verify','--deep','--strict','-R',f'=identifier "{identifier}" and anchor apple generic and certificate leaf[subject.OU] = "{team}"',app)
binaries = []
deployment = {}
deps = set()
for path in sorted(app.rglob('*')):
    if path.is_symlink():
        assert path.resolve(strict=True).is_relative_to(app), path
        continue
    if not path.is_file(): continue
    with path.open('rb') as stream:
        magic = stream.read(4)
    if magic.hex() not in ('cffaedfe','feedfacf','cafebabe','cafebabf','bebafeca'): continue
    run('codesign','--verify','--strict',path)
    assert f'TeamIdentifier={team}' in run('codesign','-dv','--verbose=4',path),path
    binaries.append(str(path.relative_to(app)))
    for line in run('otool','-L',path).splitlines()[1:]:
        if ' (compatibility version' not in line: continue
        dep=line.strip().split(' (compatibility version')[0]
        assert dep.startswith('@') or system(dep), (path,dep)
        deps.add(dep)
    lines=run('otool','-l',path).splitlines()
    for i,line in enumerate(lines):
        if line.strip() in ('cmd LC_BUILD_VERSION','cmd LC_VERSION_MIN_MACOSX'):
            fields = dict(part for line_field in lines[i+1:i+6]
                          if len(part:=line_field.strip().split(maxsplit=1))==2)
            minimum = fields.get('minos',fields.get('version'))
            platform = fields.get('platform','1')
            assert platform in ('1','MACOS','macos') and minimum, (path,fields)
            assert tuple(map(int,minimum.split('.'))) <= (27,0,0), (path,minimum)
            deployment[str(path.relative_to(app))] = minimum
        if line.strip()=='cmd LC_RPATH':
            rpath=lines[i+2].strip().removeprefix('path ').split(' (offset')[0]
            assert rpath.startswith('@') or system(rpath), (path,rpath)
info=plistlib.loads((app/'Contents/Info.plist').read_bytes())
assert 'ShotSensePython' not in info and 'ShotSensePreviewConfig' not in info
assert len(deployment) == len(binaries), 'Missing deployment target for an embedded Mach-O'
print(json.dumps(dict(deployment_targets=deployment,identifier=identifier,team=team,binaries=binaries,dependencies=sorted(deps),
    designated_requirement=run('codesign','-d','-r-',app).split('designated => ')[1].strip(),
    embedded_profiles=len(list(app.rglob('embedded.provisionprofile')))),indent=2))
