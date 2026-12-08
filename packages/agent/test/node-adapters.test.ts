import {
  chmodSync,
  existsSync,
  mkdtempSync,
  readdirSync,
  readFileSync,
  rmSync,
  statSync,
  writeFileSync,
} from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { DatabaseSync } from 'node:sqlite';
import { afterEach, beforeEach, describe, expect, it } from 'vitest';
import { base64urlEncode, utf8 } from '@waitboard/relay-crypto';
import { FileKeyStore } from '../src/node/fileKeyStore';
import { SqliteHistory } from '../src/node/history';
import { githubHttp, failureOf, relayTransport } from '../src/node/fetchTransport';
import { sleepAwareMonotonic, zoneOffsetMinutes } from '../src/node/clock';
import { describeStatus, statusFile } from '../src/node/status';
import { parseConfig } from '../src/node/config';
import { readToken, tokenConditions } from '../src/node/tokens';
import { computeStatus } from '@waitboard/relay-crypto';

let dir: string;
beforeEach(() => {
  dir = mkdtempSync(join(tmpdir(), 'wb-agent-test-'));
});
afterEach(() => {
  rmSync(dir, { recursive: true, force: true });
});

const mode = (p: string): number => statSync(p).mode & 0o777;

describe('FileKeyStore', () => {
  it('writes the Swift format: one JSON object of base64url values, file 0600, directory 0700', () => {
    const data = join(dir, 'data');
    const store = new FileKeyStore(join(data, 'identity.json'));
    store.secureDirectory();
    store.write('signKey', Uint8Array.of(251, 255, 0, 1));
    store.write('kxKey', Uint8Array.of(9));
    expect(JSON.parse(readFileSync(join(data, 'identity.json'), 'utf8'))).toEqual({
      signKey: '-_8AAQ',
      kxKey: 'CQ',
    });
    expect(mode(join(data, 'identity.json'))).toBe(0o600);
    expect(mode(data)).toBe(0o700);
    expect(readdirSync(data)).toEqual(['identity.json']);
  });

  it('reads a file the Swift agent wrote', () => {
    const p = join(dir, 'identity.json');
    writeFileSync(
      p,
      JSON.stringify({
        signKey: base64urlEncode(Uint8Array.of(1, 2, 3)),
        config: base64urlEncode(utf8('{"a":1}')),
      }),
      { mode: 0o600 },
    );
    const store = new FileKeyStore(p);
    expect(store.read('signKey')).toEqual(Uint8Array.of(1, 2, 3));
    expect(store.read('missing')).toBeNull();
    expect([...store.names()].sort()).toEqual(['config', 'signKey']);
  });

  it('forces an existing directory to 0700', () => {
    chmodSync(dir, 0o755);
    new FileKeyStore(join(dir, 'identity.json')).secureDirectory();
    expect(mode(dir)).toBe(0o700);
  });

  it('removes a name and treats a missing file as empty', () => {
    const store = new FileKeyStore(join(dir, 'identity.json'));
    expect(store.names()).toEqual([]);
    store.remove('nothing');
    expect(existsSync(join(dir, 'identity.json'))).toBe(false);
    store.write('a', Uint8Array.of(1));
    store.write('b', Uint8Array.of(2));
    store.remove('a');
    expect(store.names()).toEqual(['b']);
  });

  it('refuses a file that does not parse instead of treating it as "never enrolled"', () => {
    const p = join(dir, 'identity.json');
    writeFileSync(p, '{not json');
    const store = new FileKeyStore(p);
    expect(() => store.read('signKey')).toThrow();
    expect(() => store.write('signKey', Uint8Array.of(1))).toThrow();
    expect(readFileSync(p, 'utf8')).toBe('{not json');
    writeFileSync(p, '{"signKey": 5}');
    expect(() => store.names()).toThrow();
  });
});

