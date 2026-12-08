// Notification planning: events from board changes -> merged, de-duplicated candidates (NotifyEngine.swift; see docs/ui-copy.md).
// Quiet hours are judged by the caller (it knows the zone): pass `quiet`. Text rendering is the host's.
import type { BoardState, CIResult } from './board';
import { makeNoticeEvent, hasFailure } from './notice';
import type { NoticeEntry, NoticeEvent } from './notice';
import { isMuted } from './prefs';
import type { Prefs } from './prefs';
import { stallTextEnglish } from './trainStatus';

export interface NotifiedStore {
  wasNotified(key: string): boolean;
  /** Epoch ms. */
  markNotified(key: string, at: number): void;
}

export class MemoryNotifiedStore implements NotifiedStore {
  private readonly keys = new Set<string>();
  wasNotified(key: string): boolean {
    return this.keys.has(key);
  }
  markNotified(key: string, _at: number): void {
    this.keys.add(key);
  }
}

/** What a holder carries across a hand-over (relay 6.1 `notify`). */
export interface NotifyState {
  readonly lastOutcome: Readonly<
    Record<string, { readonly sha: string; readonly outcome: CIResult['outcome'] }>
  >;
  readonly recent: Readonly<
    Record<string, { readonly at: number; readonly entries: readonly NoticeEntry[]; readonly id: string }>
  >;
  readonly runnerAlerted: readonly string[];
  readonly trainAlerted: readonly string[];
  readonly suppressed: { readonly pass: number; readonly fail: number };
  readonly wasMuted: boolean;
}

/** Seconds. */
export const MERGE_WINDOW = 120;

/** How many keys of each grow-only memory are kept: past it, the oldest keys that nothing on the board refers to any more are dropped. */
export const MAX_LAST_OUTCOMES = 500;
export const MAX_RUNNER_ALERTED = 100;

/** The keys to forget: oldest first (insertion order), never one in `live`, until at most `max` remain. */
function staleKeys(keys: Iterable<string>, live: ReadonlySet<string>, max: number): readonly string[] {
  const all = [...keys];
  const excess = all.length - max;
  return excess <= 0 ? [] : all.filter((k) => !live.has(k)).slice(0, excess);
}

const cmp = (a: string, b: string): number => (a < b ? -1 : a > b ? 1 : 0);
const secs = (ms: number): number => Math.floor(ms / 1000);

export class NotifyEngine {
  private lastOutcome = new Map<string, { sha: string; outcome: CIResult['outcome'] }>();
  private recent = new Map<string, { at: number; entries: readonly NoticeEntry[]; id: string }>();
  private runnerAlerted = new Set<string>();
  /** Merge train repos whose current stall was already announced; a repo leaves the set when it moves again, so the next stall is announced anew. */
  private trainAlerted = new Set<string>();
  private wasMuted = false;
  private suppressed = { pass: 0, fail: 0 };

  constructor(private readonly store: NotifiedStore) {}

  /**
   * Every candidate the board produced, with the preferences passed in (the holder passes all kinds on, no quiet hours, no mute: relay DESIGN 7.2).
   * Trackers advance whether or not a kind is switched off.
   */
  events(board: BoardState, now: number, prefs: Prefs, quiet = false): readonly NoticeEvent[] {
    const ci = this.ciNotices(board, now, prefs, quiet);
    const runners = this.runnerNotices(board, prefs);
    const stalls = this.trainNotices(board);
    return [...ci, ...(prefs.notifyRunnerQueue ? runners : []), ...(prefs.notifyTrainStall ? stalls : [])];
  }

  /** The notices a device shows itself: mute holds everything back (and counts it), quiet hours let only failures through. */
  evaluate(board: BoardState, now: number, prefs: Prefs, quiet: boolean): readonly NoticeEvent[] {
    const candidates = this.events(board, now, prefs, quiet);
    const muted = isMuted(prefs, now);
    const wasMuted = this.wasMuted;
    this.wasMuted = muted;
    if (muted) {
      this.suppressed = {
        pass: this.suppressed.pass + candidates.reduce((a, n) => a + n.passCount, 0),
        fail: this.suppressed.fail + candidates.reduce((a, n) => a + n.failCount, 0),
      };
      return [];
    }
    const summary = wasMuted ? this.muteSummary(now) : undefined;
    if (summary !== undefined) this.suppressed = { pass: 0, fail: 0 };
    return [
      ...(summary === undefined ? [] : [summary]),
      ...(quiet ? candidates.filter(hasFailure) : candidates),
    ];
  }

