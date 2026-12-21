#!/usr/bin/env python3
"""Run paired 0.6.3 checks against signed builds with disposable synthetic materials."""
import argparse
from contextlib import contextmanager
import json
from pathlib import Path
import statistics
import struct
import subprocess
import tempfile
import time
import zlib

from readiness_bridge import fixture
from screenshot_manager.engine import DEFAULTS, Store, signature
from screenshot_manager.mutations import revision


def measurements(function, repeats):
    first = None
    samples = []
    for index in range(repeats + 1):
        start = time.perf_counter_ns()
        function()
        elapsed = (time.perf_counter_ns() - start) / 1e6
        if index:
            samples.append(round(elapsed, 3))
        else:
            first = elapsed
    return dict(first_ms=round(first,3), median_ms=statistics.median(samples),
                p95_ms=sorted(samples)[int((len(samples)-1)*.95)], samples_ms=samples)


def organizer(bundle):
    return bundle/'Contents/Helpers/ShotSenseOrganizer.app/Contents/MacOS/ShotSenseOrganizer'


@contextmanager
def library_reader(command, persistent):
    if not persistent:
        yield lambda args: json.loads(subprocess.check_output([*command, *args]))
        return
    with subprocess.Popen([*command, 'read-session'], stdin=subprocess.PIPE, stdout=subprocess.PIPE) as reader:
        def request(arguments):
            reader.stdin.write(json.dumps(arguments).encode() + b'\n')
            reader.stdin.flush()
            size = struct.unpack('>I', reader.stdout.read(4))[0]
            return json.loads(reader.stdout.read(size))
        try:
            yield request
        finally:
            reader.stdin.close()
            if reader.wait(timeout=5):
                raise RuntimeError('Library read worker failed')


def library_check(baseline, candidate, base, rounds, persistent_baseline=False):
    fixture(base)
    config_path = base/'config.json'
    config = json.loads(config_path.read_text())
    writer = Store(config)
    try:
        writer.db.execute('BEGIN')
        for row in writer.db.execute('SELECT id,current_path FROM files').fetchall():
            info = Path(row['current_path']).stat()
            writer.update(row['id'],revision=revision(info),signature=signature(info))
        writer.db.execute('COMMIT')
    finally:
        writer.close()
    original = [organizer(baseline),'--config',config_path]
    replacement = [organizer(candidate),'--config',config_path]
    workloads = {
        'combined': (['library','--live-only','--include-status'],2000,100),
        'search': (['library','--live-only','--include-status','--query=Atlas'],2000,100),
        'second_page': (['library','--live-only','--include-status','--offset','100'],2000,100),
        'recent': (['library','--live-only','--limit','5'],2000,5),
    }

    def verify(result, total, count):
        page = result.get('page',result)
        assert page['total']==total and len(page['items'])==count
        return [item['filename'] for item in page['items']]

    with (library_reader(original, persistent_baseline) as original_request,
          library_reader(replacement, True) as request):
        results = {}
        for key, (arguments,total,count) in workloads.items():
            def old_call():
                return verify(original_request(arguments),total,count)
            def new_call():
                return verify(request(arguments),total,count)
            results[key] = dict(baseline=measurements(old_call,rounds), candidate=measurements(new_call,rounds))
            # FTS results are tie-broken by capture date and row ID.
            assert old_call()==new_call(),key
    return results


def image(path, width, height, modified=False):
    def chunk(kind, value):
        return struct.pack('>I',len(value))+kind+value+struct.pack('>I',zlib.crc32(kind+value))
    raw = bytearray((width+1)*height)
    if modified:
        raw[-1] = 255
    path.write_bytes(b'\x89PNG\r\n\x1a\n'+chunk(b'IHDR',struct.pack('>IIBBBBB',width,height,8,0,0,0,0))
                     +chunk(b'IDAT',zlib.compress(raw))+chunk(b'IEND',b''))


def helper(path):
    return path/'Contents/Helpers/screenshot-helper' if path.is_dir() else path


