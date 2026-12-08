import { describe, expect, it } from 'vitest';
import {
  backfillBudget,
  backfillListPath,
  backfillOverlaps,
  backfillTake,
  BACKFILL_HOURLY_CEILING,
} from '../src/backfill';
import {
  assignLanes,
  buildGantt,
  CapacitySeries,
  chartEstimated,
  estimateNow,
  estimateWindowCapacity,
  findGaps,
  ganttTipData,
  maxCapacity,
  minCapacity,
  PALETTE_SIZE,
  shouldRecord,
  STEP,
  utilization,
} from '../src/gantt';
import { makeRunnerHistory } from '../src/history';
import type { GanttJob, RunnerCountSample, RunnerHistory } from '../src/history';

const T0 = 1_800_000_000_000;
const at = (minutes: number): number => T0 + minutes * 60_000;

function gjob(
  id: number,
  o: {
    repo?: string;
    start: number;
    end?: number | null;
    queued?: number;
    arch?: string;
    conclusion?: string;
    runner?: string;
  },
): GanttJob {
  const end = o.end === undefined ? undefined : o.end;
  return {
    id,
    repo: o.repo ?? 'Acme/web',
    labels: ['self-hosted', 'Linux', o.arch ?? 'X64'],
    workflow: 'CI',
    jobName: 'test',
    branch: 'main',
    runner: o.runner ?? 'r1',
    ...(end === undefined || end === null
      ? {}
      : { conclusion: o.conclusion ?? 'success', completedAt: at(end) }),
    queuedAt: at(o.queued ?? o.start),
    startedAt: at(o.start),
  };
}
const sample = (m: number, arch: string, online: number, busy = 0): RunnerCountSample => ({
  ts: at(m),
  arch,
  online,
  busy,
});
const range = (from: number, to: number, by: number): readonly number[] => {
  const out: number[] = [];
  for (let x = from; x <= to; x += by) out.push(x);
  return out;
};
const spans = (xs: readonly (readonly [number, number])[]): readonly { start: number; end: number }[] =>
  xs.map(([a, b]) => ({ start: at(a), end: at(b) }));

describe('GanttLaneTests', () => {
  it('testLanesEqualConcurrentJobs', () => {
    // Swift: GanttLaneTests.testLanesEqualConcurrentJobs
    expect(
      assignLanes(
        spans([
          [0, 10],
          [5, 15],
          [10, 20],
          [16, 18],
        ]),
      ),
    ).toEqual([0, 1, 0, 1]);
  });
  it('testInputOrderDoesNotMatter', () => {
    // Swift: GanttLaneTests.testInputOrderDoesNotMatter
    expect(
      assignLanes(
        spans([
          [10, 20],
          [0, 10],
          [5, 15],
        ]),
      ),
    ).toEqual([0, 0, 1]);
  });
  it('testBackToBackJobsShareALane', () => {
    // Swift: GanttLaneTests.testBackToBackJobsShareALane
    expect(
      assignLanes(
        spans([
          [0, 5],
          [5, 9],
        ]),
      ),
    ).toEqual([0, 0]);
  });
  it('testNoJobsNoLanes', () => {
    // Swift: GanttLaneTests.testNoJobsNoLanes
    expect(assignLanes([])).toEqual([]);
  });
});

