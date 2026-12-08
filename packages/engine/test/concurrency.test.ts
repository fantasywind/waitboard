import { expect, test } from 'vitest';
import { fetchActionJobs } from '../src/actions';
import { GitHubClient } from '../src/github';
import { attempt, pool, poolAttempt } from '../src/util';
import { FakeClock, FakeHttp, FakeTokens, reply } from './support/fakes';

const sleep = (ms: number): Promise<void> => new Promise((resolve) => setTimeout(resolve, ms));

// Swift: ConcurrencyTests.testParallelMapKeepsOrderAndRunsSideBySide
test('testParallelMapKeepsOrderAndRunsSideBySide', async () => {
  const started = Date.now();
  const out = await pool(
    [0, 1, 2, 3, 4, 5],
    async (i) => {
      await sleep(200);
      return i * 2;
    },
    6,
  );
  expect(out).toEqual([0, 2, 4, 6, 8, 10]);
  expect(Date.now() - started, 'six 0.2 s jobs must overlap').toBeLessThan(800);
});

// Swift: ConcurrencyTests.testParallelMapHonoursLimit
test('testParallelMapHonoursLimit', async () => {
  const state = { running: 0, peak: 0 };
  await pool(
    Array.from({ length: 12 }, (_, i) => i),
    async () => {
      state.running += 1;
      state.peak = Math.max(state.peak, state.running);
      await sleep(50);
      state.running -= 1;
    },
    3,
  );
  expect(state.peak).toBeLessThanOrEqual(3);
  expect(state.peak).toBeGreaterThan(1);
});

// Swift: ConcurrencyTests.testClientNeverHasMoreThanSixRequestsInFlight
test('testClientNeverHasMoreThanSixRequestsInFlight', async () => {
  const http = new FakeHttp().queue(...Array.from({ length: 30 }, () => reply(200, '{}')));
  http.delayMs = 50;
  const clock = new FakeClock();
  const gh = new GitHubClient({ http, tokens: new FakeTokens(), clock });
  await pool(
    Array.from({ length: 30 }, (_, i) => i),
    (i) => attempt(() => gh.rest(`x/${i}`)),
    20,
  );
  expect(http.peak).toBeLessThanOrEqual(6);
  expect(http.peak).toBeGreaterThan(1);
  expect(gh.usage.hourly(clock.now()).restCalls, 'every request is counted exactly once').toBe(30);
});

// Swift: ConcurrencyTests.testOneFailingRepoDoesNotHoldBackTheOthers (the pool half; the Engine.poll half is in engine.test.ts)
test('testOneFailingRepoDoesNotHoldBackTheOthers', async () => {
  const http = new FakeHttp();
  http.fallback = (req) => (req.url.includes('/bad') ? reply(500) : reply(200, '{"ok":true}'));
  const gh = new GitHubClient({ http, tokens: new FakeTokens(), clock: new FakeClock() });
  const paths = ['a', 'bad', 'c', 'bad2', 'e'].map((p) => `repos/o/${p}`);
  const out = await poolAttempt(paths, (path) => gh.rest(path), 6);
  expect(out.map((r) => r.ok)).toEqual([true, false, true, false, true]);
  expect(out[1]).toEqual({ ok: false, failure: { kind: 'http', status: 500 } });
  expect(out[0]).toMatchObject({ ok: true, value: { json: { ok: true }, notModified: false } });
});

// Swift: ConcurrencyTests.testJobsOfOneRepoAreFetchedTogether
test('testJobsOfOneRepoAreFetchedTogether', async () => {
  const http = new FakeHttp();
  http.delayMs = 150;
  http.fallback = (req) =>
    req.url.includes('status=queued')
      ? reply(
          200,
          '{"workflow_runs":[{"id":1,"status":"queued","name":"ci"},{"id":2,"status":"queued","name":"ci"}]}',
        )
      : req.url.includes('status=in_progress')
        ? reply(200, '{"workflow_runs":[{"id":3,"status":"in_progress","name":"ci"}]}')
        : reply(200, '{"jobs":[]}');
  const gh = new GitHubClient({ http, tokens: new FakeTokens(), clock: new FakeClock() });
  const started = Date.now();
  await fetchActionJobs(gh, { owner: 'o', name: 'a' });
  expect(http.requests.length).toBe(5);
  expect(
    Date.now() - started,
    '2 lists, then 3 runs, each stage in one go (sequential would take 0.75 s)',
  ).toBeLessThan(600);
});
