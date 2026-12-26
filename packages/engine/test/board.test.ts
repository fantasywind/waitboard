import { describe, expect, it } from 'vitest';
import type { QueueSnapshot } from '../src/actions';
import { buildBoard, trackedSessions } from '../src/boardBuilder';
import type { BoardInput } from '../src/boardBuilder';
import type { BoardState } from '../src/board';
import {
  failedCount,
  isCalm,
  makeMenuStatus,
  MENU_SLOT_COUNT,
  menuCells,
  menuIsIdle,
  IDLE_MENU,
} from '../src/board';
import type { MenuCell } from '../src/board';
import type { CheckSnapshot } from '../src/checkQuery';
import { defaultPrefs, inQuietHours } from '../src/prefs';
import { makeTrainConfig, effectiveTrains } from '../src/train';
import { boardInput, check, makeJob, makeRunner, makeSession, repoA, snapshot } from './support/builders';
import { FakeZones, t0 } from './support/fakes';
import { render, renderStatus } from './support/render';

const sec = (n: number): number => t0 + n * 1000;
const build = (input: BoardInput): BoardState =>
  buildBoard({ trainIntegrators: new Map([['acme/widget', ['train-bot']]]), ...input });
const queueOf = (
  jobs: QueueSnapshot['jobs'],
  runners: QueueSnapshot['runners'] = [],
  denied: readonly string[] = [],
): QueueSnapshot => ({ jobs, runners, runnerOrgsDenied: denied, fetchedAt: t0 });
const withComments = (
  s: CheckSnapshot,
  comments: readonly { body: string; at?: number; author?: string }[],
): CheckSnapshot => ({ ...s, comments: comments.map((c) => ({ author: 'train-bot', ...c })) });
const slots = (r: number, q: number, e: number, failure = false): readonly MenuCell[] => [
  ...(failure ? (['failure'] as const) : []),
  ...Array.from({ length: r }, () => 'running' as const),
  ...Array.from({ length: q }, () => 'queued' as const),
  ...Array.from({ length: e }, () => 'empty' as const),
];

