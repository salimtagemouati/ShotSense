"""Durable work queue, exclusive renames, recovery, and native event monitoring."""
import concurrent.futures
import contextlib
import ctypes
import errno
import fcntl
import hashlib
import json
import logging
import math
import logging.handlers
import os
import plistlib
import select
import signal
import sqlite3
import stat
import sys
import struct
import time
import zlib
from datetime import datetime
from pathlib import Path
from .naming import NATIVE, capture_time, filename, validate_template
from .native import Native, Retryable
from .app_history import AppHistory
from .capture_provenance import apply_capture_context

DEFAULTS={'ocr_languages':['en-US','fr-FR'],'naming_template':'{date}_{time}_{app}_{slug}','ocr_profile':'pinned','grace_seconds':5,'stable_seconds':0.75,'ocr_timeout':150,'ocr_long_side':0,'app_history_seconds':300,'model_timeout':30,'retry_seconds':[15,60,300,900],'tags':True,'foundation_models':True,'dry_run':False}
SCHEMA='''
CREATE TABLE IF NOT EXISTS settings(key TEXT PRIMARY KEY,value TEXT NOT NULL);
CREATE TABLE IF NOT EXISTS files(
 id INTEGER PRIMARY KEY, identity TEXT NOT NULL UNIQUE, original_path TEXT NOT NULL,
 current_path TEXT NOT NULL, filename TEXT NOT NULL, capture_time TEXT NOT NULL,
 observed_at REAL NOT NULL,event_app TEXT NOT NULL DEFAULT '',creation_app TEXT NOT NULL DEFAULT '',app_source TEXT NOT NULL DEFAULT 'ocr',state TEXT NOT NULL,
 signature TEXT NOT NULL,stable_since REAL NOT NULL,attempts INTEGER NOT NULL DEFAULT 0,
 next_attempt REAL NOT NULL DEFAULT 0,hash TEXT,app TEXT NOT NULL DEFAULT '',
 category TEXT NOT NULL DEFAULT '',slug TEXT NOT NULL DEFAULT '',ocr TEXT NOT NULL DEFAULT '',
 analysis_method TEXT NOT NULL DEFAULT '',error TEXT NOT NULL DEFAULT '',end_to_end_seconds REAL);
CREATE TABLE IF NOT EXISTS controls(id INTEGER PRIMARY KEY, file_id INTEGER NOT NULL REFERENCES files(id), action TEXT NOT NULL, status TEXT NOT NULL DEFAULT 'pending', created_at REAL NOT NULL);
CREATE INDEX IF NOT EXISTS files_capture_idx ON files(capture_time DESC,id DESC);
CREATE TABLE IF NOT EXISTS journal(
 id INTEGER PRIMARY KEY,file_id INTEGER NOT NULL REFERENCES files(id),direction TEXT NOT NULL,
 source TEXT NOT NULL,target TEXT NOT NULL,identity TEXT NOT NULL,hash TEXT NOT NULL,
 status TEXT NOT NULL,created_at REAL NOT NULL,tag_before TEXT,tag_added TEXT, tags_done INTEGER NOT NULL DEFAULT 0,duration_seconds REAL);
CREATE INDEX IF NOT EXISTS files_current_path_idx ON files(current_path);
CREATE INDEX IF NOT EXISTS files_identity_suffix_idx ON files(substr(identity,instr(identity,':')+1));
CREATE VIRTUAL TABLE IF NOT EXISTS search_index USING fts5(filename,ocr,app,category,content='files',content_rowid='id');
CREATE TRIGGER IF NOT EXISTS files_ai AFTER INSERT ON files BEGIN
 INSERT INTO search_index(rowid,filename,ocr,app,category) VALUES(new.id,new.filename,new.ocr,new.app,new.category); END;
CREATE TRIGGER IF NOT EXISTS files_ad AFTER DELETE ON files BEGIN
 INSERT INTO search_index(search_index,rowid,filename,ocr,app,category) VALUES('delete',old.id,old.filename,old.ocr,old.app,old.category); END;
CREATE TRIGGER IF NOT EXISTS files_au AFTER UPDATE OF filename,ocr,app,category ON files BEGIN
 INSERT INTO search_index(search_index,rowid,filename,ocr,app,category) VALUES('delete',old.id,old.filename,old.ocr,old.app,old.category);
 INSERT INTO search_index(rowid,filename,ocr,app,category) VALUES(new.id,new.filename,new.ocr,new.app,new.category); END;
'''

