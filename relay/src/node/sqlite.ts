import Database from 'better-sqlite3';
import type { Sql, SqlValue } from '../core/ports';

type Param = string | number | null | Buffer;

const toParam = (v: SqlValue): Param =>
  v instanceof Uint8Array ? Buffer.from(v.buffer, v.byteOffset, v.byteLength) : v;

/** Sql over better-sqlite3 (WAL). Pass ":memory:" for tests. */
export function openSqlite(path: string): { sql: Sql; close(): void } {
  const db = new Database(path);
  db.pragma('journal_mode = WAL');
  db.pragma('synchronous = NORMAL');
  const stmts = new Map<string, Database.Statement>();
  const stmt = (text: string): Database.Statement => {
    let s = stmts.get(text);
    if (!s) {
      s = db.prepare(text);
      stmts.set(text, s);
    }
    return s;
  };
  const sql: Sql = {
    all: <T>(text: string, ...params: SqlValue[]): T[] => stmt(text).all(...params.map(toParam)) as T[],
    run: (text, ...params) => ({ changes: stmt(text).run(...params.map(toParam)).changes }),
    tx: <T>(fn: () => T): T => db.transaction(fn)(),
  };
  return { sql, close: () => db.close() };
}
