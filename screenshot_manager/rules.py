"""Smart Rules: ordered, validated rules that tag, categorize, rename and file screenshots into folders.

A rule has literal conditions (keywords, equality and number ranges, never regular expressions or code) and
actions: Finder tags, a category, a rename template and a folder template. Rules run top to bottom; tags
accumulate, and the first matching rule wins the category, the name and the folder. A rule can stop the rules
below it.

Safety:
- Conditions read only inputs that no action can change: redacted OCR text, app, the analyzed category, the
  original file name, capture time and pixel size. Re-running rules therefore converges and cannot loop.
- Every change is one journaled organizer mutation inside the authorized screenshot folder, with exclusive
  renames (collisions get a numbered suffix and never overwrite). Folders are created below the root only.
- New captures follow the rules while Watching is on. Existing screenshots change only through a
  digest-approved plan, and every applied batch can be undone, including the folders it created.
"""
import functools
import hashlib
import json
import os
import re
import string
import time
import unicodedata
from dataclasses import dataclass, field
from datetime import datetime
from pathlib import Path

from .naming import CATEGORIES

VERSION = 2
TEXT_FIELDS = {'text', 'filename'}
ENUM_FIELDS = {'app', 'category', 'orientation'}
NUMBER_FIELDS = {'weekday', 'hour', 'month', 'year', 'age_days', 'width', 'height'}
FIELDS = TEXT_FIELDS | ENUM_FIELDS | NUMBER_FIELDS
OPERATORS = {
    **{name: {'contains_any', 'contains_all', 'not_contains', 'starts_with', 'is', 'is_not'} for name in TEXT_FIELDS},
    **{name: {'is', 'is_not'} for name in ENUM_FIELDS},
    **{name: {'is', 'is_not', 'at_least', 'at_most'} for name in NUMBER_FIELDS},
}
PIXEL_FIELDS = {'width', 'height', 'orientation'}
TOKENS = {'app', 'category', 'date', 'time', 'yyyy', 'mm', 'dd', 'month', 'weekday', 'slug', 'name'}
MONTHS = ['January', 'February', 'March', 'April', 'May', 'June', 'July', 'August', 'September', 'October',
          'November', 'December']
WEEKDAYS = ['Monday', 'Tuesday', 'Wednesday', 'Thursday', 'Friday', 'Saturday', 'Sunday']
MAX_RULES = 64
MAX_VALUES = 40
MAX_FOLDERS = 4
RESERVED = {'collections'}
TAG = re.compile(r'[^\x00-\x1f\x7f/:]{1,40}')
UNSAFE = re.compile(r'[\x00-\x1f\x7f/:\\]')
# Combining marks removed after NFKD, so accents fold away in C rather than per character in Python.
_COMBINING = re.compile('[\u0300-\u036f\u1ab0-\u1aff\u1dc0-\u1dff\u20d0-\u20ff\ufe20-\ufe2f]')

BUILT_IN = [
    {'id': 'receipts', 'name': 'Receipts and orders', 'enabled': True, 'match': 'any',
     'conditions': [{'field': 'text', 'op': 'contains_any', 'value': [
         'receipt', 'invoice', 'order number', 'order confirmation', 'subtotal', 'total due', 'amount paid',
         'payment received', 'vat', 'facture', 'reçu', 'montant', 'tva', 'commande n', 'bon de commande']}],
     'actions': {'tags': ['Receipts']}},
    {'id': 'errors', 'name': 'Errors and crashes', 'enabled': True, 'match': 'any',
     'conditions': [{'field': 'text', 'op': 'contains_any', 'value': [
         'error', 'exception', 'traceback', 'stack trace', 'fatal error', 'segmentation fault',
         'kernel panic', 'erreur', 'échec', 'build failed', 'tests failed', 'test failed', 'crashed']}],
     'actions': {'tags': ['Errors']}},
    {'id': 'code', 'name': 'Code and terminals', 'enabled': True, 'match': 'any',
     'conditions': [{'field': 'category', 'op': 'is', 'value': ['Development']},
                    {'field': 'app', 'op': 'is', 'value': [
                        'VSCode', 'Xcode', 'Terminal', 'Ghostty', 'Warp', 'ITerm', 'Cursor', 'Zed', 'Codex', 'GitHub']}],
     'actions': {'tags': ['Code']}},
    {'id': 'ai', 'name': 'AI conversations', 'enabled': True, 'match': 'any',
     'conditions': [{'field': 'category', 'op': 'is', 'value': ['AI']},
                    {'field': 'app', 'op': 'is', 'value': ['ChatGPT', 'Claude', 'Gemini', 'Perplexity', 'Codex']}],
     'actions': {'tags': ['AI Chats']}},
    {'id': 'messages', 'name': 'Messages and social', 'enabled': True, 'match': 'any',
     'conditions': [{'field': 'app', 'op': 'is', 'value': [
         'WhatsApp', 'Messages', 'Slack', 'Discord', 'Telegram', 'Signal', 'Mail', 'LinkedIn', 'X', 'Instagram']}],
     'actions': {'tags': ['Messages']}},
    {'id': 'meetings', 'name': 'Meetings and calendar', 'enabled': True, 'match': 'any',
     'conditions': [{'field': 'text', 'op': 'contains_any', 'value': [
         'meeting', 'calendar', 'zoom.us', 'google meet', 'teams meeting', 'invitation', 'rsvp',
         'réunion', 'rendez-vous', 'agenda']},
                    {'field': 'app', 'op': 'is', 'value': ['Calendar', 'Zoom', 'Teams', 'Notion Calendar']}],
     'actions': {'tags': ['Meetings']}},
    {'id': 'travel', 'name': 'Travel and bookings', 'enabled': True, 'match': 'any',
     'conditions': [{'field': 'text', 'op': 'contains_any', 'value': [
         'boarding pass', 'flight', 'booking reference', 'reservation', 'check-in', 'itinerary',
         'carte d\'embarquement', 'vol ', 'réservation', 'hotel', 'hôtel']}],
     'actions': {'tags': ['Travel']}},
    {'id': 'design', 'name': 'Design and inspiration', 'enabled': True, 'match': 'any',
     'conditions': [{'field': 'app', 'op': 'is', 'value': ['Figma', 'Sketch', 'Pixelmator', 'Photos', 'Preview']}],
     'actions': {'tags': ['Design']}},
]

