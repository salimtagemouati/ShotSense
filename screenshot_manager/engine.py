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
from .naming import REDACTION_VERSION, redact, NATIVE, capture_time, filename, validate_template
from .native import Native, Retryable
from .app_history import AppHistory
from .capture_provenance import apply_capture_context
from . import rules as smart_rules
from .mutations import (Directory, MutationConflict, RootOffline, identity, rename_exclusive,
                        read_finder_tags, write_finder_tags, tag_name, revision, digest_fd)

DEFAULTS={'ocr_languages':['en-US','fr-FR'],'naming_template':'{date}_{time}_{app}_{slug}','ocr_profile':'pinned','grace_seconds':5,'stable_seconds':0.75,'ocr_timeout':150,'ocr_long_side':0,'app_history_seconds':300,'model_timeout':30,'retry_seconds':[15,60,300,900],'tags':True,'foundation_models':True,'foundation_model_pixels':False,'dry_run':False}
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
CREATE INDEX IF NOT EXISTS journal_file_status_idx ON journal(file_id,status);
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
    for key in ('tags','foundation_models','foundation_model_pixels','dry_run'):
        if not isinstance(data[key],bool):raise ValueError(f'Invalid {key}')
    validate_template(data['naming_template'])
    if not isinstance(data['ocr_languages'],list) or not data['ocr_languages'] or len(data['ocr_languages'])>8 or any(not isinstance(x,str) or not __import__('re').fullmatch(r'[A-Za-z]{2,3}(?:-[A-Za-z0-9]{2,8})?',x) for x in data['ocr_languages']):raise ValueError('Invalid ocr_languages')
    if data['ocr_profile'] not in ('current','pinned','cpu','gpu'):raise ValueError('Invalid ocr_profile')
    if not isinstance(data['ocr_long_side'],int) or data['ocr_long_side']!=0 and not 256<=data['ocr_long_side']<=8192:raise ValueError('ocr_long_side must be 0 or 256–8192')
    if not isinstance(data['app_history_seconds'],int) or not 10<=data['app_history_seconds']<=3600:raise ValueError('app_history_seconds must be 10–3600')
    return data

def signature(st): return json.dumps([st.st_size,st.st_mtime_ns])
def sha256(path):
    digest=hashlib.sha256()
    # O_NOFOLLOW prevents swapping the source for a symlink during open.
    fd=os.open(path,os.O_RDONLY|os.O_NOFOLLOW)
    with os.fdopen(fd,'rb') as stream:
        if not stat.S_ISREG(os.fstat(stream.fileno()).st_mode): raise ValueError('Not a regular file')
        for chunk in iter(lambda:stream.read(1024*1024),b''): digest.update(chunk)
    return digest.hexdigest()

def valid_png(path, descriptor=None):
    """Check complete chunk framing and CRCs, including IEND, before native decode."""
    try:
        fd=os.dup(descriptor) if descriptor is not None else os.open(path,os.O_RDONLY|os.O_NOFOLLOW)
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

