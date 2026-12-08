import { describe, expect, it } from 'vitest';
import { GitHubClient } from '../src/github';
import { defaultPrefs } from '../src/prefs';
import {
  fetchCandidates,
  filterCandidates,
  parseCandidates,
  probeRepo,
  pushedAgo,
  TrainList,
  WatchedRepoList,
} from '../src/repoDiscovery';
import type { RepoCandidate } from '../src/repoDiscovery';
import { makeTrainConfig } from '../src/train';
import { parseISO } from '../src/util';
import { FakeClock, FakeHttp, FakeTokens, reply, t0 } from './support/fakes';

const client = (http: FakeHttp): GitHubClient =>
  new GitHubClient({ http, tokens: new FakeTokens(), clock: new FakeClock() });

describe('RepoDiscoveryTests', () => {
  it('testCandidatesSortedByPushAndArchivedDropped', () => {
    // Swift: RepoDiscoveryTests.testCandidatesSortedByPushAndArchivedDropped
    const json = [
      { full_name: 'A/old', pushed_at: '2026-01-01T00:00:00Z' },
      { full_name: 'A/new', pushed_at: '2026-03-01T00:00:00Z' },
      { full_name: 'A/dead', pushed_at: '2026-04-01T00:00:00Z', archived: true },
      { full_name: 'A/never' },
    ];
    expect(parseCandidates(json).map((c) => c.slug)).toEqual(['A/new', 'A/old', 'A/never']);
    expect(parseCandidates('nope')).toEqual([]);
  });

  it('testFilterMatchesWordsAndSkipsListed', () => {
    // Swift: RepoDiscoveryTests.testFilterMatchesWordsAndSkipsListed
    const all: readonly RepoCandidate[] = ['Acme/Widget', 'Acme/Atlas', 'Orbit/Gadget'].map((slug) => ({
      slug,
    }));
    expect(filterCandidates(all, 'acm atl', []).map((c) => c.slug)).toEqual(['Acme/Atlas']);
    expect(filterCandidates(all, 'acme/', ['acme/widget']).map((c) => c.slug)).toEqual(['Acme/Atlas']);
    expect(filterCandidates(all, '', []).length).toBe(3);
  });

  it('testPushedText', () => {
    // Swift: RepoDiscoveryTests.testPushedText (the words stay in the host: here the seconds behind them)
    expect(pushedAgo(t0 - 7300_000, t0)).toBe(7300);
    expect(pushedAgo(t0 - 100_000_000, t0)).toBe(100_000);
    expect(pushedAgo(undefined, t0)).toBeUndefined();
  });

  it('testProbeReadsBranchPermissionAndConfig', async () => {
    // Swift: RepoDiscoveryTests.testProbeReadsBranchPermissionAndConfig
    const file = `{"content":"${Buffer.from('{"memberLabel":"queue"}').toString('base64')}"}`;
    const http = new FakeHttp().queue(
      reply(200, '{"full_name":"Acme/Widget","default_branch":"trunk","permissions":{"push":true}}'),
      reply(200, file),
    );
    const out = await probeRepo('acme/widget', client(http));
    if (out.kind !== 'ok') throw new Error(JSON.stringify(out));
    expect(out.info.slug).toBe('Acme/Widget');
    expect(out.info.defaultBranch).toBe('trunk');
    expect(out.info.canPush).toBe(true);
    expect(out.info.trainConfig?.memberLabel).toBe('queue');
  });

  it('testProbeWithoutConfigAndUnreadable', async () => {
    // Swift: RepoDiscoveryTests.testProbeWithoutConfigAndUnreadable
    const first = await probeRepo(
      'Acme/Widget',
      client(new FakeHttp().queue(reply(200, '{"default_branch":"main"}'), reply(404))),
    );
    if (first.kind !== 'ok') throw new Error('expected ok');
    expect(first.info.trainConfig).toBeUndefined();
    expect(first.info.canPush).toBe(false);
    expect(await probeRepo('Acme/Nope', client(new FakeHttp().queue(reply(404))))).toEqual({
      kind: 'notFound',
    });
    expect(await probeRepo('Acme/Private', client(new FakeHttp().queue(reply(403))))).toEqual({
      kind: 'notFound',
    });
    expect(await probeRepo('Acme/X', client(new FakeHttp().queue(reply(500))))).toEqual({
      kind: 'failed',
      failure: { kind: 'http', status: 500 },
    });
  });

  it('testWatchedListOrigins', () => {
    // Swift: RepoDiscoveryTests.testWatchedListOrigins
    expect(WatchedRepoList.entries(['A/auto', 'A/Hand'], ['a/hand']).map((e) => e.origin)).toEqual([
      'auto',
      'manual',
    ]);
  });

  it('testAddAndRemoveWatchedRepo', () => {
    // Swift: RepoDiscoveryTests.testAddAndRemoveWatchedRepo
    let p = { ...defaultPrefs(), removedRepos: ['A/back'] };
    p = WatchedRepoList.adding('a/back', p);
    expect(p.extraRepos).toEqual(['a/back']);
    expect(p.removedRepos).toEqual([]);
    expect(WatchedRepoList.adding('A/BACK', p).extraRepos.length).toBe(1);
    p = WatchedRepoList.removing('A/back', p);
    expect(p.extraRepos).toEqual([]);
    expect(p.removedRepos).toEqual(['A/back']);
    expect(WatchedRepoList.removing('a/BACK', p).removedRepos.length).toBe(1);
  });

  it('testTrainListDetectedNotRemovable', () => {
    // Swift: RepoDiscoveryTests.testTrainListDetectedNotRemovable
    const manual = [makeTrainConfig('Acme/Widget'), makeTrainConfig('Acme/Both')];
    const e = TrainList.entries(['Orbit/Builder', 'acme/both'], manual);
    expect(e.map((x) => x.repo)).toEqual(['Orbit/Builder', 'Acme/Widget', 'Acme/Both']);
    expect(e.map((x) => x.removable)).toEqual([false, true, true]);
    expect(TrainList.isListed('ORBIT/builder', ['Orbit/Builder'], [])).toBe(true);
    expect(TrainList.isListed('A/b', [], manual)).toBe(false);
  });

  it('testTrainConfigNeedsAllFields', () => {
    // Swift: RepoDiscoveryTests.testTrainConfigNeedsAllFields
    expect(TrainList.config('A/b', 'queue', 'bounced', 'train:')).not.toBeNull();
    expect(TrainList.config('A/b', ' ', 'x', 'y')).toBeNull();
    expect(TrainList.config('nope', 'a', 'b', 'c')).toBeNull();
  });

  it('fetchCandidates reads the repo list the user can see', async () => {
    // Swift: (no test; fetchCandidates was only exercised by the settings view)
    const http = new FakeHttp().queue(reply(200, '[{"full_name":"A/b","pushed_at":"2026-01-01T00:00:00Z"}]'));
    const out = await fetchCandidates(client(http));
    expect(out).toEqual({
      ok: true,
      candidates: [{ slug: 'A/b', pushedAt: parseISO('2026-01-01T00:00:00Z') }],
    });
  });
});
