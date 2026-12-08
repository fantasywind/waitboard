import { describe, expect, it } from 'vitest';
import { createEngine } from '../src/engine';
import { decodePayload, encodePayload, payload } from '../src/wire/v1';
import type { Engine, EngineInit } from '../src/engine';
import type { EngineView } from '../src/engineState';
import { defaultDevicePrefs, defaultSharedPrefs } from '../src/prefs';
import type { SharedPrefs } from '../src/prefs';
import { makeSessionManifest } from '../src/watch';
import {
  check,
  makeJob,
  makeRunner,
  makeSession,
  repoA,
  runJSON,
  snapshot,
  waitReq,
} from './support/builders';
import { fakePorts, FakeHttp, reply, t0 } from './support/fakes';
import type { FakePorts } from './support/fakes';

const INIT: EngineInit = { githubAPI: 'https://api.github.com', mode: 'standalone', checkpoint: 'none' };

const prefsWith = (
  over: Partial<SharedPrefs> = {},
): { shared: SharedPrefs; device: ReturnType<typeof defaultDevicePrefs> } => ({
  shared: { ...defaultSharedPrefs(), ...over },
  device: defaultDevicePrefs(),
});

const make = async (
  ports: FakePorts = fakePorts({ http: FakeHttp.routed() }),
  init: Partial<EngineInit> = {},
  shared: Partial<SharedPrefs> = { extraRepos: ['Acme/Widget'] },
): Promise<{ engine: Engine; ports: FakePorts }> => {
  const engine = await createEngine(ports, { ...INIT, ...init });
  engine.setPrefs(prefsWith(shared));
  return { engine, ports };
};

const roundTrip = <T>(v: T): T => JSON.parse(JSON.stringify(v)) as T;