# Ready-made starting points for the rule editor. Disabled until the person adds and reviews one.
TEMPLATES = [
    {'id': 'file-by-app', 'name': 'File by app and month', 'enabled': True, 'match': 'all',
     'conditions': [{'field': 'app', 'op': 'is_not', 'value': ['Unknown']}],
     'actions': {'move': '{app}/{yyyy}-{mm}'}},
    {'id': 'receipts-folder', 'name': 'Receipts into Finance', 'enabled': True, 'match': 'any',
     'conditions': [{'field': 'text', 'op': 'contains_any', 'value': ['receipt', 'invoice', 'facture', 'order confirmation']}],
     'actions': {'tags': ['Receipts'], 'move': 'Finance/{yyyy}', 'rename': '{date} {slug}'}},
    {'id': 'ai-chats-folder', 'name': 'AI chats by month', 'enabled': True, 'match': 'any',
     'conditions': [{'field': 'app', 'op': 'is', 'value': ['ChatGPT', 'Claude', 'Gemini', 'Perplexity']}],
     'actions': {'move': 'AI/{app}/{yyyy}-{mm}'}},
    {'id': 'archive-old', 'name': 'Archive older than 90 days', 'enabled': True, 'match': 'all',
     'conditions': [{'field': 'age_days', 'op': 'at_least', 'value': [90]}],
     'actions': {'move': 'Archive/{yyyy}'}},
]


def fold(value):
    """Case- and accent-insensitive comparison, so 'Réunion' matches 'reunion'."""
    value = str(value)
    if value.isascii():
        return value.lower()
    return _COMBINING.sub('', unicodedata.normalize('NFKD', value).casefold())


def default_path(config):
    explicit = config.get('rules_file')
    return Path(explicit) if explicit else Path(config['state_dir']).parent / 'rules.json'


def _template_fields(template, what):
    try:
        parsed = list(string.Formatter().parse(template))
    except ValueError as exc:
        raise ValueError(f'{what}: unbalanced braces') from exc
    literal = ''
    for text, name, spec, conversion in parsed:
        literal += text
        if name is not None and (name not in TOKENS or spec or conversion):
            raise ValueError(f'{what}: unknown token {{{name}}}. Use ' + ', '.join('{' + t + '}' for t in sorted(TOKENS)))
    return literal


def validate_rename(template, rule_id):
    what = f'Rule {rule_id} rename'
    if not isinstance(template, str) or not 0 < len(template) <= 120 or template != template.strip():
        raise ValueError(f'{what}: give a name template of 1–120 characters')
    literal = _template_fields(template, what)
    if UNSAFE.search(literal) or template.startswith('.') or template.lower().endswith('.png'):
        raise ValueError(f'{what}: no slashes, colons, leading dots or extension')
    return template


def validate_move(template, rule_id):
    what = f'Rule {rule_id} folder'
    if not isinstance(template, str) or not 0 < len(template) <= 160:
        raise ValueError(f'{what}: give a folder of 1–160 characters')
    segments = template.split('/')
    if len(segments) > MAX_FOLDERS:
        raise ValueError(f'{what}: at most {MAX_FOLDERS} levels of folders')
    for segment in segments:
        literal = _template_fields(segment, what)
        if (not segment.strip() or segment != segment.strip() or segment.startswith('.')
                or re.search(r'[\x00-\x1f\x7f:\\]', literal)):
            raise ValueError(f'{what}: folders are relative names separated by /, without dots at the start')
    if fold(segments[0]) in RESERVED:
        raise ValueError(f'{what}: Collections is reserved for smart folders')
    return template