describe('BoardTests', () => {
  it('testFinishedSessionsLeaveAfterADay', () => {
    // Swift: BoardTests.testFinishedSessionsLeaveAfterADay
    const old = makeSession('a', { phase: 'done', finished: sec(-25 * 3600) });
    const recent = makeSession('b', { phase: 'done', finished: sec(-23 * 3600) });
    const fresh = makeSession('c', { phase: 'done', finished: sec(-3600) });
    expect(trackedSessions([old, recent, fresh], t0).map((s) => s.id)).toEqual(['b', 'c']);
  });

  it('testCIRowsOrderedFailQueueRun', () => {
    // Swift: BoardTests.testCIRowsOrderedFailQueueRun
    const s = makeSession('s1', { prs: [1, 2, 3] });
    const snaps = [
      snapshot(1, [
        check('build', 'pass', { start: -600, end: -400 }),
        check('test', 'run', { start: -300 }),
      ]),
      snapshot(2, [check('a', 'fail', { start: -900, end: -700 }), check('b', 'run', { start: -300 })]),
      snapshot(3, [check('a', 'pass', { start: -900, end: -700 }), check('b', 'queue')]),
    ];
    const board = build(boardInput([s], { snaps }));
    expect(board.ci.map((r) => r.tone)).toEqual(['fail', 'queue', 'run']);
    expect(renderStatus(board.ci[0]!.status)).toBe('Failed · a · 1 not finished');
    expect(renderStatus(board.ci[0]!.rowStatus)).toBe('Failed · a');
    expect(renderStatus(board.ci[1]!.rowStatus)).toBe('Queued');
    expect(renderStatus(board.ci[2]!.rowStatus)).toBe('Running · 1/2 passed');
    expect(board.ci[2]!.title).toBe('Widget · #1');
    expect(renderStatus(board.ci[2]!.status).startsWith('Running · 1/2 passed')).toBe(true);
    expect(board.ci[0]!.segments).toEqual(['fail', 'run']);
    expect(renderStatus(board.ci[0]!.sessions)).toBe('Related sessions: Widget work');
  });

  it('testPassedRowsAreHiddenButReported', () => {
    // Swift: BoardTests.testPassedRowsAreHiddenButReported
    const board = build(
      boardInput([makeSession('s1', { prs: [1] })], {
        snaps: [snapshot(1, [check('t', 'pass', { start: -100, end: -10 })])],
      }),
    );
    expect(board.ci).toEqual([]);
    expect(board.results[0]?.outcome).toBe('passed');
    expect(board.menu).toEqual(IDLE_MENU);
  });

  it('testOldFailureDisappears', () => {
    // Swift: BoardTests.testOldFailureDisappears
    const snap = snapshot(1, [check('t', 'fail', { start: -9 * 3600, end: -8 * 3600 })]);
    expect(build(boardInput([makeSession('s1', { prs: [1] })], { snaps: [snap] })).ci).toEqual([]);
  });

  it('testSnapshotWithoutSessionIsIgnored', () => {
    // Swift: BoardTests.testSnapshotWithoutSessionIsIgnored
    const board = build(
      boardInput([makeSession('s1', { prs: [] })], {
        snaps: [snapshot(9, [check('t', 'run', { start: -10 })])],
      }),
    );
    expect(board.ci).toEqual([]);
  });

  it('testFailureAlertUntilSeen', () => {
    // Swift: BoardTests.testFailureAlertUntilSeen
    const s = makeSession('s1', { prs: [1] });
    const snap = snapshot(1, [check('t', 'fail', { start: -100, end: -50 })]);
    const i = boardInput([s], { snaps: [snap] });
    const b1 = build(i);
    expect(b1.menu).toEqual(makeMenuStatus({ unseenFailure: true }));
    const seen: BoardInput = { ...i, seenFailures: new Set(b1.failureKeys) };
    expect(build(seen).menu.unseenFailure, 'opening the panel clears the red mark').toBe(false);
    expect(build(seen).menu).toEqual(IDLE_MENU);
    expect(failedCount(build(seen)), 'the row itself stays').toBe(1);
  });

  it('testMenuStatusCountsRunningAndQueued', () => {
    // Swift: BoardTests.testMenuStatusCountsRunningAndQueued
    const s = makeSession('s1', { prs: [1, 2, 3] });
    const run = snapshot(1, [check('t', 'run', { start: -10 })]);
    const q1 = snapshot(2, [check('t', 'queue')]);
    const q2 = snapshot(3, [check('t', 'queue')]);
    expect(build(boardInput([s], { snaps: [run] })).menu).toEqual(makeMenuStatus({ running: 1 }));
    expect(build(boardInput([s], { snaps: [run, q1, q2] })).menu).toEqual(
      makeMenuStatus({ running: 1, queued: 2 }),
    );
    expect(build(boardInput([s], { snaps: [q1] })).menu).toEqual(makeMenuStatus({ queued: 1 }));
    expect(build(boardInput([s])).menu).toEqual(IDLE_MENU);
    expect(build({ ...boardInput([s]), githubFailure: { kind: 'offline' } }).menu).toEqual(
      makeMenuStatus({ offline: true }),
    );
  });

  it('testMenuStatusKeepsCountsAlongsideAnUnseenFailure', () => {
    // Swift: BoardTests.testMenuStatusKeepsCountsAlongsideAnUnseenFailure
    const m = makeMenuStatus({ running: 3, queued: 2, unseenFailure: true });
    expect(menuCells(m)).toEqual(slots(3, 2, 6, true));
    expect(m.unseenFailure).toBe(true);
    expect(menuIsIdle(makeMenuStatus({ unseenFailure: true, offline: true }))).toBe(true);
  });

  it('testMenuCellsAlwaysFillTwelveSlots', () => {
    // Swift: BoardTests.testMenuCellsAlwaysFillTwelveSlots
    expect(MENU_SLOT_COUNT).toBe(12);
    expect(menuCells(IDLE_MENU)).toEqual(slots(0, 0, 12));
    expect(menuCells(makeMenuStatus({ running: 3, queued: 2 }))).toEqual(slots(3, 2, 7));
    expect(menuCells(makeMenuStatus({ running: 5, queued: 3 }))).toEqual(slots(5, 3, 4));
    expect(menuCells(makeMenuStatus({ running: 8, queued: 4 }))).toEqual(slots(8, 4, 0));
    expect(menuCells(makeMenuStatus({ offline: true })), 'offline changes opacity, not shape').toEqual(
      slots(0, 0, 12),
    );
  });

  it('testMenuCellsScaleProportionallyPastTwelve', () => {
    // Swift: BoardTests.testMenuCellsScaleProportionallyPastTwelve
    expect(menuCells(makeMenuStatus({ running: 20 }))).toEqual(slots(12, 0, 0));
    expect(menuCells(makeMenuStatus({ running: 9, queued: 9 }))).toEqual(slots(6, 6, 0));
    expect(menuCells(makeMenuStatus({ running: 15, queued: 3 }))).toEqual(slots(10, 2, 0));
    expect(menuCells(makeMenuStatus({ running: 1, queued: 20 })), 'running keeps a slot').toEqual(
      slots(1, 11, 0),
    );
    expect(menuCells(makeMenuStatus({ running: 20, queued: 1 })), 'queued keeps a slot').toEqual(
      slots(11, 1, 0),
    );
    expect(menuCells(makeMenuStatus({ queued: 15 }))).toEqual(slots(0, 12, 0));
  });

  it('testMenuFailureTakesTheFirstSlot', () => {
    // Swift: BoardTests.testMenuFailureTakesTheFirstSlot
    expect(menuCells(makeMenuStatus({ unseenFailure: true }))).toEqual(slots(0, 0, 11, true));
    expect(menuCells(makeMenuStatus({ running: 2, unseenFailure: true }))).toEqual(slots(2, 0, 9, true));
    expect(menuCells(makeMenuStatus({ running: 12, unseenFailure: true }))).toEqual(slots(11, 0, 0, true));
    expect(menuCells(makeMenuStatus({ running: 4, queued: 4, unseenFailure: true })).length).toBe(12);
  });

  it('testQueueRowShowsPositionAndEstimate', () => {
    // Swift: BoardTests.testQueueRowShowsPositionAndEstimate
    const s = makeSession('s1', { prs: [25] });
    const snap = snapshot(
      25,
      [check('gate/build', 'pass', { start: -3000, end: -2800 }), check('gate/test', 'queue')],
      { sha: 'sha25' },
    );
    const jobs = [
      ...[1, 2, 3, 4].map((n) => makeJob(n, -3000 + n, { sha: `other${n}` })),
      makeJob(25, -2900, { sha: 'sha25' }),
    ];
    const runners = [makeRunner(1, 'r1', true), makeRunner(2, 'r2', true)];
    const base = boardInput([s], { snaps: [snap], queue: queueOf(jobs, runners) });
    const row = build({ ...base, medianJob: () => ({ median: 540, samples: 9 }) }).ci[0]!;
    const text = renderStatus(row.status);
    expect(text).toContain('#5 in queue');
    expect(text).toContain('starts in about 18 min');
    expect(row.eta).toBeDefined();
    // with too little history the position is shown but no number is invented
    const few = build({ ...base, medianJob: () => ({ median: 540, samples: 2 }) }).ci[0]!;
    expect(renderStatus(few.status)).toBe('Queued · 1/2 passed · #5 in queue');
    expect(renderStatus(few.rowStatus)).toBe('Queued · #5 in queue');
  });

  it('testRowCarriesTheRunnerWaitAndEtaNumbersForTheLiveCard', () => {
    // Swift: BoardTests.testRowCarriesTheRunnerWaitAndEtaNumbersForTheLiveCard
    const s = makeSession('s1', { prs: [25] });
    const queued = snapshot(25, [check('gate/test', 'queue')], { sha: 'sha25' });
    const jobs = [
      makeJob(25, -300, { sha: 'sha25', labels: ['self-hosted', 'ARM64'] }),
      makeJob(26, -100, { sha: 'sha25' }),
    ];
    const q = build(boardInput([s], { snaps: [queued], queue: queueOf(jobs, []) })).ci[0]!;
    expect(q.runnerLabel).toBe('ARM64');
    expect(q.waitedSeconds).toBe(300);
    expect(q.etaSeconds).toBeUndefined();
    const running = snapshot(25, [check('gate/test', 'run', { start: -600 })], { sha: 'sha25' });
    const base = boardInput([s], { snaps: [running] });
    const r = build({ ...base, medianRun: () => ({ median: 900, samples: 8 }) }).ci[0]!;
    expect(r.etaSeconds).toBe(300);
    expect(r.runnerLabel).toBeUndefined();
    expect(r.waitedSeconds).toBeUndefined();
    // too little history: no number is invented
    expect(
      build({ ...base, medianRun: () => ({ median: 900, samples: 2 }) }).ci[0]!.etaSeconds,
    ).toBeUndefined();
  });

  const repoB = { owner: 'Acme', name: 'Gadget' };

  it('testTrainClassification', () => {
    // Swift: BoardTests.testTrainClassification
    const s = makeSession('a', { name: 'Release Helper', prs: [101, 102] });
    const out = withComments(snapshot(101, [], { labels: ['merge-train', 'train-failed'] }), [
      { body: '🚂 列車 #120 的 lint 失敗', at: t0 },
    ]);
    const on = withComments(snapshot(102, [], { labels: ['merge-train'] }), [
      { body: '🚂 搭上列車 #120', at: t0 },
    ]);
    const train = snapshot(120, [
      check('a', 'pass', { start: -10, end: -5 }),
      check('b', 'run', { start: -5 }),
    ]);
    const board = build({
      ...boardInput([s], { snaps: [out, on] }),
      trainSnapshots: [train],
      trains: effectiveTrains([makeTrainConfig('Acme/Widget')], []),
    });
    expect(board.train.length).toBe(2);
    expect(board.trainRepos).toEqual(['Acme/Widget']);
    const failed = board.train.find((r) => r.title.endsWith('101'));
    expect(failed?.position).toBe('removed');
    expect(renderStatus(failed?.text ?? [])).toBe('Train #120: lint failed');
    const ride = board.train.find((r) => r.title.endsWith('102'));
    expect(ride?.position).toBe('boarded');
    expect(renderStatus(ride?.text ?? [])).toContain('CI Running 1/2 passed');
    expect(
      board.ci.map((r) => r.title),
      'members do not run their own CI; the train PR is one CI row',
    ).toEqual(['Widget · #120']);
    expect(board.menu.running).toBe(1);
  });

  it('testOnlyATrustedAuthorsTrainCommentCounts', () => {
    // Swift: BoardDetailsTests
    const s = makeSession('a', { prs: [101] });
    const noteOf = (snap: CheckSnapshot): string | undefined =>
      build({
        ...boardInput([s], { snaps: [snap] }),
        trains: effectiveTrains([makeTrainConfig('Acme/Widget')], []),
      }).train[0]?.note;
    const held = snapshot(101, [], { labels: ['merge-train'] });
    const note = '🚂 Boarded merge train #120';
    expect(noteOf(withComments(held, [{ body: note }]))).toBe(note);
    expect(noteOf(withComments(held, [{ body: note, author: 'stranger' }]))).toBe('');
    expect(noteOf({ ...held, comments: [{ body: note }] })).toBe('');
  });

  it('testTrainClassificationEnglishComments', () => {
    // Swift: BoardTests.testTrainClassificationEnglishComments
    const s = makeSession('a', { name: 'Release Helper', prs: [101, 102] });
    const out = withComments(snapshot(101, [], { labels: ['merge-train'] }), [
      {
        body: '🚂 Merge train removed this PR: Train #120 CI failed (lint); this was the only member on the train.',
        at: t0,
      },
    ]);
    const on = withComments(snapshot(102, [], { labels: ['merge-train'] }), [
      { body: '🚂 Boarded merge train #120 (https://github.com/o/r/pull/120). When CI is green', at: t0 },
    ]);
    const train = snapshot(120, [
      check('a', 'pass', { start: -10, end: -5 }),
      check('b', 'run', { start: -5 }),
    ]);
    const board = build({
      ...boardInput([s], { snaps: [out, on] }),
      trainSnapshots: [train],
      trains: effectiveTrains([makeTrainConfig('Acme/Widget')], []),
    });
    const failed = board.train.find((r) => r.title.endsWith('101'));
    expect(failed?.position).toBe('removed');
    expect(renderStatus(failed?.text ?? [])).toBe('Train #120: lint failed');
    const ride = board.train.find((r) => r.title.endsWith('102'));
    expect(ride?.position).toBe('boarded');
    expect(renderStatus(ride?.text ?? [])).toBe('Train #120 · CI Running 1/2 passed');
  });

  it('testMenuCountsOneTrainOnceForAllItsMembers', () => {
    // Swift: BoardTests.testMenuCountsOneTrainOnceForAllItsMembers
    const s = makeSession('a', { name: 'Release Helper', prs: [102, 103] });
    const members = [102, 103].map((n) =>
      withComments(snapshot(n, [], { labels: ['merge-train'] }), [
        { body: '🚂 Boarded merge train #120 (https://github.com/o/r/pull/120).', at: t0 },
      ]),
    );
    const train = snapshot(120, [check('a', 'run', { start: -5 })]);
    const board = build({
      ...boardInput([s], { snaps: members }),
      trainSnapshots: [train],
      trains: effectiveTrains([makeTrainConfig('Acme/Widget')], []),
    });
    expect(board.menu.running, 'two members on train #120 share one CI run').toBe(1);
  });

  it('testTrainLabelsOnlyCountInTrainRepos', () => {
    // Swift: BoardTests.testTrainLabelsOnlyCountInTrainRepos
    const s = makeSession('s1', { prs: [1] });
    const s2 = { ...makeSession('b', { prs: [2], repo: repoB }), name: 'Gadget work' };
    const a = snapshot(1, [check('x', 'run', { start: -5 })], { labels: ['merge-train'] });
    const b = snapshot(2, [check('x', 'run', { start: -5 })], { labels: ['queue-me'], repo: repoB });
    const base = boardInput([s, s2], { snaps: [a, b] });
    let board = build({ ...base, trains: new Map() });
    expect(board.train, 'a label alone does not make a train outside a train repo').toEqual([]);
    expect(board.ci.length).toBe(2);
    board = build({
      ...base,
      trains: effectiveTrains(
        [makeTrainConfig('Acme/Widget')],
        [makeTrainConfig('Acme/Gadget', { memberLabel: 'queue-me' })],
      ),
    });
    expect(new Set(board.train.map((r) => r.repo))).toEqual(new Set(['Acme/Widget', 'Acme/Gadget']));
    expect(board.ci).toEqual([]);
    expect(board.trainRepos).toEqual(['Acme/Gadget', 'Acme/Widget']);
  });

  it('testBusyRunnerShowsItsJob', () => {
    // Swift: BoardTests.testBusyRunnerShowsItsJob
    const runners = [
      makeRunner(1, 'r1', true),
      makeRunner(2, 'r2', true),
      makeRunner(3, 'r3', false),
      makeRunner(4, 'r4', true),
    ];
    const jobs = [
      makeJob(1, 0, { status: 'in_progress', runner: 'r1' }),
      makeJob(2, 10, { status: 'in_progress', runner: 'r1', repo: repoB }),
      makeJob(3, 0, { status: 'in_progress', runner: 'r4', repo: { owner: 'Other', name: 'Elsewhere' } }),
      makeJob(4, 0),
    ];
    const members = build(boardInput([], { queue: queueOf(jobs, runners) })).runners[0]!.members;
    const by = new Map(members.map((m) => [m.name, m]));
    expect(by.get('r1')?.job).toEqual({ repo: repoB.name, name: 'gate/test', startedAt: sec(70) });
    expect(
      by.get('r2')?.busy === true && by.get('r2')?.job === undefined,
      'busy but its job is not watched',
    ).toBe(true);
    expect(by.get('r4')?.busy === true && by.get('r4')?.job === undefined).toBe(true);
    expect(by.get('r3')?.busy === false && by.get('r3')?.job === undefined).toBe(true);
  });

  it('testHiddenRunnerOrgsAndArchs', () => {
    // Swift: BoardTests.testHiddenRunnerOrgsAndArchs
    const runners = [
      makeRunner(1, 'r1', true),
      makeRunner(3, 'arm', false, { labels: ['self-hosted', 'ARM64'] }),
    ];
    const q = queueOf([], runners);
    const all = build(boardInput([], { queue: q })).runners;
    expect(all.length).toBe(2);
    const arm = all.find((r) => r.arch === 'ARM64')!;
    const rest = all.map((r) => r.arch).filter((a) => a !== 'ARM64');
    const prefs = { ...defaultPrefs(), hiddenRunnerArchs: [`${arm.org}|ARM64`] };
    expect(build(boardInput([], { queue: q, prefs })).runners.map((r) => r.arch)).toEqual(rest);
    const raw = { ...prefs, hiddenRunnerArchs: [`${arm.org}|aarch64`] };
    expect(
      build(boardInput([], { queue: q, prefs: raw })).runners.map((r) => r.arch),
      'stored raw names still match',
    ).toEqual(rest);
    expect(
      build(boardInput([], { queue: q, prefs: { ...raw, hiddenRunnerOrgs: [arm.org] } })).runners,
    ).toEqual([]);
  });

  it('testRunnerGroupsAndFull', () => {
    // Swift: BoardTests.testRunnerGroupsAndFull
    const runners = [
      makeRunner(1, 'r1', true),
      makeRunner(2, 'r2', true),
      makeRunner(3, 'arm', false, { labels: ['self-hosted', 'ARM64'] }),
    ];
    const jobs = [
      makeJob(1, -7440, { status: 'in_progress', runner: 'r1' }),
      makeJob(2, -7440 + 1, { status: 'in_progress', runner: 'r2' }),
      makeJob(3, -7440),
      makeJob(4, -3000),
    ];
    const board = build(boardInput([], { queue: queueOf(jobs, runners) }));
    const x64 = board.runners.find((r) => render(r.name) === 'Acme · x64');
    expect(x64?.busy).toBe(2);
    expect(x64?.queued).toBe(2);
    expect(renderStatus(x64?.text ?? [])).toBe('x64 2/2 busy · 2 queued · oldest 2 hr');
    expect(x64?.running.length).toBe(2);
    expect(render(x64!.others[0]!.left)).toBe('arm');
    expect(renderStatus(board.runners.find((r) => render(r.name) === 'Acme · ARM64')?.text ?? [])).toBe(
      'ARM64 0/1',
    );
    expect(board.runnerFull).toBe(true);
  });

  it('testQueueLineWhenRunnersUnreadable', () => {
    // Swift: BoardTests.testQueueLineWhenRunnersUnreadable
    const board = build(boardInput([], { queue: queueOf([makeJob(3, -600)], [], ['Acme']) }));
    expect(render(board.runners[0]!.name)).toBe('Acme · Queued');
    expect(board.banners, 'a refused runner list is not a banner').toEqual([]);
    expect(board.runners[0]!.accessDenied).toBe(true);
    expect(renderStatus(board.runners[0]!.text)).not.toContain('runners unreadable');
    expect(board.runners[0]!.tone).toBe('neutral');
  });

  it('testRefusedOrgWithNothingQueuedStillGetsAMarkedRow', () => {
    // Swift: BoardTests.testRefusedOrgWithNothingQueuedStillGetsAMarkedRow
    const board = build(boardInput([], { queue: queueOf([], [], ['Acme']) }));
    expect(board.banners).toEqual([]);
    expect(board.runners.map((r) => r.org)).toEqual(['Acme']);
    expect(board.runners[0]!.accessDenied).toBe(true);
    expect(renderStatus(board.runners[0]!.text)).toBe('No runner list access');
    expect(isCalm(board)).toBe(true);
  });

  it('testReadableOrgIsNotMarked', () => {
    // Swift: BoardTests.testReadableOrgIsNotMarked
    const board = build(boardInput([], { queue: queueOf([], [makeRunner(1, 'a', false)], ['Globex']) }));
    expect(board.runners.find((r) => r.org === 'Acme')?.accessDenied).toBe(false);
    expect(board.runners.find((r) => r.org === 'Globex')?.accessDenied).toBe(true);
  });

  it('testDegradedStates', () => {
    // Swift: BoardTests.testDegradedStates
    const i = boardInput([makeSession('a', { prs: [1] })]);
    expect(build({ ...i, githubFailure: { kind: 'notLoggedIn' } }).banners[0]?.command).toBe('gh auth login');
    expect(build({ ...i, githubFailure: { kind: 'rateLimited', resetAt: sec(600) } }).banners[0]?.kind).toBe(
      'rateLimited',
    );
    const u = {
      ...boardInput([makeSession('a')], { snaps: [snapshot(7, [check('t', 'queue')])] }),
      formatUnreadable: true,
    };
    const ub = build(u);
    expect(ub.ci.length, 'CI shows by repo without a session').toBe(1);
    expect(renderStatus(ub.ci[0]!.sessions)).toBe('No matching session');
    expect(ub.banners[0]?.kind).toBe('sessionFormat');
  });

  it('testStaleCIIsMarked', () => {
    // Swift: BoardTests.testStaleCIIsMarked
    const i = {
      ...boardInput([makeSession('s1', { prs: [1] })], {
        snaps: [snapshot(1, [check('t', 'run', { start: -10 })])],
      }),
      githubFailure: { kind: 'offline' } as const,
    };
    const row = build(i).ci[0]!;
    expect(row.stale).toBe(true);
    expect(renderStatus(row.status)).toMatch(/ · data as of \d\d:\d\d$/);
  });

  it('testMarkedTargetsReflectedInRows', () => {
    // Swift: BoardTests.testMarkedTargetsReflectedInRows
    const prefs = { ...defaultPrefs(), markedTargets: ['Acme/Widget#1'] };
    const i = boardInput([makeSession('s1', { prs: [1] })], {
      snaps: [snapshot(1, [check('t', 'run', { start: -10 })])],
      prefs,
    });
    expect(build(i).ci[0]!.notifyOn).toBe(true);
  });

  it('testBranchSnapshotDedupedAgainstPR', () => {
    // Swift: BoardTests.testBranchSnapshotDedupedAgainstPR
    const s = makeSession('s1', { prs: [1] });
    const branch: CheckSnapshot = {
      target: { kind: 'branch', repo: repoA, branch: 'feat-1' },
      prOpen: true,
      isDraft: false,
      labels: [],
      comments: [],
      sha: 'abc1234def',
      headline: '',
      committedAt: t0,
      checks: [check('t', 'run', { start: -10 })],
      fetchedAt: t0,
    };
    const pr = snapshot(1, [check('t', 'run', { start: -10 })]);
    expect(build(boardInput([s], { snaps: [pr, branch] })).ci.length).toBe(1);
  });

  it('testPrefsQuietHours', () => {
    // Swift: BoardTests.testPrefsQuietHours
    const p = { quietStartMinute: 22 * 60, quietEndMinute: 7 * 60 };
    const at = (h: number): number => Date.UTC(2026, 0, 1, h);
    const zones = new FakeZones();
    expect(inQuietHours(p, at(23), zones, 'UTC')).toBe(true);
    expect(inQuietHours(p, at(3), zones, 'UTC')).toBe(true);
    expect(inQuietHours(p, at(12), zones, 'UTC')).toBe(false);
  });
});
