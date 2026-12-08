import Database from 'better-sqlite3';
import { describe, expect, it } from 'vitest';
import { githubApiOf } from '../../src/cloudflare/github-api';
import { SEALED_TABLE_SQL, SealedKeyStore, open, seal, sealKeyOf } from '../../src/cloudflare/sealed-store';
import type { Sql } from '../../src/core/ports';
import { unsealBundle } from '../../src/core/cloud';

const KEY_B64 = Buffer.alloc(32, 9).toString('base64');
const key = sealKeyOf(KEY_B64) as Uint8Array;
const bytes = (s: string): Uint8Array => new TextEncoder().encode(s);

const memorySql = (): Sql => {
  const db = new Database(':memory:');
  db.exec(SEALED_TABLE_SQL);
  return {
    all: <T>(sql: string, ...p: (string | number | null | Uint8Array)[]): T[] =>
      db.prepare(sql).all(...p) as T[],
    run: (sql, ...p) => ({ changes: db.prepare(sql).run(...p).changes }),
    tx: <T>(fn: () => T): T => db.transaction(fn)(),
  };
};

describe('sealed store (AES-256-GCM under AGENT_SEAL_KEY)', () => {
  it('seals and opens, and the sealed bytes show nothing of the plaintext', () => {
    const sealed = seal(key, 'bundle', bytes('github_pat_secret'));
    expect(sealed.length).toBe(12 + 'github_pat_secret'.length + 16);
    expect(Buffer.from(sealed).toString('latin1')).not.toContain('github_pat');
    expect(open(key, 'bundle', sealed)).toEqual(bytes('github_pat_secret'));
  });

  it('two seals of the same text differ (fresh nonce each time)', () => {
    expect(seal(key, 'a', bytes('x'))).not.toEqual(seal(key, 'a', bytes('x')));
  });

  it('refuses another key, another name and altered or short data', () => {
    const sealed = seal(key, 'bundle', bytes('x'));
    expect(
      open(sealKeyOf(Buffer.alloc(32, 1).toString('base64')) as Uint8Array, 'bundle', sealed),
    ).toBeNull();
    expect(open(key, 'other', sealed)).toBeNull();
    const flipped = sealed.slice();
    flipped[20] = (flipped[20] ?? 0) ^ 1;
    expect(open(key, 'bundle', flipped)).toBeNull();
    expect(open(key, 'bundle', sealed.subarray(0, 20))).toBeNull();
  });

  it('writes the same format as the relay hub seals the bundle with (WebCrypto), both ways', async () => {
    const { sealBundle } = await import('../../src/core/cloud');
    const fromHub = await sealBundle(KEY_B64, '{"a":1}');
    const raw = Uint8Array.from(Buffer.from(fromHub, 'base64url'));
    expect(open(key, '', raw)).toEqual(bytes('{"a":1}'));
    const mine = seal(key, '', bytes('{"b":2}'));
    expect(await unsealBundle(KEY_B64, Buffer.from(mine).toString('base64url'))).toBe('{"b":2}');
  });

  it('a key that is missing, short or not base64 is no key', () => {
    expect(sealKeyOf(undefined)).toBeNull();
    expect(sealKeyOf('')).toBeNull();
    expect(sealKeyOf(Buffer.alloc(16).toString('base64'))).toBeNull();
    expect(sealKeyOf('***')).toBeNull();
  });

  it('the key store keeps only sealed rows, reads them back, and a row moved to another name reads as absent', () => {
    const sql = memorySql();
    const store = new SealedKeyStore(sql, key);
    store.write('signKey', bytes('private-key-bytes'));
    store.write('kxKey', bytes('other'));
    expect(store.read('signKey')).toEqual(bytes('private-key-bytes'));
    expect(store.names()).toEqual(['kxKey', 'signKey']);
    const raw = sql.all<{ sealed: Uint8Array }>('SELECT sealed FROM ca_sealed WHERE name = ?', 'signKey')[0];
    expect(Buffer.from(raw?.sealed ?? []).toString('latin1')).not.toContain('private-key');
    sql.run('UPDATE ca_sealed SET name = ? WHERE name = ?', 'kxKey2', 'signKey');
    expect(store.read('kxKey2')).toBeNull();
    store.remove('kxKey');
    expect(store.read('kxKey')).toBeNull();
    expect(store.read('missing')).toBeNull();
  });
});

describe('GitHub API base of the cloud agent', () => {
  it('is api.github.com unless a variable names http to this machine, or the Enterprise setting names an https host', () => {
    expect(githubApiOf({})).toBe('https://api.github.com');
    // the general variable never sends the token to another host, https or not
    expect(githubApiOf({ WB_GITHUB_API: 'https://ghe.example/api/v3/' })).toBe('https://api.github.com');
    expect(githubApiOf({ WB_GITHUB_ENTERPRISE_API: 'https://ghe.example/api/v3/' })).toBe(
      'https://ghe.example/api/v3',
    );
    expect(githubApiOf({ WB_GITHUB_ENTERPRISE_API: 'http://ghe.example/api/v3' })).toBe(
      'https://api.github.com',
    );
    expect(githubApiOf({ WB_GITHUB_API: 'http://127.0.0.1:9911' })).toBe('http://127.0.0.1:9911');
    expect(githubApiOf({ WB_GITHUB_API: 'http://localhost:1' })).toBe('http://localhost:1');
    // never plain http to another host, never anything that is not a URL: the token would go there
    expect(githubApiOf({ WB_GITHUB_API: 'http://evil.example' })).toBe('https://api.github.com');
    expect(githubApiOf({ WB_GITHUB_API: 'not a url' })).toBe('https://api.github.com');
  });
});
