import { describe, expect, it } from 'vitest';
import { defaultPrefs } from '../src/prefs';
import { isStalled, lastActivity, newTrainData, RELEASED_WINDOW, trainPhase } from '../src/trainData';
import type { TrainData } from '../src/trainData';
import { trainStatusRows } from '../src/trainStatus';
import type { TrainStatusRow } from '../src/trainStatus';
import { demoTrainData } from './support/demo';
import { trainData as data } from './support/builders';
import { t0 } from './support/fakes';
import { render, renderStatus } from './support/render';

const rowsOf = (ds: readonly TrainData[], minutes?: number): readonly TrainStatusRow[] =>
  trainStatusRows(ds, t0, { trainStallMinutes: minutes ?? defaultPrefs().trainStallMinutes });

describe('TrainPhaseTests', () => {
  it('testIdleWithoutPassengersOrTrain', () => {
    // Swift: TrainPhaseTests.testIdleWithoutPassengersOrTrain
    expect(trainPhase(data(), t0)).toEqual({ kind: 'idle' });
    expect(trainPhase(data({ release: 4 * 3600 }), t0)).toEqual({ kind: 'idle' });
  });
  it('testJustReleasedOnlyWhenNobodyWaits', () => {
    // Swift: TrainPhaseTests.testJustReleasedOnlyWhenNobodyWaits
    expect(trainPhase(data({ release: 300 }), t0)).toEqual({ kind: 'released' });
    expect(trainPhase(data({ release: RELEASED_WINDOW + 1 }), t0)).toEqual({ kind: 'idle' });
    expect(trainPhase(data({ passengers: [103], release: 300 }), t0)).toEqual({ kind: 'waiting' });
  });
  it('testWaitingToAssembleHasPassengersButNoTrainPR', () => {
    // Swift: TrainPhaseTests.testWaitingToAssembleHasPassengersButNoTrainPR
    expect(trainPhase(data({ passengers: [101, 102] }), t0)).toEqual({ kind: 'waiting' });
  });
  it('testRunningCIShowsProgress', () => {
    // Swift: TrainPhaseTests.testRunningCIShowsProgress
    expect(
      trainPhase(data({ train: true, passengers: [101, 102], ci: { done: 6, total: 9, failed: 0 } }), t0),
    ).toEqual({ kind: 'ci', done: 6, total: 9 });
    expect(trainPhase(data({ train: true, passengers: [101, 102] }), t0)).toEqual({
      kind: 'ci',
      done: 0,
      total: 0,
    });
  });
  it('testRedCIWinsOverPendingChecks', () => {
    // Swift: TrainPhaseTests.testRedCIWinsOverPendingChecks
    expect(
      trainPhase(data({ train: true, passengers: [101, 102], ci: { done: 5, total: 9, failed: 1 } }), t0),
    ).toEqual({ kind: 'failed' });
  });
  it('testGreenCIMergesMembersOneByOneThenDeploys', () => {
    // Swift: TrainPhaseTests.testGreenCIMergesMembersOneByOneThenDeploys
    const green = { done: 4, total: 4, failed: 0, finishedAt: t0 - 60_000 };
    expect(trainPhase(data({ train: true, passengers: [101, 102], ci: green }), t0)).toEqual({
      kind: 'merging',
      landed: 0,
      total: 2,
    });
    expect(trainPhase(data({ train: true, passengers: [102], ci: green }), t0)).toEqual({
      kind: 'merging',
      landed: 1,
      total: 2,
    });
    expect(trainPhase(data({ train: true, passengers: [], ci: green }), t0)).toEqual({ kind: 'deploying' });
  });
  it('testMemberSentBackIsNotCountedAsMerged', () => {
    // Swift: TrainPhaseTests.testMemberSentBackIsNotCountedAsMerged
    const green = { done: 4, total: 4, failed: 0 };
    expect(trainPhase(data({ train: true, passengers: [102], removed: [101], ci: green }), t0)).toEqual({
      kind: 'merging',
      landed: 0,
      total: 2,
    });
  });
});

