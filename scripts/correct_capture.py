#!/usr/bin/env python3
"""Apply one explicitly approved, digest-bound correction through the rename journal."""
import argparse,hashlib,json,sys
from pathlib import Path
root=Path(__file__).resolve().parents[1];sys.path.insert(0,str(root))
from screenshot_manager.engine import Store,load_config
from screenshot_manager.lifecycle import Service
from screenshot_manager.naming import filename,evidence

def apply(store,plan):
    if store.config['dry_run']:raise ValueError('Correction unavailable in dry run')
    row=store.row(plan['file_id'])
    if not row or row['state']!='done' or row['current_path']!=plan['current_path'] or row['identity']!=plan['identity'] or row['hash']!=plan['sha256']:raise ValueError('Capture record changed')
    source=Path(row['current_path']);target=store.folder/plan['proposed_filename']
    if source.parent!=store.folder or target.parent!=store.folder:raise ValueError('Unexpected screenshot folder')
    proposal=evidence(row['ocr'],row['event_app'])
    expected=filename(row['capture_time'],proposal['app'],proposal['slug'],store.config['naming_template'],proposal['category'],source.suffix)
    if proposal['ambiguous'] or expected!=target.name or proposal['category']!=plan['new_category']:raise ValueError('Naming evidence or configuration changed')
    prior = store.check_prior(row, store.journal_entry(plan['source_journal']))
    metadata = {'app': proposal['app'], 'category': proposal['category'], 'slug': proposal['slug'],
                'analysis_method': proposal['method']}
    owned = json.loads(prior['tag_added'] or '[]')
    desired = {proposal['app'], proposal['category']}
    remove = [tag for tag in owned if tag in (row['app'], row['category']) and tag not in desired]
    try:
        journal_id = store.rename(row, target, exact=True, metadata=metadata, prior=prior, remove_tags=remove)
    except FileExistsError as exc:
        raise ValueError('Correction destination is occupied') from exc
    applied = store.journal_entry(journal_id)
    return {'journal_id': journal_id, 'path': str(target), 'warning': applied['tag_error']}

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
