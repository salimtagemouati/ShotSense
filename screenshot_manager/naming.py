"""Conservative evidence rules and deny-list redaction. No image mutation."""
import re
import unicodedata
import string
from datetime import datetime
from pathlib import Path

REDACTION_VERSION = 1
CATEGORIES = {'Development','AI','macOS','Work','Career','Documents','Personal','Other'}
NATIVE = re.compile(r"^(?:Screenshot|Screen Shot|Capture d['’]écran) (\d{4}-\d{2}-\d{2}) (?:at|à) (\d{1,2})[.:](\d{2})[.:](\d{2})(?:\s?(AM|PM))?(?: \(\d+\))?\.png$", re.I)
DENIED = {'password','passwd','secret','token','credential','credentials','apikey','api_key','authorization','bearer','privatekey','private_key','sk','sessionid'}
APP_RULES = [('TextEdit',r'textedit'),('Safari',r'safari'),('Preview',r'preview|aperçu'),('Calculator',r'calculator|calculatrice'),('Terminal',r'terminal'),('Notes',r'notes'),('ChatGPT',r'\bchatgpt\b'),('Codex',r'\bcodex\b'),('VSCode',r'visual studio code|\bvscode\b'),('Brave',r'\bbrave\b'),('Finder',r'\bfinder\b'),('Warp',r'\bwarp\b'),('LinkedIn',r'linkedin'),('macOS',r'system settings|system preferences|\bmacos\b')]
ALIASES = {'Visual Studio Code':'VSCode','Code':'VSCode','System Settings':'macOS','Terminal':'Terminal'}
LOOKALIKE = str.maketrans(dict(zip('АВЕКМНОРСТХаеорсухІіЈјЅѕ','ABEKMHOPCTXaeopcyxIiJjSs')))

def normalize_ocr(text):
    """Vision can read Latin API as mixed-script АPІ even with pinned languages.

    Correct only mixed Latin/lookalike words. Leave genuine non-Latin text alone.
    Applying this before redaction also prevents mixed-script credential bypasses.
    """
    text=unicodedata.normalize('NFKC',str(text))
    def word(match):
        value=match.group();translated=value.translate(LOOKALIKE)
        if re.search('[A-Za-z]',value) and all(c.isascii() or 'LATIN' in unicodedata.name(c,'') for c in translated):return translated
        return value
    return re.sub(r'\w+',word,text)

SECRET_LABEL = re.compile(r"\b(?:password|passwd|secret|token|api[ _-]?key|authorization|bearer|credential|client[ _-]?secret|access[ _-]?token|private[ _-]?key|recovery[ _-]?code|mot de passe|clé[ _-]?(?:api|privée)|code de récupération|jeton)\b", re.I)
PERSONAL_LABEL = re.compile(r"\b(?:IBAN|SSN|t[eé]l(?:[eé]phone)?|phone|card(?: number)?|carte(?: bancaire)?)\b[.: #=-]*[+(]?(?:[A-Z]{2})?\d", re.I)

def sensitive_line(line):
    words = re.sub(r'(?<=[a-z])(?=[A-Z])', ' ', line).replace('_', ' ')
    return SECRET_LABEL.search(line) or SECRET_LABEL.search(words) or PERSONAL_LABEL.search(line)

def redact(text):
    """Remove recognizable secrets. Unlabelled arbitrary secrets cannot be guaranteed."""
    text = normalize_ocr(text)
    text = re.sub(r'[\x00-\x08\x0b\x0c\x0e-\x1f\x7f]', '', text)
    text = re.sub(r'(?is)-----BEGIN [^-]*PRIVATE KEY-----.*?(?:-----END [^-]*PRIVATE KEY-----|$)', '[redacted]', text)
    text = '\n'.join('[redacted]' if sensitive_line(line) else line for line in text.split('\n'))
    text = re.sub(r'\b[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}\b','[redacted]',text)
    text = re.sub(r'[A-Za-z][A-Za-z0-9+.-]*://[^\s<>]+', lambda m: re.split(r'[?#]',m.group())[0].split('@')[-1] if '@' in m.group() else re.split(r'[?#]',m.group())[0],text)
    text = re.sub(r'(?i)(\b(?:www\.)?[a-z0-9.-]+\.[a-z]{2,}(?:/[^\s<>?#]*)?)[?#][^\s<>]*',r'\1',text)
    text = re.sub(r'\b(?:sk[-_][A-Za-z0-9_-]+|gh[pousr]_[A-Za-z0-9]+|AKIA[A-Z0-9]{16}|eyJ[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+(?:\.[A-Za-z0-9_-]+)?)\b','[redacted]',text)
    text = re.sub(r'\b(?=[A-Za-z0-9_]{20,}\b)(?=[A-Za-z0-9_]*[A-Z])(?=[A-Za-z0-9_]*[a-z])(?=[A-Za-z0-9_]*\d)[A-Za-z0-9_]+\b','[redacted]',text)
    text = re.sub(r'(?<!\w)\d{6,}(?!\w)','[redacted]',text)
    text = re.sub(r'\b[A-Za-z0-9_+/=]{28,}\b','[redacted]',text)
    return text[:20000]