describe('EngineModeTests', () => {
  it('testStandaloneAndFollowerAndFence', async () => {
    // Swift: EngineModeTests.testStandaloneAndFollowerAndFence
    const { engine, ports } = await make();
    engine.setMode('follower');
    await engine.tick();
    await engine.pollNow('waitersOnly');
    expect(ports.http.requests.length, 'a follower never sends a request').toBe(0);
    engine.setMode('holder');
    engine.setFence(() => false);
    await engine.tick();
    expect(ports.http.requests.length, 'a holder that lost the lease sends nothing').toBe(0);
    engine.setFence(() => true);
    await engine.tick();
    expect(ports.http.requests.length).toBeGreaterThan(0);
  });

  it('testFenceLostInTheMiddleStopsTheRest', async () => {
    // Swift: EngineModeTests.testFenceLostInTheMiddleStopsTheRest
    const first = await make();
    first.engine.setMode('holder');
    let calls = 0;
    first.engine.setFence(() => {
      calls += 1;
      return calls <= 2;
    });
    await first.engine.tick();
    const count = first.ports.http.requests.length;
    const full = await make();
    full.engine.setMode('holder');
    await full.engine.tick();
    expect(count, 'the interrupted poll asked for less than a whole one').toBeLessThan(
      full.ports.http.requests.length,
    );
  });

  it('testExternalDemandKeepsTheBoardActive', async () => {
    // Swift: EngineModeTests.testExternalDemandKeepsTheBoardActive
    const { engine } = await make();
    expect(engine.nextIntervalMs()).toBe(60_000);
    engine.setDemand(true);
    expect(engine.nextIntervalMs()).toBe(15_000);
  });

  it('testViewRoundTripsAndAFollowerAppliesIt', async () => {
    // Swift: EngineModeTests.testViewRoundTripsAndAFollowerAppliesIt
    const holder = await make();
    const seeded: EngineView = {
      ...holder.engine.view().body,
      snapshots: [snapshot(1, [check('build', 'run', { start: 0 })])],
      queue: {
        jobs: [makeJob(1, 0)],
        runners: [makeRunner(1, 'r', false)],
        runnerOrgsDenied: [],
        fetchedAt: t0,
      },
    };
    holder.engine.applyView(payload('view', seeded));
    const view = holder.engine.view().body;
    expect(roundTrip(view)).toEqual(roundTrip(view));
    const follower = await make(undefined, { mode: 'follower' });
    follower.engine.applyView(payload('view', roundTrip(view)));
    expect(follower.engine.view().body.snapshots.length).toBe(1);
    expect(follower.engine.view().body.queue.jobs.length).toBe(1);
    expect(follower.engine.nextIntervalMs(), 'active: the holder said 15 s').toBe(15_000);
    expect(follower.engine.waitState().runs).toEqual(view.waitState.runs);
  });

  it('testL18_SeededQuotaSlowsTheNewHolderDown', async () => {
    // Swift: EngineModeTests.testL18_SeededQuotaSlowsTheNewHolderDown
    const old = await make();
    old.engine.applyView(
      payload('view', {
        ...old.engine.view().body,
        snapshots: [snapshot(1, [check('build', 'run', { start: 0 })])],
        restRate: { limit: 5000, remaining: 250, resetAt: t0 + 1_800_000 },
      }),
    );
    expect(old.engine.nextIntervalMs()).toBe(300_000);
    const state = decodePayload('handoff', encodePayload('handoff', old.engine.exportHandoff()));
    const next = await make();
    next.engine.setMode('holder');
    expect(next.engine.nextIntervalMs(), 'without the seed it would start from a full quota').toBe(60_000);
    next.engine.importHandoff(state);
    expect(next.engine.nextIntervalMs()).toBe(300_000);
  });

  it('testFollowerShowsTheQuotaTheHolderSent', async () => {
    // Swift: EngineModeTests.testFollowerShowsTheQuotaTheHolderSent
    const holder = await make();
    const follower = await make(undefined, { mode: 'follower' });
    expect(holder.engine.board().quota, 'nothing before GitHub has answered').toBeUndefined();
    const rate = { limit: 5000, remaining: 4200, resetAt: t0 };
    holder.engine.applyView(payload('view', { ...holder.engine.view().body, restRate: rate }));
    const view = holder.engine.view().body;
    expect(view.quota?.remaining).toBe(4200);
    const sent = { ...roundTrip(view), quota: { ...view.quota!, usedThisHour: 186 } };
    follower.engine.applyView(payload('view', sent));
    expect(follower.engine.board().quota).toEqual({ ...rate, usedThisHour: 186 });
    expect(follower.engine.view().body.quota?.usedThisHour).toBe(186);
  });

  it('testStateKeepsThePacingAndWaiters', async () => {
    // Swift: EngineModeTests.testStateKeepsThePacingAndWaiters
    const old = await make();
    const w = { ...waitReq('run', { run: 5 }), id: 'w1', repo: 'Acme/Widget' };
    old.engine.setWaiters([w], []);
    const base = old.engine.exportHandoff().body;
    const state = decodePayload(
      'handoff',
      encodePayload(
        'handoff',
        payload('handoff', {
          ...base,
          trainAskedAt: { 'acme/widget': t0 },
          queueAskedAt: { 'Acme/Widget': t0 },
          knownJobs: [makeJob(7, 0)],
        }),
      ),
    );
    const next = await make();
    next.engine.importHandoff(state);
    const back = next.engine.exportHandoff().body;
    expect(back.waiters.map((x) => x.id)).toEqual(['w1']);
    expect(back.trainAskedAt['acme/widget']).toBe(t0);
    expect(back.queueAskedAt['Acme/Widget']).toBe(t0);
    expect(back.knownJobs.map((j) => j.id)).toEqual([7]);
  });
});

describe('WatchSourceTests (engine half)', () => {
  it('testEngineUsesTheSourceItIsGiven', async () => {
    // Swift: WatchSourceTests.testEngineUsesTheSourceItIsGiven
    const { engine, ports } = await make(undefined, {}, {});
    const manifest = makeSessionManifest({
      sessions: [makeSession('m', { prs: [4] })],
      contexts: { m: { repo: repoA, branch: 'feat', isWorktree: false } },
      formatUnreadable: false,
      total: 1,
      updatedAt: t0,
    });
    engine.setSources({ manifests: [manifest] });
    expect(engine.runnerCatalog().map((c) => c.org)).toEqual(['Acme']);
    await engine.tick();
    const asked = ports.http.requests.filter((r) => r.url.endsWith('/graphql')).map((r) => r.body ?? '');
    expect(
      asked.some((b) => b.includes('pullRequest(number: 4)')),
      'the manifest session was planned',
    ).toBe(true);
  });
});

describe('ConcurrencyTests (engine half)', () => {
  it('testOneFailingRepoDoesNotHoldBackTheOthers', async () => {
    // Swift: ConcurrencyTests.testOneFailingRepoDoesNotHoldBackTheOthers
    const http = new FakeHttp();
    http.delayMs = 40;
    http.fallback = (req) => {
      if (req.url.includes('/repos/o/bad/')) return reply(500);
      if (req.url.includes('/actions/runs?')) return reply(200, '{"workflow_runs":[]}');
      return reply(404);
    };
    const repos = [...Array.from({ length: 8 }, (_, i) => `o/r${i}`), 'o/bad'];
    const { engine, ports } = await make(fakePorts({ http }), {}, { extraRepos: repos });
    const started = Date.now();
    await engine.tick();
    const elapsed = Date.now() - started;
    for (let i = 0; i < 8; i += 1) {
      expect(
        ports.http.paths.some((p) => p.includes(`/repos/o/r${i}/actions/runs?status=queued`)),
        `r${i} was asked`,
      ).toBe(true);
    }
    expect(ports.http.paths.some((p) => p.includes('/repos/o/bad/'))).toBe(true);
    expect(elapsed, 'sequential: 9 repos x 2 lists x 40 ms for the queue alone').toBeLessThan(700);
    expect(engine.view().body.failure).toBeUndefined();
    expect(ports.http.peak).toBeLessThanOrEqual(6);
  });
});