describe('TrainRowTests', () => {
  const runningDemo = (): TrainData => ({
    ...data({
      train: true,
      passengers: [102, 125, 126],
      removed: [101],
      ci: { done: 6, total: 9, failed: 0 },
      release: 3 * 3600,
      comment: 120,
    }),
    driver: 'train-bot',
    releaseIsDeploy: true,
    repo: 'acme/widget',
  });

  it('testRunningRowReadsLikeTheSpec', () => {
    // Swift: TrainRowTests.testRunningRowReadsLikeTheSpec
    const row = rowsOf([runningDemo()])[0]!;
    expect(renderStatus(row.status)).toBe(
      'train-bot driving · Train #120 · CI 6/9 · 3 waiting · 1 removed · Last release 05:00',
    );
    expect(row.tone).toBe('run');
    expect(row.stalled).toBe(false);
  });
  it('testStalledRowSaysSoWithAgeAndDriver', () => {
    // Swift: TrainRowTests.testStalledRowSaysSoWithAgeAndDriver
    const d = {
      ...data({ passengers: [101], comment: 32 * 60, passengerAge: 40 * 60 }),
      driver: 'train-bot',
    };
    const row = rowsOf([d])[0]!;
    expect(renderStatus(row.status)).toBe(
      'Integrator may have stopped · Last activity 32 min ago · Driver train-bot',
    );
    expect(row.tone).toBe('warn');
    expect(row.stalled).toBe(true);
    expect(row.stall).toEqual({ activityAgeSec: 32 * 60, driver: 'train-bot' });
    expect(rowsOf([d], 60)[0]!.stalled).toBe(false);
  });
  it('testUnreadableRepoIsAGreyLineNotAnError', () => {
    // Swift: TrainRowTests.testUnreadableRepoIsAGreyLineNotAnError
    const row = rowsOf([{ ...newTrainData('initech/portal', t0), readable: false }])[0]!;
    expect(row.unreadable).toBe(true);
    expect(row.tone).toBe('neutral');
    expect(renderStatus(row.status)).toBe("Can't read this repo's merge train (no access)");
  });
  it('testMembersShowWhichAreMerged', () => {
    // Swift: TrainRowTests.testMembersShowWhichAreMerged
    const row = rowsOf([
      data({ train: true, members: [101, 102], passengers: [102], ci: { done: 3, total: 3, failed: 0 } }),
    ])[0]!;
    expect(row.members.map((m) => m.merged)).toEqual([true, false]);
    expect(row.phase).toEqual({ kind: 'merging', landed: 1, total: 2 });
  });
  it('testLinesCarryTheAuthorAndOlderDataReadsAsNone', () => {
    // Swift: TrainRowTests.testLinesCarryTheAuthorAndOlderDataReadsAsNone
    const d = data({
      train: true,
      members: [101, 102],
      passengers: [102],
      removed: [103],
      ci: { done: 3, total: 3, failed: 0 },
    });
    const withAuthor: TrainData = { ...d, passengers: d.passengers.map((p) => ({ ...p, author: 'alice' })) };
    const row = rowsOf([withAuthor])[0]!;
    expect(row.waiting.map((l) => l.author)).toEqual(['alice']);
    expect(row.members.map((l) => l.author)).toEqual([undefined, 'alice']);
    expect(row.removed.map((l) => l.author)).toEqual([undefined]);
  });
  it('testNoDeployBranchSaysLastMerge', () => {
    // Swift: TrainRowTests.testNoDeployBranchSaysLastMerge
    const d = data({ release: 3600 });
    expect(renderStatus(rowsOf([{ ...d, releaseIsDeploy: false }])[0]!.status)).toContain('Last merge');
    expect(renderStatus(rowsOf([{ ...d, releaseIsDeploy: true }])[0]!.status)).toContain('Last release');
  });
  it('testDemoHasARunningAStalledAndAnUnreadableTrain', () => {
    // Swift: TrainRowTests.testDemoHasARunningAStalledAndAnUnreadableTrain
    const rows = rowsOf(demoTrainData(t0));
    expect(rows.map((r) => r.stalled)).toEqual([true, false, false]);
    expect(rows.map((r) => r.unreadable)).toEqual([false, false, true]);
    expect(rows[1]!.phase).toEqual({ kind: 'ci', done: 6, total: 9 });
  });
});

