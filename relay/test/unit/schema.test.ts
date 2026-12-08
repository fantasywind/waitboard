import { describe, expect, it } from 'vitest';
import { migrate, wipe } from '../../src/core/schema';
import { openSqlite } from '../../src/node/sqlite';

describe('schema', () => {
  it('migrations are idempotent and leave a single FREE lease row', () => {
    const { sql, close } = openSqlite(':memory:');
    migrate(sql);
    migrate(sql);
    expect(sql.all<{ value: string }>("SELECT value FROM meta WHERE key = 'schema_version'")[0]?.value).toBe(
      '5',
    );
    expect(sql.all<{ state: string; epoch: number }>('SELECT state, epoch FROM lease')).toEqual([
      { state: 'FREE', epoch: 0 },
    ]);
    close();
  });

  it.each([
    [1, ['revoked_id', 'sig', 'signer', 'chain']],
    [2, ['chain']],
    [3, []],
    [4, []],
  ])('a database at schema version %i upgrades to the latest and keeps its rows', (version, dropped) => {
    const { sql, close } = openSqlite(':memory:');
    migrate(sql);
    for (const c of dropped) sql.run(`ALTER TABLE vault_wraps DROP COLUMN ${c}`);
    sql.run('ALTER TABLE devices DROP COLUMN la_start_token');
    sql.run('ALTER TABLE devices DROP COLUMN la_token');
    if (version < 4) sql.run('ALTER TABLE devices DROP COLUMN leave');
    sql.run("UPDATE meta SET value = ? WHERE key = 'schema_version'", String(version));
    sql.run("INSERT INTO vault_wraps (device_id, epoch, wrap) VALUES ('d', 1, 'w')");
    migrate(sql);
    expect(sql.all<{ value: string }>("SELECT value FROM meta WHERE key = 'schema_version'")[0]?.value).toBe(
      '5',
    );
    expect(
      sql.all<{ wrap: string; signer: string | null; chain: string | null }>(
        'SELECT wrap, signer, chain FROM vault_wraps',
      ),
    ).toEqual([{ wrap: 'w', signer: null, chain: null }]);
    close();
  });

  it('wipe empties every table and resets the lease', () => {
    const { sql, close } = openSqlite(':memory:');
    migrate(sql);
    sql.run("INSERT INTO meta (key, value) VALUES ('relay_id', 'x')");
    sql.run('UPDATE lease SET epoch = 9');
    wipe(sql);
    expect(sql.all('SELECT * FROM meta WHERE key = ?', 'relay_id')).toEqual([]);
    expect(sql.all<{ epoch: number }>('SELECT epoch FROM lease')[0]?.epoch).toBe(0);
    close();
  });

  it('the better-sqlite3 adapter rolls back a failed transaction and nests', () => {
    const { sql, close } = openSqlite(':memory:');
    sql.run('CREATE TABLE t (n INTEGER)');
    expect(() =>
      sql.tx(() => {
        sql.run('INSERT INTO t VALUES (1)');
        sql.tx(() => sql.run('INSERT INTO t VALUES (2)'));
        throw new Error('boom');
      }),
    ).toThrow('boom');
    expect(sql.all('SELECT * FROM t')).toEqual([]);
    close();
  });

  it('keeps blobs byte-exact', () => {
    const { sql, close } = openSqlite(':memory:');
    sql.run('CREATE TABLE b (d BLOB)');
    const bytes = Uint8Array.from([0, 255, 1, 2]);
    sql.run('INSERT INTO b VALUES (?)', bytes);
    const got = sql.all<{ d: Uint8Array }>('SELECT d FROM b')[0]?.d;
    expect(Array.from(got ?? [])).toEqual([0, 255, 1, 2]);
    close();
  });
});
