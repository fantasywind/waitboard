import { describe, expect, it } from 'vitest';
import { createEngine } from '../src/engine';
import { defaultDevicePrefs, defaultSharedPrefs } from '../src/prefs';
import { payload } from '../src/wire/v1';
import { ETAG_EXPORT_MAX_BYTES, ETAG_MAX_BYTES, ETAG_MAX_ENTRIES, GitHubClient } from '../src/github';
import type { EtagEntry } from '../src/github';
import { runJSON } from './support/builders';
import { fakePorts, FakeClock, FakeHttp, FakeTokens, reply } from './support/fakes';

const bytes = (s: string): number => new TextEncoder().encode(s).length;

/** Every path answers 200 with an ETag of its own and a body of about `size` bytes. */
function bodyHttp(size: number): FakeHttp {
  const http = new FakeHttp();
  http.fallback = (req) =>
    reply(200, JSON.stringify({ u: req.url, pad: 'x'.repeat(size) }), { etag: `"${req.url.length}"` });
  return http;
}
const clientOver = (http: FakeHttp): GitHubClient =>
  new GitHubClient({ http, tokens: new FakeTokens(), clock: new FakeClock() });
const entry = (path: string, size = 10): EtagEntry => ({
  path,
  etag: '"e"',
  body: JSON.stringify({ pad: 'x'.repeat(size) }),
});
const totalBytes = (es: readonly EtagEntry[]): number =>
  es.reduce((a, e) => a + bytes(e.path) + bytes(e.etag) + bytes(e.body), 0);

describe('EtagCacheLimits', () => {
  it('caps the number of entries and evicts the least recently used', async () => {
    const gh = clientOver(bodyHttp(10));
    for (let i = 0; i < ETAG_MAX_ENTRIES; i++) await gh.rest(`repos/a/b/actions/runs/${i}`);
    await gh.rest('repos/a/b/actions/runs/0'); // a hit: 0 becomes the most recent
    await gh.rest('repos/a/b/actions/runs/new');
    const paths = gh.exportCache().map((e) => e.path);
    expect(paths.length).toBe(ETAG_MAX_ENTRIES);
    expect(paths).toContain('repos/a/b/actions/runs/0');
    expect(paths).toContain('repos/a/b/actions/runs/new');
    expect(paths, 'the oldest untouched entry went').not.toContain('repos/a/b/actions/runs/1');
  });

  it('caps the total bytes', async () => {
    const gh = clientOver(bodyHttp(20_000));
    for (let i = 0; i < 40; i++) await gh.rest(`repos/a/b/actions/runs/${i}`);
    const all = gh.exportCache((): boolean => true, ETAG_MAX_BYTES);
    expect(totalBytes(all)).toBeLessThanOrEqual(ETAG_MAX_BYTES);
    expect(all.length).toBeLessThan(40);
    expect(all.map((e) => e.path)).toContain('repos/a/b/actions/runs/39');
  });

  it('does not cache one response larger than the limit, and keeps the rest', async () => {
    const gh = clientOver(bodyHttp(ETAG_MAX_BYTES + 1));
    await gh.rest('repos/a/b/actions/runs/1');
    expect(gh.exportCache()).toEqual([]);
  });

  it('an unchanged 304 still answers from the cache', async () => {
    const http = new FakeHttp().queue(reply(200, '{"a":1}', { etag: '"1"' }), reply(304, ''));
    const gh = clientOver(http);
    await gh.rest('repos/a/b/x');
    expect((await gh.rest('repos/a/b/x')).notModified).toBe(true);
  });

  it('export keeps the most recent entries within the export limit and drops filtered paths', async () => {
    const gh = clientOver(bodyHttp(10_000));
    for (let i = 0; i < 25; i++) await gh.rest(`repos/a/b/actions/runs/${i}`);
    const out = gh.exportCache((p) => !p.endsWith('/24'));
    expect(totalBytes(out)).toBeLessThanOrEqual(ETAG_EXPORT_MAX_BYTES);
    expect(out.map((e) => e.path)).not.toContain('repos/a/b/actions/runs/24');
    expect(out.map((e) => e.path)).toContain('repos/a/b/actions/runs/23');
    expect(out.map((e) => e.path)).not.toContain('repos/a/b/actions/runs/0');
  });

  it('import applies the same limits to an oversized or corrupt handoff', () => {
    const gh = clientOver(new FakeHttp());
    const many = Array.from({ length: 1000 }, (_, i) => entry(`repos/a/b/actions/runs/${i}`));
    const hostile: readonly EtagEntry[] = [
      ...many,
      entry('repos/a/b/big', ETAG_MAX_BYTES + 1),
      { path: 'https://evil.example/x', etag: '"e"', body: '{}' },
      { path: 'repos/a/b/notjson', etag: '"e"', body: 'not json' },
    ];
    gh.importCache(hostile);
    const out = gh.exportCache((): boolean => true, Number.MAX_SAFE_INTEGER);
    expect(out.length).toBeLessThanOrEqual(ETAG_MAX_ENTRIES);
    expect(out.map((e) => e.path)).not.toContain('repos/a/b/big');
    expect(out.map((e) => e.path)).not.toContain('https://evil.example/x');
    const heavy = Array.from({ length: 150 }, (_, i) => entry(`repos/a/b/h/${i}`, 10_000));
    gh.importCache(heavy);
    expect(totalBytes(gh.exportCache((): boolean => true, Number.MAX_SAFE_INTEGER))).toBeLessThanOrEqual(
      ETAG_MAX_BYTES,
    );
  });
});