describe('SqliteHistory', () => {
  const columns = (db: DatabaseSync, t: string): string[] =>
    (db.prepare(`PRAGMA table_info(${t})`).all() as { name: string }[]).map((r) => r.name);

  it('creates the Swift tables column for column, plus kv', () => {
    const path = join(dir, 'history.sqlite');
    new SqliteHistory(path).close();
    const db = new DatabaseSync(path);
    expect(columns(db, 'job_samples')).toEqual([
      'job_id',
      'repo',
      'labels',
      'workflow',
      'queued_at',
      'started_at',
      'completed_at',
      'seen_at',
      'runner_name',
      'job_name',
      'run_id',
      'head_branch',
      'conclusion',
    ]);
    expect(columns(db, 'run_samples')).toEqual([
      'run_id',
      'repo',
      'workflow',
      'duration',
      'success',
      'seen_at',
    ]);
    expect(columns(db, 'notified')).toEqual(['key', 'at']);
    expect(columns(db, 'runner_counts')).toEqual(['ts', 'org', 'arch', 'online', 'busy']);
    expect(columns(db, 'backfill_runs')).toEqual(['run_id', 'repo', 'created_at']);
    expect(columns(db, 'usage_events')).toEqual(['ts', 'kind', 'points', 'category']);
    expect(columns(db, 'kv')).toEqual(['key', 'value']);
    db.close();
  });

  it('migrates a database from the first Swift release and keeps its rows', async () => {
    const path = join(dir, 'history.sqlite');
    const old = new DatabaseSync(path);
    old.exec(`CREATE TABLE job_samples(job_id INTEGER PRIMARY KEY, repo TEXT, labels TEXT, workflow TEXT, queued_at REAL, started_at REAL, completed_at REAL, seen_at REAL);
              CREATE TABLE usage_events(ts REAL, kind TEXT, points INTEGER);
              INSERT INTO job_samples VALUES(7,'o/r','self-hosted,x64','ci',100.5,110.25,160.75,161);
              INSERT INTO usage_events VALUES(50, 'graphql', 3);`);
    old.close();
    const h = new SqliteHistory(path);
    const jobs = await h.query('jobs', { from: 0 });
    expect(jobs).toHaveLength(1);
    expect(jobs[0]?.key).toBe('7');
    expect(jobs[0]?.at).toBe(161_000);
    expect(JSON.parse(jobs[0]?.data ?? '{}')).toEqual({
      id: 7,
      repo: 'o/r',
      labels: 'self-hosted,x64',
      workflow: 'ci',
      queuedAt: 100_500,
      startedAt: 110_250,
      completedAt: 160_750,
      seenAt: 161_000,
    });
    const usage = await h.query('usage', { from: 0 });
    expect(usage[0]).toEqual({ key: 'other', at: 50_000, data: '{"kind":"graphql","points":3}' });
    h.close();
  });

  it('round-trips every series table through the Swift columns', async () => {
    const path = join(dir, 'history.sqlite');
    const h = new SqliteHistory(path);
    const job = {
      id: 1,
      repo: 'o/r',
      labels: 'self-hosted',
      workflow: 'ci',
      queuedAt: 1000,
      startedAt: 2000,
      completedAt: 5000,
      seenAt: 6000,
      runnerName: 'r1',
      jobName: 'build',
      runID: 9,
      headBranch: 'main',
      conclusion: 'success',
    };
    await h.append('jobs', [{ key: '1', at: 6000, data: JSON.stringify(job) }]);
    await h.append('runs', [
      {
        key: '4',
        at: 7000,
        data: JSON.stringify({
          id: 4,
          repo: 'o/r',
          workflow: 'ci',
          duration: 12.5,
          success: true,
          seenAt: 7000,
        }),
      },
    ]);
    await h.append('runnerCounts', [
      {
        key: 'o|x64',
        at: 8000,
        data: JSON.stringify({ org: 'O', arch: 'x64', ts: 8000, online: 3, busy: 1 }),
      },
    ]);
    await h.append('usage', [
      { key: 'runs-list', at: 9000, data: '{"kind":"rest","points":1}' },
      { key: 'runs-list', at: 9000, data: '{"kind":"rest","points":0}' },
    ]);
    await h.append('notified', [{ key: 'row:sha:fail', at: 10_000, data: '{}' }]);
    await h.append('backfilled', [{ key: '77', at: 11_000, data: '{"runID":77}' }]);

    expect(JSON.parse((await h.query('jobs', { from: 0 }))[0]?.data ?? '{}')).toEqual(job);
    expect(JSON.parse((await h.query('runs', { from: 0 }))[0]?.data ?? '{}')).toEqual({
      id: 4,
      repo: 'o/r',
      workflow: 'ci',
      duration: 12.5,
      success: true,
      seenAt: 7000,
    });
    expect(await h.query('runnerCounts', { from: 0 })).toEqual([
      {
        key: 'o|x64',
        at: 8000,
        data: JSON.stringify({ org: 'O', arch: 'x64', ts: 8000, online: 3, busy: 1 }),
      },
    ]);
    expect((await h.query('usage', { from: 0 })).map((r) => r.data)).toEqual([
      '{"kind":"rest","points":1}',
      '{"kind":"rest","points":0}',
    ]);
    expect(await h.query('notified', { from: 0 })).toEqual([{ key: 'row:sha:fail', at: 10_000, data: '{}' }]);
    expect(await h.query('backfilled', { from: 0 })).toEqual([
      { key: '77', at: 11_000, data: '{"runID":77}' },
    ]);

    // the file is plain Swift History: seconds in the columns
    const db = new DatabaseSync(path);
    expect(db.prepare('SELECT queued_at, started_at, completed_at, seen_at FROM job_samples').get()).toEqual({
      queued_at: 1,
      started_at: 2,
      completed_at: 5,
      seen_at: 6,
    });
    expect(db.prepare('SELECT success, duration FROM run_samples').get()).toEqual({
      success: 1,
      duration: 12.5,
    });
    expect(db.prepare('SELECT ts, org, arch FROM runner_counts').get()).toEqual({
      ts: 8,
      org: 'O',
      arch: 'x64',
    });
    db.close();
    h.close();
  });

  it('answers range, prefix, limit, has and purge', async () => {
    const h = new SqliteHistory(join(dir, 'history.sqlite'));
    await h.append('notified', [
      { key: 'delivered:a', at: 1000, data: '{}' },
      { key: 'delivered:b', at: 2000, data: '{}' },
      { key: 'event:c', at: 3000, data: '{}' },
    ]);
    expect((await h.query('notified', { from: 1500 })).map((r) => r.key)).toEqual(['delivered:b', 'event:c']);
    expect((await h.query('notified', { from: 0, to: 3000 })).map((r) => r.key)).toEqual([
      'delivered:a',
      'delivered:b',
    ]);
    expect(
      (await h.query('notified', { from: 0, keyPrefix: 'delivered:', limit: 1 })).map((r) => r.key),
    ).toEqual(['delivered:a']);
    expect([...(await h.has('notified', ['delivered:a', 'nope']))]).toEqual(['delivered:a']);
    await h.purge('notified', 2500);
    expect((await h.query('notified', { from: 0 })).map((r) => r.key)).toEqual(['event:c']);
    await h.append('backfilled', [{ key: '5', at: 1000, data: '{"runID":5}' }]);
    expect([...(await h.has('backfilled', ['5', '6']))]).toEqual(['5']);
    h.close();
  });

  it('keeps the last row of a job id and runs the kv port', async () => {
    const h = new SqliteHistory(join(dir, 'history.sqlite'));
    const j = (conclusion: string): string =>
      JSON.stringify({
        id: 1,
        repo: 'o/r',
        labels: '',
        workflow: 'w',
        queuedAt: 0,
        startedAt: 0,
        completedAt: 0,
        seenAt: 5,
        conclusion,
      });
    await h.append('jobs', [{ key: '1', at: 5, data: j('failure') }]);
    await h.append('jobs', [{ key: '1', at: 6, data: j('success') }]);
    expect(JSON.parse((await h.query('jobs', { from: 0 }))[0]?.data ?? '{}').conclusion).toBe('success');
    await h.put('engine/state/0000', 'a');
    await h.put('engine/state/0001', 'b');
    await h.put('other/x_y', 'c');
    expect(await h.list('engine/state/')).toEqual(['engine/state/0000', 'engine/state/0001']);
    expect(await h.list('other/x_')).toEqual(['other/x_y']);
    expect(await h.get('engine/state/0001')).toBe('b');
    await h.delete('engine/state/0001');
    expect(await h.get('engine/state/0001')).toBeNull();
    h.close();
  });
});