describe('GanttCapacityTests', () => {
  const samples = [
    sample(0, 'x64', 2),
    sample(5, 'x64', 2, 1),
    sample(10, 'x64', 4, 3),
    sample(15, 'ARM64', 1),
  ];
  it('testStepsHoldUntilTheNextReading', () => {
    // Swift: GanttCapacityTests.testStepsHoldUntilTheNextReading
    const s = new CapacitySeries('x64', samples);
    expect(s.valueAt(at(-1))).toBeUndefined();
    expect(s.valueAt(at(0))).toBe(2);
    expect(s.valueAt(at(9.9))).toBe(2);
    expect(s.valueAt(at(10))).toBe(4);
    expect(s.valueAt(at(12))).toBe(4);
  });
  it('testNoValueWhenReadingsStopped', () => {
    // Swift: GanttCapacityTests.testNoValueWhenReadingsStopped
    const s = new CapacitySeries('x64', samples);
    expect(s.valueAt(at(20))).toBe(4);
    expect(s.valueAt(at(20.1))).toBeUndefined();
  });
  it('testGapsAreSpansWithoutReadings', () => {
    // Swift: GanttCapacityTests.testGapsAreSpansWithoutReadings
    expect(findGaps([at(0), at(2), at(4), at(60), at(62)], at(0), at(62))).toEqual([
      { start: at(4), end: at(60) },
    ]);
  });
  it('testGapsAtTheEdgesOfTheWindow', () => {
    // Swift: GanttCapacityTests.testGapsAtTheEdgesOfTheWindow
    expect(findGaps([at(30), at(32), at(34)], at(0), at(60))).toEqual([
      { start: at(0), end: at(30) },
      { start: at(34), end: at(60) },
    ]);
  });
  it('testReadingBeforeTheWindowCoversItsStart', () => {
    // Swift: GanttCapacityTests.testReadingBeforeTheWindowCoversItsStart
    expect(findGaps([at(-5), at(3), at(6)], at(0), at(8))).toEqual([]);
  });
  it('testNoReadingsAtAllIsOneGap', () => {
    // Swift: GanttCapacityTests.testNoReadingsAtAllIsOneGap
    expect(findGaps([], at(0), at(60))).toEqual([{ start: at(0), end: at(60) }]);
  });
  it('testShortPausesAreNotGaps', () => {
    // Swift: GanttCapacityTests.testShortPausesAreNotGaps
    expect(findGaps([at(0), at(9), at(18)], at(0), at(18))).toEqual([]);
  });
  it('testRecordingOnlyWhenSomethingChanged', () => {
    // Swift: GanttCapacityTests.testRecordingOnlyWhenSomethingChanged
    const previous = { at: at(0), online: 2, busy: 1 };
    expect(shouldRecord({ previous, online: 2, busy: 1, now: at(1) })).toBe(false);
    expect(shouldRecord({ previous, online: 3, busy: 1, now: at(1) })).toBe(true);
    expect(shouldRecord({ previous, online: 2, busy: 0, now: at(1) })).toBe(true);
    expect(shouldRecord({ previous, online: 2, busy: 1, now: at(2) })).toBe(true);
    expect(shouldRecord({ online: 0, busy: 0, now: at(0) })).toBe(true);
  });
});

