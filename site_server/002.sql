BEGIN IMMEDIATE;
CREATE TABLE IF NOT EXISTS autonomous (
 device TEXT PRIMARY KEY, owner TEXT NOT NULL, revision INTEGER NOT NULL,
 settings TEXT NOT NULL
);
CREATE TABLE IF NOT EXISTS toy_nonces (
 device TEXT NOT NULL, nonce TEXT NOT NULL, valid_until INTEGER NOT NULL,
 PRIMARY KEY(device,nonce)
);
CREATE INDEX IF NOT EXISTS toy_expiry ON toy_nonces(valid_until);
PRAGMA user_version=2;
COMMIT;
