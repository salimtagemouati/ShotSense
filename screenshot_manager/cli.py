"""User commands. Persistent installation is explicitly gated in install.py."""
import argparse
import json
import os
import re
import subprocess
import sys
from datetime import datetime
from pathlib import Path
from .engine import Store, Watcher, load_config, identity, signature
import stat
from .native import warmup
from .lifecycle import Service
from . import backfill, library

def parser():
    p=argparse.ArgumentParser(prog='screenshots')
    p.add_argument('--config',default=os.environ.get('SCREENSHOTS_CONFIG',str(Path.home()/'Library/Application Support/ScreenshotManager/config.json')))
    p.add_argument('--dry-run',action='store_true')
    sub=p.add_subparsers(dest='command',required=True)
    sub.add_parser('baseline');sub.add_parser('watch');sub.add_parser('pause');sub.add_parser('resume');sub.add_parser('status');sub.add_parser('recover');sub.add_parser('proposals')
    q=sub.add_parser('search');q.add_argument('query');q.add_argument('--open',choices=['finder','quicklook'],nargs='?',const='finder')
    q=sub.add_parser('inspect');q.add_argument('file_id',type=int)
    q=sub.add_parser('recognized-text');q.add_argument('file_id',type=int)
    q=sub.add_parser('library');q.add_argument('--include-status',action='store_true');q.add_argument('--query',default='');q.add_argument('--scope',choices=['all','attention','pending'],default='all');q.add_argument('--category',default='');q.add_argument('--limit',type=int,default=100);q.add_argument('--offset',type=int,default=0)
    q.add_argument('--live-only',action='store_true')
    for command in ('retry','cancel'):
        q=sub.add_parser(command);q.add_argument('file_id',type=int)
    q=sub.add_parser('undo');q.add_argument('journal_id',type=int,nargs='?')
    q=sub.add_parser('backfill');g=q.add_mutually_exclusive_group(required=True);g.add_argument('--plan',nargs='?',const='default');g.add_argument('--apply');q.add_argument('--approve');q.add_argument('--ids',type=int,nargs='+')
    q=sub.add_parser('logs');q.add_argument('--lines',type=int,default=30)
    q=sub.add_parser('warmup');q.add_argument('--timeout',type=float,default=180)
    q=sub.add_parser('uninstall');q.add_argument('--preview',action='store_true')
    return p

def search(s,query):
    tokens=re.findall(r'\w+',__import__('unicodedata').normalize('NFC',query),flags=re.UNICODE)
    if not tokens:raise ValueError('Use words in the search query')
    if len(tokens)>32:raise ValueError('Use at most 32 search words')
    match=' AND '.join('"'+token.replace('"','""')+'"*' for token in tokens)
    # Filter stale paths before taking the top ten. Never reveal a replacement or
    # symlink under an indexed filename, or show old OCR for changed content.
    cursor=s.db.execute("SELECT f.*, snippet(search_index,1,'[',']','…',24) AS snippet FROM search_index JOIN files f ON f.id=search_index.rowid WHERE search_index MATCH ? ORDER BY bm25(search_index,5.0,1.0,3.0,2.0),f.capture_time DESC,f.id DESC",(match,))
    hits=[]
    for row in cursor:
        try:
            info=Path(row['current_path']).lstat()
            if not stat.S_ISREG(info.st_mode) or identity(info)!=row['identity'] or signature(info)!=row['signature']:continue
        except OSError:continue
        hits.append(dict(row))
        if len(hits)==10:break
    return hits

