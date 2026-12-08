import { describe, expect, it } from 'vitest';
import { emptyBoard } from '../src/board';
import type { BoardState, CIResult, RunnerGroupRow } from '../src/board';
import { DeliveryPlanner, allows } from '../src/delivery';
import type { PlannerDevice } from '../src/delivery';
import { makeNoticeEvent } from '../src/notice';
import type { NoticeEntry, NoticeEvent } from '../src/notice';
import { MemoryNotifiedStore, NotifyEngine } from '../src/notify';
import { defaultDevicePrefs, defaultPrefs, inQuietHours } from '../src/prefs';
import type { DevicePrefs, Prefs } from '../src/prefs';
import { desc } from '../src/descriptor';
import { trainStatusRows } from '../src/trainStatus';
import type { TrainData } from '../src/trainData';
import { trainData as data } from './support/builders';
import { FakeZones, t0 } from './support/fakes';

const at = (s: number): number => t0 + s * 1000;

function result(
  o: CIResult['outcome'],
  p: {
    key?: string;
    sha?: string;
    session?: string;
    failed?: readonly string[];
    finished?: number;
    label?: string;
  } = {},
): CIResult {
  const key = p.key ?? 'Acme/Widget#1';
  const session = p.session ?? 'Widget work';
  return {
    key,
    sha: p.sha ?? 's1',
    outcome: o,
    failedNames: p.failed ?? [],
    checkCount: 5,
    ...(p.finished === undefined ? {} : { finishedAt: p.finished, startedAt: p.finished - 700_000 }),
    sessionKey: session,
    sessionNames: [session],
    label: p.label ?? `Widget #${key.split('#').pop() ?? '1'}`,
    prURL: 'https://github.com/pr',
    runURL: 'https://github.com/run',
  };
}
const board = (rs: readonly CIResult[] = [], runners: readonly RunnerGroupRow[] = []): BoardState => ({
  ...emptyBoard(t0),
  results: rs,
  runners,
});
const group = (q: number, w: number, id = 'k'): RunnerGroupRow => ({
  id,
  name: desc('%@ · %@', { key: '%@', args: ['Acme'] }, { key: '%@', args: ['x64'] }),
  busy: 2,
  total: 2,
  queued: q,
  oldestWait: w,
  text: [],
  tone: 'warn',
  running: [],
  queue: [],
  queueMore: 0,
  others: [],
  inferred: true,
  org: 'Acme',
  arch: 'x64',
  members: [],
  queuedJobIDs: [],
  accessDenied: false,
});
const kinds = (es: readonly NoticeEvent[]): readonly string[] => es.map((e) => e.kind);