describe('GanttBuildTests', () => {
  const now = at(600);
  const history = (
    jobs: readonly GanttJob[],
    counts?: readonly RunnerCountSample[],
    hidden: readonly string[] = [],
  ): RunnerHistory =>
    makeRunnerHistory({
      org: 'Acme',
      jobs,
      hiddenArchs: hidden,
      now,
      counts: counts ?? range(-130, 600, 5).map((m) => sample(m, 'x64', m < 300 ? 2 : 3, 1)),
    });

  it('testGroupsByArchitectureWithLanesAndCapacity', () => {
    // Swift: GanttBuildTests.testGroupsByArchitectureWithLanesAndCapacity
    const jobs = [
      gjob(1, { start: 400, end: 420 }),
      gjob(2, { start: 410, end: 430 }),
      gjob(3, { start: 500, end: 510, arch: 'ARM64' }),
    ];
    const counts = [
      sample(595, 'x64', 3),
      sample(595, 'ARM64', 1),
      ...range(-130, 590, 5).flatMap((m) => [sample(m, 'x64', 3), sample(m, 'ARM64', 1)]),
    ];
    const chart = buildGantt(history(jobs, counts), 12);
    expect(chart.groups.map((g) => g.arch)).toEqual(['x64', 'ARM64']);
    expect(chart.groups[0]?.segs.map((s) => s.lane)).toEqual([0, 1]);
    expect(chart.groups[0]?.lanes).toBe(3);
    expect(chart.groups[1]?.lanes).toBe(1);
    expect(minCapacity(chart.groups[0] as never)).toBe(3);
    // rangeLine text is the host's: here the numbers behind it
    expect(chart.groups.map((g) => [minCapacity(g), maxCapacity(g)])).toEqual([
      [3, 3],
      [1, 1],
    ]);
  });
  it('testWindowClipsJobsAndRunningJobsReachNow', () => {
    // Swift: GanttBuildTests.testWindowClipsJobsAndRunningJobsReachNow
    const jobs = [
      gjob(1, { start: -300, end: 5 }),
      gjob(2, { start: 590, end: null }),
      gjob(3, { start: 700, end: 710 }),
    ];
    const chart = buildGantt(history(jobs), 12);
    const segs = chart.groups[0]?.segs ?? [];
    expect(segs.length).toBe(2);
    expect(segs[0]?.start).toBe(chart.from);
    expect(segs[1]?.end).toBe(now);
  });
  it('testRepoColoursFollowOccupiedTimeAndTheRestIsOther', () => {
    // Swift: GanttBuildTests.testRepoColoursFollowOccupiedTimeAndTheRestIsOther
    const jobs = range(0, 7, 1).map((i) =>
      gjob(100 + i, { repo: `Acme/repo${i}`, start: i * 30, end: i * 30 + (60 - i * 5) }),
    );
    const chart = buildGantt(history(jobs), 12);
    expect(chart.legend.map((l) => (l.other ? 'Other' : l.name))).toEqual([
      'repo0',
      'repo1',
      'repo2',
      'repo3',
      'repo4',
      'repo5',
      'Other',
    ]);
    expect(chart.legend.map((l) => l.slot)).toEqual([0, 1, 2, 3, 4, 5, 6]);
    expect(chart.legend[chart.legend.length - 1]?.seconds).toBe((60 - 30 + 60 - 35) * 60);
    expect(new Set(chart.groups[0]?.segs.map((s) => s.slot))).toEqual(new Set(range(0, 6, 1)));
  });
  it('testNoOtherEntryWithSixRepos', () => {
    // Swift: GanttBuildTests.testNoOtherEntryWithSixRepos
    const jobs = range(0, 5, 1).map((i) => gjob(i, { repo: `Acme/r${i}`, start: i * 10, end: i * 10 + 5 }));
    expect(buildGantt(history(jobs), 12).legend.some((l) => l.slot === PALETTE_SIZE)).toBe(false);
  });
  it('testQueueCountsJobsWaitingForARunner', () => {
    // Swift: GanttBuildTests.testQueueCountsJobsWaitingForARunner
    const jobs = [
      gjob(1, { start: 330, end: 340, queued: 300 }),
      gjob(2, { start: 300.1, end: 301, queued: 300 }),
    ];
    const g = buildGantt(history(jobs), 12).groups[0];
    const from = now - 12 * 3600_000;
    const step = (m: number): number => Math.trunc((at(m) - from) / (STEP * 1000));
    const q = g?.queue ?? [];
    expect(q[step(315)]).toBe(1);
    expect(q[step(345)]).toBe(0);
    expect(q.reduce((a, b) => a + b, 0)).toBe(q.slice(step(300), step(329) + 1).reduce((a, b) => a + b, 0));
  });
  it('testQueuedJobsStillWaitingCountUntilNow', () => {
    // Swift: GanttBuildTests.testQueuedJobsStillWaitingCountUntilNow
    const waiting: GanttJob = {
      id: 9,
      repo: 'Acme/web',
      labels: ['self-hosted', 'X64'],
      workflow: 'CI',
      jobName: 'e2e',
      branch: 'main',
      runner: '',
      queuedAt: at(570),
    };
    const g = buildGantt(history([waiting]), 12).groups[0];
    expect(g?.queue[g.queue.length - 1]).toBe(1);
    expect(g?.segs).toEqual([]);
  });
  it('testHiddenArchitecturesAreLeftOut', () => {
    // Swift: GanttBuildTests.testHiddenArchitecturesAreLeftOut
    const jobs = [gjob(1, { start: 400, end: 420 }), gjob(2, { start: 400, end: 420, arch: 'ARM64' })];
    const counts = [sample(595, 'x64', 2), sample(595, 'ARM64', 2)];
    expect(buildGantt(history(jobs, counts, ['ARM64']), 12).groups.map((g) => g.arch)).toEqual(['x64']);
  });
  it('testGapsAreReportedForTheWindow', () => {
    // Swift: GanttBuildTests.testGapsAreReportedForTheWindow
    const counts = [...range(-130, 200, 5).map((m) => sample(m, 'x64', 2)), sample(600, 'x64', 2)];
    expect(buildGantt(history([], counts), 12).gaps).toEqual([{ start: at(200), end: at(600) }]);
  });
  it('testTooltipWords', () => {
    // Swift: GanttBuildTests.testTooltipWords
    const j = gjob(1, { start: 100, end: 112, queued: 97, conclusion: 'failure', runner: 'acme-x64-1' });
    const chart = buildGantt(history([j]), 12);
    const g = chart.groups[0] as NonNullable<(typeof chart.groups)[number]>;
    const tip = ganttTipData(g.segs[0] as never, g, now);
    expect(tip.repo).toBe('web');
    expect(tip.kind).toBe('failed');
    expect(tip.workflow).toBe('CI / test');
    expect(tip.branch).toBe('main');
    expect(tip.clockAt).toBe(at(100));
    expect(tip.tookSeconds).toBe(12 * 60);
    expect(tip.running).toBe(false);
    expect(tip.waitSeconds).toBe(3 * 60);
    expect(tip.runner).toBe('acme-x64-1');
    expect(tip.runnersOnline).toBe(2);
  });
  it('testUtilizationIsBusyOverAvailableAndNilWithoutData', () => {
    // Swift: GanttBuildTests.testUtilizationIsBusyOverAvailableAndNilWithoutData
    const counts = range(0, 1440, 2)
      .filter((m) => m < 600 || m > 900)
      .map((m) => sample(m - 840, 'x64', 2));
    const jobs = [gjob(1, { start: -300, end: -285 }), gjob(2, { start: -300, end: -285, runner: 'r2' })];
    const util = utilization({ jobs, counts, now, hours: 24 });
    expect(util.length).toBe(96);
    const from = now - 24 * 3600_000;
    const busyStep = Math.trunc((at(-300) - from) / (STEP * 1000));
    expect(util[busyStep]).toBeCloseTo(1, 3);
    expect(util[busyStep - 3]).toBeCloseTo(0, 3);
    expect(util[Math.trunc((at(-170) - from) / (STEP * 1000))]).toBeNull();
  });
  it('testUtilizationNeverExceedsOne', () => {
    // Swift: GanttBuildTests.testUtilizationNeverExceedsOne
    const counts = [sample(0, 'x64', 1, 1), sample(590, 'x64', 1, 1)];
    const jobs = range(0, 2, 1).map((i) => gjob(i, { start: 100, end: 200, runner: `r${i}` }));
    const util = utilization({ jobs, counts, now: at(595), hours: 12 });
    expect(util.every((u) => u === null || u <= 1)).toBe(true);
  });
});

