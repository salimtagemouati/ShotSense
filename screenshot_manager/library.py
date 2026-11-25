"""Read-only presentation boundary. No migrations, OCR, tags or file mutations."""
import json
import re
import sqlite3
import stat
import unicodedata
from pathlib import Path
from .engine import identity, signature
from .lifecycle import Service

ERRORS = {
 'ocr-timeout': 'Text recognition timed out. The original is safe; a retry is scheduled.',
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

def file_available(row,folder):
    path=Path(row['current_path'])
    if path.parent!=Path(folder) or path.suffix.lower()!='.png':return False
    try:
        st=path.lstat()
        return stat.S_ISREG(st.st_mode) and identity(st)==row['identity'] and signature(st)==row['signature']
    except OSError:return False

def match_query(query):
    tokens=re.findall(r'\w+',unicodedata.normalize('NFC',query),flags=re.UNICODE)
    if not tokens:return None
    if len(tokens)>32:raise ValueError('Search with at most 32 words')
    return ' AND '.join('"'+t+'"*' for t in tokens)

def display_title(row):
    # Stored subject is independent of a user-defined filename template.
    return row['slug'].replace('-', ' ') if row['slug'] and row['analysis_method'] else row['filename']

def recognized_text(config,file_id):
    """Full stored, redacted text for explicit copy; never re-run OCR or mutate state."""
    db=connect(config)
    try:
        row=db.execute('SELECT * FROM files WHERE id=?',(file_id,)).fetchone()
        if not row or not file_available(row,config['folder']):
            raise ValueError('Screenshot changed or is unavailable; refresh the library')
        return {key:row[key] for key in ('identity','signature','current_path')} | {'text':row['ocr']}
    finally:db.close()

def listing(config,query='',scope='all',category='',limit=100,offset=0):
    if not 1<=limit<=200 or offset<0:raise ValueError('Invalid page size')
    if scope not in ('all','attention','pending'):raise ValueError('Invalid library filter')
    db=connect(config)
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
        if scope=='pending':where.append("f.state IN ('pending','analyzed')")
        if category:where.append('f.category=?');args.append(category)
        condition=' AND '.join(where)
        total=db.execute(f'SELECT count(*) FROM files f {join} WHERE {condition}',args).fetchone()[0]
        columns='f.id,f.filename,f.current_path,f.capture_time,f.app,f.category,f.state,f.error,f.attempts,f.next_attempt,f.identity,f.signature,f.analysis_method,f.slug'
        rows=db.execute(f'SELECT {columns},{snippet} AS snippet FROM files f {join} WHERE {condition} ORDER BY {order} LIMIT ? OFFSET ?',[*args,limit,offset]).fetchall()
        items=[]
        for row in rows:
            item=dict(row);item['display_title']=display_title(row);item.pop('slug');item['available']=file_available(row,config['folder'])
            item['message']=ERRORS.get(row['error'],'Processing could not finish. The screenshot is retained; inspect the local service log.' if row['error'] else '')
            item.pop('error');items.append(item)
        categories=[r[0] for r in db.execute("SELECT DISTINCT category FROM files WHERE category!='' ORDER BY category")]
        return {'items':items,'total':total,'offset':offset,'has_more':offset+len(items)<total,'categories':categories}
    finally:db.close()

def status(config,config_path):
    db=connect(config)
    try:
        settings=dict(db.execute('SELECT key,value FROM settings'))
        counts=dict(db.execute('SELECT state,count(*) FROM files GROUP BY state'))
        recent=[dict(r) for r in db.execute("SELECT j.id,j.source,j.target,j.created_at,j.duration_seconds,f.capture_time FROM journal j JOIN files f ON j.file_id=f.id WHERE j.direction='rename' AND j.status='applied' ORDER BY j.id DESC LIMIT 5")]
        return {'service':Service(config_path,config).status(),'paused':settings.get('paused')=='1','pending_count':sum(counts.get(s,0) for s in ('pending','analyzed')),'states':counts,'conflicts':db.execute("SELECT count(*) FROM journal WHERE status='conflict'").fetchone()[0],'folder':config['folder'],'folder_available':Path(config['folder']).is_dir() and not Path(config['folder']).is_symlink(),'app_history_ready':settings.get('app_history_ready')=='1','last_5_renames':recent,'baseline':settings.get('baseline_initialized'),'preferences':{k:config.get(k) for k in ('ocr_languages','foundation_models','grace_seconds','naming_template','tags')}}
    finally:db.close()

def inspect(config,file_id):
    db=connect(config)
    try:
        row=db.execute('SELECT * FROM files WHERE id=?',(file_id,)).fetchone()
        if not row:raise ValueError('Capture is no longer indexed')
        item={k:row[k] for k in ('id','filename','current_path','capture_time','app','category','state','attempts','next_attempt','identity','signature','analysis_method')}
        item.update(display_title=display_title(row),available=file_available(row,config['folder']),snippet=row['ocr'][:1000],message=ERRORS.get(row['error'],'Processing needs attention.' if row['error'] else ''))
        return item
    finally:db.close()