describe('NotifyTests', () => {
  const setup = (
    prefs: Prefs = defaultPrefs(),
  ): {
    store: MemoryNotifiedStore;
    engine: NotifyEngine;
    ev: (b: BoardState, now: number, p?: Prefs, quiet?: boolean) => readonly NoticeEvent[];
  } => {
    const store = new MemoryNotifiedStore();
    const engine = new NotifyEngine(store);
    const ev = (b: BoardState, now: number, p: Prefs = prefs, quiet = false): readonly NoticeEvent[] =>
      engine.evaluate(b, now, p, quiet);
    return { store, engine, ev };
  };

  it('testPassNotifiesOnlyAfterObservingPending', () => {
    // Swift: NotifyTests.testPassNotifiesOnlyAfterObservingPending
    const { ev } = setup();
    expect(
      ev(board([result('passed', { finished: at(-3600) })]), t0),
      'already finished before we looked: stay quiet',
    ).toEqual([]);
    const s2 = setup();
    s2.ev(board([result('pending')]), t0);
    const n = s2.ev(board([result('passed', { finished: t0 })]), at(20));
    expect(n.length).toBe(1);
    expect(n[0]?.kind).toBe('ciPassed');
    expect(n[0]?.entries[0]?.prURL).toBe('https://github.com/pr');
    expect(n[0]?.entries[0]?.checkCount).toBe(5);
    expect(
      s2.ev(board([result('passed', { finished: t0 })]), at(40)),
      'same commit, same result: once',
    ).toEqual([]);
  });

  it('testFailureFiresOnceEvenWhileOthersRun', () => {
    // Swift: NotifyTests.testFailureFiresOnceEvenWhileOthersRun
    const { ev } = setup();
    ev(board([result('pending')]), t0);
    const f = result('failed', { failed: ['Isolation'], finished: t0 });
    const n = ev(board([f]), at(10));
    expect(kinds(n)).toEqual(['ciFailed']);
    expect(n[0]?.entries[0]?.failedNames[0]).toBe('Isolation');
    expect(ev(board([f]), at(30))).toEqual([]);
  });

  it('testRerunThatPassesNotifiesAgain', () => {
    // Swift: NotifyTests.testRerunThatPassesNotifiesAgain
    const { ev } = setup();
    ev(board([result('pending')]), t0);
    ev(board([result('failed', { failed: ['t'], finished: t0 })]), at(5));
    ev(board([result('pending')]), at(100));
    const n = ev(board([result('passed', { finished: at(200) })]), at(205));
    expect(kinds(n), 'the result changed after a re-run').toEqual(['ciPassed']);
  });

  it('testStaleFailureAtStartupIsSilent', () => {
    // Swift: NotifyTests.testStaleFailureAtStartupIsSilent
    const { ev, store } = setup();
    expect(ev(board([result('failed', { failed: ['t'], finished: at(-7200) })]), t0)).toEqual([]);
    expect(store.wasNotified('Acme/Widget#1:s1:fail')).toBe(true);
  });

  it('testMergesSameSessionWithinTwoMinutesAndKeepsFailures', () => {
    // Swift: NotifyTests.testMergesSameSessionWithinTwoMinutesAndKeepsFailures
    const { ev } = setup();
    const w = (
      n: number,
      o: CIResult['outcome'],
      extra: { failed?: readonly string[]; finished?: number } = {},
    ): CIResult => result(o, { key: `Acme/Widget#${n}`, sha: `s${n}`, session: 'Widget', ...extra });
    ev(board([1, 2, 3].map((n) => w(n, 'pending'))), t0);
    const first = ev(board([w(1, 'passed', { finished: t0 }), w(2, 'pending'), w(3, 'pending')]), at(5));
    expect(first.length).toBe(1);
    expect(first[0]?.kind).toBe('ciPassed');
    const second = ev(
      board([
        w(1, 'passed', { finished: t0 }),
        w(2, 'failed', { failed: ['gate/test'], finished: at(50) }),
        w(3, 'pending'),
      ]),
      at(60),
    );
    expect(second.length).toBe(1);
    expect(second[0]?.id, 'same identifier replaces the earlier banner').toBe(first[0]?.id);
    expect(second[0]?.kind).toBe('ciMixed');
    expect(second[0]?.entries.filter((e) => !e.failed).map((e) => e.short)).toEqual(['#1']);
    expect(second[0]?.entries.filter((e) => e.failed).map((e) => [e.short, e.failedNames[0]])).toEqual([
      ['#2', 'gate/test'],
    ]);
    // after the window a new result is a separate notice
    const third = ev(board([w(3, 'passed', { finished: at(400) })]), at(401));
    expect(third[0]?.id).not.toBe(first[0]?.id);
  });

  it('testScopeMarkedOnly', () => {
    // Swift: NotifyTests.testScopeMarkedOnly
    const prefs = { ...defaultPrefs(), ciScope: 'marked' as const };
    const { ev } = setup(prefs);
    ev(board([result('pending')]), t0);
    expect(ev(board([result('passed', { finished: t0 })]), at(5))).toEqual([]);
    const marked = { ...prefs, markedTargets: ['Acme/Widget#1'] };
    const e = setup(marked);
    e.ev(board([result('pending')]), t0);
    expect(e.ev(board([result('passed', { finished: t0 })]), at(5)).length).toBe(1);
  });

  it('testRunnerQueueAlertOncePerEpisode', () => {
    // Swift: NotifyTests.testRunnerQueueAlertOncePerEpisode
    const { ev } = setup();
    const g = (q: number, w: number): RunnerGroupRow => group(q, w);
    expect(ev(board([], [g(3, 600)]), t0), 'below the 30 minute threshold').toEqual([]);
    const first = ev(board([], [g(7, 7440)]), at(1));
    expect(first.length).toBe(1);
    expect([first[0]?.groupName, first[0]?.queued, first[0]?.oldestWait, first[0]?.thresholdMinutes]).toEqual(
      ['Acme · x64', 7, 7440, 30],
    );
    expect(ev(board([], [g(7, 7500)]), at(2))).toEqual([]);
    ev(board([], [g(0, 0)]), at(3));
    expect(ev(board([], [g(2, 4000)]), at(4)).length, 'new episode alerts again').toBe(1);
    const e = setup({ ...defaultPrefs(), runnerQueueMinutes: 180 });
    expect(e.ev(board([], [g(7, 7440)]), t0), 'threshold is adjustable').toEqual([]);
  });

  it('testMuteSuppressesThenSummarises', () => {
    // Swift: NotifyTests.testMuteSuppressesThenSummarises
    const { ev } = setup();
    ev(
      board([
        result('pending', { key: 'Acme/Widget#1' }),
        result('pending', { key: 'Acme/Widget#2', sha: 's2' }),
      ]),
      t0,
    );
    const muted = { ...defaultPrefs(), mutedUntil: at(3600) };
    const held = ev(
      board([
        result('passed', { key: 'Acme/Widget#1', finished: t0 }),
        result('failed', { key: 'Acme/Widget#2', sha: 's2', failed: ['x'], finished: t0 }),
      ]),
      at(5),
      muted,
    );
    expect(held).toEqual([]);
    const after = ev(board(), at(4000), defaultPrefs());
    expect(kinds(after)).toEqual(['summary']);
    expect([after[0]?.passCount, after[0]?.failCount]).toEqual([1, 1]);
    expect(ev(board(), at(4100)), 'summary only once').toEqual([]);
  });

  it('testQuietHoursKeepOnlyFailures', () => {
    // Swift: NotifyTests.testQuietHoursKeepOnlyFailures
    const prefs = { ...defaultPrefs(), quietStartMinute: 22 * 60, quietEndMinute: 7 * 60 };
    const quiet = inQuietHours(prefs, Date.UTC(2026, 0, 1, 23), new FakeZones(), 'UTC');
    expect(quiet).toBe(true);
    const { ev } = setup(prefs);
    ev(
      board([
        result('pending', { key: 'Acme/Widget#1' }),
        result('pending', { key: 'Acme/Widget#2', sha: 's2' }),
      ]),
      t0,
      prefs,
      quiet,
    );
    const n = ev(
      board([
        result('passed', { key: 'Acme/Widget#1', finished: t0 }),
        result('failed', { key: 'Acme/Widget#2', sha: 's2', failed: ['x'], finished: t0 }),
      ]),
      at(3),
      prefs,
      quiet,
    );
    expect(kinds(n), 'quiet hours keep only CI failures').toEqual(['ciFailed']);
  });
});

