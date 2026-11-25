
CREATE TABLE IF NOT EXISTS settings(key TEXT PRIMARY KEY,value TEXT NOT NULL);
CREATE TABLE IF NOT EXISTS files(
 id INTEGER PRIMARY KEY, identity TEXT NOT NULL UNIQUE, original_path TEXT NOT NULL,
 current_path TEXT NOT NULL, filename TEXT NOT NULL, capture_time TEXT NOT NULL,
 observed_at REAL NOT NULL,event_app TEXT NOT NULL DEFAULT '',state TEXT NOT NULL,
 signature TEXT NOT NULL,stable_since REAL NOT NULL,attempts INTEGER NOT NULL DEFAULT 0,
 next_attempt REAL NOT NULL DEFAULT 0,hash TEXT,app TEXT NOT NULL DEFAULT '',
 category TEXT NOT NULL DEFAULT '',slug TEXT NOT NULL DEFAULT '',ocr TEXT NOT NULL DEFAULT '',
 analysis_method TEXT NOT NULL DEFAULT '',error TEXT NOT NULL DEFAULT '',end_to_end_seconds REAL);
CREATE TABLE IF NOT EXISTS journal(
 id INTEGER PRIMARY KEY,file_id INTEGER NOT NULL REFERENCES files(id),direction TEXT NOT NULL,
 source TEXT NOT NULL,target TEXT NOT NULL,identity TEXT NOT NULL,hash TEXT NOT NULL,
 status TEXT NOT NULL,created_at REAL NOT NULL,tag_before TEXT,tag_added TEXT, tags_done INTEGER NOT NULL DEFAULT 0);
CREATE VIRTUAL TABLE IF NOT EXISTS search_index USING fts5(filename,ocr,app,category,content='files',content_rowid='id');
CREATE TRIGGER IF NOT EXISTS files_ai AFTER INSERT ON files BEGIN
 INSERT INTO search_index(rowid,filename,ocr,app,category) VALUES(new.id,new.filename,new.ocr,new.app,new.category); END;
CREATE TRIGGER IF NOT EXISTS files_ad AFTER DELETE ON files BEGIN
 INSERT INTO search_index(search_index,rowid,filename,ocr,app,category) VALUES('delete',old.id,old.filename,old.ocr,old.app,old.category); END;
CREATE TRIGGER IF NOT EXISTS files_au AFTER UPDATE ON files BEGIN
 INSERT INTO search_index(search_index,rowid,filename,ocr,app,category) VALUES('delete',old.id,old.filename,old.ocr,old.app,old.category);
 INSERT INTO search_index(rowid,filename,ocr,app,category) VALUES(new.id,new.filename,new.ocr,new.app,new.category); END;
