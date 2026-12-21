"""Read-only presentation boundary. No migrations, OCR, tags or file mutations."""
import json
import hashlib
import os
import contextlib
import re
import sqlite3
import stat
import time
import unicodedata
from datetime import datetime
from pathlib import Path
from .engine import identity, signature
from .mutations import Directory, MutationConflict, revision
from .lifecycle import Service
from .naming import REDACTION_VERSION

ERRORS = {
 'ocr-timeout': 'Text recognition timed out. The original is safe; a retry is scheduled.',
 'ocr-image-too-large': 'This screenshot exceeds the text recognition size limit. Image actions are still available.',
 'ocr-failed': 'Text recognition failed. Check access to the screenshot and retry.',
 'incomplete-png': 'Waiting for the screenshot to finish saving.',
 'source-removed': 'The screenshot was moved or removed. Its indexed record is retained.',
 'rename-precondition-failed': 'The file changed or its destination is unavailable. The original is retained.',
 'cancelled-by-user': 'Automatic processing was cancelled. The screenshot is retained.',
}

def connect(config):
    state=Path(config['state_dir'])
    path=state/'metadata.sqlite'
    if state.is_symlink() or path.is_symlink():raise ValueError('Metadata path must not be a symbolic link')
    db=sqlite3.connect(path.absolute().as_uri()+'?mode=ro',uri=True,timeout=3)
    db.row_factory=sqlite3.Row
    db.execute('PRAGMA query_only=ON')
    return db

@contextlib.contextmanager
def library_root(db, folder):
    with contextlib.ExitStack() as stack:
        try:
            directory = stack.enter_context(Directory(Path(folder)))
        except (OSError, MutationConflict):
            yield None
            return
        bound = db.execute("SELECT value FROM settings WHERE key='mutation_root'").fetchone()
        binding = json.dumps([directory.key, str(directory.canonical)])
        yield directory if bound is None or bound[0] == binding else None


def file_info(row, directory):
    if directory is None:
        return None
    path = Path(row['current_path'])
    if path.suffix.lower() != '.png':
        return None
    try:
        # Screenshots that rules filed into subfolders are verified without following symbolic links.
        info = directory.member(directory.name(path))
    except (OSError, MutationConflict):
        return None
    return info if info is not None and stat.S_ISREG(info.st_mode) and identity(info) == row['identity'] else None


def metadata_current(row, info):
    return (info is not None and 'redaction_version' in row.keys() and row['redaction_version']==REDACTION_VERSION
            and 'revision' in row.keys() and row['revision'] == revision(info)
            and row['signature'] == signature(info) and row['state'] not in ('reindex','oversized'))


def present(row, directory, info):
    item = dict(row)
    fresh = metadata_current(item, info)
    item['available'] = info is not None
    item['metadata_current'] = fresh
    item['display_title'] = display_title(item) if fresh else item['filename']
    if not fresh:
        item.update(snippet='',app='',category='',analysis_method='')
    if info is not None:
        # The app verifies the folder that directly holds the file: the root or a rule-made subfolder.
        folder, folder_info = directory.canonical, directory.info
        relative = Path(item['current_path']).parent.relative_to(directory.path)
        if relative != Path('.'):
            try:
                folder_info = directory.member(str(relative))
                folder = directory.canonical / relative
            except OSError:
                folder_info = None
        if folder_info is None:
            item['available'] = False
        else:
            item.update(signature=signature(info), file_revision=revision(info),
                        root_identity=identity(folder_info), root_path=str(folder))
    for key in ('revision','slug','hash','redaction_version'):
        item.pop(key,None)
    return item


def match_query(query):
    tokens=re.findall(r'\w+',unicodedata.normalize('NFC',query),flags=re.UNICODE)
    if not tokens:return None
    if len(tokens)>32:raise ValueError('Search with at most 32 words')
    return ' AND '.join('"'+t+'"*' for t in tokens)

def display_title(row):
    # Stored subject is independent of a user-defined filename template.
    return row['slug'].replace('-', ' ') if row['slug'] and row['analysis_method'] else row['filename']

def recognized_text(config,file_id):
    """Copy only the redacted text verified against the original content digest."""
    db = connect(config)
    try:
        row = db.execute('SELECT * FROM files WHERE id=?',(file_id,)).fetchone()
        with library_root(db, config['folder']) as directory:
            if row is None or not metadata_current(row,file_info(row,directory)) or not row['hash']:
                raise ValueError('Screenshot changed or is unavailable; refresh the library')
            try:
                name = directory.name(row['current_path'])
                with directory.verified_file(name,row['identity'],row['hash'],json.loads(row['signature'])) as (_,info):
                    if revision(info)!=row['revision']:
                        raise MutationConflict('Screenshot revision changed')
                    return {key:row[key] for key in ('identity','signature','current_path')} | {
                        'text':row['ocr'],'file_revision':revision(info)}
            except (OSError, MutationConflict) as exc:
                raise ValueError('Screenshot changed or is unavailable; refresh the library') from exc
    finally:
        db.close()