describe('NotifySwitchTests', () => {
  const res = (
    o: CIResult['outcome'],
    p: { key?: string; sha?: string; finished?: number } = {},
  ): CIResult => ({
    ...result(o, { ...p, failed: ['t'], session: 'S', label: 'Widget #1' }),
    prURL: 'u',
    runURL: 'r',
  });

  it('testDefaultsAreAllOn', () => {
    // Swift: NotifySwitchTests.testDefaultsAreAllOn
    const p = defaultPrefs();
    expect(p.notifyCIFailed && p.notifyCIDone && p.notifyRunnerQueue).toBe(true);
  });

  it('testFailureSwitchOffSilencesFailuresOnly', () => {
    // Swift: NotifySwitchTests.testFailureSwitchOffSilencesFailuresOnly
    const p = { ...defaultPrefs(), notifyCIFailed: false };
    const e = new NotifyEngine(new MemoryNotifiedStore());
    e.evaluate(board([res('pending'), res('pending', { key: 'Acme/Widget#2', sha: 'x' })]), t0, p, false);
    const n = e.evaluate(
      board([
        res('failed', { finished: t0 }),
        res('passed', { key: 'Acme/Widget#2', sha: 'x', finished: t0 }),
      ]),
      at(5),
      p,
      false,
    );
    expect(kinds(n)).toEqual(['ciPassed']);
  });

  it('testDoneSwitchOffSilencesPassesOnly', () => {
    // Swift: NotifySwitchTests.testDoneSwitchOffSilencesPassesOnly
    const p = { ...defaultPrefs(), notifyCIDone: false };
    const e = new NotifyEngine(new MemoryNotifiedStore());
    e.evaluate(board([res('pending')]), t0, p, false);
    expect(e.evaluate(board([res('passed', { finished: t0 })]), at(5), p, false)).toEqual([]);
    e.evaluate(board([res('pending', { sha: 's2' })]), at(10), p, false);
    expect(
      kinds(e.evaluate(board([res('failed', { sha: 's2', finished: at(12) })]), at(15), p, false)),
    ).toEqual(['ciFailed']);
  });

  it('testRunnerSwitch', () => {
    // Swift: NotifySwitchTests.testRunnerSwitch
    const p = { ...defaultPrefs(), notifyRunnerQueue: false };
    const e = new NotifyEngine(new MemoryNotifiedStore());
    e.evaluate(board(), t0, p, false);
    const g = group(3, 7200, 'g');
    expect(e.evaluate(board([], [g]), at(5), p, false)).toEqual([]);
    // turning them back on does not replay what was already seen while off
    expect(e.evaluate(board([], [g]), at(10), defaultPrefs(), false)).toEqual([]);
  });
});

