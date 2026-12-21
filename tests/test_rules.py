"""Smart Rules: validation, new-capture tags, digest-approved apply and batch undo on temporary fixtures."""
import json
import os
import plistlib
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

from screenshot_manager import rules
from screenshot_manager.engine import DEFAULTS, Store
from screenshot_manager.mutations import read_finder_tags, tag_name

ROOT = Path(__file__).resolve().parents[1]
HELPER = ROOT / 'native/screenshot-helper'


class ReceiptNative:
    text = 'Order confirmation Subtotal 42.00 Total due'

    def frontmost(self):
        return 'Brave Browser'

    def analyze(self, path, event_app=''):
        return {'app': 'Brave', 'slug': 'order-confirmation', 'category': 'Other', 'method': 'rules', 'ocr': self.text}

    def call(self, mode, path, data=None, timeout=None):
        return {}


def tags(path):
    fd = os.open(path, os.O_RDONLY)
    try:
        return {tag_name(tag) for tag in read_finder_tags(fd)}
    finally:
        os.close(fd)


class Validation(unittest.TestCase):
    def test_built_in_rules_are_valid(self):
        rules.validate({'version': 1, 'rules': rules.BUILT_IN})

    def test_rejects_unsafe_tags_and_unknown_fields(self):
        base = {'id': 'x', 'name': 'X', 'conditions': [{'field': 'text', 'op': 'contains_any', 'value': ['a']}]}
        for actions in ({'tags': ['a/b']}, {'tags': ['line\nbreak']}, {'tags': []}, {'move': '../Desktop'},
                        {'move': '/Users/x'}, {'move': 'Collections/x'}, {'move': '.hidden'}, {'move': 'a/b/c/d/e'},
                        {'move': 'a//b'}, {'move': '{secret}'}, {'rename': 'a/b'}, {'rename': '{name}.png'},
                        {'rename': '{app!r}'}, {'category': 'Nonsense'}, {'shell': 'rm'}):
            with self.assertRaises(ValueError):
                rules.validate({'version': 1, 'rules': [base | {'actions': actions}]})
        for condition in ({'field': 'path', 'op': 'regex', 'value': '.*'}, {'field': 'width', 'op': 'contains_any', 'value': ['1']},
                          {'field': 'age_days', 'op': 'at_least', 'value': ['soon']},
                          {'field': 'hour', 'op': 'at_most', 'value': [1, 2]},
                          {'field': 'orientation', 'op': 'is', 'value': ['diagonal']}):
            with self.assertRaises(ValueError):
                rules.validate({'version': 2, 'rules': [base | {'conditions': [condition], 'actions': {'tags': ['T']}}]})

    def test_tag_only_rules_stay_readable_by_the_previous_release(self):
        with tempfile.TemporaryDirectory() as temp:
            config = {'state_dir': f'{temp}/state'}
            rules.save(config, {'version': 2, 'rules': rules.BUILT_IN})
            self.assertEqual(json.loads(rules.default_path(config).read_text())['version'], 1)
            rules.save(config, {'version': 2, 'rules': rules.TEMPLATES})
            self.assertEqual(json.loads(rules.default_path(config).read_text())['version'], 2)
            self.assertEqual(rules.load(config)['rules'][0]['actions']['move'], '{app}/{yyyy}-{mm}')

    def test_order_first_wins_and_stop(self):
        row = {'ocr': 'invoice', 'app': 'Slack', 'category': 'Other', 'analysis_category': 'Work',
               'current_path': '/x/a.png', 'original_path': '/x/Screenshot.png', 'capture_time': '2026-03-14T09:30:00',
               'slug': 'invoice', 'identity': 'i', 'signature': 's'}
        document = rules.validate({'version': 2, 'rules': [
            {'id': 'a', 'name': 'A', 'match': 'all', 'conditions': [
                {'field': 'category', 'op': 'is', 'value': ['Work']}, {'field': 'month', 'op': 'is', 'value': [3]},
                {'field': 'hour', 'op': 'at_most', 'value': [9]}],
             'actions': {'tags': ['A'], 'move': 'Work/{app}/{yyyy}-{mm}', 'rename': '{date} {slug}'}},
            {'id': 'b', 'name': 'B', 'stop': True, 'conditions': [{'field': 'app', 'op': 'is', 'value': ['slack']}],
             'actions': {'tags': ['B'], 'move': 'Elsewhere', 'category': 'Documents'}},
            {'id': 'c', 'name': 'C', 'conditions': [{'field': 'filename', 'op': 'starts_with', 'value': ['screenshot']}],
             'actions': {'tags': ['C']}}]})
        decision = rules.decide(rules.compile_rules(document), row)
        self.assertEqual(decision.matched, ['a', 'b'])
        self.assertEqual(decision.tags, ['A', 'B'])
        self.assertEqual((decision.folder, decision.name, decision.category),
                         ('Work/Slack/2026-03', '2026-03-14 invoice', 'Documents'))
        # Category conditions read the analyzed category, so a category action cannot feed another rule.
        self.assertEqual(rules.decide(rules.compile_rules(document), row | {'category': 'Documents'}).matched, ['a', 'b'])

    def test_rendered_folders_are_sanitized(self):
        values = {'app': '../../etc', 'category': 'Collections', 'yyyy': '2026'}
        self.assertEqual(rules.render_folder('{app}/{yyyy}', values), 'etc/2026')
        self.assertEqual(rules.render_folder('{category}', values), '_Collections')
        self.assertEqual(rules.render_name('{app}: {yyyy}', values), 'etc- 2026')
        self.assertTrue(rules.satisfied(Path('/r/A/x_2.png'), Path('/r/A/x.png')))
        self.assertFalse(rules.satisfied(Path('/r/B/x_2.png'), Path('/r/A/x.png')))

    def test_keywords_fold_accents_and_respect_word_boundaries(self):
        document = {'version': 1, 'rules': [
            {'id': 'vat', 'name': 'VAT', 'conditions': [{'field': 'text', 'op': 'contains_any', 'value': ['vat', 'réunion']}],
             'actions': {'tags': ['Hit']}}]}
        row = {'ocr': 'private repository', 'app': '', 'category': '', 'current_path': '/x/a.png',
               'capture_time': '2026-12-12T10:00:00'}
        self.assertEqual(rules.evaluate(document, row)[0], [])
        self.assertEqual(rules.evaluate(document, row | {'ocr': 'Notes de REUNION'})[1], ['Hit'])
        self.assertEqual(rules.evaluate(document, row | {'ocr': 'VAT 20%'})[1], ['Hit'])