describe('EtagCacheHandoff', () => {
  it('stays bounded after 2000 runs and drops runs nobody asks about any more', async () => {
    const ports = fakePorts({ http: FakeHttp.routed() });
    const engine = await createEngine(ports, {
      githubAPI: 'https://api.github.com',
      mode: 'standalone',
      checkpoint: 'none',
    });
    engine.setPrefs({
      shared: { ...defaultSharedPrefs(), extraRepos: ['Acme/Widget'] },
      device: defaultDevicePrefs(),
    });
    const runBody = JSON.stringify({
      r: runJSON(1, { status: 'completed', conclusion: 'success' }),
      pad: 'x'.repeat(1500),
    });
    const flood: readonly EtagEntry[] = [
      ...Array.from({ length: 2000 }, (_, i) => [
        { path: `repos/Acme/Widget/actions/runs/${i}`, etag: `"r${i}"`, body: runBody },
        { path: `repos/Acme/Widget/actions/runs/${i}/jobs?per_page=100`, etag: `"j${i}"`, body: runBody },
      ]).flat(),
      { path: 'repos/Acme/Widget/actions/runs?per_page=30', etag: '"list"', body: '{"workflow_runs":[]}' },
      { path: 'repos/Other/Gone/actions/runs?per_page=30', etag: '"gone"', body: '{"workflow_runs":[]}' },
      { path: 'orgs/Acme/actions/runners?per_page=100', etag: '"org"', body: '{"runners":[]}' },
    ];
    const before = engine.exportHandoff().body;
    engine.importHandoff(payload('handoff', { ...before, etagCache: flood }));
    const out = engine.exportHandoff().body.etagCache ?? [];
    const paths = out.map((e) => e.path);
    expect(bytes(JSON.stringify(out))).toBeLessThanOrEqual(ETAG_EXPORT_MAX_BYTES * 1.1);
    expect(out.length).toBeLessThanOrEqual(ETAG_MAX_ENTRIES);
    expect(paths).toContain('repos/Acme/Widget/actions/runs?per_page=30');
    expect(paths).toContain('orgs/Acme/actions/runners?per_page=100');
    expect(paths, 'an unwatched repo is not carried').not.toContain(
      'repos/Other/Gone/actions/runs?per_page=30',
    );
    expect(
      paths.some((p) => /actions\/runs\/\d+/.test(p)),
      'no run is live',
    ).toBe(false);
  });
});
