#!/usr/bin/env python3
"""Apply one explicitly approved, digest-bound correction through the rename journal."""
import argparse,hashlib,json,os,sys
from pathlib import Path
root=Path(__file__).resolve().parents[1];sys.path.insert(0,str(root))
from screenshot_manager.engine import Store,load_config,matches
from screenshot_manager.lifecycle import Service
from screenshot_manager.naming import filename,evidence
from screenshot_manager.native import Retryable

def apply(store,plan):
    if store.config['dry_run']:raise ValueError('Correction unavailable in dry run')
    row=store.row(plan['file_id'])
    if not row or row['state']!='done' or row['current_path']!=plan['current_path'] or row['identity']!=plan['identity'] or row['hash']!=plan['sha256']:raise ValueError('Capture record changed')
    source=Path(row['current_path']);target=store.folder/plan['proposed_filename']
    if source.parent!=store.folder or target.parent!=store.folder or os.path.lexists(target) or not matches(source,row['identity'],row['hash'],row['signature']):raise ValueError('Source changed or destination occupied')
    proposal=evidence(row['ocr'],row['event_app'])
    expected=filename(row['capture_time'],proposal['app'],proposal['slug'],store.config['naming_template'],proposal['category'],source.suffix)
    if proposal['ambiguous'] or expected!=target.name or proposal['category']!=plan['new_category']:raise ValueError('Naming evidence or configuration changed')
    prior=store.db.execute("select * from journal where id=? and file_id=? and status='applied' and direction='rename'",(plan['source_journal'],row['id'])).fetchone()
    if not prior or prior['target']!=str(source) or prior['hash']!=row['hash']:raise ValueError('Original rename journal changed')
    old={k:row[k] for k in ('app','category','slug','analysis_method')}
    store.update(row['id'],app=proposal['app'],category=proposal['category'],slug=proposal['slug'],analysis_method=proposal['method'])
    try:journal_id=store.rename(store.row(row['id']),target,exact=True)
    except Exception:
        # If the rename happened, the journal recovers it on restart. If it did
        # not, restore prior metadata; never move/overwrite a file in rollback.
        current=store.row(row['id'])
        if current['current_path']==str(source) and source.exists() and not target.exists():store.update(row['id'],**old)
        raise
    warning=''
    originally_added=json.loads(prior['tag_added'] or '[]')
    if store.config['tags'] and old['category']!=proposal['category'] and old['category'] in originally_added:
        try:store.native.call('tags',target,{'remove':[old['category']],'add':[]},timeout=10)
        except (Retryable,OSError):warning='Previous service-added category tag could not be removed.'
    return {'journal_id':journal_id,'path':str(target),'warning':warning}

def main():
    p=argparse.ArgumentParser();p.add_argument('plan',type=Path);p.add_argument('--approve',required=True);p.add_argument('--config',default=str(Path.home()/'Library/Application Support/ScreenshotManager/config.json'));a=p.parse_args()
    data=a.plan.read_bytes()
    if hashlib.sha256(data).hexdigest()!=a.approve:raise ValueError('Approval digest does not match the plan')
    plan=json.loads(data);config=load_config(a.config)
    if plan.get('folder')!=config['folder']:raise ValueError('Plan belongs to a different folder')
    service=Service(a.config,config)
    with service.stopped_for_operation():
        store=Store(config)
        try:
            with store.lock():print(json.dumps(apply(store,plan),ensure_ascii=False))
        finally:store.close()
if __name__=='__main__':main()