describe('RunTrackerTests (engine half)', () => {
  it('testEngineFastLaneRunsEveryThirtySecondsAndStopsWhenQuotaIsLow', async () => {
    // Swift: RunTrackerTests.testEngineFastLaneRunsEveryThirtySecondsAndStopsWhenQuotaIsLow
    const http = new FakeHttp();
    const low = { 'x-ratelimit-limit': '5000', 'x-ratelimit-remaining': '300' };
    let headers: Record<string, string> = {};
    http.fallback = (req) =>
      req.url.includes('actions/runs/77')
        ? reply(200, runJSON(77, { status: 'in_progress' }), headers)
        : reply(404, '{}');
    const { engine, ports } = await make(
      fakePorts({ http }),
      {},
      { extraRepos: [], activePollSeconds: 600, idlePollSeconds: 600 },
    );
    engine.setWaiters([{ ...waitReq('run', { run: 77 }), repo: 'Acme/Widget' }], []);
    expect((await engine.tick()).polled, 'never looked at: a full poll first').toBe('board');
    ports.clock.advance(20_000);
    expect((await engine.tick()).polled).toBe('none');
    ports.clock.advance(10_000);
    expect((await engine.tick()).polled, 'thirty seconds since the last look').toBe('waitersOnly');
    headers = low;
    ports.clock.advance(30_000);
    expect((await engine.pollNow('waitersOnly')).polled).toBe('waitersOnly');
    ports.clock.advance(40_000);
    expect((await engine.tick()).polled, 'under 10% of the quota the targets follow the main poll').toBe(
      'none',
    );
  });
});

describe('EngineTests', () => {
  it('a tick asks the scheduler for the next wake and emits the result', async () => {
    // Swift: (no test; the host loop was the driver)
    const { engine, ports } = await make();
    const r = await engine.tick();
    expect(r.polled).toBe('board');
    expect(r.nextWakeAt).toBe(t0 + 60_000);
    expect(ports.scheduler.current).toBe(t0 + 60_000);
    expect(ports.emit.outputs.some((o) => o.type === 'tick')).toBe(true);
    expect((await engine.tick()).polled, 'called early: nothing is due').toBe('none');
  });

  it('markDelivered answers true once per event', async () => {
    // Swift: (no test; relay delivery bookkeeping)
    const { engine } = await make();
    expect(await engine.markDelivered('e1')).toBe(true);
    expect(await engine.markDelivered('e1')).toBe(false);
    expect(await engine.markDelivered('e2')).toBe(true);
  });

  it('the checkpoint brings the state back after a restart', async () => {
    // Swift: (no test; the Mac rebuilt cold on launch)
    const ports = fakePorts({ http: FakeHttp.routed() });
    const first = await make(ports, { checkpoint: 'everyRound' });
    await first.engine.tick();
    expect((await ports.kv.list('engine/state/')).length).toBeGreaterThan(0);
    const again = await createEngine(ports, { ...INIT, checkpoint: 'everyRound' });
    expect(again.view().body.polledAt).toBe(first.engine.view().body.polledAt);
    const damaged = fakePorts({ http: FakeHttp.routed() });
    await damaged.kv.put('engine/state/0000', '{not json');
    expect(
      (await createEngine(damaged, { ...INIT, checkpoint: 'everyRound' })).view().body.polledAt,
    ).toBeUndefined();
  });

  it('a follower holds no request and shows the applied wait state', async () => {
    // Swift: (no test; EngineModeTests covers the mode, this the wait state)
    const holder = await make();
    holder.engine.setWaiters([{ ...waitReq('run', { run: 9 }), repo: 'Acme/Widget' }], []);
    const view = holder.engine.view();
    const follower = await make(undefined, { mode: 'follower' });
    follower.engine.applyView(view);
    expect(follower.engine.waitState()).toEqual(view.body.waitState);
    expect((await follower.engine.tick()).polled).toBe('none');
  });
});