def load_config(path,require_folder=True):
    data=DEFAULTS|json.loads(Path(path).read_text())
    if getattr(sys, 'frozen', False) and os.environ.get('SHOTSENSE_STAGING_HELPER'):
        data['helper'] = os.environ['SHOTSENSE_STAGING_HELPER']
    for key in ('folder','state_dir','helper'):
        data[key]=str(Path(data[key]).expanduser().absolute())
    if require_folder and (not Path(data['folder']).is_dir() or Path(data['folder']).is_symlink()): raise ValueError('Folder must be an existing non-symlink directory')
    if not Path(data['helper']).is_file(): raise ValueError('Build the native helper first')
    for key in ('grace_seconds','stable_seconds','ocr_timeout','model_timeout'):
        if isinstance(data[key],bool) or not isinstance(data[key],(int,float)) or not math.isfinite(data[key]) or data[key]<0 or (key.endswith('timeout') and data[key]==0): raise ValueError(f'Invalid {key}')
    if not isinstance(data['retry_seconds'],list) or not data['retry_seconds'] or any(isinstance(x,bool) or not isinstance(x,(int,float)) or not math.isfinite(x) or x<=0 for x in data['retry_seconds']): raise ValueError('Positive retry delays required')
    for key in ('tags','foundation_models','dry_run'):
        if not isinstance(data[key],bool):raise ValueError(f'Invalid {key}')
    validate_template(data['naming_template'])
    if not isinstance(data['ocr_languages'],list) or not data['ocr_languages'] or len(data['ocr_languages'])>8 or any(not isinstance(x,str) or not __import__('re').fullmatch(r'[A-Za-z]{2,3}(?:-[A-Za-z0-9]{2,8})?',x) for x in data['ocr_languages']):raise ValueError('Invalid ocr_languages')
    if data['ocr_profile'] not in ('current','pinned','cpu','gpu'):raise ValueError('Invalid ocr_profile')
    if not isinstance(data['ocr_long_side'],int) or data['ocr_long_side']!=0 and not 256<=data['ocr_long_side']<=8192:raise ValueError('ocr_long_side must be 0 or 256–8192')
    if not isinstance(data['app_history_seconds'],int) or not 10<=data['app_history_seconds']<=3600:raise ValueError('app_history_seconds must be 10–3600')
    return data

def identity(st): return f'{st.st_dev}:{st.st_ino}:{round(st.st_birthtime*1_000_000_000)}'
def signature(st): return json.dumps([st.st_size,st.st_mtime_ns])
def sha256(path):
    digest=hashlib.sha256()
    # O_NOFOLLOW prevents swapping the source for a symlink during open.
    fd=os.open(path,os.O_RDONLY|os.O_NOFOLLOW)
    with os.fdopen(fd,'rb') as stream:
        if not stat.S_ISREG(os.fstat(stream.fileno()).st_mode): raise ValueError('Not a regular file')
        for chunk in iter(lambda:stream.read(1024*1024),b''): digest.update(chunk)
    return digest.hexdigest()

def valid_png(path):
    """Check complete chunk framing and CRCs, including IEND, before native decode."""
    try:
        fd=os.open(path,os.O_RDONLY|os.O_NOFOLLOW)
        with os.fdopen(fd,'rb') as stream:
            if stream.read(8)!=b'\x89PNG\r\n\x1a\n': return False
            first=True; idat=False
            while True:
                header=stream.read(8)
                if len(header)!=8:return False
                length,kind=struct.unpack('>I4s',header)
                if length>256*1024*1024:return False
                if first and (kind!=b'IHDR' or length!=13):return False
                first=False
                remaining=length;crc=zlib.crc32(kind)
                while remaining:
                    data=stream.read(min(remaining,1024*1024))
                    if not data:return False
                    crc=zlib.crc32(data,crc);remaining-=len(data)
                checksum=stream.read(4)
                if len(checksum)!=4 or (crc&0xffffffff)!=struct.unpack('>I',checksum)[0]:return False
                idat=idat or kind==b'IDAT'
                if kind==b'IEND':return length==0 and idat and stream.read(1)==b''
    except (OSError,ValueError):return False

def screenshot_marker(path):
    lib=ctypes.CDLL('/usr/lib/libSystem.B.dylib',use_errno=True)
    get=lib.fgetxattr;get.argtypes=[ctypes.c_int,ctypes.c_char_p,ctypes.c_void_p,ctypes.c_size_t,ctypes.c_uint32,ctypes.c_int];get.restype=ctypes.c_ssize_t
    fd=os.open(path,os.O_RDONLY|os.O_NOFOLLOW)
    try:
        name=b'com.apple.metadata:kMDItemIsScreenCapture'
        size=get(fd,name,None,0,0,0)
        if size<0 or size>4096:return False
        buffer=ctypes.create_string_buffer(size)
        if get(fd,name,buffer,size,0,0)!=size:return False
        return plistlib.loads(buffer.raw) in (True,1)
    finally:os.close(fd)

def eligible(path):
    path=Path(path)
    try:
        info=path.lstat()
        if path.name.startswith('.') or path.suffix.lower()!='.png' or not stat.S_ISREG(info.st_mode):return False
        if any(x in path.name.lower() for x in ('.tmp.','.partial.','.download.')):return False
        if NATIVE.fullmatch(path.name):
            capture_time(path,info) # reject malformed capture dates
            return True
        try: return screenshot_marker(path)
        except (OSError,ValueError,plistlib.InvalidFileException):return False
    except (OSError,ValueError):return False

