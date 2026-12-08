import type { Sql, SqlValue } from '../core/ports';

type Binding = string | number | null | ArrayBuffer;

const toBinding = (v: SqlValue): Binding =>
  v instanceof Uint8Array ? (v.buffer.slice(v.byteOffset, v.byteOffset + v.byteLength) as ArrayBuffer) : v;

const fromRow = (row: Record<string, unknown>): Record<string, unknown> => {
  for (const k of Object.keys(row)) {
    const v = row[k];
    if (v instanceof ArrayBuffer) row[k] = new Uint8Array(v);
  }
  return row;
};

/** Sql over the SQLite-backed Durable Object storage. */
export function doSql(storage: DurableObjectStorage): Sql {
  return {
    all: <T>(text: string, ...params: SqlValue[]): T[] =>
      storage.sql
        .exec<Record<string, SqlStorageValue>>(text, ...params.map(toBinding))
        .toArray()
        .map(fromRow) as T[],
    run: (text, ...params) => {
      const cursor = storage.sql.exec(text, ...params.map(toBinding));
      cursor.toArray();
      return { changes: cursor.rowsWritten };
    },
    tx: <T>(fn: () => T): T => storage.transactionSync(fn),
  };
}
