import { expect, test } from 'vitest';
import { GitHubClient, UsageMeter } from '../src/github';
import { RunTracker } from '../src/runTracker';
import { FakeClock, FakeHttp, FakeSeries, FakeTokens, reply, t0 } from './support/fakes';
import { repoA, runJSON, waitReq } from './support/builders';

const client = (http: FakeHttp, usage?: UsageMeter): GitHubClient =>
  new GitHubClient({
    http,
    tokens: new FakeTokens(),
    clock: new FakeClock(),
    ...(usage === undefined ? {} : { usage }),
  });
const urls = (http: FakeHttp): readonly string[] => http.requests.map((r) => r.url);

// Swift: RunTrackerTests.testTrackerListsRunsAndNamesFailedJobs
test('testTrackerListsRunsAndNamesFailedJobs', async () => {
  const http = FakeHttp.routed();
  http.json(
    'actions/runs?per_page=30',
    `{"workflow_runs":[${runJSON(1, { status: 'in_progress', pr: 7 })},${runJSON(2, { status: 'completed', conclusion: 'failure' })},
    ${runJSON(3, { status: 'completed', conclusion: 'success', updated: t0 - 3 * 3600_000 })}]}`,
  );
  http.json(
    'runs/2/jobs',
    '{"jobs":[{"name":"build","conclusion":"success"},{"name":"test","conclusion":"failure"}]}',
  );
  const tracker = new RunTracker();
  await tracker.poll({ client: client(http), repos: [repoA], hot: new Set(), waiters: [], now: t0 });
  const runs = tracker.runEntries(t0);
  expect(runs.map((r) => r.id).sort(), 'a run finished three hours ago is outside the window').toEqual([
    1, 2,
  ]);
  expect(runs.find((r) => r.id === 2)?.failedJobs).toEqual(['test']);
  expect(runs.find((r) => r.id === 1)?.pr).toBe(7);
  expect(runs.find((r) => r.id === 1)?.branch).toBe('feat');
  expect(runs.find((r) => r.id === 1)?.event).toBe('push');
});

// Swift: RunTrackerTests.testTrackerFollowsARunNobodyListed
test('testTrackerFollowsARunNobodyListed', async () => {
  const http = FakeHttp.routed();
  http.json('actions/runs?per_page=30', '{"workflow_runs":[]}');
  http.json('actions/runs/77', runJSON(77, { status: 'completed', conclusion: 'success' }));
  const tracker = new RunTracker();
  const w = waitReq('run', { run: 77 });
  expect(tracker.hasPending([w], t0)).toBe(true);
  await tracker.poll({ client: client(http), repos: [], hot: new Set(), waiters: [w], now: t0 });
  expect(tracker.satisfied(w, t0)).toBe(true);
  expect(tracker.hasPending([w], t0), 'a finished target is not polled again').toBe(false);
  expect(tracker.waitAcks([w])).toEqual([{ id: w.id, status: 'tracking' }]);
});

// Swift: RunTrackerTests.testTrackerMarksAMissingRun
test('testTrackerMarksAMissingRun', async () => {
  const http = FakeHttp.routed();
  http.json('actions/runs?per_page=30', '{"workflow_runs":[]}');
  const tracker = new RunTracker();
  const w = waitReq('run', { run: 404 });
  await tracker.poll({ client: client(http), repos: [], hot: new Set(), waiters: [w], now: t0 });
  expect(tracker.waitAcks([w])[0]?.status).toBe('notFound');
  expect(tracker.hasPending([w], t0)).toBe(false);
});

// Swift: RunTrackerTests.testTrackerIdleRepoIsListedAtMostEveryFiveMinutes
test('testTrackerIdleRepoIsListedAtMostEveryFiveMinutes', async () => {
  const http = FakeHttp.routed();
  http.json('actions/runs?per_page=30', '{"workflow_runs":[]}');
  const tracker = new RunTracker();
  const gh = client(http);
  const poll = (hot: readonly string[], seconds: number): Promise<void> =>
    tracker.poll({ client: gh, repos: [repoA], hot: new Set(hot), waiters: [], now: t0 + seconds * 1000 });
  await poll([], 0);
  await poll([], 15);
  expect(http.requests.length).toBe(1);
  await poll(['acme/widget'], 30);
  expect(http.requests.length, 'a repo with something running is listed once a minute at most').toBe(1);
  await poll(['acme/widget'], 61);
  expect(http.requests.length).toBe(2);
  await poll([], 200);
  expect(http.requests.length, 'nothing running there: not again within five minutes').toBe(2);
  await poll([], 362);
  expect(http.requests.length).toBe(3);
});