class Applied(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.samples = tempfile.TemporaryDirectory()
        cls.sample = Path(cls.samples.name) / 'sample.png'
        subprocess.run([str(HELPER), 'render', str(cls.sample)], input=json.dumps({'text': 'Order confirmation'}),
                       text=True, capture_output=True, check=True, timeout=15)

    @classmethod
    def tearDownClass(cls):
        cls.samples.cleanup()

    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.base = Path(self.temp.name)
        self.folder = self.base / 'Screenshots'
        self.folder.mkdir()
        self.config = DEFAULTS | {'folder': str(self.folder), 'state_dir': str(self.base / 'state'), 'helper': str(HELPER),
                                  'tags': True, 'grace_seconds': 0, 'stable_seconds': 0}
        self.native = ReceiptNative()
        self.s = Store(self.config, self.native)
        self.s.baseline()

    def tearDown(self):
        self.s.close()
        self.temp.cleanup()

    def organized(self, name='Screenshot 2026-12-12 at 10.00.00.png'):
        path = self.folder / name
        shutil.copyfile(self.sample, path)
        self.s.scan('Brave Browser')
        row = self.s.db.execute('SELECT * FROM files WHERE original_path=?', (str(path),)).fetchone()
        self.s.accept(row, self.s.analysis_job(dict(row)))
        self.s.finalize()
        return self.s.row(row['id'])

    def test_new_capture_gets_rule_tags_in_its_rename(self):
        row = self.organized()
        self.assertEqual(row['state'], 'done')
        self.assertIn('Receipts', tags(row['current_path']))
        self.assertIn('Brave', tags(row['current_path']))
        plan = json.loads(self.s.db.execute('SELECT mutation_plan FROM journal ORDER BY id DESC').fetchone()[0])
        self.assertEqual(plan['rules'], ['receipts'])

    def test_invalid_rules_file_never_blocks_naming(self):
        rules.default_path(self.config).write_text('{"version": 1, "rules": [{"id": "BAD"}]}')
        row = self.organized()
        self.assertEqual(row['state'], 'done')
        self.assertNotIn('Receipts', tags(row['current_path']))

    def test_plan_apply_and_undo_existing_captures(self):
        rules.save(self.config, {'version': 1, 'rules': []})
        row = self.organized()
        self.assertNotIn('Receipts', tags(row['current_path']))
        rules.save(self.config, {'version': 1, 'rules': [
            {'id': 'orders', 'name': 'Orders', 'conditions': [{'field': 'text', 'op': 'contains_any', 'value': ['subtotal']}],
             'actions': {'tags': ['Orders'], 'category': 'Documents'}}]})
        preview = rules.preview(self.s)
        self.assertEqual(preview['rules'][0]['matches'], 1)
        self.assertEqual([e['add_tags'] for e in preview['entries']], [['Orders']])
        before = self.folder.stat().st_mtime_ns, sorted(p.name for p in self.folder.iterdir())
        planned = rules.plan(self.s)
        with self.assertRaises(ValueError):
            rules.apply(self.s, planned['path'], '0' * 64)
        result = rules.apply(self.s, planned['path'], planned['digest'])
        self.assertEqual(len(result['journal_ids']), 1)
        after = self.s.row(row['id'])
        self.assertEqual((after['state'], after['category'], after['current_path']), ('done', 'Documents', row['current_path']))
        self.assertIn('Orders', tags(row['current_path']))
        self.assertEqual(sorted(p.name for p in self.folder.iterdir()), before[1])
        self.assertEqual(rules.preview(self.s)['entries'], [])
        self.assertEqual([b['batch'] for b in rules.batches(self.s)], [result['batch']])
        undone = rules.undo(self.s, result['batch'])
        self.assertEqual(len(undone['journal_ids']), 1)
        reverted = self.s.row(row['id'])
        self.assertEqual((reverted['state'], reverted['category']), ('done', 'Other'))
        self.assertNotIn('Orders', tags(row['current_path']))
        self.assertIn('Brave', tags(row['current_path']))
        self.assertEqual(rules.batches(self.s), [])
        with self.assertRaises(ValueError):
            self.s.unorganize(result['journal_ids'][0])

    def test_changed_file_is_skipped_not_overwritten(self):
        rules.save(self.config, {'version': 1, 'rules': []})
        row = self.organized()
        rules.save(self.config, {'version': 1, 'rules': [dict(rules.BUILT_IN[0])]})
        planned = rules.plan(self.s)
        with open(row['current_path'], 'ab') as stream:
            stream.write(b'changed')
        result = rules.apply(self.s, planned['path'], planned['digest'])
        self.assertEqual(result['journal_ids'], [])
        self.assertEqual(result['skipped'], [row['id']])

    def test_new_capture_is_renamed_and_filed_into_folders(self):
        rules.save(self.config, {'version': 2, 'rules': [
            {'id': 'orders', 'name': 'Orders', 'conditions': [{'field': 'text', 'op': 'contains_any', 'value': ['subtotal']}],
             'actions': {'tags': ['Orders'], 'move': 'Finance/{app}/{yyyy}', 'rename': '{date} order'}}]})
        row = self.organized()
        self.assertEqual(Path(row['current_path']), self.folder / 'Finance/Brave/2026/2026-12-12 order.png')
        self.assertEqual(row['filename'], '2026-12-12 order.png')
        self.assertIn('Orders', tags(row['current_path']))
        from screenshot_manager import library
        listing = library.listing(self.config)
        item = next(i for i in listing['items'] if i['id'] == row['id'])
        self.assertTrue(item['available'])
        self.assertEqual(item['root_path'], str((self.folder / 'Finance/Brave/2026').resolve()))
        self.s.scan()
        self.assertEqual(self.s.row(row['id'])['state'], 'done')
        self.s.undo()
        restored = self.s.row(row['id'])
        self.assertEqual(Path(restored['current_path']).parent, self.folder)
        self.assertFalse((self.folder / 'Finance').exists())

    def test_watching_off_leaves_new_captures_to_naming_only(self):
        rules.save(self.config, {'version': 2, 'watching': False, 'rules': [
            {'id': 'all', 'name': 'All', 'conditions': [{'field': 'year', 'op': 'at_least', 'value': [2000]}],
             'actions': {'tags': ['Every'], 'move': 'Sorted'}}]})
        row = self.organized()
        self.assertEqual(Path(row['current_path']).parent, self.folder)
        self.assertNotIn('Every', tags(row['current_path']))

    def test_run_now_moves_existing_screenshots_converges_and_undoes(self):
        rules.save(self.config, {'version': 2, 'rules': []})
        first = self.organized('Screenshot 2026-12-12 at 10.00.00.png')
        second = self.organized('Screenshot 2026-12-12 at 11.00.00.png')
        (self.folder / 'Work').mkdir()
        rules.save(self.config, {'version': 2, 'rules': [
            {'id': 'brave', 'name': 'Brave', 'conditions': [{'field': 'app', 'op': 'is', 'value': ['Brave']}],
             'actions': {'move': 'Work/Web/{yyyy}-{mm}', 'rename': '{app} {date}', 'tags': ['Web']}}]})
        tested = rules.test(self.s, rules.load(self.config)['rules'][0])
        self.assertEqual(tested['matches'], 2)
        self.assertEqual(tested['examples'][0]['target'].split('/')[:3], ['Work', 'Web', '2026-12'])
        planned = rules.plan(self.s)
        self.assertEqual(planned['summary']['moves'], 2)
        result = rules.apply(self.s, planned['path'], planned['digest'])
        self.assertEqual(result['skipped'], [])
        names = sorted(p.name for p in (self.folder / 'Work/Web/2026-12').iterdir())
        self.assertEqual(names, ['Brave 2026-12-12.png', 'Brave 2026-12-12_2.png'])
        # The numbered suffix satisfies the rule: running again changes nothing (no rename loop).
        self.assertEqual(rules.preview(self.s)['entries'], [])
        history = rules.history(self.s)
        self.assertEqual(history['total'], 2)
        self.assertEqual(history['items'][0]['to'], 'Work/Web/2026-12')
        self.assertEqual(rules.batches(self.s)[0]['moved'], 2)
        undone = rules.undo(self.s, result['batch'])
        self.assertEqual((len(undone['journal_ids']), undone['skipped']), (2, []))
        self.assertEqual({Path(self.s.row(r['id'])['current_path']) for r in (first, second)},
                         {Path(first['current_path']), Path(second['current_path'])})
        self.assertNotIn('Web', tags(first['current_path']))
        # Folders the batch created are removed; the folder that already existed stays.
        self.assertTrue((self.folder / 'Work').is_dir())
        self.assertFalse((self.folder / 'Work/Web').exists())
        self.assertEqual(rules.history(self.s)['items'][0]['kind'], 'unfile')

    def test_rule_folder_symlink_is_refused(self):
        rules.save(self.config, {'version': 2, 'rules': []})
        row = self.organized()
        outside = self.base / 'outside'
        outside.mkdir()
        (self.folder / 'Out').symlink_to(outside)
        rules.save(self.config, {'version': 2, 'rules': [
            {'id': 'out', 'name': 'Out', 'conditions': [{'field': 'app', 'op': 'is', 'value': ['Brave']}],
             'actions': {'move': 'Out'}}]})
        planned = rules.plan(self.s)
        result = rules.apply(self.s, planned['path'], planned['digest'])
        self.assertEqual(result['skipped'], [row['id']])
        self.assertEqual(list(outside.iterdir()), [])
        self.assertTrue(Path(self.s.row(row['id'])['current_path']).exists())

    def test_tampered_plan_destination_is_rejected(self):
        rules.save(self.config, {'version': 2, 'rules': []})
        self.organized()
        rules.save(self.config, {'version': 2, 'rules': [
            {'id': 'w', 'name': 'W', 'conditions': [{'field': 'app', 'op': 'is', 'value': ['Brave']}], 'actions': {'move': 'W'}}]})
        planned = rules.plan(self.s)
        data = json.loads(Path(planned['path']).read_text())
        data['entries'][0]['target'] = '../escape.png'
        forged = self.base / 'forged.json'
        forged.write_text(json.dumps(data))
        import hashlib
        with self.assertRaises(ValueError):
            rules.apply(self.s, forged, hashlib.sha256(forged.read_bytes()).hexdigest())

    def test_collections_are_owned_smart_folders(self):
        self.organized()
        root = self.folder / 'Collections'
        root.mkdir()
        (root / 'Errors.savedSearch').write_bytes(plistlib.dumps({'RawQuery': 'mine'}))
        result = rules.write_collections(self.config, self.s.db)
        self.assertIn('Receipts', result['collections'])
        self.assertIn('Apps/Brave', result['collections'])
        receipts = plistlib.loads((root / 'Receipts.savedSearch').read_bytes())
        self.assertIn('kMDItemUserTags == "Receipts"cd', receipts['RawQuery'])
        self.assertEqual(receipts['RawQueryDict']['SearchScopes'], [str(self.folder)])
        self.assertEqual(plistlib.loads((root / 'Errors.savedSearch').read_bytes()), {'RawQuery': 'mine'})
        rules.save(self.config, {'version': 1, 'rules': []})
        again = rules.write_collections(self.config, self.s.db)
        self.assertIn('Receipts', again['removed'])
        self.assertTrue((root / 'Errors.savedSearch').exists())
        self.s.scan()
        self.assertEqual(self.s.db.execute("SELECT COUNT(*) FROM files").fetchone()[0], 1)


if __name__ == '__main__':
    unittest.main()
