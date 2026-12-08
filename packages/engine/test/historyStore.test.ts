import { describe, expect, it } from 'vitest';
import { UsageMeter } from '../src/github';
import { HistoryStore } from '../src/historyStore';
import { HourlyUsageLogger, usageLogLine } from '../src/usageLog';
import { FakeSeries, t0 } from './support/fakes';

const at = (minutes: number): number => t0 + minutes * 60_000;
const open = (series = new FakeSeries(), now = () => t0): Promise<HistoryStore> =>
  HistoryStore.open(series, now, 0);
const job = (
  h: HistoryStore,
  id: number,
  o: {
    repo?: string;
    labels?: readonly string[];
    start?: number;
    end?: number;
    runner?: string;
    branch?: string;
    conclusion?: string;
  },
): Promise<void> =>
  h.recordJob({
    id,
    repo: o.repo ?? 'a/b',
    labels: o.labels ?? ['self-hosted', 'X64'],
    workflow: 'w',
    queuedAt: at(o.start ?? 0),
    startedAt: at(o.start ?? 0),
    completedAt: at(o.end ?? 1),
    ...(o.runner === undefined ? {} : { runnerName: o.runner }),
    ...(o.branch === undefined ? {} : { headBranch: o.branch }),
    ...(o.conclusion === undefined ? {} : { conclusion: o.conclusion }),
  });

describe('HistoryTests', () => {
  it('testHistoryMediansAndDedupe', async () => {
    // Swift: QueueTests.testHistoryMediansAndDedupe
    const h = await open();
    for (const [i, d] of [300, 600, 540, 480, 900, 60].entries()) {
      await h.recordJob({
        id: i,
        repo: 'a/b',
        labels: ['self-hosted', 'X64'],
        workflow: 'w',
        queuedAt: t0,
        startedAt: t0,
        completedAt: t0 + d * 1000,
      });
    }
    const m = h.medianJob(['X64', 'self-hosted'], t0 + 1000);
    expect(m.samples).toBe(6);
    expect(m.median, 'label order does not matter; median of 60,300,480,540,600,900').toBe(510);
    expect(h.medianJob(['macOS'], t0).samples).toBe(0);
    for (let i = 0; i < 3; i += 1)
      await h.recordRun({ id: i, repo: 'a/b', workflow: 'w', duration: 600 + i * 60, success: true });
    await h.recordRun({ id: 9, repo: 'a/b', workflow: 'w', duration: 9999, success: false });
    expect(h.medianRun('a/b', 'w').median, 'failed runs are ignored').toBe(660);
    expect(h.wasNotified('k')).toBe(false);
    h.markNotified('k', t0);
    expect(h.wasNotified('k')).toBe(true);
    await h.purge(0, t0 + 10_000);
    expect(h.wasNotified('k')).toBe(false);
  });

  it('testClearAllDropsDurationsButKeepsDedupeKeys', async () => {
    // Swift: QueueTests.testClearAllDropsDurationsButKeepsDedupeKeys
    const h = await open();
    await h.recordJob({
      id: 1,
      repo: 'a/b',
      labels: ['X64'],
      workflow: 'w',
      queuedAt: t0,
      startedAt: t0,
      completedAt: t0 + 60_000,
    });
    await h.recordRun({ id: 1, repo: 'a/b', workflow: 'w', duration: 100, success: true });
    h.markNotified('k', t0);
    await h.clearAll();
    expect(h.medianJob(['X64'], t0 + 100_000).samples).toBe(0);
    expect(h.medianRun('a/b', 'w').samples).toBe(0);
    expect(h.wasNotified('k'), 'clearing history must not re-announce old CI results').toBe(true);
  });

  it('testJobsAndCountsRoundTrip', async () => {
    // Swift: HistoryMigrationTests.testJobsAndCountsRoundTrip
    const h = await open();
    await h.recordJob({
      id: 1,
      repo: 'Acme/web',
      labels: ['self-hosted', 'Linux', 'X64'],
      workflow: 'CI',
      queuedAt: at(0),
      startedAt: at(2),
      completedAt: at(9),
      runnerName: 'acme-1',
      jobName: 'test',
      runID: 55,
      headBranch: 'main',
      conclusion: 'failure',
    });
    await job(h, 2, { repo: 'Other/web', start: 2, end: 9, runner: 'o-1' });
    await job(h, 3, {
      repo: 'Acme/hosted',
      labels: ['ubuntu-latest'],
      start: 2,
      end: 9,
      runner: 'GitHub Actions 4',
    });
    await job(h, 4, { repo: 'Acme/api', start: 2, end: 9, runner: 'GitHub Actions 5' });
    const jobs = h.ganttJobs('acme', at(-10));
    expect(
      jobs.map((j) => j.id),
      "only this organization's self-hosted runners",
    ).toEqual([1]);
    expect(jobs[0]?.conclusion).toBe('failure');
    expect(jobs[0]?.runner).toBe('acme-1');
    expect(jobs[0]?.branch).toBe('main');
    expect(jobs[0]?.labels).toEqual(['linux', 'self-hosted', 'x64']);
    expect(h.ganttJobs('Acme', at(10))).toEqual([]);
    await h.recordRunnerCount('Acme', 'x64', 3, 1, at(1));
    await h.recordRunnerCount('Other', 'x64', 9, 9, at(1));
    expect(h.runnerCounts('acme', at(0))).toEqual([{ ts: at(1), arch: 'x64', online: 3, busy: 1 }]);
  });

  it('testBackfilledRunsAreRememberedAndPurged', async () => {
    // Swift: HistoryMigrationTests.testBackfilledRunsAreRememberedAndPurged
    const now = t0;
    const h = await open(new FakeSeries(), () => now);
    await h.markBackfilled(5, now);
    await h.markBackfilled(6, now - 40 * 86400_000);
    expect(h.backfilledRuns([5, 6, 7])).toEqual(new Set([5, 6]));
    await h.recordRunnerCount('Acme', 'x64', 1, 0, now - 40 * 86400_000);
    await h.purge(30, now);
    expect(h.backfilledRuns([5, 6, 7])).toEqual(new Set([5]));
    expect(h.runnerCounts('Acme', -Infinity)).toEqual([]);
    await h.recordRunnerCount('Acme', 'x64', 1, 0, now);
    await h.clearAll();
    expect(h.runnerCounts('Acme', -Infinity)).toEqual([]);
    expect(h.backfilledRuns([5])).toEqual(new Set());
  });

  it('reloads what the series holds', async () => {
    // Swift: (no test; the SQLite file is the persistence in Swift)
    const series = new FakeSeries();
    const first = await open(series);
    await job(first, 7, { start: 0, end: 10 });
    first.markNotified('k', t0);
    await first.flush();
    await first.recordRunnerCount('Acme', 'x64', 2, 1, at(1));
    const again = await open(series);
    expect(again.medianJob(['self-hosted', 'X64'], at(20)).samples).toBe(1);
    expect(again.wasNotified('k')).toBe(true);
    expect(again.runnerCounts('Acme', 0).length).toBe(1);
  });
});