// Swift: RunTrackerTests.testFailedJobNamesAreLookedUpOncePerFailedRecentRun
test('testFailedJobNamesAreLookedUpOncePerFailedRecentRun', async () => {
  const http = FakeHttp.routed();
  http.json(
    'actions/runs?per_page=30',
    `{"workflow_runs":[${runJSON(1, { status: 'completed', conclusion: 'success' })},${runJSON(2, { status: 'completed', conclusion: 'failure' })},
    ${runJSON(3, { status: 'completed', conclusion: 'failure', updated: t0 - 3 * 3600_000 })}]}`,
  );
  http.json('runs/2/jobs', '{"jobs":[{"name":"test","conclusion":"failure"}]}');
  const tracker = new RunTracker();
  const gh = client(http);
  for (let i = 0; i < 4; i += 1) {
    await tracker.poll({
      client: gh,
      repos: [repoA],
      hot: new Set(['acme/widget']),
      waiters: [],
      now: t0 + i * 15_000,
    });
  }
  expect(
    urls(http).filter((u) => u.includes('/jobs')).length,
    'only the recent failed run, once; the success and the three hour old failure are never asked about',
  ).toBe(1);
  expect(tracker.runEntries(t0).find((r) => r.id === 2)?.failedJobs).toEqual(['test']);
});

// Swift: RunTrackerTests.testWaiterLaneAsksOnlyForTheTarget
test('testWaiterLaneAsksOnlyForTheTarget', async () => {
  const sha = 'a'.repeat(40);
  const http = FakeHttp.routed();
  http.json(
    `head_sha=${sha}`,
    `{"workflow_runs":[${runJSON(5, { sha, status: 'completed', conclusion: 'failure' })}]}`,
  );
  http.json('runs/5/jobs', '{"jobs":[{"name":"build","conclusion":"failure"}]}');
  const series = new FakeSeries();
  const gh = client(http, new UsageMeter(series));
  const tracker = new RunTracker();
  const w = waitReq('sha', { sha });
  await tracker.poll({
    client: gh,
    repos: [repoA],
    hot: new Set(),
    waiters: [w],
    now: t0,
    scope: 'waitersOnly',
  });
  expect(http.requests.length, `the commit's runs, then the failed job names: ${urls(http).join()}`).toBe(2);
  expect(urls(http)[0]).toContain('head_sha=');
  expect(tracker.runEntries(t0)[0]?.failedJobs).toEqual(['build']);
  const rows = await series.query('usage', { from: 0 });
  expect(new Set(rows.map((r) => r.key))).toEqual(new Set(['wait-target']));
});

// Swift: RunTrackerTests.testWaiterLaneKeepsAnOldFinishedRunSomebodyAsksFor
test('testWaiterLaneKeepsAnOldFinishedRunSomebodyAsksFor', async () => {
  const http = FakeHttp.routed();
  http.json(
    'actions/runs/77',
    runJSON(77, { status: 'completed', conclusion: 'success', updated: t0 - 5 * 3600_000 }),
  );
  const tracker = new RunTracker();
  const w = waitReq('run', { run: 77 });
  await tracker.poll({
    client: client(http),
    repos: [],
    hot: new Set(),
    waiters: [w],
    now: t0,
    scope: 'waitersOnly',
  });
  expect(tracker.satisfied(w, t0)).toBe(true);
});

// Swift: RunTrackerTests.testTrackerPRSummary
test('testTrackerPRSummary', async () => {
  const http = FakeHttp.routed();
  http.json('actions/runs?per_page=30', '{"workflow_runs":[]}');
  http.route(
    { url: 'graphql' },
    reply(
      200,
      `{"data":{"t0":{"pullRequest":{"title":"x","url":"https://github.com/Acme/Widget/pull/7","state":"OPEN","isDraft":false,"headRefName":"feat",
      "commits":{"nodes":[{"commit":{"oid":"abc1234def","messageHeadline":"m","committedDate":"2026-01-01T00:00:00Z","statusCheckRollup":{"state":"PENDING","contexts":{"nodes":[
      {"__typename":"CheckRun","name":"build","status":"COMPLETED","conclusion":"SUCCESS"},
      {"__typename":"CheckRun","name":"test","status":"COMPLETED","conclusion":"FAILURE"},
      {"__typename":"CheckRun","name":"e2e","status":"IN_PROGRESS","conclusion":null}]}}}}]}}}}}`,
    ),
  );
  const tracker = new RunTracker();
  const w = waitReq('pr', { pr: 7 });
  await tracker.poll({ client: client(http), repos: [], hot: new Set(), waiters: [w], now: t0 });
  const p = tracker.prEntries()[0];
  expect(p?.checks).toEqual({ pass: 1, fail: 1, run: 1, queue: 0, cancelled: 0 });
  expect(p?.failedChecks).toEqual(['test']);
  expect(p?.headSha).toBe('abc1234def');
  expect(tracker.satisfied(w, t0), 'one check is still running').toBe(false);
});