def main():
    args=parser().parse_args();store=None
    try:
        if args.command=='uninstall':
            base=Path.home()/'Library/Application Support/ScreenshotManager'
            root=Path(__file__).resolve().parents[1]
            if Path(args.config).expanduser().resolve()!=(base/'config.json').resolve() or root!=(base/'app').resolve():raise ValueError('Uninstall is available only from the installed CLI using its default configuration')
            subprocess.run([sys.executable,str(root/'scripts/uninstall.py')]+([] if args.preview else ['--apply']),check=True,timeout=30)
            return 0
        config=load_config(args.config,require_folder=args.command not in ('status','library','inspect','recognized-text','search','logs','pause'))
        if args.dry_run:config['dry_run']=True
        service=Service(args.config,config)
        if args.command=='recognized-text':
            print(json.dumps(library.recognized_text(config,args.file_id)));return 0
        if args.command=='inspect':
            print(json.dumps(library.inspect(config,args.file_id)));return 0
        if args.command=='library':
            page=library.listing(config,args.query,args.scope,args.category,args.limit,args.offset,args.live_only)
            result={'page':page,'health':library.status(config,args.config)} if args.include_status else page
            print(json.dumps(result));return 0
        if args.command=='status':
            print(json.dumps(library.status(config,args.config),indent=2));return 0
        if args.command=='search':
            from types import SimpleNamespace
            db=library.connect(config)
            try:rows=search(SimpleNamespace(db=db),args.query)
            finally:db.close()
            for row in rows:print(f"{row['capture_time']}  {row['current_path']}\n  {row['snippet'] or row['app']+' / '+row['category']}")
            if args.open and rows:
                path=rows[0]['current_path']
                if args.open=='finder':subprocess.run(['/usr/bin/open','-R',path],check=True)
                else:subprocess.Popen(['/usr/bin/qlmanage','-p',path],stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL)
            return 0
        if args.command in ('undo','warmup'):
            with service.stopped_for_operation():
                store=Store(config)
                try:
                    with store.lock():
                        if args.command=='undo':print(f'Undo journal: {store.undo(args.journal_id)}')
                        else:warmup(store.native,args.timeout)
                finally:store.close();store=None
            return 0
        store=Store(config);s=store
        if args.command=='pause':s.pause(True);print('Paused: originals remain unchanged; in-flight analysis may finish.')
        elif args.command=='resume':service.start();s.pause(False);print('Resumed. Use screenshots status to check the service and queue.')
        elif args.command in ('retry','cancel'):
            print(json.dumps({'request_id':s.request_control(args.file_id,args.command),'status':'queued','note':'Applied by the watcher after any in-flight analysis finishes.'}))
        elif args.command=='proposals':
            for row in s.db.execute("SELECT * FROM files WHERE state='analyzed' ORDER BY observed_at"):
                print(f"{row['id']}: {row['current_path']} -> {s.target_for(row)}")
        elif args.command=='logs':
            print('\n'.join((s.state/'service.log').read_text().splitlines()[-max(1,min(args.lines,1000)):]))
        else:
            with s.lock():
                if args.command=='baseline':s.baseline();print('Existing files recorded as historical; no files modified.')
                elif args.command=='watch':
                    Watcher(s).run(ready=lambda:print('READY',flush=True))
                elif args.command=='recover':
                    if config['dry_run']:raise ValueError('Recovery is a mutation; disable dry run to recover')
                    s.recover();print('Recovery complete; inspect status for conflicts.')
                elif args.command=='backfill':
                    if args.plan:
                        output=s.state/f'backfill-{datetime.now():%Y%m%d-%H%M%S}.json' if args.plan=='default' else Path(args.plan)
                        result=backfill.plan(s,output)
                        for e in result['entries']:print(f"{e['id']}: {e['old_name']} -> {e.get('new_name', 'PENDING: '+e.get('error','unknown'))}")
                        print(f"Plan: {result['path']}\nApproval digest: {result['digest']}")
                    else:
                        if not args.approve:raise ValueError('Review the plan and supply --approve DIGEST to apply explicitly approved entries')
                        print(json.dumps({'journal_ids':backfill.apply(s,args.apply,args.approve,args.ids)}))
        return 0
    except Exception as exc:
        # Never echo raw native error text, OCR or credentials.
        print(f'{type(exc).__name__}: {exc}',file=sys.stderr);return 1
    finally:
        if store:store.close()
if __name__=='__main__':raise SystemExit(main())
