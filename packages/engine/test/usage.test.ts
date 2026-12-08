import { expect, test } from 'vitest';
import { GitHubClient, UsageMeter } from '../src/github';
import { FakeClock, FakeHttp, FakeSeries, FakeTokens, reply, t0 } from './support/fakes';

const minutes = (n: number): number => n * 60_000;
const seconds = (n: number): number => n * 1000;

// Swift: UsageTests.testMeterSurvivesARestart
test('testMeterSurvivesARestart', async () => {
  const series = new FakeSeries();
  const m = await UsageMeter.create(series, t0);
  await m.recordREST('other', t0 - minutes(10));
  await m.recordREST('other', t0 - minutes(5));
  await m.recordGraphQL(7, 'other', t0 - seconds(100));
  expect(m.hourly(t0).restCalls).toBe(2);
  const again = await UsageMeter.create(series, t0 + minutes(1));
  const u = again.hourly(t0 + minutes(1));
  expect(u.restCalls, 'a restart does not hand out a fresh hour').toBe(2);
  expect(u.graphqlPoints).toBe(7);
});

// Swift: UsageTests.testOnlyTheLastHourCountsButTwoHoursAreKept
test('testOnlyTheLastHourCountsButTwoHoursAreKept', async () => {
  const series = new FakeSeries();
  const writer = await UsageMeter.create(series, t0);
  await writer.recordREST('other', t0 - seconds(5400)); // 90 min ago
  await writer.recordREST('other', t0 - seconds(1800));
  await writer.recordREST('other', t0 - seconds(8000)); // beyond two hours
  const m = await UsageMeter.create(series, t0);
  expect(m.hourly(t0).restCalls).toBe(1);
  expect(await series.query('usage', { from: t0 - UsageMeter.retention * 1000 })).toHaveLength(2);
  await m.purge(t0);
  expect(await series.query('usage', { from: 0 }), 'the two hour old row is purged').toHaveLength(2);
});

// Swift: UsageTests.testClientRecordsIntoTheStore
test('testClientRecordsIntoTheStore', async () => {
  const series = new FakeSeries();
  const http = new FakeHttp().queue(reply(200, '{"a":1}'));
  const gh = new GitHubClient({
    http,
    tokens: new FakeTokens(),
    clock: new FakeClock(),
    usage: new UsageMeter(series),
  });
  await gh.rest('repos/a/b');
  expect(series.rows('usage').map((r) => (JSON.parse(r.data) as { kind: string }).kind)).toEqual(['rest']);
});

// Swift: UsageTests.testSpendIsSplitByCategoryAndA304IsNotCharged
test('testSpendIsSplitByCategoryAndA304IsNotCharged', async () => {
  const json = '{"a":1}';
  const http = new FakeHttp().queue(reply(200, json, { etag: '"x"' }), reply(304, ''), reply(200, json));
  const clock = new FakeClock();
  const meter = new UsageMeter(new FakeSeries());
  const gh = new GitHubClient({ http, tokens: new FakeTokens(), clock, usage: meter });
  await gh.rest('repos/a/b/actions/runs', 'runs-list');
  const again = await gh.rest('repos/a/b/actions/runs', 'runs-list');
  await gh.rest('repos/a/b/actions/runs/1/jobs', 'jobs');
  expect(again.notModified).toBe(true);
  expect(meter.hourly(clock.now()).restCalls, 'the 304 does not count toward the 650 limit').toBe(2);
  const rows = meter.byCategory(0, clock.now() + 1000);
  const pair = (category: string): readonly number[] | undefined => {
    const row = rows.find((r) => r.category === category);
    return row === undefined ? undefined : [row.rest, row.cached];
  };
  expect(pair('runs-list')).toEqual([1, 1]);
  expect(pair('jobs')).toEqual([1, 0]);
});

// Swift: UsageTests.testCachedRowsDoNotComeBackAsSpendAfterARestart
test('testCachedRowsDoNotComeBackAsSpendAfterARestart', async () => {
  const series = new FakeSeries();
  const writer = await UsageMeter.create(series, t0);
  await writer.recordCached('runs-list', t0);
  await writer.recordREST('runs-list', t0);
  const later = t0 + seconds(10);
  expect((await UsageMeter.create(series, later)).hourly(later).restCalls).toBe(1);
});

// Not ported here:
// - testClearingHistoryKeepsUsage: History.clearAll (history/series owner)
// - testTheTransportKeepsNoUrlCacheSoA304ReachesTheClient: URLSessionTransport, stays in the Swift host tests
// - testOldRowsWithoutACategoryReadAsOther: SQLite schema migration, host
// - testReportShowsPerHourScaling: UsageReport lives in WaitBoardHost (renderer test)
// - testHourlyLogLineListsCategories: UsageLog.line -> usageLog.test.ts (needs src/usageLog.ts, not part of this batch)