class LiveFolderView:
    """A session-local view of directory membership. SQLite still has one writer."""
    def __init__(self):
        self.stamp = None
        self.names = ()
        self.rescan_at = 0
        self.recent = None
        self.enumerations = 0

    def refresh(self, directory):
        info = os.fstat(directory.fd)
        stamp = (directory.key, info.st_mtime_ns, info.st_ctime_ns)
        now = time.monotonic()
        if self.stamp != stamp or now >= self.rescan_at:
            self.names = tuple(name for name in os.listdir(directory.fd)
                               if not name.startswith('.') and name.lower().endswith('.png'))
            self.enumerations += 1
            self.stamp = stamp
            self.rescan_at = now + 30
            self.recent = None

    def files(self, directory):
        paths = {}
        for name in self.names:
            try:
                info = directory.member(name)
            except OSError:
                continue
            if info is not None and stat.S_ISREG(info.st_mode):
                paths[str(directory.path/name)] = info
        return paths

    def recent_page(self, db, directory):
        version = db.execute('PRAGMA data_version').fetchone()[0]
        if self.recent is None or version != self.recent[0]:
            return None
        _, total, rows = self.recent
        items = []
        for row in rows:
            info = file_info(row,directory)
            if info is None:
                return None
            items.append(present(row,directory,info))
        return total, items

    def remember_recent(self, db_version, rows):
        self.recent = (db_version, len(rows), [row for row,_ in rows[:5]])


def on_disk_item(pathname, info):
    return dict(id=-int.from_bytes(hashlib.sha256(pathname.encode()).digest()[:7],'big')-1,
                filename=Path(pathname).name,current_path=pathname,
                capture_time=datetime.fromtimestamp(info.st_birthtime).astimezone().isoformat(),
                app='',category='',state='unindexed',error='',attempts=0,next_attempt=0,
                identity=identity(info),signature=signature(info),revision='',
                analysis_method='',slug='',snippet='')


def live_items(db, rows, paths, query, scope, category, directory=None):
    tokens = re.findall(r'\w+', unicodedata.normalize('NFC',query).casefold())

    def same_file(row):
        info = paths.get(row['current_path'])
        if info is None and directory is not None and Path(row['current_path']).parent != directory.path:
            info = file_info(row, directory)
        return info if info is not None and identity(info)==row['identity'] else None

    def filename_match(name):
        return not query.strip() or bool(tokens and all(token in name.casefold() for token in tokens))

    items = []
    shown = set()
    for row in rows:
        info = same_file(row)
        if info is not None and (metadata_current(row,info) or not category and filename_match(row['filename'])):
            items.append((dict(row),info))
            shown.add(row['current_path'])
    if scope == 'all' and not category:
        if query.strip():
            columns = {column[1] for column in db.execute('PRAGMA table_info(files)')}
            stamp = 'revision' if 'revision' in columns else "'' AS revision"
            policy = 'redaction_version' if 'redaction_version' in columns else '0 AS redaction_version'
            indexed = db.execute('SELECT current_path,identity,signature,state,' + stamp + ',' + policy + ' FROM files')
            shown.update(row['current_path'] for row in indexed if metadata_current(row,same_file(row)))
        for pathname, info in paths.items():
            if pathname not in shown and filename_match(Path(pathname).name):
                items.append((on_disk_item(pathname,info),info))
    if not query.strip():
        items.sort(key=lambda item: (item[0]['capture_time'],item[0]['id']),reverse=True)
    return items