def matches(path,expected_identity,expected_hash,expected_signature=None):
    try:
        st=Path(path).lstat()
        return stat.S_ISREG(st.st_mode) and identity(st)==expected_identity and (expected_signature is None or signature(st)==expected_signature) and sha256(path)==expected_hash
    except (OSError,ValueError):return False

def exclusive_rename(source,target):
    """Darwin atomic no-replace rename. No fallback to overwrite-capable os.rename."""
    source,target=Path(source),Path(target)
    if source.parent!=target.parent: raise ValueError('Flat-folder renames only')
    lib=ctypes.CDLL('/usr/lib/libSystem.B.dylib',use_errno=True)
    func=lib.renameatx_np;func.argtypes=[ctypes.c_int,ctypes.c_char_p,ctypes.c_int,ctypes.c_char_p,ctypes.c_uint];func.restype=ctypes.c_int
    fd=os.open(source.parent,os.O_RDONLY|os.O_DIRECTORY)
    try:
        if func(fd,os.fsencode(source.name),fd,os.fsencode(target.name),0x00000004):
            code=ctypes.get_errno(); raise OSError(code,os.strerror(code))
        # Best-effort directory sync; APFS can reject directory fsync. SQLite stays FULL.
        with contextlib.suppress(OSError):os.fsync(fd)
    finally:os.close(fd)

