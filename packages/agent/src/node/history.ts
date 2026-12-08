// `history.sqlite` on `node:sqlite`: the portable `SqlHistory` (src/runtime/history.ts) over a `DatabaseSync`.
import { DatabaseSync } from 'node:sqlite';
import { SqlHistory, type HistoryDb, type Row, type SqlValue } from '../runtime/history';

const nodeDb = (db: DatabaseSync): HistoryDb => ({
  exec: (sql) => db.exec(sql),
  all: (sql, ...binds: SqlValue[]) => db.prepare(sql).all(...binds) as Row[],
  run: (sql, ...binds: SqlValue[]) => {
    db.prepare(sql).run(...binds);
  },
  tx: (fn) => {
    db.exec('BEGIN');
    try {
      fn();
      db.exec('COMMIT');
    } catch (e) {
      db.exec('ROLLBACK');
      throw e;
    }
  },
});

export class SqliteHistory extends SqlHistory {
  private readonly raw: DatabaseSync;

  constructor(path: string) {
    const raw = new DatabaseSync(path);
    // the agent and `waitboard-agent status` may open the same file
    raw.exec('PRAGMA busy_timeout = 3000');
    super(nodeDb(raw));
    this.raw = raw;
  }

  close(): void {
    this.raw.close();
  }
}
