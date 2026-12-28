BEGIN IMMEDIATE;
CREATE TABLE IF NOT EXISTS devices(
 owner TEXT, deviceId TEXT, name TEXT NOT NULL, platform TEXT, version TEXT,
 capabilities TEXT, secretHash TEXT, lastSeen INTEGER, revoked INTEGER DEFAULT 0,
 PRIMARY KEY(owner,deviceId));
CREATE TABLE IF NOT EXISTS sites(
 owner TEXT, siteId TEXT, name TEXT, url TEXT, deviceId TEXT, route TEXT,
 enabled INTEGER, revision INTEGER, PRIMARY KEY(owner,siteId),
 FOREIGN KEY(owner,deviceId) REFERENCES devices(owner,deviceId));
CREATE TABLE IF NOT EXISTS aliases(
 owner TEXT, siteId TEXT, phrase TEXT, PRIMARY KEY(owner,siteId,phrase),
 FOREIGN KEY(owner,siteId) REFERENCES sites(owner,siteId) ON DELETE CASCADE);
CREATE TABLE IF NOT EXISTS jobs(
 owner TEXT, deviceId TEXT, op TEXT, siteId TEXT, source TEXT,
 created INTEGER, expiresAt INTEGER, sent INTEGER, ack INTEGER, outcome TEXT
 CHECK(outcome IN ('OK','DENIED','UNAVAILABLE','UNKNOWN')), cancelled INTEGER,
 PRIMARY KEY(owner,deviceId,op));
CREATE INDEX IF NOT EXISTS recent ON jobs(owner,created DESC);
CREATE INDEX IF NOT EXISTS pending ON jobs(owner,deviceId) WHERE outcome IS NULL;
PRAGMA user_version=1;
COMMIT;
