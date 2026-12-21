"""Synthetic rule evaluation benchmark: N indexed rows, built-in + custom rules, read-only preview."""
import json, random, sys, tempfile, time, statistics
from pathlib import Path
from types import SimpleNamespace
sys.path.insert(0, sys.argv[1])
from screenshot_manager import rules
from screenshot_manager.engine import DEFAULTS, Store

N = int(sys.argv[2])
random.seed(7)
words = ('invoice meeting error traceback chatgpt figma budget roadmap the a of to and with deploy build failed '
         'subtotal flight hotel kernel design review sprint ticket customer réunion facture commit merge').split()
apps = ['BraveBrowser', 'ChatGPT', 'Xcode', 'Slack', 'Figma', 'Terminal', 'Notes', 'Unknown', 'Claude', 'Mail']
cats = ['Development', 'AI', 'Work', 'Documents', 'Other', 'Personal']
with tempfile.TemporaryDirectory() as tmp:
    base = Path(tmp); folder = base / 'Screenshots'; folder.mkdir()
    config = DEFAULTS | {'folder': str(folder), 'state_dir': str(base / 'state')}
    s = Store(config, SimpleNamespace())
    s.db.execute('BEGIN')
    for i in range(N):
        text = ' '.join(random.choice(words) for _ in range(random.randint(50, 400)))
        month = random.randint(1, 12)
        s.db.execute("INSERT INTO files(identity,original_path,current_path,filename,capture_time,observed_at,state,signature,stable_since,hash,app,category,analysis_category,slug,ocr,analysis_method) "
                     "VALUES(?,?,?,?,?,0,'done','[1,1]',0,'h',?,?,?,?,?,'rules')",
                     (f'1:{i}:0', f'{folder}/Screenshot {i}.png', f'{folder}/s{i}.png', f's{i}.png',
                      f'2026-{month:02}-{random.randint(1,28):02}T{random.randint(0,23):02}:00:00',
                      random.choice(apps), random.choice(cats), random.choice(cats), 'slug words', text))
    s.db.execute('COMMIT')
    custom = [
        {'id': 'web', 'name': 'Web by month', 'match': 'all', 'conditions': [{'field': 'app', 'op': 'is', 'value': ['BraveBrowser']}],
         'actions': {'move': 'Web/{yyyy}-{mm}', 'rename': '{date} {slug}'}},
        {'id': 'work-ai', 'name': 'Work AI', 'match': 'all', 'conditions': [{'field': 'category', 'op': 'is', 'value': ['AI']},
         {'field': 'text', 'op': 'contains_all', 'value': ['roadmap', 'sprint']}, {'field': 'hour', 'op': 'at_least', 'value': [9]}],
         'actions': {'tags': ['Work AI'], 'move': 'Work/{app}/{yyyy}-{mm}'}},
        {'id': 'old', 'name': 'Archive', 'conditions': [{'field': 'age_days', 'op': 'at_least', 'value': [200]}],
         'actions': {'move': 'Archive/{yyyy}'}},
    ]
    document = rules.validate({'version': 2, 'rules': rules.BUILT_IN + custom})
    view = SimpleNamespace(db=s.db, config=config, folder=folder, state=base / 'state')
    times = []
    for _ in range(5):
        start = time.perf_counter(); result = rules.preview(view, document); times.append(time.perf_counter() - start)
    compiled = rules.compile_rules(document)
    row = s.db.execute('SELECT * FROM files LIMIT 1').fetchone()
    start = time.perf_counter()
    for _ in range(1000): rules.decide(compiled, row)
    single = (time.perf_counter() - start) / 1000
    tested = []
    for _ in range(5):
        start = time.perf_counter(); rules.test(view, custom[1]); tested.append(time.perf_counter() - start)
    print(json.dumps({'rows': N, 'rules': len(document['rules']), 'preview_ms_median': round(statistics.median(times) * 1000, 1),
                      'preview_ms_all': [round(t * 1000, 1) for t in times], 'per_row_us': round(statistics.median(times) / N * 1e6, 2),
                      'new_capture_decide_us': round(single * 1e6, 1), 'editor_test_ms_median': round(statistics.median(tested) * 1000, 1),
                      'matches': {r['id']: r['matches'] for r in result['rules']}}, indent=1))
    s.close()