  /** "While paused: 2 passed, 1 failed" for what was held back, or undefined when nothing was. */
  muteSummary(now: number): NoticeEvent | undefined {
    return this.suppressed.pass + this.suppressed.fail > 0
      ? makeNoticeEvent({
          id: `summary-${secs(now)}`,
          kind: 'summary',
          passCount: this.suppressed.pass,
          failCount: this.suppressed.fail,
        })
      : undefined;
  }

  exportState(): NotifyState {
    return {
      lastOutcome: Object.fromEntries(this.lastOutcome),
      recent: Object.fromEntries(this.recent),
      runnerAlerted: [...this.runnerAlerted].sort(cmp),
      trainAlerted: [...this.trainAlerted].sort(cmp),
      suppressed: { ...this.suppressed },
      wasMuted: this.wasMuted,
    };
  }

  importState(s: NotifyState): void {
    this.lastOutcome = new Map(Object.entries(s.lastOutcome));
    this.recent = new Map(Object.entries(s.recent));
    this.runnerAlerted = new Set(s.runnerAlerted);
    this.trainAlerted = new Set(s.trainAlerted);
    this.suppressed = { ...s.suppressed };
    this.wasMuted = s.wasMuted;
  }

  // MARK: CI

  private ciNotices(board: BoardState, now: number, prefs: Prefs, quiet: boolean): readonly NoticeEvent[] {
    const fresh = new Map<string, NoticeEntry[]>();
    const add = (sk: string, e: NoticeEntry): void => {
      fresh.set(sk, [...(fresh.get(sk) ?? []), e]);
    };
    for (const r of board.results) {
      const prev = this.lastOutcome.get(r.key);
      this.lastOutcome.set(r.key, { sha: r.sha, outcome: r.outcome });
      const sameSHA = prev?.sha === r.sha;
      const justFinished = r.finishedAt !== undefined && (now - r.finishedAt) / 1000 < MERGE_WINDOW;
      const wasPending = sameSHA && prev?.outcome === 'pending';
      const duration =
        r.startedAt !== undefined && r.finishedAt !== undefined
          ? Math.max(0, (r.finishedAt - r.startedAt) / 1000)
          : undefined;
      const entry = (failed: boolean): NoticeEntry => ({
        key: r.key,
        label: r.label,
        short:
          r.label
            .split(' ')
            .filter((p) => p !== '')
            .pop() ?? '',
        failed,
        failedNames: r.failedNames,
        checkCount: r.checkCount,
        ...(duration === undefined ? {} : { duration }),
        session: r.sessionNames[0] ?? '',
        ...(r.prURL === undefined ? {} : { prURL: r.prURL }),
        ...(r.runURL === undefined ? {} : { runURL: r.runURL }),
        dedupeKey: `${r.key}:${r.sha}:${failed ? 'fail' : 'pass'}`,
      });
      if (r.outcome === 'failed') {
        const key = `${r.key}:${r.sha}:fail`;
        if (this.store.wasNotified(key)) continue;
        this.store.markNotified(key, now);
        if (!sameSHA && !justFinished) continue; // already failed before WaitBoard saw it
        if (!prefs.notifyCIFailed) continue;
        add(r.sessionKey, entry(true));
      } else if (r.outcome === 'passed') {
        const key = `${r.key}:${r.sha}:pass`;
        if (this.store.wasNotified(key)) continue;
        if (!(wasPending || (!sameSHA && justFinished))) {
          this.store.markNotified(key, now);
          continue;
        }
        if (!(prefs.ciScope === 'all' || prefs.markedTargets.includes(r.key))) continue;
        this.store.markNotified(key, now);
        if (!quiet && prefs.notifyCIDone) add(r.sessionKey, entry(false));
      }
    }
    const liveKeys = new Set(board.results.map((r) => r.key));
    for (const k of staleKeys(this.lastOutcome.keys(), liveKeys, MAX_LAST_OUTCOMES))
      this.lastOutcome.delete(k);
    this.recent = new Map([...this.recent].filter(([, v]) => (now - v.at) / 1000 < 300));
    const out: NoticeEvent[] = [];
    for (const sk of [...fresh.keys()].sort(cmp)) {
      const entries = fresh.get(sk) as NoticeEntry[];
      let all: readonly NoticeEntry[] = entries;
      let id = `ci-${sk}-${secs(now)}`;
      const r = this.recent.get(sk);
      if (r !== undefined && (now - r.at) / 1000 < MERGE_WINDOW) {
        all = [...r.entries, ...entries];
        id = r.id;
      }
      this.recent.set(sk, { at: now, entries: all, id });
      out.push(compose(sk, all, id));
    }
    return out;
  }