class Store:
    def __init__(self,config,native=None):
        self.config=config;self.folder=Path(config['folder']);self.state=Path(config['state_dir'])
        if self.state.is_symlink():raise ValueError('State directory cannot be a symlink')
        self.state.mkdir(parents=True,exist_ok=True,mode=0o700);os.chmod(self.state,0o700)
        os.umask(0o077)
        for name in ('metadata.sqlite','metadata.sqlite-wal','metadata.sqlite-shm','operation.lock','service.log'):
            if (self.state/name).is_symlink():raise ValueError('State files cannot be symbolic links')
        self.db=sqlite3.connect(self.state/'metadata.sqlite',timeout=10,isolation_level=None)
        self.db.row_factory=sqlite3.Row
        self.db.execute('PRAGMA journal_mode=WAL');self.db.execute('PRAGMA synchronous=FULL');self.db.execute('PRAGMA foreign_keys=ON')
        self.db.executescript(SCHEMA)
        if self.setting('fts_scoped_trigger')!='1':
            self.db.execute('DROP TRIGGER IF EXISTS files_au');self.db.executescript(SCHEMA);self.set_setting('fts_scoped_trigger','1')
        os.chmod(self.state/'metadata.sqlite',0o600)
        # Additive migration; existing capture state and rename history are retained.
        for table,column,definition in [('files','creation_app',"TEXT NOT NULL DEFAULT ''"),('files','app_source',"TEXT NOT NULL DEFAULT 'ocr'"),('journal','duration_seconds','REAL'),('files','decision_trace',"TEXT NOT NULL DEFAULT '{}'"),('journal','decision_trace',"TEXT NOT NULL DEFAULT '{}'")]:
            if column not in {r[1] for r in self.db.execute(f'PRAGMA table_info({table})')}:self.db.execute(f'ALTER TABLE {table} ADD COLUMN {column} {definition}')
        self.db.execute("UPDATE files SET creation_app=event_app,app_source='creation-event' WHERE creation_app='' AND event_app!='' AND app_source='ocr'")
        self.db.execute("UPDATE journal SET duration_seconds=(SELECT end_to_end_seconds FROM files f WHERE f.id=journal.file_id AND f.state='done' AND f.current_path=journal.target) WHERE direction='rename' AND status='applied' AND duration_seconds IS NULL")
        existing=self.setting('folder')
        if existing and existing!=str(self.folder): raise ValueError('This state database belongs to a different folder')
        self.set_setting('folder',str(self.folder));self.set_setting('schema_version','3')
        self.native=native or Native(config)
        self.log=logging.getLogger(f'screenshot-manager.{self.state}')
        if not self.log.handlers:
            handler=logging.handlers.RotatingFileHandler(self.state/'service.log',maxBytes=1024*1024,backupCount=3)
            handler.setFormatter(logging.Formatter('%(asctime)s %(levelname)s %(message)s'));self.log.addHandler(handler);self.log.setLevel(logging.INFO)
    def close(self):self.db.close()
    @contextlib.contextmanager
    def lock(self):
        fd=os.open(self.state/'operation.lock',os.O_WRONLY|os.O_APPEND|os.O_CREAT|os.O_NOFOLLOW,0o600)
        with os.fdopen(fd,'a') as stream:
            try:fcntl.flock(stream,fcntl.LOCK_EX|fcntl.LOCK_NB)
            except BlockingIOError:raise ValueError('Service or another mutation command is running; stop the service first')
            try:yield
            finally:fcntl.flock(stream,fcntl.LOCK_UN)
    def setting(self,key):
        row=self.db.execute('SELECT value FROM settings WHERE key=?',(key,)).fetchone();return row[0] if row else None
    def set_setting(self,key,value):self.db.execute('INSERT INTO settings VALUES(?,?) ON CONFLICT(key) DO UPDATE SET value=excluded.value',(key,str(value)))
    def update(self,file_id,**fields):
        self.db.execute('UPDATE files SET '+','.join(f'{k}=?' for k in fields)+' WHERE id=?',(*fields.values(),file_id))
    def row(self,file_id):return self.db.execute('SELECT * FROM files WHERE id=?',(file_id,)).fetchone()
    def observe(self,path,state='pending',event_app='',observed=None,app_at_capture=None):
        st=path.lstat();now=time.time() if observed is None else observed
        captured=capture_time(path,st,historical=state=='historical');stamp=datetime.fromisoformat(captured).timestamp()
        owner=getattr(app_at_capture,'__self__',None)
        if owner and hasattr(owner,'decide') and state!='historical':trace=owner.decide(stamp,event_app)
        else:
            history_app=app_at_capture(stamp) if app_at_capture and state!='historical' else ''
            trace={'capture_timestamp':datetime.fromtimestamp(stamp).astimezone().isoformat(),'capture_unix':stamp,'creation_app':event_app,'history_app':history_app,'chosen_app':history_app or event_app,'chosen_source':'capture-history' if history_app else 'creation-event' if event_app else 'ocr','reason':'no-instrumented-history','pre_capture_app':None}
        trace=apply_capture_context(trace,path,st,state)
        chosen=trace['chosen_app'];source=trace['chosen_source']
        # Optional independent measurement supplied by a local capture harness; never used to choose an app.
        context=self.config.get('capture_context_dir')
        if context:
            try:
                trace['independent_pre_capture']=json.loads((Path(context)/(path.name+'.json')).read_text())
                trace['pre_capture_app']=trace['independent_pre_capture'].get('app')
                trace['pre_capture_app_source']='independent-fresh-query'
            except (OSError,ValueError):pass
        self.db.execute('INSERT OR IGNORE INTO files(identity,original_path,current_path,filename,capture_time,observed_at,event_app,creation_app,app_source,state,signature,stable_since) VALUES(?,?,?,?,?,?,?,?,?,?,?,?)',
                        (identity(st),str(path),str(path),path.name,captured,now,chosen,event_app,source,state,signature(st),now))
        row=self.db.execute('SELECT * FROM files WHERE identity=?',(identity(st),)).fetchone()
        self.update(row['id'],decision_trace=json.dumps(trace))
        return self.row(row['id'])
    def baseline(self):
        if self.setting('baseline_initialized'):raise ValueError('Baseline already initialized')
        # All regular files are recorded: even unrelated files must not later become new.
        self.db.execute('BEGIN IMMEDIATE')
        try:
            for path in self.folder.iterdir():
                if stat.S_ISREG(path.lstat().st_mode):self.observe(path,'historical')
            self.set_setting('baseline_initialized',datetime.now().isoformat());self.db.execute('COMMIT')
        except Exception:self.db.execute('ROLLBACK');raise
    def _rebind_identity(self,row,path,st):
        """Rebind after device-number changes only with inode/birth and content evidence."""
        old=row['identity'];new=identity(st)
        if old==new:return True
        if old.split(':',1)[-1]!=new.split(':',1)[-1]:return False
        if self.db.execute('SELECT id FROM files WHERE identity=? AND id!=?',(new,row['id'])).fetchone():return False
        try:
            if row['hash']:
                if sha256(path)!=row['hash']:return False
            elif signature(st)!=row['signature']:return False
            after=path.lstat()
            if identity(after)!=new or signature(after)!=signature(st):return False
        except (OSError,ValueError):return False
        self.db.execute('BEGIN IMMEDIATE')
        try:
            self.update(row['id'],identity=new,signature=signature(st))
            self.db.execute('UPDATE journal SET identity=? WHERE file_id=? AND identity=?',(new,row['id'],old))
            self.db.execute('COMMIT')
        except Exception:self.db.execute('ROLLBACK');raise
        self.log.info('file_id=%s identity rebound after device change',row['id'])
        return True
    def reconcile_intents(self):
        # A crash can leave the file at the target while the row still points at
        # the source. Rebind before recovery makes any rename decisions.
        for entry in self.db.execute("SELECT * FROM journal WHERE status='intent'").fetchall():
            row=self.row(entry['file_id'])
            for name in (entry['source'],entry['target']):
                try:
                    path=Path(name);st=path.lstat()
                    if stat.S_ISREG(st.st_mode) and self._rebind_identity(row,path,st):break
                except OSError:continue
    def scan(self,event_app='',observed=None,app_at_capture=None):
        for path in self.folder.iterdir():
            try:st=path.lstat()
            except FileNotFoundError:continue
            if not stat.S_ISREG(st.st_mode):continue
            row=self.db.execute('SELECT * FROM files WHERE identity=?',(identity(st),)).fetchone()
            if row is None:
                # The filesystem device number may change at reboot. A known
                # path is never treated as a new capture without reconciliation.
                candidates=self.db.execute('SELECT * FROM files WHERE current_path=? ORDER BY id DESC',(str(path),)).fetchall()
                if not candidates:
                    suffix=identity(st).split(':',1)[1]
                    candidates=self.db.execute("SELECT * FROM files WHERE substr(identity,instr(identity,':')+1)=? ORDER BY id DESC",(suffix,)).fetchall()
                for candidate in candidates:
                    if str(path)!=candidate['current_path'] and Path(candidate['current_path']).exists():continue
                    if self._rebind_identity(candidate,path,st):row=self.row(candidate['id']);break
                if row is None and candidates:
                    self.log.warning('identity reconciliation blocked: known file changed or ambiguous')
                    continue
                if row is None:
                    if not eligible(path):continue
                    historic=self.db.execute("SELECT 1 FROM files WHERE state='historical' AND (original_path=? OR current_path=?)",(str(path),str(path))).fetchone()
                    self.observe(path,state='historical' if historic else 'pending',event_app=event_app,observed=observed,app_at_capture=app_at_capture);continue
            if str(path)!=row['current_path'] and Path(row['current_path']).exists():continue # do not follow a hard-link alias
            if str(path)!=row['current_path']:
                # Respect user-driven renames; never fight them with a pending automatic rename.
                self.update(row['id'],current_path=str(path),filename=path.name,state='undone' if row['state'] in ('pending','analyzed') else row['state'])
                continue
            if row['state']=='missing' or row['state'] in ('pending','analyzed') and signature(st)!=row['signature']:
                self.update(row['id'],signature=signature(st),stable_since=time.time(),state='pending',hash=None,ocr='',slug='',next_attempt=0)
        for row in self.db.execute("SELECT * FROM files WHERE state IN ('pending','analyzed')").fetchall():
            if not os.path.lexists(row['current_path']):self.update(row['id'],state='missing',error='source-removed')
    def analysis_job(self,row):
        path=Path(row['current_path'])
        if not valid_png(path):raise Retryable('incomplete-png')
        st=path.lstat()
        if identity(st)!=row['identity'] or signature(st)!=row['signature']:raise Retryable('changed-before-analysis')
        digest=sha256(path);result=self.native.analyze(path,row['event_app'])
        if not matches(path,row['identity'],digest,row['signature']):raise Retryable('changed-during-analysis')
        return result|{'hash':digest}
    def accept(self,row,result):
        current=self.row(row['id'])
        if current['state'] not in ('pending','analyzed') or current['signature']!=row['signature']:return
        self.update(row['id'],state='analyzed',hash=result['hash'],ocr=result['ocr'],app=result['app'],category=result['category'],slug=result['slug'],analysis_method=result['method'],error='',next_attempt=0)
    def retry(self,row,error):
        current=self.row(row['id'])
        if current['state'] not in ('pending','analyzed'):return
        attempts=current['attempts']+1;delays=self.config['retry_seconds'];delay=delays[min(attempts-1,len(delays)-1)]
        self.update(row['id'],state='pending',attempts=attempts,next_attempt=time.time()+delay,error=error)
        self.log.warning('file_id=%s retry=%s reason=%s',row['id'],attempts,error)
    def target_for(self,row):return self.folder/filename(row['capture_time'],row['app'],row['slug'],self.config['naming_template'],row['category'],Path(row['current_path']).suffix)
    def rename(self,row,target=None,direction='rename',exact=False,tag_before=None,tag_added=None):
        if self.config['dry_run']:return None
        if self.db.execute("SELECT 1 FROM journal WHERE file_id=? AND status IN ('conflict','intent')",(row['id'],)).fetchone():raise ValueError('Resolve pending journal before another rename')
        source=Path(row['current_path']);target=Path(target or self.target_for(row))
        if target.parent!=self.folder or source.parent!=self.folder:raise ValueError('Unexpected folder')
        if source==target:
            if direction!='rename' or exact:raise ValueError('Source and target are identical')
            if not matches(source,row['identity'],row['hash'],row['signature']):raise ValueError('Source identity or content changed')
            # A native-metadata capture may already have its proposed name.
            # Journal metadata completion without a fictitious rename or retry loop.
            cursor=self.db.execute('INSERT INTO journal(file_id,direction,source,target,identity,hash,status,created_at,decision_trace) VALUES(?,?,?,?,?,?,?,?,?)',(row['id'],'organize',str(source),str(target),row['identity'],row['hash'],'intent',time.time(),row['decision_trace']))
            self.finish(self.db.execute('SELECT * FROM journal WHERE id=?',(cursor.lastrowid,)).fetchone())
            return cursor.lastrowid
        if not matches(source,row['identity'],row['hash'],row['signature']):raise ValueError('Source identity or content changed')
        base=target;index=1
        while True:
            if os.path.lexists(target):
                if exact:raise FileExistsError('Target already exists')
                index+=1;target=base.with_name(f'{base.stem}_{index}{base.suffix}');continue
            cursor=self.db.execute('INSERT INTO journal(file_id,direction,source,target,identity,hash,status,created_at,tag_before,tag_added,decision_trace) VALUES(?,?,?,?,?,?,?, ?,?,?,?)',
              (row['id'],direction,str(source),str(target),row['identity'],row['hash'],'intent',time.time(),tag_before,tag_added,row['decision_trace']))
            journal_id=cursor.lastrowid
            trace=json.loads(row['decision_trace']) if 'decision_trace' in row.keys() else {}
            gaps=trace.get('sampling_gaps_previous_5m',{})
            self.log.info('app_decision file_id=%s source=%s reason=%s poll_gap_min=%s median=%s max=%s',row['id'],trace.get('chosen_source'),trace.get('reason'),gaps.get('min'),gaps.get('median'),gaps.get('max'))
            if not matches(source,row['identity'],row['hash'],row['signature']):
                self.db.execute("UPDATE journal SET status='conflict' WHERE id=?",(journal_id,));raise ValueError('Source changed after journaling')
            try:exclusive_rename(source,target)
            except OSError as exc:
                # Collision races are safe, but their unapplied intents must be retired.
                self.db.execute("UPDATE journal SET status=? WHERE id=?",('collision' if exc.errno==errno.EEXIST else 'conflict',journal_id))
                if exc.errno==errno.EEXIST and not exact:index+=1;target=base.with_name(f'{base.stem}_{index}{base.suffix}');continue
                raise
            entry=self.db.execute('SELECT * FROM journal WHERE id=?',(journal_id,)).fetchone()
            self.finish(entry)
            if self.db.execute('SELECT status FROM journal WHERE id=?',(journal_id,)).fetchone()[0]!='applied':raise ValueError('Rename requires recovery; inspect journal conflict')
            return journal_id
    def finish(self,entry):
        if not matches(entry['target'],entry['identity'],entry['hash']):
            self.db.execute("UPDATE journal SET status='conflict' WHERE id=?",(entry['id'],));return
        row=self.row(entry['file_id']);target=Path(entry['target']);now=time.time()
        self.db.execute('BEGIN IMMEDIATE')
        try:
            self.update(row['id'],current_path=str(target),filename=target.name,state='undone' if entry['direction']=='undo' else 'done',signature=signature(target.lstat()),end_to_end_seconds=now-row['observed_at'])
            self.db.execute("UPDATE journal SET status='applied',duration_seconds=? WHERE id=?",(now-row['observed_at'],entry['id']));self.db.execute('COMMIT')
        except Exception:self.db.execute('ROLLBACK');raise
        self.log.info('file_id=%s %s complete seconds=%.3f',row['id'],entry['direction'],now-row['observed_at'])
        self.apply_tags(self.db.execute('SELECT * FROM journal WHERE id=?',(entry['id'],)).fetchone())
    def apply_tags(self,entry):
        if entry['tags_done'] or not self.config['tags'] or self.config['dry_run'] or self.setting('paused')=='1':return
        if not matches(entry['target'],entry['identity'],entry['hash']):return
        row=self.row(entry['file_id'])
        try:
            before=self.native.call('tags',entry['target'],timeout=10)['tags']
            if entry['direction']=='undo':
                remove=json.loads(entry['tag_added'] or '[]')
                self.native.call('tags',entry['target'],{'remove':remove,'add':[]},timeout=10)
            else:
                if entry['tag_added'] is None:
                    added=[tag for tag in (row['app'],row['category']) if tag and tag!='Unknown' and tag not in before]
                    self.db.execute('UPDATE journal SET tag_before=?,tag_added=? WHERE id=?',(json.dumps(before),json.dumps(added),entry['id']))
                else:added=json.loads(entry['tag_added'])
                self.native.call('tags',entry['target'],{'add':added,'remove':[]},timeout=10)
            self.db.execute('UPDATE journal SET tags_done=1 WHERE id=?',(entry['id'],))
        except Retryable:self.log.warning('journal_id=%s tags deferred',entry['id'])
    def recover(self):
        if self.config['dry_run']:return
        for entry in self.db.execute("SELECT * FROM journal WHERE status='intent'").fetchall():
            src=os.path.lexists(entry['source']);dst=os.path.lexists(entry['target'])
            if entry['direction']=='organize' and entry['source']==entry['target'] and matches(entry['target'],entry['identity'],entry['hash']):self.finish(entry)
            elif dst and not src and matches(entry['target'],entry['identity'],entry['hash']):self.finish(entry)
            elif src and not dst and matches(entry['source'],entry['identity'],entry['hash']):
                if self.setting('paused')=='1':continue
                try:exclusive_rename(entry['source'],entry['target']);self.finish(entry)
                except OSError:self.db.execute("UPDATE journal SET status='conflict' WHERE id=?",(entry['id'],))
            else:self.db.execute("UPDATE journal SET status='conflict' WHERE id=?",(entry['id'],))
        for entry in self.db.execute("SELECT j.* FROM journal j JOIN files f ON j.file_id=f.id WHERE j.status='applied' AND j.tags_done=0 AND j.target=f.current_path").fetchall():self.apply_tags(entry)
    def undo(self,journal_id=None):
        if self.config['dry_run']:raise ValueError('Undo unavailable in dry run')
        sql="SELECT j.* FROM journal j JOIN files f ON j.file_id=f.id WHERE j.direction='rename' AND j.status='applied' AND f.state='done' AND f.current_path=j.target"
        args=()
        if journal_id is not None:sql+=' AND j.id=?';args=(journal_id,)
        entry=self.db.execute(sql+' ORDER BY j.id DESC LIMIT 1',args).fetchone()
        if not entry:raise ValueError('No matching rename to undo')
        row=self.row(entry['file_id'])
        if not matches(entry['target'],entry['identity'],entry['hash']):raise ValueError('Renamed screenshot changed or moved')
        return self.rename(row,entry['source'],'undo',True,entry['tag_before'],entry['tag_added'])
    def finalize(self):
        if self.setting('paused')=='1' or self.config['dry_run']:return
        now=time.time()
        for row in self.db.execute("SELECT * FROM files WHERE state='analyzed'").fetchall():
            if self.setting('paused')=='1':break
            if now-row['observed_at']<self.config['grace_seconds'] or now-row['stable_since']<self.config['stable_seconds']:continue
            try:self.rename(row)
            except (OSError,ValueError):self.retry(row,'rename-precondition-failed')
    def accept_historical(self,row,result):
        self.update(row['id'],hash=result['hash'],ocr=result['ocr'],app=result['app'],category=result['category'],slug=result['slug'],analysis_method=result['method'])
    def request_control(self,file_id,action):
        if action not in ('retry','cancel'):raise ValueError('Invalid processing action')
        row=self.row(file_id)
        if not row or row['state'] not in ('pending','analyzed','cancelled'):raise ValueError('Only pending or cancelled processing can be changed')
        if self.db.execute("SELECT 1 FROM journal WHERE file_id=? AND status IN ('intent','conflict')",(file_id,)).fetchone():raise ValueError('Resolve the journal conflict before retrying')
        cursor=self.db.execute('INSERT INTO controls(file_id,action,created_at) VALUES(?,?,?)',(file_id,action,time.time()))
        self.wake();return cursor.lastrowid
    def process_controls(self,busy_id=None):
        # Only the watcher applies queue mutations, between analysis/finalization.
        for request in self.db.execute("SELECT * FROM controls WHERE status='pending' ORDER BY id").fetchall():
            if request['file_id']==busy_id:continue
            row=self.row(request['file_id'])
            allowed=row and row['state'] in ('pending','analyzed','cancelled') and not self.db.execute("SELECT 1 FROM journal WHERE file_id=? AND status IN ('intent','conflict')",(request['file_id'],)).fetchone()
            if allowed:
                if request['action']=='cancel':self.update(row['id'],state='cancelled',error='cancelled-by-user')
                else:self.update(row['id'],state='pending',next_attempt=0,error='',attempts=0)
            self.db.execute('UPDATE controls SET status=? WHERE id=?',('applied' if allowed else 'refused',request['id']))
    def wake(self):
        # Directory kqueue observes entry changes, not writes inside an existing file.
        temporary=self.state/f'control-{time.time_ns()}.tmp'
        temporary.write_text(str(time.time()));os.replace(temporary,self.state/'control')
    def pause(self,value):
        self.set_setting('paused','1' if value else '0');self.wake()

