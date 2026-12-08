import type { Sql } from './ports';

/** Ordered migrations; the applied count is kept in meta.schema_version (DO SQL has no PRAGMA user_version). */
const MIGRATIONS: readonly string[] = [
  `
CREATE TABLE devices (
  device_id TEXT PRIMARY KEY,
  kind TEXT NOT NULL,
  role TEXT NOT NULL,
  sign_pub TEXT NOT NULL,
  kx_pub TEXT NOT NULL,
  approval TEXT,
  approval_sig TEXT,
  approved_by TEXT,
  meta_env TEXT,
  status_env TEXT,
  eligible INTEGER NOT NULL DEFAULT 0,
  score INTEGER NOT NULL DEFAULT 0,
  tier TEXT NOT NULL,
  viewing INTEGER NOT NULL DEFAULT 0,
  ineligible_reason TEXT,
  protocol INTEGER,
  schema_v INTEGER,
  status_at INTEGER,
  eligible_since INTEGER,
  debounce INTEGER NOT NULL DEFAULT 0,
  skip_until INTEGER,
  push_token TEXT,
  push_env TEXT,
  created_at INTEGER NOT NULL,
  last_seen INTEGER,
  revoked_at INTEGER
);
CREATE TABLE vault_wraps (
  device_id TEXT NOT NULL,
  epoch INTEGER NOT NULL,
  wrap TEXT NOT NULL,
  PRIMARY KEY (device_id, epoch)
);
CREATE TABLE nonces (
  device_id TEXT NOT NULL,
  nonce TEXT NOT NULL,
  expires_at INTEGER NOT NULL,
  PRIMARY KEY (device_id, nonce)
);
CREATE INDEX nonces_expires ON nonces (expires_at);
CREATE TABLE lease (
  id INTEGER PRIMARY KEY CHECK (id = 1),
  state TEXT NOT NULL,
  holder TEXT,
  epoch INTEGER NOT NULL,
  granted_at INTEGER,
  expires_at INTEGER,
  successor TEXT,
  handoff_deadline INTEGER,
  offered_to TEXT,
  offer_expires_at INTEGER,
  last_release_reason TEXT,
  freed_at INTEGER,
  yield_blocked_epoch INTEGER NOT NULL DEFAULT -1
);
INSERT INTO lease (id, state, epoch) VALUES (1, 'FREE', 0);
CREATE TABLE pairings (
  pairing_id TEXT PRIMARY KEY,
  created_by TEXT NOT NULL,
  state TEXT NOT NULL,
  created_at INTEGER NOT NULL,
  expires_at INTEGER NOT NULL,
  attempts INTEGER NOT NULL DEFAULT 0,
  device_id TEXT,
  sign_pub TEXT,
  kx_pub TEXT,
  kind TEXT,
  enc_meta TEXT,
  mac TEXT,
  self_sig TEXT,
  claimed_at INTEGER,
  approval TEXT,
  approval_sig TEXT,
  approver_id TEXT
);
CREATE TABLE view (
  id INTEGER PRIMARY KEY CHECK (id = 1),
  lease_epoch INTEGER NOT NULL,
  seq INTEGER NOT NULL,
  env_seq INTEGER NOT NULL,
  received_at INTEGER NOT NULL,
  polled_at INTEGER NOT NULL,
  env BLOB NOT NULL
);
CREATE TABLE handoffs (
  blob_id TEXT PRIMARY KEY,
  lease_epoch INTEGER NOT NULL,
  creator TEXT NOT NULL,
  size INTEGER NOT NULL,
  chunks INTEGER NOT NULL,
  state TEXT NOT NULL,
  sha256 TEXT,
  created_at INTEGER NOT NULL,
  committed_at INTEGER
);
CREATE TABLE blob_chunks (
  blob_id TEXT NOT NULL,
  n INTEGER NOT NULL,
  data BLOB NOT NULL,
  PRIMARY KEY (blob_id, n)
);
CREATE TABLE events (
  cursor INTEGER PRIMARY KEY AUTOINCREMENT,
  id TEXT NOT NULL UNIQUE,
  collapse_id TEXT NOT NULL,
  received_at INTEGER NOT NULL,
  env BLOB NOT NULL
);
CREATE TABLE event_targets (
  cursor INTEGER NOT NULL,
  device_id TEXT NOT NULL,
  PRIMARY KEY (device_id, cursor)
);
CREATE TABLE waits (
  cursor INTEGER PRIMARY KEY AUTOINCREMENT,
  id TEXT NOT NULL UNIQUE,
  creator TEXT NOT NULL,
  expires_at INTEGER NOT NULL,
  env BLOB NOT NULL,
  created_at INTEGER NOT NULL
);
CREATE TABLE manifests (
  device_id TEXT PRIMARY KEY,
  received_at INTEGER NOT NULL,
  env BLOB NOT NULL
);
CREATE TABLE shared_prefs (
  id INTEGER PRIMARY KEY CHECK (id = 1),
  version INTEGER NOT NULL,
  env BLOB NOT NULL,
  updated_at INTEGER NOT NULL
);
CREATE TABLE agent_bundle (
  id INTEGER PRIMARY KEY CHECK (id = 1),
  device_id TEXT NOT NULL,
  sealed TEXT NOT NULL,
  created_at INTEGER NOT NULL
);
`,
  `
ALTER TABLE vault_wraps ADD COLUMN signer TEXT;
ALTER TABLE vault_wraps ADD COLUMN sig TEXT;
ALTER TABLE vault_wraps ADD COLUMN revoked_id TEXT;
`,
  `
ALTER TABLE vault_wraps ADD COLUMN chain TEXT;
`,
  `
ALTER TABLE devices ADD COLUMN leave TEXT;
`,
  `
ALTER TABLE devices ADD COLUMN la_start_token TEXT;
ALTER TABLE devices ADD COLUMN la_token TEXT;
`,
];

const DATA_TABLES = [
  'devices',
  'vault_wraps',
  'nonces',
  'pairings',
  'view',
  'handoffs',
  'blob_chunks',
  'events',
  'event_targets',
  'waits',
  'manifests',
  'shared_prefs',
  'agent_bundle',
] as const;

export function migrate(sql: Sql): void {
  sql.run('CREATE TABLE IF NOT EXISTS meta (key TEXT PRIMARY KEY, value TEXT NOT NULL)');
  const row = sql.all<{ value: string }>("SELECT value FROM meta WHERE key = 'schema_version'")[0];
  const applied = row ? Number(row.value) : 0;
  for (let v = applied; v < MIGRATIONS.length; v++) {
    sql.tx(() => {
      for (const stmt of (MIGRATIONS[v] ?? '')
        .split(/;\s*\n/)
        .map((s) => s.trim())
        .filter(Boolean)) {
        sql.run(stmt);
      }
      sql.run(
        "INSERT INTO meta (key, value) VALUES ('schema_version', ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value",
        String(v + 1),
      );
    });
  }
}

/** Admin reset: removes every record and returns the lease to its initial row. Epoch restarts at 0. */
export function wipe(sql: Sql): void {
  sql.tx(() => {
    for (const t of DATA_TABLES) sql.run(`DELETE FROM ${t}`);
    sql.run("DELETE FROM meta WHERE key != 'schema_version'");
    sql.run(
      `UPDATE lease SET state='FREE', holder=NULL, epoch=0, granted_at=NULL, expires_at=NULL, successor=NULL,
       handoff_deadline=NULL, offered_to=NULL, offer_expires_at=NULL, last_release_reason=NULL, freed_at=NULL,
       yield_blocked_epoch=-1 WHERE id = 1`,
    );
  });
}