  // MARK: merge train

  /** One notice per stall. Quiet hours, pausing and the preference are applied by `evaluate`, like for the runner queue. */
  private trainNotices(board: BoardState): readonly NoticeEvent[] {
    const stalled = board.trainStatus.filter((r) => r.stalled);
    const ids = new Set(stalled.map((r) => r.id));
    this.trainAlerted = new Set([...this.trainAlerted].filter((id) => ids.has(id)));
    return stalled
      .filter((r) => {
        if (this.trainAlerted.has(r.id)) return false;
        this.trainAlerted.add(r.id);
        return true;
      })
      .map((r) =>
        makeNoticeEvent({
          id: `train-stalled-${r.id}`,
          kind: 'trainStalled',
          rowKey: r.id,
          passCount: 0,
          failCount: 0,
          trainName: r.name,
          stallText: r.stall === undefined ? '' : stallTextEnglish(r.stall),
          ...(r.stall === undefined ? {} : { stall: r.stall }),
        }),
      );
  }

  // MARK: runner queue

  private runnerNotices(board: BoardState, prefs: Prefs): readonly NoticeEvent[] {
    const out: NoticeEvent[] = [];
    const limit = prefs.runnerQueueMinutes * 60;
    const liveGroups = new Set(board.runners.map((g) => g.id));
    for (const id of staleKeys(this.runnerAlerted, liveGroups, MAX_RUNNER_ALERTED))
      this.runnerAlerted.delete(id);
    for (const g of board.runners) {
      if (g.queued > 0 && g.oldestWait >= limit) {
        if (!this.runnerAlerted.has(g.id)) {
          this.runnerAlerted.add(g.id);
          out.push(
            makeNoticeEvent({
              id: `runner-${g.id}`,
              kind: 'runnerQueue',
              rowKey: g.id,
              passCount: 0,
              failCount: 0,
              groupName: runnerGroupName(g),
              queued: g.queued,
              oldestWait: g.oldestWait,
              thresholdMinutes: prefs.runnerQueueMinutes,
            }),
          );
        }
      } else if (g.queued === 0) {
        this.runnerAlerted.delete(g.id);
      }
    }
    return out;
  }
}

/** "Acme · x64" (a queue-only row, whose runners are unreadable: "Acme · Queued"): what Swift's `RunnerGroupRow.name` held, in English for wire v1. */
const runnerGroupName = (g: BoardState['runners'][number]): string =>
  `${g.org} · ${g.arch === '' ? 'Queued' : g.arch}`;

function compose(sk: string, entries: readonly NoticeEntry[], id: string): NoticeEvent {
  const fails = entries.filter((e) => e.failed).length;
  const passes = entries.length - fails;
  const kind = entries.length === 1 ? (fails === 1 ? 'ciFailed' : 'ciPassed') : 'ciMixed';
  const only = entries.length === 1 ? entries[0] : undefined;
  return makeNoticeEvent({
    id,
    kind,
    passCount: passes,
    failCount: fails,
    entries,
    sessionKey: sk,
    dedupeKeys: entries.map((e) => e.dedupeKey),
    ...(only === undefined ? {} : { rowKey: only.key }),
  });
}