def _values(condition, rule_id):
    values = condition.get('value')
    if isinstance(values, (str, int)) and not isinstance(values, bool):
        values = [values]
    if (not isinstance(values, list) or not 0 < len(values) <= MAX_VALUES
            or any(isinstance(v, bool) or not isinstance(v, (str, int)) or not str(v).strip()
                   or len(str(v)) > 80 for v in values)):
        raise ValueError(f'Rule {rule_id}: condition values must be 1–{MAX_VALUES} short words')
    if condition['field'] in NUMBER_FIELDS:
        if not all(re.fullmatch(r'\d{1,6}', str(v).strip()) for v in values):
            raise ValueError(f'Rule {rule_id}: {condition["field"]} takes whole numbers')
        if condition['op'] in ('at_least', 'at_most') and len(values) != 1:
            raise ValueError(f'Rule {rule_id}: at least and at most take one number')
    if condition['field'] == 'orientation' and not {fold(v) for v in values} <= {'landscape', 'portrait', 'square'}:
        raise ValueError(f'Rule {rule_id}: orientation is landscape, portrait or square')
    return values


def validate(document):
    if not isinstance(document, dict) or document.get('version') not in (1, VERSION):
        raise ValueError('Rules file must have version 1 or 2')
    rules = document.get('rules')
    if not isinstance(rules, list) or len(rules) > MAX_RULES:
        raise ValueError(f'Rules must be a list of at most {MAX_RULES}')
    watching = document.get('watching', True)
    if not isinstance(watching, bool):
        raise ValueError('Watching must be true or false')
    seen = set()
    clean = []
    for rule in rules:
        if not isinstance(rule, dict):
            raise ValueError('Each rule must be an object')
        rule_id = rule.get('id')
        if not isinstance(rule_id, str) or not re.fullmatch(r'[a-z0-9][a-z0-9-]{0,39}', rule_id) or rule_id in seen:
            raise ValueError('Rule ids must be unique lowercase words')
        seen.add(rule_id)
        name = rule.get('name', rule_id)
        if not isinstance(name, str) or not 0 < len(name) <= 60:
            raise ValueError(f'Rule {rule_id}: name must be 1–60 characters')
        if rule.get('match', 'any') not in ('any', 'all'):
            raise ValueError(f'Rule {rule_id}: match must be any or all')
        conditions = rule.get('conditions')
        if not isinstance(conditions, list) or not 0 < len(conditions) <= 8:
            raise ValueError(f'Rule {rule_id}: give 1–8 conditions')
        tidy = []
        for condition in conditions:
            if (not isinstance(condition, dict) or condition.get('field') not in FIELDS
                    or condition.get('op') not in OPERATORS[condition['field']]):
                raise ValueError(f'Rule {rule_id}: unknown condition field or operator')
            tidy.append({'field': condition['field'], 'op': condition['op'], 'value': _values(condition, rule_id)})
        actions = rule.get('actions')
        if not isinstance(actions, dict) or set(actions) - {'tags', 'category', 'rename', 'move'} or not actions:
            raise ValueError(f'Rule {rule_id}: actions may set tags, category, rename and move')
        tags = actions.get('tags', [])
        if (not isinstance(tags, list) or len(tags) > 4
                or any(not isinstance(t, str) or not TAG.fullmatch(t) or t != t.strip() for t in tags)):
            raise ValueError(f'Rule {rule_id}: give up to 4 tags without slashes, colons or control characters')
        if 'category' in actions and actions['category'] not in CATEGORIES:
            raise ValueError(f'Rule {rule_id}: category must be one of {", ".join(sorted(CATEGORIES))}')
        if 'rename' in actions:
            validate_rename(actions['rename'], rule_id)
        if 'move' in actions:
            validate_move(actions['move'], rule_id)
        if not tags and not set(actions) & {'category', 'rename', 'move'}:
            raise ValueError(f'Rule {rule_id}: add a tag, a category, a name or a folder')
        if 'stop' in rule and not isinstance(rule['stop'], bool):
            raise ValueError(f'Rule {rule_id}: stop must be true or false')
        clean.append({**rule, 'conditions': tidy, 'enabled': rule.get('enabled', True) is True,
                      'stop': rule.get('stop', False) is True})
    return {'version': VERSION, 'watching': watching, 'rules': clean}


def built_in_document():
    return {'version': VERSION, 'watching': True, 'rules': [dict(rule, stop=False) for rule in BUILT_IN]}


def load(config):
    """Return the validated rule set. A missing file means the built-in rules."""
    path = default_path(config)
    try:
        if path.is_symlink():
            raise ValueError('Rules file cannot be a symbolic link')
        data = path.read_bytes()
    except FileNotFoundError:
        return built_in_document()
    if len(data) > 256 * 1024:
        raise ValueError('Rules file is too large')
    return validate(json.loads(data))


V1_FIELDS = {'text', 'app', 'category', 'filename', 'weekday', 'hour'}
V1_OPERATORS = {'contains_any', 'contains_all', 'not_contains', 'is', 'is_not'}