describe('TrainNotifyTests', () => {
  const boardOf = (...ds: readonly TrainData[]): BoardState => ({
    ...emptyBoard(t0),
    trainStatus: trainStatusRows(ds, t0, defaultPrefs()),
  });
  const stalledData = data({ passengers: [101], comment: 32 * 60, passengerAge: 40 * 60 });

  it('testOneNoticePerStallAndANewOneAfterRecovery', () => {
    // Swift: TrainNotifyTests.testOneNoticePerStallAndANewOneAfterRecovery
    const e = new NotifyEngine(new MemoryNotifiedStore());
    const prefs = defaultPrefs();
    const first = e.evaluate(boardOf(stalledData), t0, prefs, false);
    expect(kinds(first)).toEqual(['trainStalled']);
    expect(first[0]?.trainName).toBe('Widget');
    expect(first[0]?.stallText).toContain('Integrator may have stopped');
    expect(first[0]?.stall).toEqual({ activityAgeSec: 32 * 60, driver: 'bot' });
    expect(e.evaluate(boardOf(stalledData), at(60), prefs, false), 'still stalled: no second notice').toEqual(
      [],
    );
    expect(e.evaluate(boardOf({ ...stalledData, lastComment: t0 - 30_000 }), at(120), prefs, false)).toEqual(
      [],
    );
    expect(
      kinds(e.evaluate(boardOf(stalledData), at(180), prefs, false)),
      'recovered, then stalled again',
    ).toEqual(['trainStalled']);
  });

  it('testSwitchOffQuietHoursAndPauseAreHonoured', () => {
    // Swift: TrainNotifyTests.testSwitchOffQuietHoursAndPauseAreHonoured
    const fresh = (): NotifyEngine => new NotifyEngine(new MemoryNotifiedStore());
    expect(
      fresh().evaluate(boardOf(stalledData), t0, { ...defaultPrefs(), notifyTrainStall: false }, false),
    ).toEqual([]);
    expect(
      fresh().evaluate(boardOf(stalledData), t0, defaultPrefs(), true),
      'quiet hours let only failures through',
    ).toEqual([]);
    expect(
      fresh().evaluate(boardOf(stalledData), t0, { ...defaultPrefs(), mutedUntil: at(3600) }, false),
    ).toEqual([]);
  });

  it('testTwoReposAreAnnouncedSeparately', () => {
    // Swift: TrainNotifyTests.testTwoReposAreAnnouncedSeparately
    const other = { ...stalledData, repo: 'Acme/Gadget' };
    expect(
      new NotifyEngine(new MemoryNotifiedStore()).evaluate(
        boardOf(stalledData, other),
        t0,
        defaultPrefs(),
        false,
      ).length,
    ).toBe(2);
  });
});

describe('NoticeEventTests', () => {
  it('testEventsCarryTheDedupeKeysForTheEventId', () => {
    // Swift: NoticeEventTests.testEventsCarryTheDedupeKeysForTheEventId
    const e = new NotifyEngine(new MemoryNotifiedStore());
    e.events(board([result('pending', { session: 'Widget' })]), t0, defaultPrefs());
    const ev = e.events(
      board([result('failed', { session: 'Widget', failed: ['t'], finished: t0 })]),
      at(5),
      defaultPrefs(),
    );
    expect(ev[0]?.dedupeKeys).toEqual(['Acme/Widget#1:s1:fail']);
  });
});