def ocr_check(baseline, candidate, base, rounds):
    alpha, beta = helper(baseline), helper(candidate)
    def call(executable, *args, data=None):
        return json.loads(subprocess.check_output([executable,*map(str,args)],input=data,timeout=150))
    seeds = [
        ('4k-dev','Python Traceback\nModuleNotFoundError: requests'),
        ('4k-fr','Projet Boréal\nRéunion jeudi à Montréal'),
        ('4k-mixed','Atlas release review\nÉléments à vérifier'),
    ]
    paths = []
    for name, text in seeds:
        path = base/f'{name}.png'
        call(alpha,'render',path,data=json.dumps(dict(text=text,width=3840,height=2160,font_size=40)).encode())
        paths.append(path)
    stages = {}
    recognitions = {}
    for label, executable in [('baseline',alpha),('candidate',beta)]:
        uniformity = []
        perform = []
        walls = []
        for index in range(rounds):
            path = paths[index % len(paths)]
            start = time.perf_counter()
            result = call(executable,'ocr',path)
            walls.append(round((time.perf_counter()-start)*1000,3))
            assert result['uniform'] is False and result['text']
            recognitions[(label,path.name)] = result['text']
            timing = result['timing_seconds']
            uniformity.append(round(1000*timing.get('uniformity',timing['pixel_scan_and_device_setup']),3))
            perform.append(round(1000*timing['vision_perform'],3))
        stages[label] = dict(uniformity_median_ms=statistics.median(uniformity),
                             vision_median_ms=statistics.median(perform),wall_median_ms=statistics.median(walls),
                             uniformity_ms=uniformity,vision_ms=perform,wall_ms=walls)
    for path in paths:
        assert recognitions[('baseline',path.name)]==recognitions[('candidate',path.name)],path.name
    for name, changed in [('blank',False),('near-blank',True)]:
        path = base/f'{name}.png'
        image(path,800,600,changed)
        assert call(alpha,'ocr',path)['uniform']==call(beta,'ocr',path)['uniform']==(not changed)
    oversized = base/'oversized.png'
    for width, height in [(1, 1), (2, 2), (128, 2), (1, 128)]:
        for changed in [False, True]:
            path = base/'tiny.png'
            image(path, width, height, changed)
            result = call(beta, 'ocr', path)
            assert result['text'] == '' and result['blocks'] == []
            assert result['uniform'] == (not changed or width * height == 1)
    image(oversized,8000,6000)
    assert call(beta,'ocr',oversized)=={'error':'image-too-large'}
    folder = base/'tiny-captures'
    folder.mkdir()
    store = Store(DEFAULTS | dict(folder=str(folder), state_dir=str(base/'state'),
                                  helper=str(beta), foundation_models=False, tags=False))
    try:
        store.baseline()
        path = folder/'Screenshot 2026-12-01 at 12.00.00.png'
        image(path, 2, 2, modified=True)
        original = path.read_bytes()
        row = store.observe(path)
        store.accept(row, store.analysis_job(dict(row)))
        store.rename(store.row(row['id']))
        store.scan()
        done = store.row(row['id'])
        assert done['state'] == 'done' and done['ocr'] == ''
        assert Path(done['current_path']).read_bytes() == original
    finally:
        store.close()
    return stages


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('workload', choices=('library','ocr'))
    parser.add_argument('baseline',type=Path)
    parser.add_argument('candidate',type=Path)
    parser.add_argument('--rounds',type=int,default=32)
    parser.add_argument('--persistent-baseline', action='store_true',
                        help='Use read-session for both packages when comparing build 22 or later.')
    args = parser.parse_args()
    function = library_check if args.workload=='library' else ocr_check
    with tempfile.TemporaryDirectory(prefix='shotsense-hardening-') as scratch:
        path = Path(scratch)
        print(json.dumps(function(args.baseline.resolve(),args.candidate.resolve(),
                                  path/'library' if args.workload=='library' else path,args.rounds,
                                  **({'persistent_baseline': args.persistent_baseline} if args.workload=='library' else {})),indent=2))


if __name__=='__main__':
    main()