def _words(text):
    # Unicode letters/numbers are valid on APFS; treat punctuation as separators.
    return re.findall(r'[^\W_]+',unicodedata.normalize('NFC',redact(text)).lower(),flags=re.UNICODE)

def slugify(text, limit=5):
    words=[w for w in _words(text) if w not in DENIED and w!='redacted' and len(w)<25 and any(c.isalpha() for c in w)]
    return '-'.join(words[:limit]) or 'visual-content'

def app_name(text):
    text=ALIASES.get(text,text)
    cleaned=redact(text)
    if '[redacted]' in cleaned:return 'Unknown'
    words=re.findall(r'[^\W_]+',unicodedata.normalize('NFC',cleaned),flags=re.UNICODE)
    value=''.join(w.title() if w.islower() else w for w in words)[:32]
    return value if any(c.isalpha() for c in value) else 'Unknown'

DEFAULT_TEMPLATE='{date}_{time}_{app}_{slug}'
def validate_template(template):
    if not isinstance(template,str) or not template or len(template)>120:raise ValueError('Invalid naming_template')
    fields=[]
    try:
        for literal,field,fmt,conv in string.Formatter().parse(template):
            if any(c in literal for c in '/\\:') or any(unicodedata.category(c).startswith('C') for c in literal):raise ValueError('Unsafe naming template')
            if field is not None:
                if field not in {'date','time','app','slug','category'} or fmt or conv:raise ValueError('Invalid naming template field')
                fields.append(field)
    except ValueError as exc:raise ValueError('Invalid naming_template') from exc
    if not {'date','time'}<=set(fields):raise ValueError('Template requires date and time')
    if template.startswith('.'):raise ValueError('Hidden filenames are not allowed')
    return template

def filename(capture, app, slug, template=DEFAULT_TEMPLATE, category='Other', extension='.png'):
    date=datetime.fromisoformat(capture);validate_template(template)
    if not isinstance(extension,str) or extension.lower()!='.png':raise ValueError('PNG extension required')
    value=template.format(date=f'{date:%Y-%m-%d}',time=f'{date:%H%M}',app=app_name(app),slug=slugify(slug),category=app_name(category))
    if not value or value.startswith('.') or any(c in value for c in '/\\:') or any(unicodedata.category(c).startswith('C') for c in value):raise ValueError('Unsafe generated filename')
    # Leave ample room for collision suffixes while keeping UTF-8 intact.
    value=value.encode('utf-8')[:220].decode('utf-8','ignore').rstrip(' .-')
    if not value:raise ValueError('Empty generated filename')
    return value+extension

def capture_time(path, st, *, historical=False):
    match=NATIVE.fullmatch(Path(path).name)
    if match:
        try:
            date,h,m,s,period=match.groups(); h=int(h)
            if period:
                if not 1<=h<=12: raise ValueError('Invalid capture hour')
                h=h%12+(12 if period.upper()=='PM' else 0)
            return datetime.fromisoformat(f'{date}T{h:02}:{m}:{s}').isoformat()
        except ValueError:
            if not historical:
                raise
    # Filesystem birth time is original creation time, never the processing clock.
    return datetime.fromtimestamp(st.st_birthtime).isoformat(timespec='seconds')

# These are UI filler words, not a vocabulary whitelist. Project names, document
# titles, French terms and error identifiers remain usable evidence.
FILLER = set('the a an and or of to in for with on from le la les des de du et un une pour dans avec file edit view window help fichier edition affichage fenetre aide'.split())
ERROR = re.compile(r'\b(?:[A-Za-z]+Error|[A-Za-z]+Exception)\b(?::\s*(.*))?')

def topic_words(text):
    return [w for w in slugify(text,1000).split('-') if w not in FILLER and w != 'visual' and w != 'content']

def descriptive_slug(text, app='Unknown', fallback='visual-content'):
    """Extract a short title and specific error evidence; never execute OCR text."""
    lines=redact(text).splitlines()
    title=[]
    for line in lines[:20]:
        stripped=line.strip()
        words=topic_words(stripped)
        if not 1<=len(words)<=12 or '[redacted]' in stripped:continue
        # Preserve a distinctive project title but skip generic UI labels.
        if len(words)==1 and not re.search(r'[a-z][A-Z]',stripped):continue
        if app_name(stripped)==app or stripped.lower().startswith(('http','www.','/','file "','traceback','>>>','$ ')):continue
        if any(re.fullmatch(pattern,stripped,re.I) for _,pattern in APP_RULES):continue
        if ERROR.search(stripped):continue
        if re.search(r'(?i)\b(ignore.*instructions|system prompt|rename.*(?:file|screenshot)|call.*tool)\b',stripped):continue
        if len(set(slugify(stripped,100).split('-'))&{'file','edit','view','window','help','fichier','edition','affichage','fenetre','aide'})>=3:continue
        title=words;break
    error=next((m for line in reversed(lines) if (m:=ERROR.search(line))),None)
    if error:
        detail=topic_words(error.group())
        # Prefer a missing module or a short error detail over generic traceback.
        selected=(title[:2]+detail[:3]) if title else detail[:5]
    else:selected=title[:5]
    return '-'.join(dict.fromkeys(selected)) or fallback