describe('BackfillBudgetTests', () => {
  it('testAtMostTwentyRequestsAPoll', () => {
    // Swift: BackfillBudgetTests.testAtMostTwentyRequestsAPoll
    expect(backfillBudget(0)).toBe(20);
    expect(backfillBudget(100)).toBe(20);
  });
  it('testShrinksAsTheHourFillsAndStopsAtTheCeiling', () => {
    // Swift: BackfillBudgetTests.testShrinksAsTheHourFillsAndStopsAtTheCeiling
    expect(BACKFILL_HOURLY_CEILING).toBe(400);
    expect(backfillBudget(300)).toBe(20);
    expect(backfillBudget(360)).toBe(10);
    expect(backfillBudget(396)).toBe(1);
    expect(backfillBudget(399)).toBe(0);
    expect(backfillBudget(400)).toBe(0);
    expect(backfillBudget(900)).toBe(0);
    expect(BACKFILL_HOURLY_CEILING).toBeLessThan(650);
  });
  it('testTakeSplitsPendingWork', () => {
    // Swift: BackfillBudgetTests.testTakeSplitsPendingWork
    const r = backfillTake(range(1, 50, 1), 20);
    expect(r.now.length).toBe(20);
    expect(r.later.length).toBe(30);
    expect(backfillTake([1, 2], 0).now).toEqual([]);
    expect(backfillTake([1, 2], 9).later).toEqual([]);
  });
  it('testOnlyRunsOverlappingAnUnwatchedSpanAreFetched', () => {
    // Swift: BackfillBudgetTests.testOnlyRunsOverlappingAnUnwatchedSpanAreFetched
    const w = [{ start: at(100), end: at(200) }];
    expect(backfillOverlaps(at(150), at(160), w)).toBe(true);
    expect(backfillOverlaps(at(50), at(110), w)).toBe(true);
    expect(backfillOverlaps(at(10), at(90), w)).toBe(false);
    expect(backfillOverlaps(at(210), at(220), w)).toBe(false);
  });
  it('testListPathEncodesTheFilter', () => {
    // Swift: BackfillBudgetTests.testListPathEncodesTheFilter
    expect(backfillListPath('Acme/web', 0)).toBe(
      'repos/Acme/web/actions/runs?status=completed&per_page=100&created=%3E%3D1970-01-01T00:00:00Z',
    );
  });
});

