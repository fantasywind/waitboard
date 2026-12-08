// The History over the engine's `series` and `kv` ports. The tables are the Swift `History` tables, column for column (times in seconds, REAL),
// so an agent upgraded from the Swift build keeps its job and run durations, runner counts, notified keys and usage meter. The engine's series rows
// carry epoch milliseconds and a JSON `data`; this file maps them to and from the columns (the same shapes as Swift `History.seedRows`).
// The one table Swift does not have is `kv` (the engine's checkpoint); Swift ignores tables it does not know.
import type { KvPort, SeriesPort, SeriesQuery, SeriesRow, SeriesTable } from '@waitboard/engine';

const SCHEMA = `
CREATE TABLE IF NOT EXISTS job_samples(
  job_id INTEGER PRIMARY KEY, repo TEXT, labels TEXT, workflow TEXT,
  queued_at REAL, started_at REAL, completed_at REAL, seen_at REAL);
CREATE TABLE IF NOT EXISTS run_samples(
  run_id INTEGER PRIMARY KEY, repo TEXT, workflow TEXT, duration REAL, success INTEGER, seen_at REAL);
CREATE TABLE IF NOT EXISTS notified(key TEXT PRIMARY KEY, at REAL);
CREATE TABLE IF NOT EXISTS runner_counts(ts REAL, org TEXT, arch TEXT, online INTEGER, busy INTEGER);
CREATE INDEX IF NOT EXISTS runner_counts_org_ts ON runner_counts(org, ts);
CREATE TABLE IF NOT EXISTS backfill_runs(run_id INTEGER PRIMARY KEY, repo TEXT, created_at REAL);
CREATE TABLE IF NOT EXISTS usage_events(ts REAL, kind TEXT, points INTEGER, category TEXT);
CREATE INDEX IF NOT EXISTS usage_events_ts ON usage_events(ts);
CREATE TABLE IF NOT EXISTS kv(key TEXT PRIMARY KEY, value TEXT NOT NULL);
`;

/** Columns Swift added to `job_samples` and `usage_events` after the first release, each added once to databases that predate them. */
const ADDED_COLUMNS: readonly (readonly [table: string, name: string, type: string])[] = [
  ['job_samples', 'runner_name', 'TEXT'],
  ['job_samples', 'job_name', 'TEXT'],
  ['job_samples', 'run_id', 'INTEGER'],
  ['job_samples', 'head_branch', 'TEXT'],
  ['job_samples', 'conclusion', 'TEXT'],
  ['usage_events', 'category', 'TEXT'],
];

export type SqlValue = string | number | null;
export type Row = Record<string, SqlValue>;

/** What the history needs of a SQLite database: `node:sqlite` on Node, `ctx.storage.sql` in the cloud agent's Durable Object. */
export interface HistoryDb {
  /** Statements without parameters, separated by `;` (the schema). */
  exec(sql: string): void;
  all(sql: string, ...binds: SqlValue[]): Row[];
  run(sql: string, ...binds: SqlValue[]): void;
  /** All or nothing: `BEGIN`/`COMMIT` on Node, `transactionSync` in a Durable Object. */
  tx(fn: () => void): void;
}

const ms = (seconds: SqlValue | undefined): number => Math.round(Number(seconds ?? 0) * 1000);
const secs = (millis: number): number => millis / 1000;
const str = (v: SqlValue | undefined): string | undefined =>
  v === null || v === undefined ? undefined : String(v);
const num = (v: SqlValue | undefined): number | undefined =>
  v === null || v === undefined ? undefined : Number(v);
const opt = <K extends string, V>(key: K, v: V | undefined): { readonly [P in K]?: V } =>
  (v === undefined ? {} : { [key]: v }) as { readonly [P in K]?: V };

const parse = (data: string): Record<string, unknown> => {
  try {
    const v: unknown = JSON.parse(data);
    return typeof v === 'object' && v !== null ? (v as Record<string, unknown>) : {};
  } catch {
    return {};
  }
};
const asStr = (v: unknown): string | null => (typeof v === 'string' ? v : null);
const asNum = (v: unknown): number | null => (typeof v === 'number' && Number.isFinite(v) ? v : null);

const TS_COLUMN: Readonly<Record<SeriesTable, { readonly table: string; readonly at: string }>> = {
  jobs: { table: 'job_samples', at: 'seen_at' },
  runs: { table: 'run_samples', at: 'seen_at' },
  runnerCounts: { table: 'runner_counts', at: 'ts' },
  usage: { table: 'usage_events', at: 'ts' },
  notified: { table: 'notified', at: 'at' },
  backfilled: { table: 'backfill_runs', at: 'created_at' },
};