class Watcher:
    def __init__(self,store):self.store=store;self.stopping=False
    def run(self,ready=None):
        s=self.store
        if not s.setting('baseline_initialized'):raise ValueError('Initialize baseline before watching')
        s.reconcile_intents();s.recover()
        # Subscribe BEFORE startup reconciliation, eliminating the catch-up race.
        kq=select.kqueue();fds=[];history=AppHistory(s.config['app_history_seconds']);history_fd=None
        for folder in (s.folder,s.state):
            fd=os.open(folder,os.O_RDONLY|os.O_DIRECTORY);fds.append(fd)
            kq.control([select.kevent(fd,filter=select.KQ_FILTER_VNODE,flags=select.KQ_EV_ADD|select.KQ_EV_CLEAR,fflags=select.KQ_NOTE_WRITE|select.KQ_NOTE_RENAME|select.KQ_NOTE_DELETE|select.KQ_NOTE_REVOKE)],0,0)
        s.set_setting('app_history_ready','0')
        try:
            history_fd=history.start(s.config['helper'])
            kq.control([select.kevent(history_fd,filter=select.KQ_FILTER_READ,flags=select.KQ_EV_ADD|select.KQ_EV_CLEAR)],0,0)
            select.select([history_fd],[],[],3);history.drain()
            if history.samples:s.set_setting('app_history_ready','1')
        except OSError:
            history.close();history_fd=None
            s.log.warning('App history unavailable; creation-event/OCR fallback remains active')
        s.scan()
        if ready:ready()
        if __import__('threading').current_thread() is __import__('threading').main_thread():
            def stop_signal(*_):
                self.stopping=True
                # Wake a blocking kevent without an idle polling interval.
                s.wake()
            signal.signal(signal.SIGTERM,stop_signal);signal.signal(signal.SIGINT,stop_signal)
        next_history_retry=time.monotonic()+30
        future=None;job=None;next_tag_retry=time.monotonic()+30;was_paused=s.setting('paused')=='1'
        with concurrent.futures.ThreadPoolExecutor(max_workers=1) as pool:
            try:
                while not self.stopping:
                    if history_fd is None and time.monotonic()>=next_history_retry:
                        next_history_retry=time.monotonic()+30
                        try:
                            history_fd=history.start(s.config['helper'])
                            kq.control([select.kevent(history_fd,filter=select.KQ_FILTER_READ,flags=select.KQ_EV_ADD|select.KQ_EV_CLEAR)],0,0)
                            s.log.info('App history observer restarted')
                        except OSError:
                            history.close();history_fd=None
                            s.log.warning('App history restart deferred')
                    paused=s.setting('paused')=='1'
                    if was_paused and not paused:s.recover()
                    was_paused=paused
                    if future and future.done():
                        try:s.accept(job,future.result())
                        except (Retryable,OSError,ValueError) as exc:s.retry(job,str(exc) if isinstance(exc,Retryable) else type(exc).__name__)
                        future=None;job=None
                    s.process_controls(job['id'] if job else None)
                    if s.setting('paused')!='1':
                        for pending_row in s.db.execute("SELECT id,decision_trace FROM files WHERE state IN ('pending','analyzed')").fetchall():
                            trace=json.loads(pending_row['decision_trace'])
                            if 'capture_unix' in trace:
                                trace.update(history.trace(trace['capture_unix']))
                                if trace.get('independent_pre_capture'):
                                    trace['pre_capture_app']=trace['independent_pre_capture'].get('app')
                                    trace['pre_capture_app_source']='independent-fresh-query'
                                s.update(pending_row['id'],decision_trace=json.dumps(trace))
                        if time.monotonic()>=next_tag_retry:
                            for entry in s.db.execute("SELECT j.* FROM journal j JOIN files f ON j.file_id=f.id WHERE j.status='applied' AND j.tags_done=0 AND j.target=f.current_path").fetchall():s.apply_tags(entry)
                            next_tag_retry=time.monotonic()+30
                        s.finalize()
                        if future is None:
                            rows=s.db.execute("SELECT * FROM files f WHERE state='pending' AND next_attempt<=? AND stable_since<=? AND NOT EXISTS (SELECT 1 FROM journal j WHERE j.file_id=f.id AND j.status='conflict') ORDER BY observed_at",(time.time(),time.time()-s.config['stable_seconds'])).fetchall()
                            if rows:job=dict(rows[0]);future=pool.submit(s.analysis_job,job)
                    active=s.db.execute("SELECT * FROM files f WHERE state IN ('pending','analyzed') AND NOT EXISTS (SELECT 1 FROM journal j WHERE j.file_id=f.id AND j.status='conflict')").fetchall()
                    pending=len(active)
                    now=time.time()
                    deadlines=[r['next_attempt'] if r['state']=='pending' and r['next_attempt']>now else r['stable_since']+s.config['stable_seconds'] if r['state']=='pending' else max(r['observed_at']+s.config['grace_seconds'],r['stable_since']+s.config['stable_seconds']) for r in active]
                    timeout=0.25 if future else max(0.25,min(30,min(deadlines)-now)) if deadlines and s.setting('paused')!='1' else 30
                    events=kq.control(None,8,timeout)
                    history.drain()
                    if history.samples and s.setting('app_history_ready')!='1':s.set_setting('app_history_ready','1')
                    if any(e.filter==select.KQ_FILTER_VNODE and e.fflags&(select.KQ_NOTE_DELETE|select.KQ_NOTE_RENAME|select.KQ_NOTE_REVOKE) for e in events):raise ValueError('Watched folder moved or removed')
                    if any(e.ident==history_fd and e.flags&select.KQ_EV_EOF for e in events):
                        kq.control([select.kevent(history_fd,filter=select.KQ_FILTER_READ,flags=select.KQ_EV_DELETE)],0,0);history_fd=None
                        history.close();history.samples.clear();history.poll_ticks.clear();next_history_retry=time.monotonic()+5;s.log.warning('App history exited; creation-event/OCR fallback remains active')
                        s.set_setting('app_history_ready','0')
                    if any(e.ident==fds[0] for e in events):
                        observed=time.time();app=s.native.frontmost();s.scan(app,observed,history.resolve)
                    elif pending and s.setting('paused')!='1':s.scan()
            finally:
                history.close()
                kq.close()
                for fd in fds:os.close(fd)