describe('GanttEstimatedCapacityTests', () => {
  const hist = (
    jobs: readonly GanttJob[],
    estimated: boolean,
    counts: readonly RunnerCountSample[] = [],
    now = at(120),
  ): RunnerHistory => makeRunnerHistory({ org: 'Acme', jobs, counts, now, capacityEstimated: estimated });

  it('testDistinctRunnerNamesWinWhenJobsRunOneAfterAnother', () => {
    // Swift: GanttEstimatedCapacityTests.testDistinctRunnerNamesWinWhenJobsRunOneAfterAnother
    const jobs = [
      gjob(1, { start: 0, end: 10, runner: 'a' }),
      gjob(2, { start: 10, end: 20, runner: 'b' }),
      gjob(3, { start: 20, end: 30, runner: 'c' }),
    ];
    expect(estimateWindowCapacity(jobs, at(0), at(60), at(60))).toBe(3);
  });
  it('testPeakConcurrencyWinsWhenNamesAreFewer', () => {
    // Swift: GanttEstimatedCapacityTests.testPeakConcurrencyWinsWhenNamesAreFewer
    const jobs = [
      gjob(1, { start: 0, end: 30, runner: 'a' }),
      gjob(2, { start: 5, end: 30, runner: 'a' }),
      gjob(3, { start: 10, end: 30, runner: 'b' }),
    ];
    expect(estimateWindowCapacity(jobs, at(0), at(60), at(60))).toBe(3);
  });
  it('testBackToBackJobsAreNotConcurrent', () => {
    // Swift: GanttEstimatedCapacityTests.testBackToBackJobsAreNotConcurrent
    const jobs = [gjob(1, { start: 0, end: 10, runner: 'a' }), gjob(2, { start: 10, end: 20, runner: 'a' })];
    expect(estimateWindowCapacity(jobs, at(0), at(60), at(60))).toBe(1);
  });
  it('testHostedRunnersAndWaitingJobsAreNotCounted', () => {
    // Swift: GanttEstimatedCapacityTests.testHostedRunnersAndWaitingJobsAreNotCounted
    const hosted = gjob(1, { start: 0, end: 10, runner: 'GitHub Actions 7' });
    const waiting: GanttJob = {
      id: 2,
      repo: 'Acme/web',
      labels: ['self-hosted', 'X64'],
      workflow: 'CI',
      jobName: 't',
      branch: 'main',
      runner: '',
      queuedAt: at(0),
    };
    const github: GanttJob = {
      id: 3,
      repo: 'Acme/web',
      labels: ['ubuntu-latest'],
      workflow: 'CI',
      jobName: 't',
      branch: 'main',
      runner: 'x',
      conclusion: 'success',
      queuedAt: at(0),
      startedAt: at(0),
      completedAt: at(5),
    };
    expect(estimateWindowCapacity([hosted, waiting, github], at(0), at(60), at(60))).toBeUndefined();
    expect(
      estimateWindowCapacity([hosted, gjob(4, { start: 0, end: 10, runner: 'mine' })], at(0), at(60), at(60)),
    ).toBe(1);
  });
  it('testJobsOutsideTheWindowDoNotCount', () => {
    // Swift: GanttEstimatedCapacityTests.testJobsOutsideTheWindowDoNotCount
    expect(estimateWindowCapacity([gjob(1, { start: 0, end: 10 })], at(20), at(80), at(80))).toBeUndefined();
  });
  it('testNoJobsMeansNoCapacityAtAll', () => {
    // Swift: GanttEstimatedCapacityTests.testNoJobsMeansNoCapacityAtAll
    expect(buildGantt(hist([], true), 12).groups).toEqual([]);
    expect(estimateNow([], [], at(120))).toEqual([]);
    expect(hist([], true).util.every((u) => u === null)).toBe(true);
  });
  it('testEstimatedChartMarksItselfAndSaysSo', () => {
    // Swift: GanttEstimatedCapacityTests.testEstimatedChartMarksItselfAndSaysSo
    const jobs = [
      gjob(1, { start: 70, end: 100, runner: 'a' }),
      gjob(2, { start: 75, end: 100, runner: 'b' }),
    ];
    const chart = buildGantt(hist(jobs, true), 12);
    expect(chart.groups.length).toBe(1);
    expect(chart.groups[0]?.estimated).toBe(true);
    expect(maxCapacity(chart.groups[0] as never)).toBe(2);
    expect(chartEstimated(chart)).toBe(true);
    expect(chart.groups[0]?.capacity[0]).toBeUndefined();
  });
  it('testRunnerListWinsOverTheEstimate', () => {
    // Swift: GanttEstimatedCapacityTests.testRunnerListWinsOverTheEstimate
    const jobs = [
      gjob(1, { start: 70, end: 100, runner: 'a' }),
      gjob(2, { start: 75, end: 100, runner: 'b' }),
    ];
    const counts = [sample(60, 'X64', 4), sample(115, 'X64', 4)];
    const h = hist(jobs, false, counts);
    const chart = buildGantt(h, 12);
    expect(chart.groups[0]?.estimated).toBe(false);
    expect(maxCapacity(chart.groups[0] as never)).toBe(4);
    expect(chartEstimated(chart)).toBe(false);
    expect(h.estimatedNow).toEqual([]);
  });
  it('testEstimatedNowCountsRunningJobsAsBusy', () => {
    // Swift: GanttEstimatedCapacityTests.testEstimatedNowCountsRunningJobsAsBusy
    const jobs = [
      gjob(1, { start: 70, end: 100, runner: 'a' }),
      gjob(2, { start: 90, end: null, runner: 'b' }),
      gjob(3, { start: 95, end: null, runner: 'c' }),
    ];
    expect(estimateNow(jobs, [], at(120))).toEqual([{ arch: 'x64', total: 3, busy: 2 }]);
  });
  it('testUtilizationUsesTheEstimatedCapacity', () => {
    // Swift: GanttEstimatedCapacityTests.testUtilizationUsesTheEstimatedCapacity
    const jobs = [
      gjob(1, { start: 60, end: 100, runner: 'a' }),
      gjob(2, { start: 60, end: 70, runner: 'b' }),
      gjob(3, { start: 100, end: null, runner: 'b' }),
    ];
    const util = hist(jobs, true).util;
    expect(util[util.length - 1]).toBeCloseTo(0.5, 3);
  });
});
