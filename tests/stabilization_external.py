"""Exercise current external-edit behavior and a disposable versioned-index design.

Run from the repository with PYTHONPATH=. python3 tests/stabilization_external.py.
The prototype tables exist only in the temporary fixture and never ship in the app.
"""
import json
import os
from pathlib import Path
import sqlite3
import struct
import tempfile
import zlib

from screenshot_manager import library
from screenshot_manager.engine import DEFAULTS, Store, identity, sha256


def png(red):
    def chunk(kind, data):
        return struct.pack('>I', len(data)) + kind + data + struct.pack('>I', zlib.crc32(kind + data))
    return (b'\x89PNG\r\n\x1a\n' + chunk(b'IHDR', struct.pack('>IIBBBBB', 1, 1, 8, 2, 0, 0, 0))
            + chunk(b'IDAT', zlib.compress(bytes((0, red, 0, 0)), level=0)) + chunk(b'IEND', b''))


def observed(config, path, store, key):
    old = 'orchard'
    listing = library.listing(config, old)
    details = library.inspect(config, key)
    try:
        full = old in library.recognized_text(config, key)
    except ValueError:
        full = False
    try:
        store.undo()
    except ValueError:
        pass
    else:
        raise AssertionError('Undo unexpectedly changed an externally edited file')
    return dict(available=details['available'], matches=listing['total'], detail_old=old in details['snippet'],
                result_old=any(old in item['snippet'] for item in listing['items']), full_old=full)


def exercise(kind, root):
    folder = root/'captures'
    folder.mkdir(parents=True)
    cfg = DEFAULTS | dict(folder=str(folder), state_dir=str(root/'state'), tags=False)
    s = Store(cfg)
    s.baseline()
    source = folder/'Screenshot 2026-10-12 at 12.00.00.png'
    source.write_bytes(png(0))
    row = s.observe(source)
    key = row['id']
    s.accept(row, dict(hash=sha256(source), ocr='orchard', app='Example', slug='fixture',
                       category='Other', method='fixture'))
    s.rename(s.row(key))
    target = Path(s.row(key)['current_path'])
    history = [tuple(r) for r in s.db.execute('SELECT * FROM journal')]
    before = target.stat()
    if kind == 'missing':
        target.unlink()
    elif kind == 'replace':
        other = root/'new.png'
        other.write_bytes(png(211))
        other.replace(target)
    else:
        target.write_bytes(png(211))
        if kind == 'preserved_mtime':
            os.utime(target, ns=(before.st_atime_ns, before.st_mtime_ns))
    s.close()
    s = Store(cfg)
    try:
        s.scan()
        s.recover()
        result = observed(cfg, target, s, key)
        assert history == [tuple(r) for r in s.db.execute('SELECT * FROM journal')]
        assert not source.exists()
        assert not target.exists() if kind == 'missing' else target.read_bytes() == png(211)
        assert result['matches'] == 1 and result['detail_old'] and result['result_old']
        assert result['available'] == result['full_old'] == (kind == 'preserved_mtime')
        return result
    finally:
        s.close()


def prototype(root):
    # A single synthetic file; production would key these tables by logical file ID.
    path = root/'prototype.sqlite'
    db = sqlite3.connect(path)
    db.executescript("""
        CREATE TABLE revision(g INTEGER PRIMARY KEY, token TEXT, text TEXT);
        CREATE TABLE head(g INTEGER, published INTEGER);
        CREATE VIRTUAL TABLE idx USING fts5(text);
        INSERT INTO revision VALUES(1, 'original', 'orchard');
        INSERT INTO head VALUES(1,1);
        INSERT INTO idx(rowid,text) VALUES(1,'orchard');
        CREATE VIEW visible AS SELECT idx.rowid AS g,idx.text FROM idx
          JOIN head ON idx.rowid=head.g AND head.g=head.published;
    """)
    def mark(token):
        with db:
            db.execute('UPDATE head SET g=g+1,published=NULL')
            db.execute('INSERT INTO revision SELECT g,?,NULL FROM head', (token,))
        return db.execute('SELECT g FROM head').fetchone()[0]

    def publish(g, token, content, *, interrupt=False):
        with db:
            changed = db.execute("""UPDATE head SET published=g WHERE g=? AND EXISTS
                (SELECT 1 FROM revision WHERE g=? AND token=?)""", (g, g, token)).rowcount
            if not changed:
                return False
            db.execute('UPDATE revision SET text=? WHERE g=?', (content, g))
            db.execute('DELETE FROM idx')
            if interrupt:
                raise InterruptedError
            db.execute('INSERT INTO idx(rowid,text) VALUES(?,?)', (g, content))
            return True

    def hits(term):
        return db.execute('SELECT count(*) FROM idx JOIN visible ON visible.g=idx.rowid WHERE idx MATCH ?',
                          (term,)).fetchone()[0]

    assert hits('orchard') == 1
    prior = mark('edited')
    current = mark('replaced')
    assert not publish(prior, 'edited', 'late')
    assert not publish(current, 'wrong digest', 'mismatch')
    try:
        publish(current, 'replaced', 'violet', interrupt=True)
    except InterruptedError:
        pass
    db.close()
    db = sqlite3.connect(path)
    assert hits('orchard') == hits('violet') == 0
    assert db.execute('SELECT text FROM revision WHERE g=1').fetchone()[0] == 'orchard'
    assert publish(current, 'replaced', 'violet') and hits('violet') == 1
    mark('missing')
    assert hits('violet') == 0
    restored = mark('restored')
    assert publish(restored, 'restored', 'violet') and hits('violet') == 1
    assert db.execute('PRAGMA integrity_check').fetchone()[0] == 'ok'
    db.close()


if __name__ == '__main__':
    with tempfile.TemporaryDirectory(prefix='shotsense-external-') as scratch:
        root = Path(scratch)
        results = {kind: exercise(kind, root/kind) for kind in ('edit', 'replace', 'missing', 'preserved_mtime')}
        prototype(root)
        print(json.dumps(dict(current=results, prototype='passed'), indent=2))
