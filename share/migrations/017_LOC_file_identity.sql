-- multi-statement migration
ALTER TABLE LOC_torrents ADD COLUMN md5 TEXT;
ALTER TABLE LOC_torrents ADD COLUMN size INTEGER;
ALTER TABLE LOC_torrents ADD COLUMN mtime REAL;
ALTER TABLE LOC_torrents ADD COLUMN fingerprint TEXT;
CREATE INDEX LOC_torrents_md5 ON LOC_torrents(md5);
CREATE INDEX LOC_torrents_hash ON LOC_torrents(hash);
