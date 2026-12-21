"""Isolated organizer process-tree measurements. macOS proc_pid_rusage v2."""
import argparse
import ctypes as C
import datetime
import json
from pathlib import Path
import os
import plistlib
import select
import statistics
import subprocess
import sqlite3
import tempfile
import uuid
import time

proc = C.CDLL('/usr/lib/libproc.dylib')
system = C.CDLL('/usr/lib/libSystem.B.dylib')
ratio = (C.c_uint32 * 2)()
system.mach_timebase_info(ratio)
tick_ns = ratio[0] / ratio[1]

def counters(pid):
    raw = (C.c_uint64 * 20)()
    if proc.proc_pid_rusage(pid, 2, C.byref(raw)) != 0:
        return None
    return dict(cpu_ticks=raw[2]+raw[3], package_idle_wakeups=raw[4], interrupt_wakeups=raw[5],
                rss=raw[8], physical_footprint=raw[9], started=raw[10],
                child_cpu_ticks=raw[12]+raw[13], child_package_idle_wakeups=raw[14],
                child_interrupt_wakeups=raw[15])

def sample(pid):
    tree = {}
    pending = [pid]
    while pending:
        process = pending.pop()
        values = counters(process)
        if values is None:
            continue
        tree[process] = values
        ids = (C.c_int * 128)()
        count = proc.proc_listchildpids(process, ids, C.sizeof(ids))
        pending.extend(child for child in ids[:max(0, count)] if child > 0 and child not in tree)
    return tree

def summarize(pid, before, points):
    after = points[-1]
    counts = ('cpu_ticks', 'interrupt_wakeups', 'package_idle_wakeups')
    all_pids = set(pid for group in [before, *points] for pid in group)
    output = {}
    for process, totals in after.items():
        old = before.get(process, {})
        output[process] = {k: totals[k]-old.get(k,0) for k in counts}
        output[process]['cpu_ms'] = tick_ns * output[process].pop('cpu_ticks') / 1e6
    children = {k: after[pid]['child_'+k]-before[pid]['child_'+k] for k in counts}
    children['cpu_ms'] = tick_ns * children.pop('cpu_ticks') / 1e6
    return dict(survivor_deltas=output, reaped_deltas=children,
                tree_totals={k: sum(p[k] for p in output.values())+children[k] for k in children},
                peak_footprint_mib=max(sum(p['physical_footprint'] for p in row.values()) for row in points)/2**20,
                median_footprint_mib=statistics.median(sum(p['physical_footprint'] for p in row.values()) for row in points)/2**20,
                peak_rss_mib=max(sum(p['rss'] for p in row.values()) for row in points)/2**20,
                unique_pids=len(all_pids), max_sampled_processes=max(map(len, points)), samples=len(points))

def measure_idle(base, executable, helper, seconds):
    base.mkdir()
    folder = base/'screens'
    folder.mkdir()
    state = base/'state'
    config = base/'config.json'
    config.write_text(json.dumps(dict(folder=str(folder), state_dir=str(state), helper=str(helper),
                                      launchagent_label='local.screenshot-manager.watcher-synthetic', launchagent_plist=str(base/'uninstalled.plist'),
                                      foundation_models=False, stable_seconds=.1, grace_seconds=.1, tags=False)))
    command = [str(executable), '--config', str(config)]
    subprocess.run([*command,'baseline'], check=True, capture_output=True, timeout=10)
    with (base/'watcher-errors.log').open('w') as error:
        child = subprocess.Popen([*command,'watch'], stdout=subprocess.PIPE, stderr=error,
                                 text=True)
        try:
            if not select.select([child.stdout],[],[],15)[0] or child.stdout.readline().strip() != 'READY':
                raise RuntimeError('fixture watcher did not become ready')
            time.sleep(2)
            start = time.monotonic()
            before = sample(child.pid)
            points = []
            print(json.dumps(dict(phase='started', seconds=seconds, pid=child.pid, baseline_pids=list(before), base=str(base))), flush=True)
            deadline = start + seconds
            while (remaining := deadline - time.monotonic()) > 0:
                time.sleep(min(1, remaining))
                points.append(sample(child.pid))
            print(json.dumps(dict(phase='idle', wall_seconds=time.monotonic()-start, **summarize(child.pid,before,points))), flush=True)
        finally:
            if child.poll() is None:
                child.terminate()
                try:
                    child.wait(timeout=15)
                except subprocess.TimeoutExpired:
                    child.kill()
                    child.wait(timeout=5)
            child.stdout.close()
            print(json.dumps(dict(orphan_pids=[pid for pid in before if pid != child.pid and counters(pid) is not None])), flush=True)