def listing(config,query='',scope='all',category='',limit=100,offset=0,live_only=False, *, db=None, view=None):
    if not 1<=limit<=200 or offset<0:raise ValueError('Invalid page size')
    if scope not in ('all','attention','pending'):raise ValueError('Invalid library filter')
    owned = db is None
    db = connect(config) if owned else db
    try:
        # Read metadata only. Existence/identity are validated just for this page.
        args=[];where=["lower(f.filename) LIKE '%.png'"]
        join='';snippet="substr(f.ocr,1,180)";order='f.capture_time DESC,f.id DESC'
        match=match_query(query) if query.strip() else None
        if query.strip() and match is None:
            where.append('0')
        elif match:
            join='JOIN search_index ON search_index.rowid=f.id'
            where.append('search_index MATCH ?');args.append(match)
            snippet="snippet(search_index,1,'','', '…',24)";order='bm25(search_index,5.0,1.0,3.0,2.0),'+order
        if scope=='attention':where.append("(f.error!='' OR f.state='missing' OR EXISTS(SELECT 1 FROM journal j WHERE j.file_id=f.id AND j.status='conflict'))")
        if scope=='pending':where.append("f.state IN ('pending','analyzed','reindex')")
        if category:where.append('f.category=?');args.append(category)
        condition=' AND '.join(where)
        db_columns = {column[1] for column in db.execute('PRAGMA table_info(files)')}
        stamp = 'f.revision' if 'revision' in db_columns else "'' AS revision"
        policy = 'f.redaction_version' if 'redaction_version' in db_columns else '0 AS redaction_version'
        columns='f.id,f.filename,f.current_path,f.capture_time,f.app,f.category,f.state,f.error,f.attempts,f.next_attempt,f.identity,f.signature,f.analysis_method,f.slug'
        selection=f'SELECT {columns},{stamp},{policy},{snippet} AS snippet FROM files f {join} WHERE {condition} ORDER BY {order}'
        with library_root(db, config['folder']) as directory:
            if live_only:
                if directory is None:
                    total, items = 0, []
                else:
                    view = view if view is not None else LiveFolderView()
                    view.refresh(directory)
                    unfiltered = not query.strip() and scope=='all' and not category
                    cached = view.recent_page(db,directory) if unfiltered and limit==5 and offset==0 else None
                    if cached is not None:
                        total, items = cached
                    else:
                        version = db.execute('PRAGMA data_version').fetchone()[0]
                        live = live_items(db,db.execute(selection,args),view.files(directory),query,scope,category,directory)
                        if unfiltered:
                            view.remember_recent(version,live)
                        total = len(live)
                        items = [present(row,directory,info) for row,info in live[offset:offset+limit]]
            else:
                # Name/text filters cannot publish matches from stale indexed metadata.
                if query.strip() or category:
                    filtered = [present(row,directory,info) for row in db.execute(selection,args)
                                if metadata_current(row,info:=file_info(row,directory))]
                    total = len(filtered)
                    items = filtered[offset:offset+limit]
                else:
                    total = db.execute(f'SELECT count(*) FROM files f {join} WHERE {condition}',args).fetchone()[0]
                    page = db.execute(selection+' LIMIT ? OFFSET ?',[*args,limit,offset])
                    items = [present(row,directory,file_info(row,directory)) for row in page]
        for item in items:
            item['message']=ERRORS.get(item['error'],'Processing could not finish. The screenshot is retained; inspect the local service log.' if item['error'] else '')
            item.pop('error')
        categories=[r[0] for r in db.execute("SELECT DISTINCT category FROM files WHERE category!='' ORDER BY category")]
        return {'items':items,'total':total,'offset':offset,'has_more':offset+len(items)<total,'categories':categories}
    finally:
        if owned:
            db.close()

def status(config,config_path, *, db=None):
    owned = db is None
    db = connect(config) if owned else db
    try:
        settings=dict(db.execute('SELECT key,value FROM settings'))
        counts=dict(db.execute('SELECT state,count(*) FROM files GROUP BY state'))
        recent=[dict(r) for r in db.execute("SELECT j.id,j.source,j.target,j.created_at,j.duration_seconds,f.capture_time FROM journal j JOIN files f ON j.file_id=f.id WHERE j.direction='rename' AND j.status='applied' ORDER BY j.id DESC LIMIT 5")]
        columns = {column[1] for column in db.execute('PRAGMA table_info(journal)')}
        attention = []
        conflict_filter = "status='conflict'"
        if 'conflict_reason' in columns:
            conflict_filter += " OR (status='applied' AND tag_error!='')"
            attention = [dict(entry) for entry in db.execute(
                'SELECT id,status,conflict_reason,tag_error FROM journal WHERE ' + conflict_filter +
                " OR (status='intent' AND conflict_reason!='') ORDER BY id DESC LIMIT 20")]
        conflicts = db.execute('SELECT count(*) FROM journal WHERE ' + conflict_filter).fetchone()[0]
        return {'service':Service(config_path,config).status(),'paused':settings.get('paused')=='1','pending_count':sum(counts.get(s,0) for s in ('pending','analyzed','reindex')),'states':counts,'conflicts':conflicts,'journal_attention':attention,'folder':config['folder'],'folder_available':Path(config['folder']).is_dir() and not Path(config['folder']).is_symlink(),'app_history_ready':settings.get('app_history_ready')=='1','last_5_renames':recent,'baseline':settings.get('baseline_initialized'),'preferences':{k:config.get(k) for k in ('ocr_languages','foundation_models','foundation_model_pixels','grace_seconds','naming_template','tags')}}
    finally:
        if owned:
            db.close()

def inspect(config,file_id):
    db=connect(config)
    try:
        row=db.execute('SELECT * FROM files WHERE id=?',(file_id,)).fetchone()
        if not row:raise ValueError('Capture is no longer indexed')
        item={k:row[k] for k in ('id','filename','current_path','capture_time','app','category','state','attempts','next_attempt','identity','signature','analysis_method','slug')}
        item.update(redaction_version=row['redaction_version'] if 'redaction_version' in row.keys() else 0,
                    revision=row['revision'] if 'revision' in row.keys() else '',snippet=row['ocr'][:1000],
                    message=ERRORS.get(row['error'],'Processing needs attention.' if row['error'] else ''))
        with library_root(db,config['folder']) as directory:
            return present(item,directory,file_info(row,directory))
    finally:
        db.close()