def _v1_compatible(document):
    """Rules an earlier ShotSense can still read are written as version 1, so a rollback keeps them."""
    return document['watching'] and all(
        not rule['stop'] and set(rule['actions']) <= {'tags', 'category'}
        and all(c['field'] in V1_FIELDS and c['op'] in V1_OPERATORS for c in rule['conditions'])
        for rule in document['rules'])


def save(config, document):
    document = validate(document)
    stored = document
    if _v1_compatible(document):
        stored = {'version': 1, 'rules': [{k: v for k, v in rule.items() if k != 'stop'} for rule in document['rules']]}
    path = default_path(config)
    path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
    temporary = path.with_name(f'.{path.name}.{os.getpid()}.tmp')
    fd = os.open(temporary, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    with os.fdopen(fd, 'w') as stream:
        json.dump(stored, stream, indent=2, ensure_ascii=False)
        stream.write('\n')
        stream.flush()
        os.fsync(stream.fileno())
    os.replace(temporary, path)
    return document


# MARK: - Evaluation

_PIXELS = {}


def _pixels(row):
    """Width and height from the PNG header, cached by file identity and signature."""
    key = (row['identity'], row['signature'])
    if key in _PIXELS:
        return _PIXELS[key]
    size = None
    try:
        fd = os.open(row['current_path'], os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
        try:
            header = os.pread(fd, 24, 0)
        finally:
            os.close(fd)
        if header[:8] == b'\x89PNG\r\n\x1a\n' and header[12:16] == b'IHDR':
            size = (int.from_bytes(header[16:20], 'big'), int.from_bytes(header[20:24], 'big'))
    except OSError:
        pass
    if len(_PIXELS) > 50_000:
        _PIXELS.clear()
    _PIXELS[key] = size
    return size


class Subject:
    """The inputs a rule may read, computed only when a condition asks for them."""
    __slots__ = ('row', 'now', 'cache')

    def __init__(self, row, now):
        self.row, self.now, self.cache = row, now, {}

    def moment(self):
        if 'moment' not in self.cache:
            try:
                self.cache['moment'] = datetime.fromisoformat(self.row['capture_time'])
            except (TypeError, ValueError):
                self.cache['moment'] = None
        return self.cache['moment']

    def category(self):
        keys = self.row.keys()
        base = self.row['analysis_category'] if 'analysis_category' in keys else ''
        return base or self.row['category'] or ''

    def original_name(self):
        return Path(self.row['original_path'] if 'original_path' in self.row.keys() else self.row['current_path']).name

    def get(self, name):
        if name in self.cache:
            return self.cache[name]
        moment = self.moment() if name in ('weekday', 'hour', 'month', 'year', 'age_days') else None
        if name == 'text':
            value = fold(self.row['ocr'] or '')
        elif name == 'app':
            value = fold(self.row['app'] or '')
        elif name == 'category':
            value = fold(self.category())
        elif name == 'filename':
            value = fold(self.original_name())
        elif name in PIXEL_FIELDS:
            size = _pixels(self.row)
            if size is None:
                value = None
            elif name == 'width':
                value = size[0]
            elif name == 'height':
                value = size[1]
            else:
                value = 'landscape' if size[0] > size[1] else 'portrait' if size[1] > size[0] else 'square'
        elif moment is None:
            value = None
        elif name == 'weekday':
            value = moment.isoweekday()
        elif name == 'hour':
            value = moment.hour
        elif name == 'month':
            value = moment.month
        elif name == 'year':
            value = moment.year
        else:
            value = max(0, int((self.now - moment.timestamp()) // 86400))
        self.cache[name] = value
        return value


def _words(values):
    folded = sorted({fold(v).strip() for v in values}, key=len, reverse=True)
    return re.compile(r'(?<!\w)(?:' + '|'.join(re.escape(v) for v in folded) + r')(?!\w)')


def _predicate(condition):
    field_name, op, values = condition['field'], condition['op'], condition['value']
    if field_name in NUMBER_FIELDS:
        numbers = {int(v) for v in values}
        bound = int(values[0])

        def number(subject):
            value = subject.get(field_name)
            if value is None:
                return False
            if op == 'is':
                return value in numbers
            if op == 'is_not':
                return value not in numbers
            return value >= bound if op == 'at_least' else value <= bound
        return number
    folded = {fold(v).strip() for v in values}
    if op in ('is', 'is_not'):
        hit = op == 'is'
        return lambda subject: (subject.get(field_name) in folded) is hit
    if op == 'starts_with':
        prefixes = tuple(folded)
        return lambda subject: subject.get(field_name).startswith(prefixes)
    if op == 'contains_all':
        patterns = [_words([v]) for v in folded]
        return lambda subject: all(p.search(subject.get(field_name)) for p in patterns)
    pattern = _words(folded)
    if op == 'contains_any':
        return lambda subject: pattern.search(subject.get(field_name)) is not None
    return lambda subject: pattern.search(subject.get(field_name)) is None


@dataclass
class Compiled:
    document: dict
    rules: list = field(default_factory=list)

    @property
    def needs_text(self):
        return any(c['field'] == 'text' for rule, _, _ in self.rules for c in rule['conditions'])


def compile_rules(document):
    compiled = Compiled(document)
    for rule in document['rules']:
        if rule.get('enabled', True):
            compiled.rules.append((rule, [_predicate(c) for c in rule['conditions']], rule.get('match', 'any') == 'all'))
    return compiled


@dataclass
class Decision:
    matched: list = field(default_factory=list)
    tags: list = field(default_factory=list)
    category: str = None
    name: str = None
    folder: str = None
    rename_rule: dict = None
    move_rule: dict = None


def decide(compiled, row, now=None):
    """Evaluate the rules for one capture row, top to bottom."""
    subject = Subject(row, time.time() if now is None else now)
    decision = Decision()
    for rule, predicates, match_all in compiled.rules:
        results = (predicate(subject) for predicate in predicates)
        if not (all(results) if match_all else any(results)):
            continue
        decision.matched.append(rule['id'])
        actions = rule['actions']
        decision.tags.extend(t for t in actions.get('tags', []) if t not in decision.tags)
        if decision.category is None and 'category' in actions:
            decision.category = actions['category']
        if decision.rename_rule is None and 'rename' in actions:
            decision.rename_rule = rule
        if decision.move_rule is None and 'move' in actions:
            decision.move_rule = rule
        if rule.get('stop'):
            break
    if decision.rename_rule or decision.move_rule:
        rename = decision.rename_rule['actions']['rename'] if decision.rename_rule else ''
        move = decision.move_rule['actions']['move'] if decision.move_rule else ''
        values = token_values(row, decision.category, subject, _tokens(rename) | _tokens(move))
        if rename:
            decision.name = render_name(rename, values)
        if move:
            decision.folder = render_folder(move, values)
    return decision


def evaluate(document, row):
    """Compatibility helper: (rule ids, tags, category or None) for one capture row."""
    decision = decide(compile_rules(document), row)
    return decision.matched, decision.tags, decision.category


def _clean(value, limit):
    value = UNSAFE.sub('-', unicodedata.normalize('NFC', str(value)))
    value = re.sub(r'\s+', ' ', value).strip(' .-')
    return value.encode('utf-8')[:limit].decode('utf-8', 'ignore').rstrip(' .-')


@functools.lru_cache(maxsize=256)
def _tokens(template):
    return frozenset(name for _, name, _, _ in string.Formatter().parse(template) if name)


def token_values(row, category, subject, needed=TOKENS):
    """Template values, computed only for the tokens the templates use, each already made path-safe."""
    from .naming import app_name, slugify
    moment = subject.moment() or datetime.fromtimestamp(subject.now)
    keys = row.keys()
    makers = {
        'app': lambda: app_name(row['app']) if row['app'] else 'Unknown',
        'category': lambda: category or row['category'] or 'Other',
        'date': lambda: f'{moment:%Y-%m-%d}', 'time': lambda: f'{moment:%H%M}', 'yyyy': lambda: f'{moment:%Y}',
        'mm': lambda: f'{moment:%m}', 'dd': lambda: f'{moment:%d}', 'month': lambda: MONTHS[moment.month - 1],
        'weekday': lambda: WEEKDAYS[moment.weekday()],
        'slug': lambda: slugify(row['slug']) if 'slug' in keys and row['slug'] else 'screenshot',
        'name': lambda: Path(subject.original_name()).stem,
    }
    return {name: _clean(makers[name](), 60) or 'Unknown' for name in needed}


def render_name(template, values):
    name = _clean(template.format(**{k: _clean(v, 80) or 'Unknown' for k, v in values.items()}), 200)
    return name or None


def render_folder(template, values):
    parts = []
    for segment in template.split('/'):
        part = _clean(segment.format(**values), 80) or 'Unknown'
        if part.startswith('.') or (not parts and fold(part) in RESERVED):
            part = '_' + part.lstrip('.')
        parts.append(part)
    return '/'.join(parts)


def place(root, default_target, where):
    """The final path for a new capture: rule folder and rule name, else the naming template's name."""
    folder, name = where
    filename = (name + '.png') if name else Path(default_target).name
    return Path(root) / folder / filename if folder else Path(root) / filename


def satisfied(current, wanted):
    """True when current already is wanted, allowing the numbered suffix a collision added (no rename loops)."""
    if current == wanted:
        return True
    if current.parent != wanted.parent or current.suffix != wanted.suffix:
        return False
    return re.fullmatch(re.escape(wanted.stem) + r'_\d+', current.stem) is not None


class Cache:
    """Reload the rules file when it changes; keep the last valid rules if an edit is invalid."""

    def __init__(self, config):
        self.config = config
        self.key = None
        self.document = None
        self.compiled_rules = None
        self.error = ''

    def get(self):
        path = default_path(self.config)
        try:
            info = path.stat()
            key = (info.st_ino, info.st_size, info.st_mtime_ns)
        except FileNotFoundError:
            key = 'built-in'
        except OSError:
            key = self.key
        if key != self.key or self.document is None:
            try:
                self.document = load(self.config)
                self.error = ''
            except (OSError, ValueError) as exc:
                self.error = str(exc)
                if self.document is None:
                    self.document = {'version': VERSION, 'watching': True, 'rules': []}
            self.compiled_rules = compile_rules(self.document)
            self.key = key
        return self.document

    def compiled(self):
        self.get()
        return self.compiled_rules


# MARK: - Existing screenshots: preview, plan, apply, undo, history

def _finder_tags(path):
    from .mutations import read_finder_tags, tag_name
    try:
        fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    except OSError:
        return None
    try:
        return {tag_name(tag) for tag in read_finder_tags(fd)}
    except OSError:
        return None
    finally:
        os.close(fd)


ELIGIBLE = "state IN ('done','historical','undone') AND hash IS NOT NULL"
COLUMNS = ('id,identity,original_path,current_path,filename,capture_time,app,category,slug,hash,signature,state,'
           '{analysis},{ocr}')


def _rows(store, compiled):
    columns = {c[1] for c in store.db.execute('PRAGMA table_info(files)')}
    select = COLUMNS.format(analysis='analysis_category' if 'analysis_category' in columns else "'' AS analysis_category",
                            ocr='ocr' if compiled.needs_text else "'' AS ocr")
    return store.db.execute(f'SELECT {select} FROM files WHERE {ELIGIBLE} ORDER BY capture_time DESC, id DESC')


def _relative(root, path):
    try:
        return str(Path(path).relative_to(root))
    except ValueError:
        return None


def change_for(root, row, decision, read_tags=True):
    """The change applying a decision to an existing screenshot, or None if it already complies."""
    current = Path(row['current_path'])
    here = _relative(root, current)
    if here is None:
        return None
    target = current
    if decision.folder is not None or decision.name is not None:
        parent = str(Path(here).parent)
        folder = decision.folder if decision.folder is not None else ('' if parent == '.' else parent)
        name = (decision.name + current.suffix) if decision.name else current.name
        wanted = Path(root) / folder / name if folder else Path(root) / name
        if not satisfied(current, wanted):
            target = wanted
    add = list(decision.tags)
    if add and read_tags:
        existing = _finder_tags(current)
        if existing is None:
            return None
        add = [t for t in add if t not in existing]
    category = decision.category if decision.category and decision.category != row['category'] else None
    if not add and not category and target == current:
        return None
    entry = {'id': row['id'], 'name': current.name, 'identity': row['identity'], 'hash': row['hash'],
             'signature': row['signature'], 'add_tags': add, 'category': category, 'rules': decision.matched,
             'source': here}
    if target != current:
        entry['target'] = _relative(root, target)
    return entry


def preview(store, document=None, *, limit=300):
    """Read-only: what running the rules on the existing library would change."""
    document = document or load(store.config)
    compiled = compile_rules(document)
    root = Path(store.folder)
    per_rule = {rule['id']: 0 for rule in document['rules']}
    entries = []
    started = time.perf_counter()
    scanned = 0
    now = time.time()
    for row in _rows(store, compiled):
        scanned += 1
        decision = decide(compiled, row, now)
        if not decision.matched:
            continue
        for rule_id in decision.matched:
            per_rule[rule_id] += 1
        entry = change_for(root, row, decision)
        if entry:
            entries.append(entry)
    summary = {'moves': sum('target' in e for e in entries), 'tags': sum(bool(e['add_tags']) for e in entries),
               'categories': sum(bool(e['category']) for e in entries)}
    return {'rules': [{'id': r['id'], 'name': r['name'], 'enabled': r.get('enabled', True), 'matches': per_rule[r['id']]}
                      for r in document['rules']],
            'watching': document.get('watching', True), 'scanned': scanned, 'total': len(entries), 'summary': summary,
            'milliseconds': round((time.perf_counter() - started) * 1000, 1),
            'entries': entries if limit is None else entries[:limit]}


def test(store, rule, *, examples=6):
    """Read-only dry run of one rule being edited: how many screenshots match and a few examples."""
    document = validate({'version': VERSION, 'rules': [dict(rule, enabled=True)]})
    compiled = compile_rules(document)
    root = Path(store.folder)
    started = time.perf_counter()
    matched = 0
    samples = []
    now = time.time()
    for row in _rows(store, compiled):
        decision = decide(compiled, row, now)
        if not decision.matched:
            continue
        matched += 1
        if len(samples) < examples:
            change = change_for(root, row, decision, read_tags=False) or {}
            samples.append({'name': Path(row['current_path']).name, 'source': _relative(root, row['current_path']),
                            'target': change.get('target'), 'tags': decision.tags, 'category': decision.category})
    return {'matches': matched, 'examples': samples, 'milliseconds': round((time.perf_counter() - started) * 1000, 1)}


def plan(store, output=None):
    result = preview(store, limit=None)
    payload = {'version': VERSION, 'kind': 'rules', 'folder': str(store.folder), 'created': time.time(),
               'entries': result['entries']}
    data = (json.dumps(payload, indent=2, ensure_ascii=False) + '\n').encode()
    output = Path(output) if output else store.state / f'rules-plan-{datetime.now():%Y%m%d-%H%M%S-%f}.json'
    output = output.absolute()
    if output.parent == store.folder:
        raise ValueError('Store approval plans outside the screenshots folder')
    output.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
    fd = os.open(output, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o400)
    with os.fdopen(fd, 'wb') as stream:
        stream.write(data)
        stream.flush()
        os.fsync(stream.fileno())
    result['entries'] = result['entries'][:300]
    return result | {'path': str(output), 'digest': hashlib.sha256(data).hexdigest()}


def _safe_target(target):
    path = Path(target)
    if (path.is_absolute() or path.suffix.lower() != '.png' or len(path.parts) > MAX_FOLDERS + 1
            or any(part in ('', '.', '..') or part.startswith('.') for part in path.parts)
            or (len(path.parts) > 1 and fold(path.parts[0]) in RESERVED)):
        raise ValueError('Plan entry has an unsafe destination')
    return path


def apply(store, path, approved_digest):
    """Apply a reviewed plan. Each file is one journaled change: tags and category in place, or a move."""
    data = Path(path).read_bytes()
    if hashlib.sha256(data).hexdigest() != approved_digest:
        raise ValueError('Approval digest does not match this plan')
    proposal = json.loads(data)
    if (proposal.get('version') not in (1, VERSION) or proposal.get('kind') != 'rules'
            or proposal.get('folder') != str(store.folder)):
        raise ValueError('Plan belongs to another folder or version')
    entries = proposal['entries']
    if not store.config['tags'] and any(entry.get('add_tags') for entry in entries):
        raise ValueError('Finder tags are turned off in the organizer configuration')
    for entry in entries:
        tags = entry.get('add_tags') or []
        if (not isinstance(tags, list) or any(not isinstance(t, str) or not TAG.fullmatch(t) for t in tags)
                or entry.get('category') not in (None, *CATEGORIES)):
            raise ValueError('Plan entry has invalid tags or category')
        if entry.get('target') is not None:
            _safe_target(entry['target'])
    batch = hashlib.sha256(data).hexdigest()[:16]
    applied, skipped = [], []
    for entry in entries:
        row = store.row(entry['id'])
        if (row is None or row['identity'] != entry['identity'] or row['hash'] != entry['hash']
                or row['signature'] != entry['signature'] or row['state'] not in ('done', 'historical', 'undone')):
            skipped.append(entry['id'])
            continue
        metadata = {'category': entry['category']} if entry.get('category') else {}
        tags = entry.get('add_tags') or []
        try:
            if entry.get('target'):
                target = Path(store.folder) / entry['target']
                applied.append(store.file(row, target, add_tags=tags, metadata=metadata, batch=batch,
                                          rules=entry.get('rules') or ()))
            else:
                applied.append(store.organize(row, add_tags=tags, metadata=metadata, batch=batch))
        except (OSError, ValueError) as exc:
            store.log.warning('file_id=%s rules apply skipped: %s', row['id'], type(exc).__name__)
            skipped.append(entry['id'])
    return {'batch': batch, 'journal_ids': applied, 'skipped': skipped}


_REVERTED = ("EXISTS (SELECT 1 FROM journal u WHERE u.direction IN ('unorganize','unfile') AND u.status='applied' "
             "AND json_extract(u.mutation_plan,'$.reverts')=journal.id)")


def batches(store):
    rows = store.db.execute(
        "SELECT json_extract(mutation_plan,'$.batch') AS batch, COUNT(*) AS files, MAX(created_at) AS created, "
        "SUM(direction='file') AS moved FROM journal WHERE direction IN ('organize','file') AND status='applied' "
        f"AND json_extract(mutation_plan,'$.batch') IS NOT NULL AND NOT {_REVERTED} "
        "GROUP BY batch ORDER BY created DESC").fetchall()
    return [dict(row) for row in rows]


def undo(store, batch):
    entries = store.db.execute(
        "SELECT id, direction FROM journal WHERE direction IN ('organize','file') AND status='applied' "
        f"AND json_extract(mutation_plan,'$.batch')=? AND NOT {_REVERTED} ORDER BY id DESC", (batch,)).fetchall()
    if not entries:
        raise ValueError('No applied rules batch with that id')
    undone, skipped = [], []
    for entry in entries:
        try:
            undone.append(store.unfile(entry['id']) if entry['direction'] == 'file' else store.unorganize(entry['id']))
        except (OSError, ValueError) as exc:
            store.log.warning('journal_id=%s rules undo skipped: %s', entry['id'], type(exc).__name__)
            skipped.append(entry['id'])
    return {'batch': batch, 'journal_ids': undone, 'skipped': skipped}


def history(store, document=None, *, limit=100):
    """Recent rule activity: new captures that rules changed and batches applied or undone."""
    try:
        names = {rule['id']: rule['name'] for rule in (document or load(store.config))['rules']}
    except (OSError, ValueError):
        names = {}
    root = Path(store.folder)
    where = ("status='applied' AND mutation_plan IS NOT NULL AND (json_extract(mutation_plan,'$.rules') IS NOT NULL "
             "OR json_extract(mutation_plan,'$.batch') IS NOT NULL OR direction IN ('unorganize','unfile'))")
    total = store.db.execute(f'SELECT COUNT(*) FROM journal WHERE {where}').fetchone()[0]
    items = []
    for row in store.db.execute(
            f"SELECT id,direction,source,target,created_at,tag_added,mutation_plan,{_REVERTED} AS reverted "
            f"FROM journal WHERE {where} ORDER BY id DESC LIMIT ?", (limit,)):
        plan_data = json.loads(row['mutation_plan'])
        rules_used = plan_data.get('rules') or []
        source, target = _relative(root, row['source']), _relative(root, row['target'])
        items.append({
            'id': row['id'], 'when': row['created_at'], 'kind': row['direction'], 'name': Path(row['target']).name,
            'from': str(Path(source).parent) if source and Path(source).parent != Path('.') else '',
            'to': str(Path(target).parent) if target and Path(target).parent != Path('.') else '',
            'moved': row['source'] != row['target'], 'tags': json.loads(row['tag_added'] or '[]'),
            'category': plan_data.get('metadata', {}).get('category'), 'batch': plan_data.get('batch'),
            'rules': [names.get(r, r) for r in rules_used], 'reverted': bool(row['reverted'])})
    return {'total': total, 'items': items}


COLLECTIONS = 'Collections'
OWNER_KEY = 'ShotSenseCollection'


def _quote(value):
    return '"' + value.replace('\\', '\\\\').replace('"', '\\"') + '"'


def _saved_search(folder, query, owner):
    scope = [str(folder)]
    return {
        'CompatibleVersion': 1,
        'RawQuery': query,
        'RawQueryDict': {'FinderFilesOnly': True, 'RawQuery': query, 'SearchScopes': scope, 'UserFilesOnly': True},
        'SearchCriteria': {'CurrentFolderPath': scope, 'FXScope': 0, 'FXScopeArrayOfPaths': scope},
        OWNER_KEY: owner,
    }


def collection_specs(document, apps=()):
    """Smart folder definitions: rule tags, recent captures and the most common apps."""
    specs = [('Today', '(kMDItemContentCreationDate >= $time.today) && (kMDItemContentType == "public.png")', 'recent:today'),
             ('Last 7 Days', '(kMDItemContentCreationDate >= $time.today(-7)) && (kMDItemContentType == "public.png")', 'recent:week')]
    tags = []
    for rule in document['rules']:
        if rule.get('enabled', True):
            tags.extend(t for t in rule['actions'].get('tags', []) if t not in tags)
    specs += [(tag, f'(kMDItemUserTags == {_quote(tag)}cd)', f'tag:{tag}') for tag in tags]
    specs += [(f'Apps/{app}', f'(kMDItemUserTags == {_quote(app)}cd)', f'app:{app}') for app in apps
              if TAG.fullmatch(app) and app not in tags]
    return specs


def write_collections(config, db, *, top_apps=8):
    """Create or refresh Finder smart folders in <folder>/Collections. Only files ShotSense wrote are replaced
    or removed; screenshots are never touched. Smart folders are live Spotlight queries over Finder tags."""
    import plistlib
    folder = Path(config['folder'])
    if not folder.is_dir() or folder.is_symlink():
        raise ValueError('Screenshot folder is unavailable')
    apps = [row[0] for row in db.execute(
        "SELECT app FROM files WHERE app NOT IN ('','Unknown') AND state IN ('done','historical','undone') "
        "GROUP BY app ORDER BY COUNT(*) DESC LIMIT ?", (top_apps,))]
    specs = collection_specs(load(config), apps)
    root = folder / COLLECTIONS
    for directory in (root, root / 'Apps'):
        if directory.is_symlink():
            raise ValueError('Collections folder cannot be a symbolic link')
        directory.mkdir(mode=0o755, exist_ok=True)

    def owned(path):
        try:
            return path.is_file() and not path.is_symlink() and OWNER_KEY in plistlib.loads(path.read_bytes())
        except (OSError, plistlib.InvalidFileException, ValueError):
            return False

    wanted = set()
    written = []
    for name, query, owner in specs:
        path = root / f'{name}.savedSearch'
        wanted.add(path)
        if path.exists() and not owned(path):
            continue  # The user's own file with this name stays.
        data = plistlib.dumps(_saved_search(folder, query, owner))
        if path.exists() and path.read_bytes() == data:
            continue
        temporary = path.with_name(f'.{path.name}.{os.getpid()}.tmp')
        fd = os.open(temporary, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o644)
        with os.fdopen(fd, 'wb') as stream:
            stream.write(data)
        os.replace(temporary, path)
        written.append(name)
    removed = []
    for path in list(root.glob('*.savedSearch')) + list((root / 'Apps').glob('*.savedSearch')):
        if path not in wanted and owned(path):
            path.unlink()
            removed.append(path.stem)
    return {'folder': str(root), 'collections': [name for name, _, _ in specs], 'written': written, 'removed': removed}