def measure_burst(base, runner, helper):
    base.mkdir()
    folder = base/'Screenshots'
    stage = base/'fixture-files'
    state = base/'state'
    config = base/'config.json'
    folder.mkdir()
    stage.mkdir()
    config.write_text(json.dumps(dict(folder=str(folder), state_dir=str(state), helper=str(helper),
                                  launchagent_label='local.screenshot-manager.watcher-synthetic',
                                  launchagent_plist=str(base/'uninstalled.plist'), foundation_models=False,
                                  stable_seconds=.1, grace_seconds=.1, tags=False)))
    command=[str(runner),'--config',str(config)]
    subprocess.run([*command,'baseline'],check=True,capture_output=True,timeout=15)
    rendered=base/'synthetic.png'
    subprocess.run([str(helper),'render',str(rendered)],input='{"text":"Python Traceback","width":480,"height":250}',text=True,
                   capture_output=True,check=True,timeout=15)
    png=rendered.read_bytes()
    targets=[]
    label_ids={}
    for i in range(100):
        stamp=datetime.datetime(2026,1,1)+datetime.timedelta(seconds=i)
        name=stamp.strftime('Screenshot %Y-%m-%d at %H.%M.%S.png')
        label='TextEdit' if i%2==0 else 'Safari'
        capture_id=str(uuid.uuid5(uuid.NAMESPACE_URL,'https://shotsense.local/test/capture/'+str(i)))
        metadata=plistlib.dumps(dict(captureID=capture_id,attribution='verified-window-owner',sourceApp=label),fmt=plistlib.FMT_BINARY)
        src=stage/name
        src.write_bytes(png)
        set_attr=system.setxattr
        set_attr.argtypes=[C.c_char_p,C.c_char_p,C.c_void_p,C.c_size_t,C.c_uint32,C.c_int]
        if set_attr(os.fsencode(src),b'local.shotsense.capture',metadata,len(metadata),0,0):
            raise OSError('failed to attach synthetic provenance')
        targets.append((src,folder/name))
        label_ids[capture_id]=label
    seen=set()
    with (base/'watcher-errors.log').open('w') as errors:
        watch=subprocess.Popen([*command,'watch'],stdout=subprocess.PIPE,stderr=errors,text=True)
        try:
            if not select.select([watch.stdout],[],[],15)[0] or watch.stdout.readline().strip()!='READY':
                raise RuntimeError('fixture watcher did not become ready')
            time.sleep(2)
            before=sample(watch.pid)
            seen.update(before)
            start=time.monotonic()
            for src,dst in targets:
                os.rename(src,dst)
            published=time.monotonic()
            points=[]
            with sqlite3.connect(state/'metadata.sqlite') as db:
                while True:
                    point=sample(watch.pid)
                    points.append(point)
                    seen.update(point)
                    count=db.execute("select count(*) from journal where status='applied' and direction='rename'").fetchone()[0]
                    if count==100:
                        break
                    if watch.poll() is not None or time.monotonic()-start>210:
                        raise RuntimeError(f'watcher exited or timed out after {count} journal operations')
                    time.sleep(.05)
                rows=db.execute('select decision_trace,app,state from files').fetchall()
                journal=db.execute('select file_id,status,direction from journal').fetchall()
            finished=time.monotonic()
            labels_correct=sum(label_ids.get(json.loads(trace).get('shotsense_capture_id'))==app
                               for trace,app,state in rows)
            summary=summarize(watch.pid,before,points)
            result = dict(phase='burst',wall_seconds=finished-start,publish_seconds=published-start,
                                  screenshot_rows=len(rows),correct_labels=labels_correct,unique_journal_files=len({r[0] for r in journal}),
                                  journal_rows=len(journal),applied_renames=sum(r[1:] == ('applied','rename') for r in journal),
                                  unchanged_pngs=sum(p.read_bytes()==png for p in folder.glob('*.png')), **summary)
            print(json.dumps(result), flush=True)
            for key in ('screenshot_rows', 'correct_labels', 'unique_journal_files',
                        'journal_rows', 'applied_renames', 'unchanged_pngs'):
                if result[key] != 100:
                    raise AssertionError(f'{key}: expected 100, got {result[key]}')
        finally:
            if watch.poll() is None:
                watch.terminate()
                try:
                    watch.wait(timeout=15)
                except subprocess.TimeoutExpired:
                    watch.kill()
                    watch.wait(timeout=5)
            watch.stdout.close()
            print(json.dumps(dict(orphan_pids=sorted(pid for pid in seen if pid != watch.pid and counters(pid) is not None))),flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('workload',choices=('idle','burst'))
    parser.add_argument('bundle',type=Path)
    parser.add_argument('--seconds',type=int,default=600)
    args = parser.parse_args()
    helpers = args.bundle.resolve()/'Contents/Helpers'
    organizer = helpers/'ShotSenseOrganizer.app/Contents/MacOS/ShotSenseOrganizer'
    with tempfile.TemporaryDirectory(prefix='shotsense-watcher-') as temporary:
        base = Path(temporary)/'disposable'
        if args.workload == 'idle':
            measure_idle(base,organizer,helpers/'screenshot-helper',args.seconds)
        else:
            measure_burst(base,organizer,helpers/'screenshot-helper')


if __name__=='__main__':
    main()