def exclusive_rename(source, target, *, directory=None, source_file=None):
    """Use the caller's verified directory and source for journaled renames."""
    source, target = Path(source), Path(target)
    if directory is None:
        with Directory(source.parent) as parent:
            rename_exclusive(parent, parent.name(source), parent.name(target))
            os.fsync(parent.fd)
        return
    source_name, target_name = directory.name(source), directory.name(target)
    directory.check_file(source_name, *source_file)
    rename_exclusive(directory, source_name, target_name)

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
        for table,column,definition in [('files','creation_app',"TEXT NOT NULL DEFAULT ''"),('files','app_source',"TEXT NOT NULL DEFAULT 'ocr'"),('journal','duration_seconds','REAL'),('files','decision_trace',"TEXT NOT NULL DEFAULT '{}'"),('journal','decision_trace',"TEXT NOT NULL DEFAULT '{}'"),('journal','mutation_plan','TEXT'),
                ('journal','conflict_reason',"TEXT NOT NULL DEFAULT ''"),('journal','tag_error',"TEXT NOT NULL DEFAULT ''"),
                ('journal','tag_removed','TEXT'),('files','revision',"TEXT NOT NULL DEFAULT ''"),
                ('files','redaction_version','INTEGER NOT NULL DEFAULT 0'),('files','index_return_state',"TEXT NOT NULL DEFAULT ''"),
                ('files','analysis_category',"TEXT NOT NULL DEFAULT ''")]:
            if column not in {r[1] for r in self.db.execute(f'PRAGMA table_info({table})')}:self.db.execute(f'ALTER TABLE {table} ADD COLUMN {column} {definition}')
        # Rules read the analyzed category, so a rule that sets a category never changes another rule's input.
        self.db.execute("UPDATE files SET analysis_category=category WHERE analysis_category='' AND category!='' AND analysis_method!=''")
        self.db.execute("UPDATE files SET creation_app=event_app,app_source='creation-event' WHERE creation_app='' AND event_app!='' AND app_source='ocr'")
        self.db.execute("UPDATE journal SET duration_seconds=(SELECT end_to_end_seconds FROM files f WHERE f.id=journal.file_id AND f.state='done' AND f.current_path=journal.target) WHERE direction='rename' AND status='applied' AND duration_seconds IS NULL")
        existing=self.setting('folder')
        if existing and existing!=str(self.folder): raise ValueError('This state database belongs to a different folder')
        self.set_setting('folder',str(self.folder));self.set_setting('schema_version','3')
        # A downgraded writer may update previously certified text. Invalidate its stamp
        # in SQLite itself, even when that writer has never heard of this migration.
        self.db.execute("""CREATE TRIGGER IF NOT EXISTS invalidate_redaction AFTER UPDATE OF ocr
                           ON files WHEN new.ocr != old.ocr AND new.redaction_version != 0 BEGIN
                           UPDATE files SET redaction_version=0 WHERE id=new.id; END""")
        self.db.create_function('current_redaction',1,redact)
        self.db.execute('BEGIN IMMEDIATE')
        try:
            self.db.execute("UPDATE files SET ocr=current_redaction(ocr) WHERE redaction_version!=? AND ocr!=''",
                            (REDACTION_VERSION,))
            self.db.execute('UPDATE files SET redaction_version=? WHERE redaction_version!=?',
                            (REDACTION_VERSION, REDACTION_VERSION))
            self.db.execute('COMMIT')
        except BaseException:
            self.db.execute('ROLLBACK')
            raise
        self.native=native or Native(config)
        self.rules=smart_rules.Cache(config)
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
        if 'ocr' in fields:
            fields['ocr'] = redact(fields['ocr'])
            self.db.execute('SAVEPOINT write_redacted_text')
            try:
                self._update_fields(file_id, fields)
                self._update_fields(file_id, {'redaction_version': REDACTION_VERSION})
                self.db.execute('RELEASE write_redacted_text')
            except BaseException:
                self.db.execute('ROLLBACK TO write_redacted_text')
                self.db.execute('RELEASE write_redacted_text')
                raise
        else:
            self._update_fields(file_id, fields)

    def _update_fields(self, file_id, fields):
        self.db.execute('UPDATE files SET '+','.join(f'{k}=?' for k in fields)+' WHERE id=?',(*fields.values(),file_id))
    def row(self,file_id):return self.db.execute('SELECT * FROM files WHERE id=?',(file_id,)).fetchone()
    def observe(self,path,state='pending',event_app='',observed=None,app_at_capture=None):
        st=path.lstat();now=time.time() if observed is None else observed
        frontmost = event_app if callable(event_app) else None
        event_app = '' if frontmost else event_app
        captured=capture_time(path,st,historical=state=='historical');stamp=datetime.fromisoformat(captured).timestamp()
        owner=getattr(app_at_capture,'__self__',None)
        if owner and hasattr(owner,'decide') and state!='historical':trace=owner.decide(stamp,event_app)
        else:
            history_app=app_at_capture(stamp) if app_at_capture and state!='historical' else ''
            trace={'capture_timestamp':datetime.fromtimestamp(stamp).astimezone().isoformat(),'capture_unix':stamp,'creation_app':event_app,'history_app':history_app,'chosen_app':history_app or event_app,'chosen_source':'capture-history' if history_app else 'creation-event' if event_app else 'ocr','reason':'no-instrumented-history','pre_capture_app':None}
        trace=apply_capture_context(trace,path,st,state)
        if frontmost and state!='historical' and not trace['chosen_app'] and 'shotsense_capture_id' not in trace:
            event_app = frontmost()
            if event_app:
                trace.update(creation_app=event_app,chosen_app=event_app,chosen_source='creation-event',
                             reason='history-missing-or-stale')
        chosen=trace['chosen_app'];source=trace['chosen_source']
        # Optional independent measurement supplied by a local capture harness; never used to choose an app.
        context=self.config.get('capture_context_dir')
        if context:
            try:
                trace['independent_pre_capture']=json.loads((Path(context)/(path.name+'.json')).read_text())
                trace['pre_capture_app']=trace['independent_pre_capture'].get('app')
                trace['pre_capture_app_source']='independent-fresh-query'
            except (OSError,ValueError):pass
        self.db.execute('INSERT OR IGNORE INTO files(identity,original_path,current_path,filename,capture_time,observed_at,event_app,creation_app,app_source,state,signature,stable_since,revision,redaction_version) VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?)',
                        (identity(st),str(path),str(path),path.name,captured,now,chosen,event_app,source,state,signature(st),now,revision(st),REDACTION_VERSION))
        row=self.db.execute('SELECT * FROM files WHERE identity=?',(identity(st),)).fetchone()
        self.update(row['id'],decision_trace=json.dumps(trace))
        return self.row(row['id'])
    @contextlib.contextmanager
    def mutation_root(self):
        with Directory(self.folder) as directory:
            binding = json.dumps([directory.key, str(directory.canonical)])
            stored = self.setting('mutation_root')
            if stored is None:
                cutoff = self.db.execute('SELECT coalesce(max(id),0) FROM journal').fetchone()[0]
                self.db.execute('BEGIN IMMEDIATE')
                try:
                    self.set_setting('mutation_root',binding)
                    self.set_setting('legacy_journal_cutoff',cutoff)
                    self.db.execute('COMMIT')
                except BaseException:
                    self.db.execute('ROLLBACK')
                    raise
            elif binding != stored:
                raise MutationConflict('Authorized screenshot folder was replaced or moved')
            yield directory

    def baseline(self):
        if self.setting('baseline_initialized'):raise ValueError('Baseline already initialized')
        with self.mutation_root():
            self._baseline()

    def _baseline(self):
        # All regular files are recorded: even unrelated files must not later become new.
        self.db.execute('BEGIN IMMEDIATE')
        try:
            for path in self.folder.iterdir():
                if stat.S_ISREG(path.lstat().st_mode):self.observe(path,'historical')
            self.set_setting('baseline_initialized',datetime.now().isoformat());self.db.execute('COMMIT')
        except Exception:self.db.execute('ROLLBACK');raise
    def _rebind_identity(self, row, path, info, directory):
        """Rebind across an APFS device-number change in the same authorized root."""
        old, new = row['identity'], identity(info)
        if old == new:
            return True
        if not directory.key.startswith('uuid:') or old.split(':', 1)[-1] != new.split(':', 1)[-1]:
            return False
        if self.db.execute('SELECT 1 FROM files WHERE identity=? AND id!=?', (new, row['id'])).fetchone():
            return False
        if self.has_pending_mutation(row['id']):
            return False
        try:
            if row['hash']:
                with directory.verified_file(directory.name(path), old, row['hash'], allow_device_change=True):
                    self.update(row['id'], identity=new, signature=signature(info), revision=revision(info))
            elif signature(info) == row['signature']:
                self.update(row['id'], identity=new)
            else:
                return False
        except (OSError, MutationConflict):
            return False
        self.log.info('file_id=%s identity rebound after device change', row['id'])
        return True

    def scan(self,event_app='',observed=None,app_at_capture=None):
        with self.mutation_root() as directory:
            self._scan(directory,event_app,observed,app_at_capture)

    def _scan(self, directory, event_app, observed, app_at_capture, names=None):
        for name in os.listdir(directory.fd) if names is None else names:
            info = directory.member(name)
            if info is None or not stat.S_ISREG(info.st_mode):
                continue
            path = self.folder / name
            value = identity(info)
            row = self.db.execute('SELECT * FROM files WHERE identity=?', (value,)).fetchone()
            if row is None:
                candidates = self.db.execute(
                    "SELECT * FROM files WHERE current_path=? OR substr(identity,instr(identity,':')+1)=? "
                    "ORDER BY id DESC", (str(path), value.split(':',1)[1])).fetchall()
                for candidate in candidates:
                    if str(path) != candidate['current_path'] and Path(candidate['current_path']).exists():
                        continue
                    if self._rebind_identity(candidate, path, info, directory):
                        row = self.row(candidate['id'])
                        break
                if row is None:
                    prior = next((candidate for candidate in candidates
                                  if candidate['current_path']==str(path)), None)
                    if (prior is not None and prior['hash'] and not self.has_pending_mutation(prior['id'])
                            and name.lower().endswith('.png')
                            and value.split(':',1)[1] != prior['identity'].split(':',1)[1]):
                        # A new inode gets its own record. Previous identities and journal rows can still
                        # describe the restored original if it returns to the library.
                        directory.check_binding()
                        row = self.observe(path, state='reindex',
                                           event_app=prior['event_app'], observed=observed)
                        self.update(row['id'], index_return_state='done')
                    elif (prior is None or (not prior['hash'] and prior['state'] in ('pending','missing')
                                            and not self.has_pending_mutation(prior['id']))) and eligible(path):
                        directory.check_binding()
                        self.observe(path, event_app=event_app, observed=observed, app_at_capture=app_at_capture)
                    continue
            if self.has_pending_mutation(row['id']):
                continue
            old = Path(row['current_path'])
            renamed = old != path
            if renamed:
                other = directory.member(old.name) if old.parent == self.folder else None
                if other is not None and identity(other) == value:
                    continue
            state = row['state']
            stamp = revision(info)
            changed = row['revision'] != stamp or row['signature'] != signature(info)
            fields = {'current_path':str(path), 'filename':name} if renamed else {}
            return_state = 'undone' if renamed and state in ('pending','analyzed','missing') else state
            if renamed and row['hash']:
                try:
                    with directory.verified_file(name,value,row['hash']) as (_, verified):
                        fields.update(state=row['index_return_state'] or return_state,index_return_state='',
                                      signature=signature(verified),revision=revision(verified),error='')
                except (OSError, MutationConflict):
                    fields.update(state='reindex',index_return_state=row['index_return_state'] or return_state,
                                  stable_since=time.time(),next_attempt=0)
            elif renamed and return_state=='undone':
                fields.update(state='undone',signature=signature(info),revision=stamp)
            elif changed and (state in ('done','undone','reindex') or state=='historical' and row['hash']
                              or state=='oversized' and row['index_return_state']):
                fields.update(state='reindex',index_return_state=row['index_return_state'] or state,
                              stable_since=time.time(),next_attempt=0)
            elif state=='missing' or changed and state in ('pending','analyzed','oversized'):
                fields.update(state='pending',signature=signature(info),revision=stamp,hash=None,
                              ocr='',slug='',stable_since=time.time(),next_attempt=0)
            if fields.get('state')=='reindex':
                # The queued witness will invalidate any worker from an earlier revision.
                fields.update(signature=signature(info),revision=stamp)
            if fields:
                self.update(row['id'], **fields)
        if names is None:
            for row in self.db.execute("SELECT * FROM files WHERE state IN ('pending','analyzed','reindex')").fetchall():
                if not self.has_pending_mutation(row['id']) and not os.path.lexists(row['current_path']):
                    self.note_missing(row)

    def note_missing(self,row):
        if row['state']=='reindex' and row['index_return_state']:
            self.update(row['id'],state=row['index_return_state'],index_return_state='',revision='',error='source-removed')
        else:
            self.update(row['id'],state='missing',error='source-removed')

    def analysis_job(self, row):
        path = Path(row['current_path'])
        with Directory(self.folder) as directory:
            binding = row.get('root_binding') if isinstance(row, dict) else None
            if binding and binding != json.dumps([directory.key,str(directory.canonical)]):
                raise Retryable('changed-before-analysis')
            name = directory.name(path)
            fd = os.open(name,os.O_RDONLY|os.O_NONBLOCK|os.O_NOFOLLOW,dir_fd=directory.fd)
            try:
                info = os.fstat(fd)
                if (not stat.S_ISREG(info.st_mode) or identity(info)!=row['identity'] or signature(info)!=row['signature']
                        or row['revision'] and revision(info)!=row['revision']):
                    raise Retryable('changed-before-analysis')
                directory.check_file(name,fd,info)
                if not valid_png(path,fd):
                    raise Retryable('incomplete-png')
                digest = digest_fd(fd)
                if row['state']=='reindex' and digest==row['hash'] and row['redaction_version']==REDACTION_VERSION:
                    result = {'unchanged':True}
                else:
                    analyze_file = getattr(self.native,'analyze_file',None)
                    result = (analyze_file(fd,row['event_app']) if analyze_file is not None else
                              self.native.analyze(path,row['event_app']))
                directory.check_file(name,fd,info)
                if digest_fd(fd)!=digest:
                    raise Retryable('changed-during-analysis')
                directory.check_file(name,fd,info)
                return result | {'hash':digest,'revision':revision(info)}
            except MutationConflict as exc:
                raise Retryable('changed-during-analysis') from exc
            finally:
                os.close(fd)

    def accept(self, row, result):
        current = self.row(row['id'])
        keys = ('state','identity','current_path','signature','revision','stable_since')
        if (current is None or current['state'] not in ('pending','analyzed','reindex')
                or any(current[key]!=row[key] for key in keys)):
            return
        try:
            with self.mutation_root() as directory:
                name = directory.name(row['current_path'])
                with directory.verified_file(name,row['identity'],result['hash'],json.loads(row['signature'])) as (_, info):
                    stamp = revision(info)
                    if stamp != result.get('revision', current['revision']):
                        return
                    fields = {'state':current['index_return_state'] or 'done','index_return_state':''} if current['state']=='reindex' else {'state':'analyzed'}
                    if not result.get('unchanged'):
                        fields.update(ocr=result['ocr'],app=result['app'],category=result['category'],analysis_category=result['category'],
                                      slug=result['slug'],analysis_method=result['method'])
                    self.update(row['id'], **fields, hash=result['hash'], revision=stamp, error='',next_attempt=0)
        except (OSError, MutationConflict):
            return

    def retry(self,row,error):
        current=self.row(row['id'])
        if current['state'] not in ('pending','analyzed','reindex') or current['revision']!=row['revision']:return
        if error=='ocr-image-too-large':
            self.update(row['id'],state='oversized',error=error,next_attempt=0)
            return
        attempts=current['attempts']+1;delays=self.config['retry_seconds'];delay=delays[min(attempts-1,len(delays)-1)]
        self.update(row['id'],state='reindex' if current['state']=='reindex' else 'pending',
                    attempts=attempts,next_attempt=time.time()+delay,error=error)
        self.log.warning('file_id=%s retry=%s reason=%s',row['id'],attempts,error)
    def target_for(self,row):return self.folder/filename(row['capture_time'],row['app'],row['slug'],self.config['naming_template'],row['category'],Path(row['current_path']).suffix)
    def has_pending_mutation(self, file_id):
        return self.db.execute(
            "SELECT 1 FROM journal WHERE file_id=? AND status IN ('conflict','intent')",
            (file_id,)).fetchone() is not None

    def journal_entry(self, journal_id):
        return self.db.execute('SELECT * FROM journal WHERE id=?', (journal_id,)).fetchone()

    def check_prior(self, row, prior):
        if (prior is None or prior['file_id'] != row['id'] or prior['status'] != 'applied'
                or prior['direction'] != 'rename' or prior['target'] != row['current_path']
                or prior['hash'] != row['hash']
                or prior['identity'].split(':', 1)[1] != row['identity'].split(':', 1)[1]):
            raise MutationConflict('Original rename journal changed')
        if prior['mutation_plan'] and not prior['tags_done']:
            self.apply_tags(prior)
            prior = self.journal_entry(prior['id'])
            if not prior['tags_done']:
                raise MutationConflict('Resolve deferred Finder tags before changing this capture')
        return prior

    def rename(self, row, target=None, direction='rename', exact=False, *,
               metadata=None, digest=None, signature_override=None, prior=None, remove_tags=(),
               add_tags=None, extra_tags=(), rules=(), batch=None, reverts=None, prune=()):
        if self.config['dry_run']:
            return None
        current = self.row(row['id'])
        if current is None or dict(row) != dict(current):
            raise MutationConflict('Capture record changed')
        if self.has_pending_mutation(row['id']):
            raise MutationConflict('Resolve pending journal before another rename')
        if prior is not None:
            prior = self.check_prior(row, prior)
        metadata = metadata or {}
        source = Path(row['current_path'])
        target = Path(target or self.target_for(row))
        if source == target:
            if direction == 'unorganize':
                pass
            elif direction in ('file', 'unfile'):
                raise MutationConflict('Source and target are identical')
            elif direction != 'rename' or exact:
                raise MutationConflict('Source and target are identical')
            else:
                direction = 'organize'
        elif direction == 'unorganize':
            raise MutationConflict('Reverting an in-place change cannot move the file')
        if direction in ('file', 'organize'):
            latest = self.db.execute("SELECT * FROM journal WHERE file_id=? AND status='applied' ORDER BY id DESC LIMIT 1",
                                     (row['id'],)).fetchone()
            if latest is not None and latest['mutation_plan'] and not latest['tags_done']:
                raise MutationConflict('Resolve deferred Finder tags before organizing this capture')
        expected_hash = digest if digest is not None else row['hash']
        expected_signature = signature_override or row['signature']
        if add_tags is None:
            add_tags = [metadata.get(key, row[key]) for key in ('app', 'category')]
        add_tags = list(add_tags) + [tag for tag in extra_tags if tag not in add_tags]
        with self.mutation_root() as directory:
            source_name = directory.name(source)
            with directory.verified_file(source_name, row['identity'], expected_hash,
                                         json.loads(expected_signature), allow_device_change=True) as opened:
                if prior:
                    self.mutation_plan(prior, directory)
                tag_plan = None
                if self.config['tags']:
                    tag_plan = {'add': list(dict.fromkeys(tag for tag in add_tags if tag and tag != 'Unknown')),
                                'remove': list(remove_tags)}
                plan = {'root': directory.key, 'signature': expected_signature, 'metadata': metadata,
                        'previous_metadata': {key: row[key] for key in metadata}, 'tags': tag_plan}
                if rules:
                    plan['rules'] = list(rules)
                if batch:
                    plan['batch'] = batch
                if reverts:
                    plan['reverts'] = reverts
                folder = directory.name(target).rpartition('/')[0]
                if folder and source != target:
                    # Not journaled: an interrupted move leaves at most an empty folder, never a lost file.
                    created = directory.parents(folder, create=True)
                    if created:
                        plan['created_dirs'] = created
                base = target
                index = 1
                while True:
                    target_name = directory.name(target)
                    directory.check_file(source_name, *opened)
                    if direction not in ('organize', 'unorganize') and directory.member(target_name) is not None:
                        if exact:
                            raise FileExistsError('Target already exists')
                    else:
                        cursor = self.db.execute(
                            "INSERT INTO journal(file_id,direction,source,target,identity,hash,status,created_at,decision_trace,mutation_plan) "
                            "VALUES(?,?,?,?,?,?,'intent',?,?,?)",
                            (row['id'], direction, str(source), str(target), identity(opened[1]), expected_hash,
                             time.time(), row['decision_trace'], json.dumps(plan)))
                        jid = cursor.lastrowid
                        entry = self.journal_entry(jid)
                        self.apply_intent(entry, directory, allow_collision=not exact, respect_pause=False)
                        status = self.journal_entry(jid)['status']
                        if status == 'applied':
                            if prune:
                                directory.prune(prune)
                            return jid
                        if status != 'collision':
                            raise MutationConflict(self.journal_entry(jid)['conflict_reason'])
                    index += 1
                    target = base.with_name(f'{base.stem}_{index}{base.suffix}')

    def mutation_plan(self, entry, directory):
        if entry['mutation_plan'] is not None:
            plan = json.loads(entry['mutation_plan'])
            if plan['root'] != directory.key:
                raise MutationConflict('Journal belongs to a different screenshot folder')
            return plan
        if entry['id'] <= int(self.setting('legacy_journal_cutoff') or 0):
            raise MutationConflict('Older journal has no verified screenshot folder binding')
        # Build 18 rows created against an already bound folder remain readable.
        row = self.row(entry['file_id'])
        add = json.loads(entry['tag_added']) if entry['tag_added'] is not None else [
            tag for tag in (row['app'], row['category']) if tag and tag != 'Unknown']
        tags = {'add': add, 'remove': []}
        if entry['direction'] == 'undo':
            tags = {'add': [], 'remove': add if entry['tag_added'] is not None else []}
        return {'signature': row['signature'], 'metadata': {}, 'tags': tags}

    def apply_intent(self, entry, directory, *, allow_collision=False, respect_pause=True):
        try:
            source = directory.name(entry['source'])
            target = directory.name(entry['target'])
            plan = self.mutation_plan(entry, directory)
            row = self.row(entry['file_id'])
            if (row is None or row['current_path'] != entry['source']
                    or row['identity'].split(':', 1)[1] != entry['identity'].split(':', 1)[1]
                    or entry['direction'] not in ('rename', 'organize', 'undo', 'unorganize', 'file', 'unfile')
                    or (source == target) != (entry['direction'] in ('organize', 'unorganize'))):
                raise MutationConflict('Journal no longer matches the capture record')
            expected_signature = json.loads(plan['signature'])
            verify = (entry['identity'], entry['hash'], expected_signature)
            if source != target:
                src, dst = directory.member(source), directory.member(target)
                if src is not None and dst is not None:
                    raise MutationConflict('Journal destination is occupied')
                if src is not None:
                    if respect_pause and self.setting('paused') == '1':
                        return
                    with directory.verified_file(source, *verify, allow_device_change=True) as opened:
                        exclusive_rename(entry['source'], entry['target'], directory=directory, source_file=opened)
                        moved = directory.member(target)
                        if moved is None or identity(moved) != identity(opened[1]) or directory.member(source) is not None:
                            raise MutationConflict('Cannot verify the result of the exclusive rename')
            if source != target:
                # Replay must also flush a rename completed before a crash or sync error.
                try:
                    directory.sync(target)
                    if source.rpartition('/')[0] != target.rpartition('/')[0]:
                        directory.sync(source)
                except OSError:
                    self.db.execute("UPDATE journal SET conflict_reason=? WHERE id=?",
                                    ('Directory sync failed; rename durability pending', entry['id']))
                    return
            with directory.verified_file(target, *verify, allow_device_change=True) as opened:
                self.finish(entry, directory, target, opened, plan)
        except RootOffline as exc:
            self.db.execute('UPDATE journal SET conflict_reason=? WHERE id=?', (str(exc), entry['id']))
        except MutationConflict as exc:
            self.db.execute("UPDATE journal SET status='conflict',conflict_reason=? WHERE id=?", (str(exc), entry['id']))
        except OSError as exc:
            collided = exc.errno == errno.EEXIST
            self.db.execute('UPDATE journal SET status=?,conflict_reason=? WHERE id=?',
                            ('collision' if collided and allow_collision else 'conflict',
                             'Journal destination is occupied' if collided else 'Filesystem operation could not be verified',
                             entry['id']))
            if not collided or not allow_collision:
                raise
        else:
            self.apply_tags(self.journal_entry(entry['id']))

    @staticmethod
    def finished_state(entry, row):
        if entry['direction'] == 'undo':
            return 'undone'
        # In-place rule changes keep a historical or undone capture in that state.
        if (entry['direction'] in ('organize', 'unorganize', 'file', 'unfile')
                and row['state'] in ('done', 'historical', 'undone')):
            return row['state']
        return 'done'

    def finish(self, entry, directory, target, opened, plan):
        row = self.row(entry['file_id'])
        now = time.time()
        directory.check_file(target, *opened)
        self.db.execute('BEGIN IMMEDIATE')
        try:
            self.update(
                row['id'], **plan['metadata'], hash=entry['hash'], identity=identity(opened[1]),
                current_path=entry['target'], filename=Path(target).name, state=self.finished_state(entry, row),
                signature=signature(opened[1]),revision=revision(opened[1]),end_to_end_seconds=now-row['observed_at'])
            self.db.execute(
                "UPDATE journal SET status='applied',duration_seconds=?,conflict_reason='',tags_done=? WHERE id=?",
                (now-row['observed_at'], int(plan['tags'] is None), entry['id']))
            directory.check_file(target, *opened)
            self.db.execute('COMMIT')
        except BaseException:
            self.db.execute('ROLLBACK')
            raise
        self.log.info('file_id=%s %s complete seconds=%.3f', row['id'], entry['direction'], now-row['observed_at'])

    def apply_tags(self, entry):
        if (entry['status'] != 'applied' or entry['tags_done'] or not self.config['tags']
                or self.config['dry_run'] or self.setting('paused') == '1'):
            return
        try:
            with self.mutation_root() as directory:
                name = directory.name(entry['target'])
                directory.name(entry['source'])
                plan = self.mutation_plan(entry, directory)
                row = self.row(entry['file_id'])
                if row is None or row['current_path'] != entry['target'] or row['hash'] != entry['hash']:
                    raise MutationConflict('Finder tag target is no longer the current capture')
                with directory.verified_file(name, entry['identity'], entry['hash'], json.loads(plan['signature']),
                                             allow_device_change=True) as opened:
                    self.apply_tag_delta(entry, directory, name, opened, plan['tags'])
        except MutationConflict as exc:
            self.db.execute('UPDATE journal SET tag_error=? WHERE id=?', (str(exc), entry['id']))
            self.log.warning('journal_id=%s Finder tags deferred: %s', entry['id'], exc)
        except OSError:
            self.db.execute("UPDATE journal SET tag_error='Finder tag storage is unavailable' WHERE id=?", (entry['id'],))
            self.log.warning('journal_id=%s Finder tag storage unavailable', entry['id'])

    def apply_tag_delta(self, entry, directory, name, opened, delta):
        fd, info = opened
        before = read_finder_tags(fd)
        names = {tag_name(tag) for tag in before}
        if entry['tag_removed'] is None:
            added = [tag for tag in delta['add'] if tag not in names]
            removed = [tag for tag in delta['remove'] if tag in before or tag + '\n0' in before]
            self.db.execute('UPDATE journal SET tag_before=?,tag_added=?,tag_removed=? WHERE id=?',
                            (json.dumps(before), json.dumps(added), json.dumps(removed), entry['id']))
        else:
            added = json.loads(entry['tag_added'])
            removed = json.loads(entry['tag_removed'])
        after = [tag for tag in before if tag not in removed and
                 not (tag.endswith('\n0') and tag_name(tag) in removed)]
        after.extend(tag + '\n0' for tag in added if tag not in names)
        directory.check_file(name, fd, info)
        write_finder_tags(fd, before, after)
        # xattr updates can change ctime. Revalidate bytes and current binding before recording success.
        with directory.verified_file(name, entry['identity'], entry['hash'], allow_device_change=True) as (_,info):
            self.update(entry['file_id'],revision=revision(info))
            self.db.execute("UPDATE journal SET tags_done=1,tag_error='' WHERE id=?", (entry['id'],))

    def recover(self):
        if self.config['dry_run']:
            return
        for entry in self.db.execute("SELECT * FROM journal WHERE status='intent' ORDER BY id").fetchall():
            try:
                with self.mutation_root() as directory:
                    self.apply_intent(entry, directory)
            except RootOffline as exc:
                self.db.execute('UPDATE journal SET conflict_reason=? WHERE id=?', (str(exc), entry['id']))
            except MutationConflict as exc:
                self.db.execute("UPDATE journal SET status='conflict',conflict_reason=? WHERE id=?", (str(exc), entry['id']))
            except OSError:
                self.log.warning('journal_id=%s filesystem recovery conflict', entry['id'])
        self.recover_tags()

    def recover_tags(self):
        if not self.config['tags'] or self.config['dry_run'] or self.setting('paused')=='1':
            return
        for entry in self.db.execute(
            "SELECT j.* FROM journal j JOIN files f ON j.file_id=f.id "
            "WHERE j.status='applied' AND j.tags_done=0 AND NOT EXISTS "
            "(SELECT 1 FROM journal newer WHERE newer.file_id=j.file_id AND newer.id>j.id AND newer.status='applied') "
            "ORDER BY j.id").fetchall():
            self.apply_tags(entry)

    def undo(self, journal_id=None):
        if self.config['dry_run']:
            raise ValueError('Undo unavailable in dry run')
        sql = ("SELECT j.* FROM journal j JOIN files f ON j.file_id=f.id "
               "WHERE j.direction='rename' AND j.status='applied' AND f.state='done' AND f.current_path=j.target")
        args = ()
        if journal_id is not None:
            sql += ' AND j.id=?'
            args = (journal_id,)
        entry = self.db.execute(sql+' ORDER BY j.id DESC LIMIT 1', args).fetchone()
        if not entry:
            raise ValueError('No matching rename to undo')
        row = self.row(entry['file_id'])
        entry = self.check_prior(row, entry)
        old = json.loads(entry['mutation_plan'])['previous_metadata'] if entry['mutation_plan'] else {}
        created = json.loads(entry['mutation_plan']).get('created_dirs', ()) if entry['mutation_plan'] else ()
        return self.rename(row, entry['source'], 'undo', True, prior=entry, metadata=old,
                           add_tags=json.loads(entry['tag_removed'] or '[]'),
                           remove_tags=json.loads(entry['tag_added'] or '[]'), prune=created)
    def finalize(self):
        if self.setting('paused')=='1' or self.config['dry_run']:return
        now=time.time()
        for row in self.db.execute("SELECT * FROM files WHERE state='analyzed'").fetchall():
            if self.setting('paused')=='1':break
            if now-row['observed_at']<self.config['grace_seconds'] or now-row['stable_since']<self.config['stable_seconds']:continue
            try:
                metadata,extra,matched,place=self.rule_decision(row)
                target=self.target_for(dict(row)|metadata)
                if place:target=smart_rules.place(self.folder,target,place)
                self.rename(row,target,metadata=metadata or None,extra_tags=extra,rules=matched)
            except (OSError,ValueError):
                if not self.has_pending_mutation(row['id']):self.retry(row,'rename-precondition-failed')
    def rule_decision(self,row):
        """Smart Rules for a new capture. A rules failure never blocks naming or organization."""
        try:
            document=self.rules.get()
            if not document.get('watching',True):
                return {},[],[],None
            decision=smart_rules.decide(self.rules.compiled(),row)
        except Exception:
            self.log.warning('file_id=%s smart rules skipped',row['id'])
            return {},[],[],None
        metadata={'category':decision.category} if decision.category and decision.category!=row['category'] else {}
        place=(decision.folder,decision.name) if decision.folder or decision.name else None
        return metadata,decision.tags,decision.matched,place
    def organize(self,row,*,add_tags=(),metadata=None,batch=None):
        """Add tags or change indexed metadata in place, as one journaled and undoable change."""
        latest=self.db.execute("SELECT * FROM journal WHERE file_id=? AND status='applied' ORDER BY id DESC LIMIT 1",(row['id'],)).fetchone()
        if latest is not None and latest['mutation_plan'] and not latest['tags_done']:
            raise MutationConflict('Resolve deferred Finder tags before organizing this capture')
        return self.rename(row,row['current_path'],metadata=metadata or {},add_tags=list(add_tags),batch=batch)
    def file(self,row,target,*,add_tags=(),metadata=None,batch=None,rules=()):
        """Move or rename an existing capture inside the authorized folder, as one journaled, undoable change."""
        return self.rename(row,target,'file',metadata=metadata or {},add_tags=list(add_tags),batch=batch,rules=rules)
    def unfile(self,journal_id):
        entry=self.journal_entry(journal_id)
        if entry is None or entry['direction']!='file' or entry['status']!='applied' or not entry['mutation_plan']:
            raise MutationConflict('Only an applied rule move can be reverted')
        if self.db.execute("SELECT 1 FROM journal WHERE direction='unfile' AND status='applied' AND json_extract(mutation_plan,'$.reverts')=?",(journal_id,)).fetchone():
            raise MutationConflict('This change was already reverted')
        row=self.row(entry['file_id'])
        if row is None or row['current_path']!=entry['target'] or row['hash']!=entry['hash']:
            raise MutationConflict('The capture changed after this change was applied')
        plan=json.loads(entry['mutation_plan'])
        old={key:value for key,value in plan.get('previous_metadata',{}).items() if row[key]==plan['metadata'].get(key)}
        return self.rename(row,entry['source'],'unfile',True,metadata=old,
                           add_tags=json.loads(entry['tag_removed'] or '[]'),
                           remove_tags=json.loads(entry['tag_added'] or '[]'),reverts=journal_id,
                           prune=plan.get('created_dirs',()))
    def unorganize(self,journal_id):
        entry=self.journal_entry(journal_id)
        if entry is None or entry['direction']!='organize' or entry['status']!='applied' or not entry['mutation_plan']:
            raise MutationConflict('Only an applied in-place change can be reverted')
        if self.db.execute("SELECT 1 FROM journal WHERE direction='unorganize' AND status='applied' AND json_extract(mutation_plan,'$.reverts')=?",(journal_id,)).fetchone():
            raise MutationConflict('This change was already reverted')
        row=self.row(entry['file_id'])
        if row is None or row['current_path']!=entry['target'] or row['hash']!=entry['hash']:
            raise MutationConflict('The capture changed after this change was applied')
        plan=json.loads(entry['mutation_plan'])
        # Restore metadata only where the later value is still the one this change set.
        old={key:value for key,value in plan.get('previous_metadata',{}).items() if row[key]==plan['metadata'].get(key)}
        return self.rename(row,row['current_path'],'unorganize',metadata=old,
                           add_tags=json.loads(entry['tag_removed'] or '[]'),
                           remove_tags=json.loads(entry['tag_added'] or '[]'),reverts=journal_id)
    def accept_historical(self,row,result):
        self.update(row['id'],hash=result['hash'],revision=result.get('revision',row['revision']),ocr=result['ocr'],app=result['app'],category=result['category'],analysis_category=result['category'],slug=result['slug'],analysis_method=result['method'])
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
    reconciliation_seconds = 30
    settle_seconds = 0.15

    def __init__(self, store):
        self.store = store
        self.stopping = False

    def run(self, ready=None, owner_pid=None):
        s = self.store
        if owner_pid is not None and os.getppid()!=owner_pid:
            raise ValueError('The staging organizer requires its owning app')
        if not s.setting('baseline_initialized'):
            raise ValueError('Initialize baseline before watching')
        history = AppHistory(s.config['app_history_seconds'])
        history_fd = root_fd = None
        next_history = 0
        history_ready = False
        kq = select.kqueue()
        completed_read, completed_write = os.pipe()
        os.set_blocking(completed_read, False)
        os.set_blocking(completed_write, False)
        state_fd = os.open(s.state, os.O_RDONLY|os.O_DIRECTORY|os.O_NOFOLLOW)
        flags = select.KQ_NOTE_WRITE | select.KQ_NOTE_RENAME | select.KQ_NOTE_DELETE | select.KQ_NOTE_REVOKE
        detached = select.KQ_NOTE_RENAME | select.KQ_NOTE_DELETE | select.KQ_NOTE_REVOKE

        def register(fd, filter_kind, events=0):
            kq.control([select.kevent(fd,filter=filter_kind,flags=select.KQ_EV_ADD|select.KQ_EV_CLEAR,fflags=events)],0,0)

        def watch_root():
            nonlocal root_fd
            try:
                with s.mutation_root() as directory:
                    root_fd = os.dup(directory.fd)
                    register(root_fd,select.KQ_FILTER_VNODE,flags)
            except (OSError, MutationConflict):
                if root_fd is not None:
                    os.close(root_fd)
                root_fd = None

        def scan_full(*, recover=False, event=False):
            if root_fd is None:
                return
            observed = time.time()
            app = None
            def frontmost_once():
                nonlocal app
                if app is None:
                    app = s.native.frontmost()
                return app
            try:
                if recover:
                    s.recover()
                s.scan(frontmost_once if event else '',observed,history.resolve)
            except (OSError, MutationConflict) as exc:
                s.log.warning('Screenshot reconciliation deferred: %s', type(exc).__name__)

        def start_history(wait=False):
            nonlocal history_fd, next_history
            try:
                history_fd = history.start(s.config['helper'])
                register(history_fd,select.KQ_FILTER_READ)
                if wait:
                    select.select([history_fd],[],[],3)
                    history.drain()
            except OSError:
                history.close()
                history_fd = None
                next_history = time.monotonic()+30
                s.log.warning('App history unavailable; creation-event/OCR fallback remains active')

        def worker_completed(_):
            with contextlib.suppress(OSError):
                os.write(completed_write,b'1')

        def stop_signal(*_):
            self.stopping = True
            worker_completed(None)

        installed_signals = {}
        if __import__('threading').current_thread() is __import__('threading').main_thread():
            for sig in (signal.SIGTERM,signal.SIGINT):
                installed_signals[sig] = signal.signal(sig,stop_signal)
        try:
            register(state_fd,select.KQ_FILTER_VNODE,flags)
            register(completed_read,select.KQ_FILTER_READ)
            if owner_pid is not None:
                register(owner_pid,select.KQ_FILTER_PROC,select.KQ_NOTE_EXIT)
            watch_root()
            start_history(wait=True)
            s.set_setting('app_history_ready','0')
            s.recover()
            scan_full()
            if ready:
                ready()
            reconcile_at = time.monotonic()+self.reconciliation_seconds
            tag_at = time.monotonic()+30
            dirty_at = None
            was_paused = s.setting('paused')=='1'
            future = job = None
            with concurrent.futures.ThreadPoolExecutor(max_workers=1) as pool, contextlib.ExitStack() as shutdown:
                if isinstance(s.native, Native):
                    shutdown.callback(s.native.cancel_analysis)
                while not self.stopping:
                    now = time.monotonic()
                    if history_fd is None and now>=next_history:
                        start_history()
                    if history_ready != bool(history.samples):
                        history_ready = bool(history.samples)
                        s.set_setting('app_history_ready','1' if history_ready else '0')
                    paused = s.setting('paused')=='1'
                    resumed = was_paused and not paused
                    was_paused = paused
                    if now>=reconcile_at:
                        reattached = root_fd is None
                        if reattached:
                            watch_root()
                        if root_fd is None:
                            s.recover()
                        else:
                            scan_full(recover=True, event=dirty_at is not None)
                        reconcile_at = now+self.reconciliation_seconds
                        dirty_at = None
                    elif dirty_at is not None and now>=dirty_at:
                        scan_full(recover=resumed,event=True)
                        dirty_at = None
                    elif resumed:
                        s.recover()
                    if future is not None and future.done():
                        try:
                            s.accept(job,future.result())
                        except (Retryable,OSError,ValueError) as exc:
                            s.retry(job,str(exc) if isinstance(exc,Retryable) else type(exc).__name__)
                        future = job = None
                    s.process_controls(job['id'] if job else None)
                    if now>=tag_at:
                        s.recover_tags()
                        tag_at = now+30
                    deadlines = [reconcile_at,tag_at]
                    if dirty_at is not None:
                        deadlines.append(dirty_at)
                    if history_fd is None:
                        deadlines.append(next_history)
                    if not paused and root_fd is not None:
                        self.record_attribution(history)
                        s.finalize()
                        if future is None:
                            job, checkpoint = self.next_analysis()
                            if job is not None:
                                future = pool.submit(s.analysis_job,job)
                                future.add_done_callback(worker_completed)
                            if checkpoint is not None:
                                deadlines.append(checkpoint)
                        next_rename = s.db.execute(
                            "SELECT min(max(observed_at+?,stable_since+?)) FROM files f "
                            "WHERE state='analyzed' AND NOT EXISTS (SELECT 1 FROM journal j WHERE j.file_id=f.id "
                            "AND j.status IN ('intent','conflict'))",
                            (s.config['grace_seconds'],s.config['stable_seconds'])).fetchone()[0]
                        if next_rename is not None:
                            deadlines.append(time.monotonic()+max(0.05,next_rename-time.time()))
                    for event in kq.control(None,8,max(0,min(deadlines)-time.monotonic())):
                        if event.filter==select.KQ_FILTER_PROC and event.ident==owner_pid:
                            self.stopping = True
                        elif event.ident==completed_read:
                            with contextlib.suppress(BlockingIOError):
                                os.read(completed_read,4096)
                        elif event.ident==history_fd:
                            if history.drain():
                                reconcile_at = time.monotonic()
                            if event.flags & select.KQ_EV_EOF:
                                history.close()
                                history_fd = None
                                history.samples.clear()
                                history.poll_ticks.clear()
                                next_history = time.monotonic()+5
                        elif event.ident==root_fd:
                            if event.fflags & detached:
                                os.close(root_fd)
                                root_fd = None
                                reconcile_at = time.monotonic()+self.settle_seconds
                            elif dirty_at is None:
                                dirty_at = time.monotonic()+self.settle_seconds
                        elif event.ident==state_fd and event.fflags & detached:
                            raise ValueError('Organizer state directory moved or disappeared')
        finally:
            history.close()
            kq.close()
            for fd in (root_fd,state_fd,completed_read,completed_write):
                if fd is not None:
                    os.close(fd)
            for sig, handler in installed_signals.items():
                signal.signal(sig,handler)

    def next_analysis(self):
        s = self.store
        now = time.time()
        stable = s.config['stable_seconds']
        row = s.db.execute(
            "SELECT * FROM files f WHERE state IN ('pending','reindex') "
            "AND NOT EXISTS (SELECT 1 FROM journal j WHERE j.file_id=f.id AND j.status IN ('intent','conflict')) "
            "ORDER BY max(next_attempt,stable_since+?),observed_at LIMIT 1",(stable,)).fetchone()
        if row is None:
            return None,None
        due = max(row['next_attempt'],row['stable_since']+stable)
        if due>now:
            return None,time.monotonic()+due-now
        try:
            with s.mutation_root() as directory:
                name = directory.name(row['current_path'])
                info = directory.member(name)
                if info is None or not stat.S_ISREG(info.st_mode) or identity(info)!=row['identity']:
                    s.note_missing(row)
                    return None,time.monotonic()+0.05
                if row['revision']!=revision(info) or row['signature']!=signature(info):
                    s._scan(directory,'',None,None,names=(name,))
                    return None,time.monotonic()+0.05
        except (OSError, MutationConflict):
            return None,time.monotonic()+self.reconciliation_seconds
        return dict(row)|{'root_binding':s.setting('mutation_root')},None

    def record_attribution(self, history):
        s = self.store
        for row in s.db.execute("SELECT id,decision_trace FROM files WHERE state IN ('pending','analyzed')"):
            trace = json.loads(row['decision_trace'])
            if 'capture_unix' not in trace:
                continue
            trace.update(history.trace(trace['capture_unix']))
            if trace.get('independent_pre_capture'):
                trace['pre_capture_app'] = trace['independent_pre_capture'].get('app')
                trace['pre_capture_app_source'] = 'independent-fresh-query'
            updated = json.dumps(trace)
            if updated != row['decision_trace']:
                s.update(row['id'],decision_trace=updated)