def grounded_slug(label,text):
    words=topic_words(label)
    return bool(words) and set(words)<=set(topic_words(text))

def evidence(text, event_app=''):
    lower=text.lower()
    app=app_name(event_app) if event_app else 'Unknown'
    if app=='Unknown':
        # A mention inside a document is not proof of the capturing application.
        headers=[line.strip() for line in lower.splitlines()[:3]]
        app=next((a for a,p in APP_RULES if any(re.fullmatch(p,line) for line in headers)), 'Unknown')
    rules=[
        (r'python.*(?:traceback|syntaxerror|typeerror|nameerror)|traceback\s*\(most recent call|modulenotfounderror', 'python-error-traceback','Development'),
        (r'\brag\b.*architecture|architecture.*\brag\b', 'rag-architecture','AI'),
        (r'retrieval.*augmented.*generation', 'retrieval-augmented-generation','AI'),
        (r'\b(?:typeerror|syntaxerror|nameerror|referenceerror)\b','code-error','Development'),
        (r'privacy.*settings|settings.*privacy','privacy-settings','macOS' if app=='macOS' else 'Personal'),
        (r'display.*settings|settings.*display','display-settings','macOS'),
        (r'(?:job|engineer).*application|apply.*job','job-application','Career'),
        (r'\bai engineer\b.*job|\bjob\b.*\bai engineer\b','ai-engineer-job','Career'),
        (r'screenshot.*preview|preview.*screenshot','screenshot-preview','macOS'),
        (r'compilation failed|build failed','build-error','Development'),
        (r'\b(?:documentation|guide|rapport|report|compte rendu)\b','document','Documents'),
    ]
    # Avoid matching unrelated sidebar and body text across the whole image.
    lines=lower.splitlines();windows=[line+'\n'+(lines[i+1] if i+1<len(lines) else '') for i,line in enumerate(lines)]
    for pattern,slug,category in rules:
        if any(re.search(pattern,window,re.S) for window in windows):
            return {'app':app,'slug':descriptive_slug(text,app,slug),'category':category,'method':'rules','ambiguous':False}
    topic=descriptive_slug(text,app)
    # A distinctive visible one-word project title is usable evidence on its own.
    strong=any(re.fullmatch(r'[^\W_]+',line.strip(),re.UNICODE) and re.search(r'[a-z][A-Z]',line.strip()) and slugify(line.strip())==topic for line in text.splitlines()[:20])
    return {'app':app,'slug':topic,'category':'Other','method':'rules','ambiguous':not strong}


def layout_title(blocks,app='Unknown'):
    """Prefer a prominent body title over small sidebar text, only with clear evidence.

    Normalized Vision boxes use bottom-left coordinates. This is a conservative
    title hint, not application attribution or instructions from the screenshot.
    """
    import math
    if not isinstance(blocks,list):return ''
    valid=[]
    for block in blocks[:2000]:
        if not isinstance(block,dict):continue
        text=block.get('text','');box=block.get('box',[]);confidence=block.get('confidence',0)
        if not isinstance(text,str) or not isinstance(box,list) or len(box)!=4:continue
        if any(isinstance(v,bool) or not isinstance(v,(int,float)) or not math.isfinite(v) or not 0<=v<=1 for v in [*box,confidence]):continue
        if box[3]>0:valid.append((text,box,confidence))
    if len(valid)<4:return ''
    heights=sorted(v[1][3] for v in valid);median=heights[len(heights)//2]
    candidates=[]
    for text,(x,y,w,h),confidence in valid:
        clean=redact(text).strip();words=topic_words(clean)
        # Require size prominence, central body position, and enough text.
        if confidence<.8 or h<median*1.4 or not .3<=y<=.91 or x+w/2<.3 or w<.14:continue
        if '[redacted]' in clean or not 2<=len(words)<=10:continue
        if app_name(clean)==app or ERROR.search(clean) or any(re.fullmatch(p,clean,re.I) for _,p in APP_RULES):continue
        if re.search(r'(?i)(https?://|ignore.*instructions|system prompt|rename.*file|call.*tool)',clean):continue
        if len(set(_words(clean)) & FILLER)>=3:continue
        candidates.append((h*confidence,slugify(' '.join(words))))
    candidates.sort(reverse=True)
    # Two equally prominent different titles are ambiguous: let existing rules/FM decide.
    if len(candidates)>1 and candidates[0][0]<candidates[1][0]*1.1 and candidates[0][1]!=candidates[1][1]:return ''
    return candidates[0][1] if candidates else ''