export class SqlHistory implements SeriesPort, KvPort {
  constructor(private readonly db: HistoryDb) {
    this.db.exec(SCHEMA);
    for (const [table, name, type] of ADDED_COLUMNS) {
      const have = new Set(this.rows(`PRAGMA table_info(${table})`).map((r) => String(r['name'])));
      if (!have.has(name)) this.db.exec(`ALTER TABLE ${table} ADD COLUMN ${name} ${type}`);
    }
  }

  private rows(sql: string, ...binds: SqlValue[]): Row[] {
    return this.db.all(sql, ...binds);
  }
  private run(sql: string, ...binds: SqlValue[]): void {
    this.db.run(sql, ...binds);
  }

  // MARK: series

  append(table: SeriesTable, rows: readonly SeriesRow[]): Promise<void> {
    this.db.tx(() => {
      for (const r of rows) this.insert(table, r);
    });
    return Promise.resolve();
  }

  private insert(table: SeriesTable, r: SeriesRow): void {
    const d = parse(r.data);
    switch (table) {
      case 'jobs':
        this.run(
          `INSERT OR REPLACE INTO job_samples(job_id, repo, labels, workflow, queued_at, started_at, completed_at, seen_at,
                                              runner_name, job_name, run_id, head_branch, conclusion)
           VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?)`,
          Number(r.key),
          asStr(d['repo']) ?? '',
          asStr(d['labels']) ?? '',
          asStr(d['workflow']) ?? '',
          secs(asNum(d['queuedAt']) ?? 0),
          secs(asNum(d['startedAt']) ?? 0),
          secs(asNum(d['completedAt']) ?? 0),
          secs(r.at),
          asStr(d['runnerName']),
          asStr(d['jobName']),
          asNum(d['runID']),
          asStr(d['headBranch']),
          asStr(d['conclusion']),
        );
        return;
      case 'runs':
        this.run(
          'INSERT OR REPLACE INTO run_samples(run_id, repo, workflow, duration, success, seen_at) VALUES(?,?,?,?,?,?)',
          Number(r.key),
          asStr(d['repo']) ?? '',
          asStr(d['workflow']) ?? '',
          asNum(d['duration']) ?? 0,
          d['success'] === true ? 1 : 0,
          secs(r.at),
        );
        return;
      case 'notified':
        this.run('INSERT OR REPLACE INTO notified(key, at) VALUES(?,?)', r.key, secs(r.at));
        return;
      case 'runnerCounts':
        this.run(
          'INSERT INTO runner_counts(ts, org, arch, online, busy) VALUES(?,?,?,?,?)',
          secs(r.at),
          asStr(d['org']) ?? '',
          asStr(d['arch']) ?? '',
          asNum(d['online']) ?? 0,
          asNum(d['busy']) ?? 0,
        );
        return;
      case 'backfilled':
        this.run(
          'INSERT OR REPLACE INTO backfill_runs(run_id, repo, created_at) VALUES(?,?,?)',
          Number(r.key),
          '',
          secs(r.at),
        );
        return;
      case 'usage':
        this.run(
          'INSERT INTO usage_events(ts, kind, points, category) VALUES(?,?,?,?)',
          secs(r.at),
          asStr(d['kind']) ?? 'rest',
          asNum(d['points']) ?? 0,
          r.key,
        );
        return;
    }
  }

  query(table: SeriesTable, q: SeriesQuery): Promise<readonly SeriesRow[]> {
    const { at } = TS_COLUMN[table];
    const range = `${at} >= ?${q.to === undefined ? '' : ` AND ${at} < ?`}`;
    const binds: SqlValue[] = [secs(q.from), ...(q.to === undefined ? [] : [secs(q.to)])];
    const all = this.read(table, range, binds).filter(
      (r) => q.keyPrefix === undefined || r.key.startsWith(q.keyPrefix),
    );
    return Promise.resolve(q.limit === undefined ? all : all.slice(0, q.limit));
  }