describe('DeliveryPlannerTests', () => {
  const entry = (n: number, failed: boolean): NoticeEntry => ({
    key: `Acme/Widget#${n}`,
    label: `Widget #${n}`,
    short: `#${n}`,
    failed,
    failedNames: failed ? ['t'] : [],
    checkCount: 5,
    session: '',
    dedupeKey: failed ? 'k' : 'k2',
  });
  const fail = (): NoticeEvent =>
    makeNoticeEvent({
      id: 'ci-1',
      kind: 'ciFailed',
      rowKey: 'Acme/Widget#1',
      passCount: 0,
      failCount: 1,
      entries: [entry(1, true)],
    });
  const pass = (): NoticeEvent =>
    makeNoticeEvent({
      id: 'ci-2',
      kind: 'ciPassed',
      rowKey: 'Acme/Widget#2',
      passCount: 1,
      failCount: 0,
      entries: [entry(2, false)],
    });
  const dev = (
    id: string,
    o: { human?: boolean; active?: boolean; prefs?: Partial<DevicePrefs> } = {},
  ): PlannerDevice => ({
    id,
    isHuman: o.human ?? true,
    prefs: { ...defaultDevicePrefs(), ...o.prefs },
    userActive: o.active ?? false,
  });
  const planner = (zones = new FakeZones({ UTC: 0, 'Asia/Taipei': 480 })): DeliveryPlanner =>
    new DeliveryPlanner(zones);

  it('testAgentsAreNeverTargetsAndTheActiveDeviceWins', () => {
    // Swift: DeliveryPlannerTests.testAgentsAreNeverTargetsAndTheActiveDeviceWins
    const p = planner();
    const out = p.plan({
      events: [fail()],
      devices: [dev('mac', { active: true }), dev('phone'), dev('agent', { human: false })],
      notifyOn: 'activeDevice',
      now: t0,
    });
    expect(out.map((o) => o.targets)).toEqual([['mac']]);
    const none = p.plan({
      events: [fail()],
      devices: [dev('mac'), dev('phone'), dev('agent', { human: false })],
      notifyOn: 'activeDevice',
      now: t0,
    });
    expect(none[0]?.targets, 'nobody active: every human device that allows it').toEqual(['mac', 'phone']);
    const all = p.plan({
      events: [fail()],
      devices: [dev('mac', { active: true }), dev('phone')],
      notifyOn: 'allDevices',
      now: t0,
    });
    expect(all[0]?.targets).toEqual(['mac', 'phone']);
  });

  it('testEachDevicesOwnSwitchesAndScopeApply', () => {
    // Swift: DeliveryPlannerTests.testEachDevicesOwnSwitchesAndScopeApply
    const p = planner();
    const out = p.plan({
      events: [fail(), pass()],
      devices: [
        dev('a', { prefs: { notifyCIDone: false } }),
        dev('b', { prefs: { ciScope: 'marked' } }),
        dev('c'),
      ],
      notifyOn: 'allDevices',
      now: t0,
    });
    expect(out.find((o) => o.event.id === 'ci-1')?.targets).toEqual(['a', 'b', 'c']);
    expect(out.find((o) => o.event.id === 'ci-2')?.targets).toEqual(['c']);
    const marked = p.plan({
      events: [pass()],
      devices: [dev('b', { prefs: { ciScope: 'marked' } })],
      notifyOn: 'allDevices',
      markedTargets: new Set(['Acme/Widget#2']),
      now: t0,
    });
    expect(marked[0]?.targets).toEqual(['b']);
    expect(allows(pass(), defaultDevicePrefs(), new Set())).toBe(true);
  });

  it('testQuietHoursAreJudgedInTheDevicesTimeZone', () => {
    // Swift: DeliveryPlannerTests.testQuietHoursAreJudgedInTheDevicesTimeZone
    const now = Date.UTC(2026, 11, 1, 23, 30);
    const quiet = (tz: string): Partial<DevicePrefs> => ({
      quietStartMinute: 23 * 60,
      quietEndMinute: 7 * 60,
      timeZone: tz,
    });
    const out = planner().plan({
      events: [pass()],
      devices: [dev('taipei', { prefs: quiet('Asia/Taipei') }), dev('london', { prefs: quiet('UTC') })],
      notifyOn: 'allDevices',
      now,
    });
    expect(out[0]?.targets, '07:30 in Taipei is after the quiet hours; 23:30 in UTC is inside them').toEqual([
      'taipei',
    ]);
  });

  it('testMuteHoldsBackAndSummarisesAfterwards', () => {
    // Swift: DeliveryPlannerTests.testMuteHoldsBackAndSummarisesAfterwards
    const p = planner();
    const muted = dev('mac', { prefs: { mutedUntil: at(60) } });
    expect(p.plan({ events: [fail(), pass()], devices: [muted], notifyOn: 'allDevices', now: t0 })).toEqual(
      [],
    );
    const after = p.plan({ events: [], devices: [dev('mac')], notifyOn: 'allDevices', now: at(120) });
    expect(after.length).toBe(1);
    expect(after[0]?.event.kind).toBe('summary');
    expect([after[0]?.event.passCount, after[0]?.event.failCount]).toEqual([1, 1]);
    expect(after[0]?.targets).toEqual(['mac']);
    expect(
      p.plan({ events: [], devices: [dev('mac')], notifyOn: 'allDevices', now: at(180) }),
      'only once',
    ).toEqual([]);
    // state survives a hand-over
    expect(JSON.parse(JSON.stringify(p.state))).toEqual(p.state);
  });
});