describe('transports', () => {
  it('sends GitHub requests without a cache, with the bearer token the host adds, and passes a 304 through', async () => {
    const seen: { url: string; init: RequestInit }[] = [];
    const http = githubHttp(
      () => 'tok',
      (url, init) => {
        seen.push({ url, init });
        return Promise.resolve(
          new Response(null, { status: 304, headers: { ETag: 'x', 'X-RateLimit-Remaining': '9' } }),
        );
      },
    );
    const r = await http.send({
      method: 'GET',
      url: 'https://api.github.com/repos',
      headers: { 'If-None-Match': 'x' },
      auth: 'github',
      timeoutMs: 10_000,
      category: 'run',
    });
    expect(r.status).toBe(304);
    expect(r.headers['x-ratelimit-remaining']).toBe('9');
    expect(r.headers['etag']).toBe('x');
    expect(seen[0]?.init.cache).toBe('no-store');
    // a redirect is never followed: the token must not travel to another host
    expect(seen[0]?.init.redirect).toBe('manual');
    expect((seen[0]?.init.headers as Record<string, string>)['Authorization']).toBe('bearer tok');
  });

  it('sends no Authorization header without a token and maps failures', async () => {
    const seen: RequestInit[] = [];
    const http = githubHttp(
      () => null,
      (_u, init) => {
        seen.push(init);
        return Promise.reject(Object.assign(new Error('x'), { name: 'TimeoutError' }));
      },
    );
    await expect(
      http.send({
        method: 'POST',
        url: 'https://api.github.com/graphql',
        headers: {},
        body: '{}',
        auth: 'github',
        timeoutMs: 10,
        category: 'other',
      }),
    ).rejects.toEqual({ kind: 'timeout' });
    expect((seen[0]?.headers as Record<string, string>)['Authorization']).toBeUndefined();
    expect(
      failureOf(new TypeError('fetch failed', { cause: { code: 'UNABLE_TO_VERIFY_LEAF_SIGNATURE' } })),
    ).toEqual({ kind: 'tls' });
    expect(failureOf(new TypeError('fetch failed', { cause: { code: 'ECONNREFUSED' } }))).toEqual({
      kind: 'offline',
    });
  });

  it('gives the relay client bytes and lower-cased headers', async () => {
    const t = relayTransport(1000, () =>
      Promise.resolve(new Response(Uint8Array.of(1, 2), { status: 200, headers: { 'WB-Server-Time': '5' } })),
    );
    const r = await t({ method: 'GET', url: 'http://x/v1', headers: {}, body: null });
    expect(r.body).toEqual(Uint8Array.of(1, 2));
    expect(r.headers['wb-server-time']).toBe('5');
  });
});

