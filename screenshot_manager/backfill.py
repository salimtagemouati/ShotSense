"""Read-only historical rename proposals and explicit digest-bound application."""
import hashlib
import json
import os
import unicodedata
from pathlib import Path
from .engine import eligible, identity, signature, sha256, matches
from .naming import filename, CATEGORIES, app_name, slugify

def name_key(name):return unicodedata.normalize('NFC',name).casefold()

def plan(store,output):
    s=store
    if not s.setting('baseline_initialized'):raise ValueError('Initialize baseline first')
    entries=[];reserved=set(name_key(p.name) for p in s.folder.iterdir())
    for path in sorted(s.folder.iterdir()):
        if not eligible(path):continue
        row=s.db.execute('SELECT * FROM files WHERE identity=?',(identity(path.lstat()),)).fetchone()
        if not row or row['state']!='historical':continue
        try:
            store_sig=signature(path.lstat())
            if store_sig!=row['signature']:
                s.update(row['id'],signature=store_sig)
                row=s.row(row['id'])
            result=s.analysis_job(dict(row));s.accept_historical(row,result)
            row=s.row(row['id']);name=filename(row['capture_time'],result['app'],result['slug'],s.config['naming_template'],result['category'],path.suffix);base=Path(name);index=1
            while name_key(name) in reserved or os.path.lexists(s.folder/name):index+=1;name=f'{base.stem}_{index}{base.suffix}'
            reserved.add(name_key(name))
            entries.append({'id':row['id'],'old_name':path.name,'new_name':name,'identity':row['identity'],'signature':row['signature'],'hash':result['hash'],'capture_time':row['capture_time'],'app':result['app'],'category':result['category'],'slug':result['slug']})
        except Exception as exc:
            # No secret-bearing exception messages or failed inference fallback.
            entries.append({'id':row['id'],'old_name':path.name,'error':type(exc).__name__})
    payload={'version':1,'folder':str(s.folder),'naming_template':s.config['naming_template'],'entries':entries}
    data=(json.dumps(payload,indent=2,ensure_ascii=False)+'\n').encode()
    output=Path(output).absolute();output.parent.mkdir(parents=True,exist_ok=True,mode=0o700)
    if output.parent==s.folder:raise ValueError('Store approval plans outside screenshots folder')
    fd=os.open(output,os.O_WRONLY|os.O_CREAT|os.O_EXCL,0o400)
    with os.fdopen(fd,'wb') as stream:stream.write(data);stream.flush();os.fsync(stream.fileno())
    return {'path':str(output),'digest':hashlib.sha256(data).hexdigest(),'entries':entries}

def apply(store,path,approved_digest,ids=None):
    data=Path(path).read_bytes()
    if hashlib.sha256(data).hexdigest()!=approved_digest:raise ValueError('Approval digest does not match this plan')
    proposal=json.loads(data)
    if proposal.get('version')!=1 or proposal.get('folder')!=str(store.folder):raise ValueError('Plan belongs to another folder or version')
    entries=proposal['entries'];selected=[e for e in entries if not e.get('error') and (ids is None or e['id'] in ids)]
    if not selected:raise ValueError('No approved entries')
    if ids is not None and set(ids)!={e['id'] for e in selected}:raise ValueError('Selected ids missing or failed analysis')
    seen=set();targets=set()
    for e in selected:
        for key in ('old_name','new_name'):
            name=e[key]
            if not isinstance(name,str) or Path(name).name!=name or '/' in name or name.startswith('.') or not name.lower().endswith('.png'):raise ValueError('Unsafe filename in plan')
        if e['id'] in seen or name_key(e['new_name']) in targets:raise ValueError('Duplicate plan entry or target')
        seen.add(e['id']);targets.add(name_key(e['new_name']))
        row=store.row(e['id']);source=store.folder/e['old_name'];target=store.folder/e['new_name']
        if not row or row['state']!='historical' or row['current_path']!=str(source):raise ValueError('Historical entry moved or changed')
        if row['identity']!=e['identity'] or row['capture_time']!=e['capture_time'] or not matches(source,e['identity'],e['hash'],e['signature']):raise ValueError('Historical content or identity changed')
        if os.path.lexists(target):raise FileExistsError('Approved destination now exists; make a new plan')
        # Proposed content is digest-approved, but still validate naming data against its rules.
        if e['app']!=app_name(e['app']) or e['slug']!=slugify(e['slug']) or e['category'] not in CATEGORIES:raise ValueError('Invalid naming data')
        expected=filename(e['capture_time'],e['app'],e['slug'],proposal.get('naming_template','{date}_{time}_{app}_{slug}'),e['category'],source.suffix)
        stem=Path(expected).stem
        if target.name!=expected and not __import__('re').fullmatch(__import__('re').escape(stem)+r'_(?:[2-9]|[1-9][0-9]+)'+__import__('re').escape(source.suffix),target.name):raise ValueError('Target differs from approved naming convention')
    journals=[]
    for e in selected:
        metadata = {key: e[key] for key in ('app', 'slug', 'category')}
        journals.append(store.rename(store.row(e['id']), store.folder/e['new_name'], exact=True,
                                     metadata=metadata, digest=e['hash'], signature_override=e['signature']))
    return journals