describe('UsageTests (history part)', () => {
  it('testClearingHistoryKeepsUsage', async () => {
    // Swift: UsageTests.testClearingHistoryKeepsUsage
    const series = new FakeSeries();
    const meter = await UsageMeter.create(series, t0);
    await meter.recordGraphQL(4, 'other', t0);
    const h = await open(series);
    await h.clearAll();
    expect(series.rows('usage').length).toBe(1);
  });

  it('testOldRowsWithoutACategoryReadAsOther', async () => {
    // Swift: UsageTests.testOldRowsWithoutACategoryReadAsOther
    const series = new FakeSeries();
    await series.append('usage', [{ key: 'other', at: t0, data: '{"kind":"rest","points":1}' }]);
    const meter = await UsageMeter.create(series, t0);
    expect(meter.byCategory(-Infinity, Infinity).map((c) => c.category)).toEqual(['other']);
  });
});

describe('UsageLogTests', () => {
  it('testLineFormat', () => {
    // Swift: UsageLogTests.testLineFormat
    const line = usageLogLine({
      hourStart: t0,
      rest: 123,
      graphql: 45,
      restRate: { limit: 5000, remaining: 4210 },
      graphqlRate: null,
    });
    expect(line.endsWith(' rest=123 graphql=45 account_rest=4210/5000 account_graphql=n/a')).toBe(true);
    expect(line.startsWith('2027-01-15T08:00:00Z')).toBe(true);
    expect(
      usageLogLine({
        hourStart: t0,
        rest: 0,
        graphql: 0,
        restRate: null,
        graphqlRate: null,
        offsetMinutes: 480,
      }).startsWith('2027-01-15T16:00:00+08:00'),
    ).toBe(true);
  });

  it('testLoggerWritesOncePerHourForTheHourThatEnded', async () => {
    // Swift: UsageLogTests.testLoggerWritesOncePerHourForTheHourThatEnded
    const hourStart = 1_800_003_600_000;
    const meter = await UsageMeter.create(null, hourStart);
    await meter.recordREST('other', hourStart + 60_000);
    await meter.recordREST('other', hourStart + 120_000);
    await meter.recordGraphQL(9, 'other', hourStart + 500_000);
    await meter.recordREST('other', hourStart + 3_700_000);
    const logger = new HourlyUsageLogger(meter, hourStart + 30_000, () => ({
      rest: { limit: 5000, remaining: 3000 },
      graphql: { limit: 5000, remaining: 4000 },
    }));
    expect(logger.tick(hourStart + 1_800_000), 'mid hour: nothing').toBeUndefined();
    const line = logger.tick(hourStart + 3_601_000);
    expect(line).toBeDefined();
    expect(logger.tick(hourStart + 3_660_000), 'once per hour').toBeUndefined();
    expect(line).toContain(' rest=2 graphql=9 account_rest=3000/5000 account_graphql=4000/5000');
  });

  it('testHourlyLogLineListsCategories', () => {
    // Swift: UsageTests.testHourlyLogLineListsCategories
    const rows = [
      { category: 'runs-list', rest: 80, cached: 5, graphqlPoints: 0, graphqlCalls: 0 },
      { category: 'pr-graphql', rest: 0, cached: 0, graphqlPoints: 12, graphqlCalls: 3 },
      { category: 'jobs', rest: 0, cached: 9, graphqlPoints: 0, graphqlCalls: 0 },
    ];
    const line = usageLogLine({
      hourStart: t0,
      rest: 80,
      graphql: 12,
      restRate: null,
      graphqlRate: null,
      categories: rows,
    });
    expect(line.endsWith(' by=runs-list:80,pr-graphql:12')).toBe(true);
  });
});