describe('clocks', () => {
  it('counts a sleep the monotonic clock did not see, never goes back', () => {
    let wall = 1_000_000;
    let mono = 5_000;
    const m = sleepAwareMonotonic({ wallMs: () => wall, monotonicMs: () => mono }, 2_000);
    expect(m()).toBe(5_000);
    wall += 1_000;
    mono += 1_000;
    expect(m()).toBe(6_000);
    wall += 600_000;
    mono += 1_000; // the machine slept for ten minutes
    expect(m()).toBe(7_000 + 599_000);
    wall -= 3_600_000;
    mono += 1_000; // the wall clock stepped back an hour
    expect(m()).toBe(8_000 + 599_000);
  });

  it('knows zone offsets', () => {
    expect(zoneOffsetMinutes('UTC', 0)).toBe(0);
    expect(zoneOffsetMinutes('Asia/Taipei', 0)).toBe(480);
    expect(zoneOffsetMinutes('America/New_York', Date.UTC(2027, 0, 15))).toBe(-300);
    expect(zoneOffsetMinutes('Not/AZone', 0)).toBeNull();
  });
});

describe('status file, config and token', () => {
  it('writes the Swift status shape and reads it back', () => {
    const text = statusFile(
      'DEV',
      'agent-vm',
      {
        state: 'holder',
        holder: 'DEV',
        leaseEpoch: 4,
        degraded: false,
        lastPollAt: Date.UTC(2027, 0, 15, 8),
        lastViewAt: null,
        githubRequestsThisHour: 12,
      },
      Date.UTC(2027, 0, 15, 8, 0, 5),
    );
    const o = JSON.parse(text) as Record<string, unknown>;
    // seconds since 2001-01-01: 2027-01-15T08:00:05Z
    expect(o['updatedAt']).toBe((Date.UTC(2027, 0, 15, 8, 0, 5) - Date.UTC(2001, 0, 1)) / 1000);
    expect(Object.keys(o).sort()).toEqual([
      'degraded',
      'deviceId',
      'githubRequestsThisHour',
      'holder',
      'kind',
      'lastPollAt',
      'leaseEpoch',
      'leaseState',
      'updatedAt',
    ]);
    const p = join(dir, 'agent-status.json');
    writeFileSync(p, text);
    expect(describeStatus(p)).toBe(
      'device DEV (agent-vm)\nlease holder epoch 4 holder DEV\nlast poll 2027-01-15T08:00:00.000Z, requests this hour 12',
    );
    expect(describeStatus(join(dir, 'none.json'))).toBeNull();
  });

  it('parses the environment and flags', () => {
    const c = parseConfig(
      ['run', '--simulate', 'ios', '--github-api', 'http://x'],
      { WB_DATA_DIR: '', WB_ALLOW_HTTP_HOSTS: ' a.test, B.test ,', WB_LOG: 'debug' },
      () => 'box',
    );
    expect(c).toEqual({
      dataDir: '/data',
      name: 'box',
      githubAPI: 'http://x',
      pairingLink: null,
      kind: 'ios',
      debug: true,
      allowHttpHosts: ['a.test', 'B.test'],
    });
    expect(
      parseConfig(['run'], { WB_GITHUB_API: 'http://y', WB_AGENT_NAME: 'n', WB_PAIRING_LINK: 'l' }).githubAPI,
    ).toBe('http://y');
    expect(parseConfig(['run', '--simulate', 'mac'], {}).kind).toBe('mac');
    expect(parseConfig(['run'], {}).kind).toBe('agent-vm');
  });

  it('reads the token file before GH_TOKEN and falls back when it is empty', () => {
    const f = join(dir, 'tok');
    writeFileSync(f, '  filetoken\n');
    expect(readToken({ GH_TOKEN_FILE: f, GH_TOKEN: 'envtoken' })).toBe('filetoken');
    writeFileSync(f, '\n');
    expect(readToken({ GH_TOKEN_FILE: f, GH_TOKEN: 'envtoken' })).toBe('envtoken');
    expect(readToken({ GH_TOKEN_FILE: join(dir, 'missing') })).toBeNull();
    expect(readToken({})).toBeNull();
  });
});

describe('tokenConditions', () => {
  it('an agent without a token is ineligible (github_auth); with one it is eligible', () => {
    const none = computeStatus(
      tokenConditions(() => null),
      'agent-vm',
    );
    expect(none.eligible).toBe(false);
    expect(none.reason).toBe('github_auth');
    const some = computeStatus(
      tokenConditions(() => 'ghp_fake'),
      'agent-vm',
    );
    expect(some.eligible).toBe(true);
  });

  it('follows a token file that appears or disappears while running', () => {
    const file = join(dir, 'tok');
    const current = (): string | null => readToken({ GH_TOKEN_FILE: file });
    expect(computeStatus(tokenConditions(current), 'agent-vm').eligible).toBe(false);
    writeFileSync(file, 'ghp_fake\n');
    expect(computeStatus(tokenConditions(current), 'agent-vm').eligible).toBe(true);
    rmSync(file);
    expect(computeStatus(tokenConditions(current), 'agent-vm').eligible).toBe(false);
  });
});