  private read(table: SeriesTable, range: string, binds: SqlValue[]): readonly SeriesRow[] {
    switch (table) {
      case 'jobs':
        return this.rows(`SELECT * FROM job_samples WHERE ${range} ORDER BY seen_at, job_id`, ...binds).map(
          (r) => ({
            key: String(r['job_id']),
            at: ms(r['seen_at']),
            data: JSON.stringify({
              id: Number(r['job_id']),
              repo: str(r['repo']) ?? '',
              labels: str(r['labels']) ?? '',
              workflow: str(r['workflow']) ?? '',
              queuedAt: ms(r['queued_at']),
              startedAt: ms(r['started_at']),
              completedAt: ms(r['completed_at']),
              seenAt: ms(r['seen_at']),
              ...opt('runnerName', str(r['runner_name'])),
              ...opt('jobName', str(r['job_name'])),
              ...opt('runID', num(r['run_id'])),
              ...opt('headBranch', str(r['head_branch'])),
              ...opt('conclusion', str(r['conclusion'])),
            }),
          }),
        );
      case 'runs':
        return this.rows(`SELECT * FROM run_samples WHERE ${range} ORDER BY seen_at, run_id`, ...binds).map(
          (r) => ({
            key: String(r['run_id']),
            at: ms(r['seen_at']),
            data: JSON.stringify({
              id: Number(r['run_id']),
              repo: str(r['repo']) ?? '',
              workflow: str(r['workflow']) ?? '',
              duration: Number(r['duration'] ?? 0),
              success: Number(r['success'] ?? 0) !== 0,
              seenAt: ms(r['seen_at']),
            }),
          }),
        );
      case 'runnerCounts':
        return this.rows(`SELECT * FROM runner_counts WHERE ${range} ORDER BY ts, rowid`, ...binds).map(
          (r) => ({
            key: `${(str(r['org']) ?? '').toLowerCase()}|${str(r['arch']) ?? ''}`,
            at: ms(r['ts']),
            data: JSON.stringify({
              org: str(r['org']) ?? '',
              arch: str(r['arch']) ?? '',
              ts: ms(r['ts']),
              online: Number(r['online'] ?? 0),
              busy: Number(r['busy'] ?? 0),
            }),
          }),
        );
      case 'usage':
        return this.rows(`SELECT * FROM usage_events WHERE ${range} ORDER BY ts, rowid`, ...binds).map(
          (r) => ({
            key: str(r['category']) ?? 'other',
            at: ms(r['ts']),
            data: JSON.stringify({ kind: str(r['kind']) ?? 'rest', points: Number(r['points'] ?? 0) }),
          }),
        );
      case 'notified':
        return this.rows(`SELECT * FROM notified WHERE ${range} ORDER BY at, key`, ...binds).map((r) => ({
          key: String(r['key']),
          at: ms(r['at']),
          data: '{}',
        }));
      case 'backfilled':
        return this.rows(
          `SELECT * FROM backfill_runs WHERE ${range} ORDER BY created_at, run_id`,
          ...binds,
        ).map((r) => ({
          key: String(r['run_id']),
          at: ms(r['created_at']),
          data: JSON.stringify({ runID: Number(r['run_id']) }),
        }));
    }
  }

  has(table: SeriesTable, keys: readonly string[]): Promise<ReadonlySet<string>> {
    const column = { jobs: 'job_id', runs: 'run_id', backfilled: 'run_id', notified: 'key' } as const;
    if (table !== 'jobs' && table !== 'runs' && table !== 'backfilled' && table !== 'notified')
      return Promise.resolve(new Set());
    if (keys.length === 0) return Promise.resolve(new Set());
    const found = new Set<string>();
    const marks = (n: number): string => Array.from({ length: n }, () => '?').join(',');
    for (let i = 0; i < keys.length; i += 500) {
      const chunk = keys.slice(i, i + 500);
      const binds: SqlValue[] = table === 'notified' ? [...chunk] : chunk.map(Number);
      for (const r of this.rows(
        `SELECT ${column[table]} AS k FROM ${TS_COLUMN[table].table} WHERE ${column[table]} IN (${marks(chunk.length)})`,
        ...binds,
      ))
        found.add(String(r['k']));
    }
    return Promise.resolve(found);
  }

  purge(table: SeriesTable, before: number): Promise<void> {
    const { table: t, at } = TS_COLUMN[table];
    this.run(`DELETE FROM ${t} WHERE ${at} < ?`, secs(before));
    return Promise.resolve();
  }

  // MARK: kv

  get(key: string): Promise<string | null> {
    const r = this.rows('SELECT value FROM kv WHERE key = ?', key)[0];
    return Promise.resolve(r === undefined ? null : String(r['value']));
  }
  put(key: string, value: string): Promise<void> {
    this.run('INSERT OR REPLACE INTO kv(key, value) VALUES(?,?)', key, value);
    return Promise.resolve();
  }
  delete(key: string): Promise<void> {
    this.run('DELETE FROM kv WHERE key = ?', key);
    return Promise.resolve();
  }
  list(prefix: string): Promise<readonly string[]> {
    const escaped = prefix.replace(/[\\%_]/g, (c) => `\\${c}`);
    return Promise.resolve(
      this.rows("SELECT key FROM kv WHERE key LIKE ? ESCAPE '\\' ORDER BY key", `${escaped}%`).map((r) =>
        String(r['key']),
      ),
    );
  }
}