describe('TrainEnglishTests', () => {
  it('testEnglishLines', () => {
    // Swift: TrainEnglishTests.testEnglishLines
    const rows = rowsOf(demoTrainData(t0));
    expect(
      renderStatus(rows[1]!.status).startsWith(
        'train-bot driving · Train #120 · CI 6/9 · 3 waiting · 1 removed · Last release ',
      ),
    ).toBe(true);
    expect(renderStatus(rows[0]!.status)).toBe(
      'Integrator may have stopped · Last activity 50 min ago · Driver train-bot',
    );
    expect(renderStatus(rows[2]!.status)).toBe("Can't read this repo's merge train (no access)");
    expect(render({ key: 'x' })).toBe('x');
  });
});

describe('TrainStallTests', () => {
  const stalled = (d: TrainData, minutes = 20): boolean => isStalled(d, t0, minutes);

  it('testPassengersWithNoActivityForLongerThanTheThresholdStall', () => {
    // Swift: TrainStallTests.testPassengersWithNoActivityForLongerThanTheThresholdStall
    expect(stalled(data({ passengers: [101], comment: 32 * 60, passengerAge: 40 * 60 }))).toBe(true);
    expect(
      stalled(data({ passengers: [101], comment: 5 * 60, passengerAge: 40 * 60 })),
      'a train comment 5 minutes ago is activity',
    ).toBe(false);
    expect(stalled(data({ passengers: [101], passengerAge: 10 * 60 }))).toBe(false);
  });
  it('testNobodyWaitingNeverStalls', () => {
    // Swift: TrainStallTests.testNobodyWaitingNeverStalls
    expect(stalled(data({ release: 5 * 3600 }))).toBe(false);
    expect(
      stalled(
        data({ train: true, passengers: [], ci: { done: 4, total: 4, failed: 0 }, trainAge: 3 * 3600 }),
      ),
      'deploying: not this alarm',
    ).toBe(false);
  });
  it('testRunningCIIsNotAStallHoweverLongItTakes', () => {
    // Swift: TrainStallTests.testRunningCIIsNotAStallHoweverLongItTakes
    const slow = data({
      train: true,
      passengers: [101, 102],
      ci: { done: 2, total: 9, failed: 0 },
      trainAge: 2 * 3600,
      comment: 2 * 3600,
      passengerAge: 2 * 3600,
    });
    expect(stalled(slow)).toBe(false);
  });
  it('testGreenForLongerThanTheThresholdWithoutMergingStalls', () => {
    // Swift: TrainStallTests.testGreenForLongerThanTheThresholdWithoutMergingStalls
    const d = data({
      train: true,
      passengers: [101, 102],
      ci: { done: 4, total: 4, failed: 0, finishedAt: t0 - 25 * 60_000 },
      trainAge: 40 * 60,
      comment: 40 * 60,
      passengerAge: 40 * 60,
    });
    expect(stalled(d)).toBe(true);
    expect(stalled(d, 30), 'the threshold is the setting').toBe(false);
    expect(
      stalled({ ...d, ci: { done: 4, total: 4, failed: 0, finishedAt: t0 - 5 * 60_000 } }),
      'CI went green 5 minutes ago',
    ).toBe(false);
  });
  it('testRedCINobodyJudgesStalls', () => {
    // Swift: TrainStallTests.testRedCINobodyJudgesStalls
    const d = data({
      train: true,
      passengers: [101, 102],
      ci: { done: 4, total: 4, failed: 1, finishedAt: t0 - 30 * 60_000 },
      trainAge: 30 * 60,
      comment: 40 * 60,
      passengerAge: 40 * 60,
    });
    expect(stalled(d)).toBe(true);
  });
  it('testUnreadableRepoNeverStalls', () => {
    // Swift: TrainStallTests.testUnreadableRepoNeverStalls
    expect(stalled({ ...data({ passengers: [101], passengerAge: 5 * 3600 }), readable: false })).toBe(false);
  });
  it('testLastActivityIsTheNewestSign', () => {
    // Swift: TrainStallTests.testLastActivityIsTheNewestSign
    const d = data({
      train: true,
      passengers: [101],
      ci: { done: 1, total: 1, failed: 0, finishedAt: t0 - 120_000 },
      trainAge: 600,
      release: 7200,
      comment: 300,
      passengerAge: 900,
    });
    expect(lastActivity(d)).toBe(t0 - 120_000);
    expect(lastActivity(newTrainData('a/b', t0))).toBeUndefined();
  });
});
