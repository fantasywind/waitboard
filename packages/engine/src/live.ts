// When a Live Activity starts, updates and ends, decided by the holder (LiveActivityState.swift `LiveSummary` and `LiveStagePlanner`; relay DESIGN 7.5).
// One summary card for every CI the user turned "Notify me when done" on for (plan A): at most `LIVE_MAX_ROWS` rows, failed first, then the soonest to
// finish, then queued, a passed one last. A CI that is over stays `LIVE_ROW_LINGER_MS` on the card and the card ends when every row has had that time. Updates are throttled
// so a poll every 15 s does not become a push every 15 s.
import type { BoardState, CIRow } from './board';
import { isCheckComplete } from './checkQuery';
import type { DevicePrefs } from './prefs';

export type LiveStage = 'start' | 'update' | 'end';
export type LivePhase = 'queued' | 'running' | 'passed' | 'failed';

/**
 * One CI of the card (Swift `LiveRow`). Structured, not prose: the widget words it in the language of the phone. Only what the board knows is carried: an
 * absent field is not shown, nothing is guessed. Times are epoch ms; the wire writes them as dates.
 */
export interface LiveRow {
  readonly rowId: string;
  readonly repo: string;
  readonly ref: string;
  readonly phase: LivePhase;
  readonly done: number;
  readonly total: number;
  /** When a running CI is expected to be done, whole minutes. */
  readonly etaAt?: number;
  readonly failedName?: string;
  readonly failedCount: number;
  /** Architecture of the runner a queued CI waits for, and since when it has waited (epoch ms, to the nearest whole minute; the widget counts the time on its own). */
  readonly runner?: string;
  readonly queuedSince?: number;
  /** Rides the merge train (the board has no position number). */
  readonly train: boolean;
  readonly url?: string;
  /** When it was first seen over; the card drops the row `LIVE_ROW_LINGER_MS` later. */
  readonly finishedAt?: number;
}

/** The sealed body of a live event (Swift `LiveActivityState`, wire v1, body version 2). Times are epoch ms; the wire writes them as dates. */
export interface LiveActivityState {
  /** Marks the body as a live state: the clear `live` field of a post is the relay's and is never what decides. */
  readonly type: 'live';
  readonly v: 2;
  readonly rows: readonly LiveRow[];
  /** How many CIs are still waiting, the hidden ones included. */
  readonly waiting: number;
  readonly fastestEtaAt?: number;
  readonly startedAt: number;
  readonly updatedAt: number;
}

/** What the planner remembers about the running activity. Not part of the handoff: a new holder starts the planner from nothing. */
export interface LiveTrack {
  /** Opaque, shows nothing about the row: `live-` + the start time in base 36. It is the collapse id of every stage of this activity. */
  readonly liveId: string;
  /** The last state that was pushed. */
  readonly state: LiveActivityState;
  /** Every CI the holder follows, the ones that do not fit on the card (`LIVE_MAX_ROWS`) included. Never sealed or pushed: only the card's rows are. */
  readonly tracked: readonly LiveRow[];
  /** Epoch ms of the last push, start included. */
  readonly pushedAt: number;
  /**
   * The phones (device ids, sorted) that were sent this activity's `start`; a phone that joins later is sent one too. Absent: not known (a handoff of a build
   * that did not write it, or an activity found after a handoff with no memory): every phone then counts as started.
   */
  readonly started?: readonly string[];
}

/**
 * What a handoff carries about the activity (relay 6.1 addition, `liveSummary`). Present with no `track`: the previous holder knew and had no activity running.
 * Absent (a handoff of an older build): not known.
 */
export interface LiveHandoff {
  readonly track?: LiveTrack;
}

export interface LiveStep {
  readonly stage: LiveStage;
  readonly liveId: string;
  readonly state: LiveActivityState;
}

/** Updates are at most this far apart (the first update comes this long after the start). Starts and ends are never held back. */
export const LIVE_UPDATE_MIN_MS = 60_000;
export const LIVE_MAX_ROWS = 4;
/** How many CIs the holder follows at most (the card shows `LIVE_MAX_ROWS` of them). */
export const LIVE_MAX_TRACKED = 32;
/** How long a finished CI stays on the card. */
export const LIVE_ROW_LINGER_MS = 300_000;

/** Limits in UTF-8 bytes, so four rows of any text seal below the 4 KB APNs limit even uncompressed (Swift LiveStateOpenerTests measures it). */
const MAX_REPO = 32;
const MAX_REF = 24;
const MAX_NAME = 24;
const MAX_RUNNER = 16;
const MAX_URL = 100;
const MAX_KEY = 64;

export const isFinalPhase = (p: LivePhase): boolean => p === 'passed' || p === 'failed';
const isFinalRow = (r: LiveRow): boolean => isFinalPhase(r.phase);

const utf8Width = (cp: number): number => (cp < 0x80 ? 1 : cp < 0x800 ? 2 : cp < 0x10000 ? 3 : 4);
function utf8Bytes(s: string): readonly number[] {
  const out: number[] = [];
  for (const c of s) {
    const cp = c.codePointAt(0) ?? 0;
    if (cp < 0x80) out.push(cp);
    else if (cp < 0x800) out.push(0xc0 | (cp >> 6), 0x80 | (cp & 0x3f));
    else if (cp < 0x10000) out.push(0xe0 | (cp >> 12), 0x80 | ((cp >> 6) & 0x3f), 0x80 | (cp & 0x3f));
    else
      out.push(0xf0 | (cp >> 18), 0x80 | ((cp >> 12) & 0x3f), 0x80 | ((cp >> 6) & 0x3f), 0x80 | (cp & 0x3f));
  }
  return out;
}
const utf8Length = (s: string): number => [...s].reduce((n, c) => n + utf8Width(c.codePointAt(0) ?? 0), 0);

const MARK = /\p{M}/u;
const PICTOGRAPH = /\p{Extended_Pictographic}/u;
const isRegionalIndicator = (cp: number): boolean => cp >= 0x1f1e6 && cp <= 0x1f1ff;

/**
 * Splits text into clusters a reader sees as one character, without `Intl.Segmenter` (the engine runs where `Intl` is not there): a code point with the marks that
 * follow it, an emoji with its modifiers and zero-width-joined parts, a pair of regional indicators (a flag). Swift cuts by `Character`, which follows the full
 * Unicode rules; on rare scripts the two can put a cut at another place, and both stay valid and within the byte limit.
 */
export function textClusters(s: string): readonly string[] {
  const cps = Array.from(s);
  const out: string[] = [];
  let i = 0;
  while (i < cps.length) {
    let c = cps[i++] as string;
    if (
      isRegionalIndicator(c.codePointAt(0) ?? 0) &&
      i < cps.length &&
      isRegionalIndicator((cps[i] as string).codePointAt(0) ?? 0)
    )
      c += cps[i++] as string;
    while (i < cps.length) {
      const n = cps[i] as string;
      const cp = n.codePointAt(0) ?? 0;
      if (cp === 0x200d) {
        c += n;
        i++;
        if (i < cps.length && PICTOGRAPH.test(cps[i] as string)) c += cps[i++] as string;
      } else if (MARK.test(n) || (cp >= 0x1f3fb && cp <= 0x1f3ff) || (cp >= 0xe0020 && cp <= 0xe007f)) {
        c += n;
        i++;
      } else break;
    }
    out.push(c);
  }
  return out;
}

/** At most `n` UTF-8 bytes (cut between clusters, like the Swift twin), the last character "…" when it was cut. */
export function cutText(s: string, n: number): string {
  if (utf8Length(s) <= n) return s;
  let out = '';
  let bytes = 0;
  for (const c of textClusters(s)) {
    const w = utf8Length(c);
    if (bytes + w > n - 3) break;
    out += c;
    bytes += w;
  }
  return `${out}…`;
}

function takeBytes(s: string, n: number): string {
  let out = '';
  let bytes = 0;
  for (const c of s) {
    const w = utf8Width(c.codePointAt(0) ?? 0);
    if (bytes + w > n) break;
    out += c;
    bytes += w;
  }
  return out;
}

/** The id a row has on the card: itself, or for a long one (a branch name) its start and the FNV-1a hash of all of it, so two long ids stay apart. */
export function liveRowKey(id: string): string {
  if (utf8Length(id) <= MAX_KEY) return id;
  let h = 0x811c9dc5;
  for (const b of utf8Bytes(id)) h = Math.imul(h ^ b, 0x01000193) >>> 0;
  return `${takeBytes(id, MAX_KEY - 12)}~${h.toString(16).padStart(8, '0')}`;
}

/** `CIRow.title` is "repo · #PR" or "repo · branch". */
function repoAndRef(title: string): { readonly repo: string; readonly ref: string } {
  const parts = title.split(' · ');
  return { repo: parts[0] ?? title, ref: parts[1] ?? '' };
}

/** When a CI began to wait, to the nearest whole minute: the same for every poll while it waits (Swift twin: `LiveSummary.queuedSince`). */
export const liveQueuedSince = (now: number, waitedSeconds: number): number =>
  Math.floor((Math.round(now) - Math.round(waitedSeconds * 1000) + 30_000) / 60_000) * 60_000;

export function liveRowOf(
  row: CIRow,
  board: BoardState,
  now: number,
  hosts: readonly string[] = [],
): LiveRow {
  const failed = row.checks.filter((c) => c.status === 'fail').map((c) => c.name);
  const active = row.checks.some((c) => !isCheckComplete(c.status));
  const phase: LivePhase =
    row.tone === 'fail' || (!active && failed.length > 0)
      ? 'failed'
      : (!active && row.checks.length > 0) || row.tone === 'pass'
        ? 'passed'
        : row.tone === 'queue'
          ? 'queued'
          : 'running';
  const { repo, ref } = repoAndRef(row.title);
  const final = isFinalPhase(phase);
  const etaAt =
    phase === 'running' && row.etaSeconds !== undefined
      ? Math.floor((now + row.etaSeconds * 1000 + 30_000) / 60_000) * 60_000
      : undefined;
  const url = livePRURL(row.prURL, hosts);
  return {
    rowId: liveRowKey(row.id),
    repo: cutText(repo, MAX_REPO),
    ref: cutText(ref, MAX_REF),
    phase,
    done: row.checks.filter((c) => c.status === 'pass').length,
    total: row.checks.length,
    ...(etaAt === undefined ? {} : { etaAt }),
    ...(phase === 'failed' && failed[0] !== undefined ? { failedName: cutText(failed[0], MAX_NAME) } : {}),
    failedCount: phase === 'failed' ? failed.length : 0,
    ...(phase === 'queued' && row.runnerLabel !== undefined
      ? { runner: cutText(row.runnerLabel, MAX_RUNNER) }
      : {}),
    ...(phase === 'queued' && row.waitedSeconds !== undefined
      ? { queuedSince: liveQueuedSince(now, row.waitedSeconds) }
      : {}),
    train: board.train.some((t) => t.id === row.id && t.position === 'boarded'),
    ...(url === undefined ? {} : { url }),
    ...(final ? { finishedAt: now } : {}),
  };
}

/**
 * The PR page a row opens, or undefined: `https` (any case), a host that is `github.com` or one of `hosts` (the GitHub Enterprise hosts, lower case), port 443 or none,
 * no credentials, a `/pull/` path, no whitespace or control character, at most `MAX_URL` UTF-8 bytes. The holder drops anything else and the widget checks again, so a
 * state that comes through the relay can not make the lock screen open `waitboard://`, `javascript:`, plain http or another site. Swift twin: `LiveSummary.prURL`.
 */
export function livePRURL(text: string | undefined, hosts: readonly string[] = []): string | undefined {
  if (text === undefined || utf8Length(text) > MAX_URL) return undefined;
  for (let i = 0; i < text.length; i++) {
    const c = text.charCodeAt(i);
    if (c <= 0x20 || c === 0x7f) return undefined;
  }
  if (text.length <= 8 || text.slice(0, 8).toLowerCase() !== 'https://') return undefined;
  const rest = text.slice(8);
  const slash = rest.search(/[/?#]/);
  if (slash < 0 || rest[slash] !== '/') return undefined;
  let host = rest.slice(0, slash);
  if (host.endsWith(':443')) host = host.slice(0, -4);
  // ASCII only, no credentials, no other port
  if (host === '' || /[^!-~]|[@:]/.test(host)) return undefined;
  const name = host.toLowerCase();
  if (name !== 'github.com' && !hosts.includes(name)) return undefined;
  const path = rest.slice(slash).split(/[?#]/, 1)[0] ?? '';
  return path.includes('/pull/') ? text : undefined;
}

/** The hosts the card may link to besides github.com: the host of a GitHub Enterprise API base (`https://ghe.example/api/v3`, or `https://api.ghe.example`) and its web host. */
export function liveHostsOf(githubAPI: string): readonly string[] {
  const m = /^https:\/\/([^/:?#@]+)/i.exec(githubAPI);
  const host = m?.[1]?.toLowerCase();
  if (host === undefined || host === 'api.github.com') return [];
  return host.startsWith('api.') ? [host, host.slice(4)] : [host];
}

/**
 * Failed first, then the running (the soonest first, one with no estimate after those that have one), then the queued; a passed one comes last and has a place only
 * when the others leave one, so four results that linger for five minutes never hide a CI that is still running.
 */
function rank(r: LiveRow): number {
  switch (r.phase) {
    case 'failed':
      return 0;
    case 'running':
      return r.etaAt === undefined ? 2 : 1;
    case 'queued':
      return 3;
    case 'passed':
      return 4;
  }
}

export function liveRowOrder(a: LiveRow, b: LiveRow): number {
  if (rank(a) !== rank(b)) return rank(a) - rank(b);
  if (a.etaAt !== undefined && b.etaAt !== undefined && a.etaAt !== b.etaAt) return a.etaAt - b.etaAt;
  const ra = a.total - a.done;
  const rb = b.total - b.done;
  if (ra !== rb) return ra - rb;
  return compareUtf8(a.rowId, b.rowId);
}

/** By UTF-8 bytes, which is by code point (a plain `<` on strings is by UTF-16 units and puts a character above U+FFFF before U+E000...U+FFFF; the Swift twin compares UTF-8). */
export function compareUtf8(a: string, b: string): number {
  const x = Array.from(a, (c) => c.codePointAt(0) ?? 0);
  const y = Array.from(b, (c) => c.codePointAt(0) ?? 0);
  for (let i = 0; i < Math.min(x.length, y.length); i++)
    if (x[i] !== y[i]) return (x[i] as number) - (y[i] as number);
  return x.length - y.length;
}

export interface LiveAdvance {
  readonly state: LiveActivityState;
  /** Every CI followed after this board (empty when the card ended). */
  readonly tracked: readonly LiveRow[];
  /** Every row has had its time: the card closes with `state`, which still lists the results. */
  readonly ended: boolean;
}

/**
 * The card after this board (`prev`: what it showed, null for none). `tracked` is every CI the holder follows, the ones that do not fit on the card included
 * (null: the rows of `prev`, which is all an activity that is not the holder's knows). A CI beyond the fourth is followed all the same: when it fails it takes a place
 * at the top, and a result that was pushed off the card is still there once there is room. null: nothing to show (no card, and none to start).
 */
export function advanceLive(
  prev: LiveActivityState | null,
  tracked: readonly LiveRow[] | null | undefined,
  board: BoardState,
  now: number,
  hosts: readonly string[] = [],
): LiveAdvance | null {
  const known = tracked ?? prev?.rows ?? [];
  const knownIds = new Set(known.map((r) => r.rowId));
  const rows: LiveRow[] = known.map((t) => {
    if (isFinalRow(t)) return t;
    const row = board.ci.find((r) => liveRowKey(r.id) === t.rowId);
    if (row !== undefined) return liveRowOf(row, board, now, hosts);
    // gone from the board: the result list tells how it ended; without one it just closes as passed
    const res = board.results.find((r) => liveRowKey(r.key) === t.rowId);
    const phase: LivePhase = res?.outcome === 'failed' ? 'failed' : 'passed';
    const { etaAt: _e, runner: _r, queuedSince: _w, failedName: _f, ...rest } = t;
    const name = res?.failedNames[0];
    return {
      ...rest,
      phase,
      done: phase === 'passed' ? t.total : t.done,
      failedCount: res?.failedNames.length ?? 0,
      ...(name === undefined ? {} : { failedName: cutText(name, MAX_NAME) }),
      finishedAt: now,
    };
  });
  const kept = rows.filter((r) => !(isFinalRow(r) && now - (r.finishedAt ?? now) >= LIVE_ROW_LINGER_MS));
  for (const r of board.ci) {
    if (kept.length >= LIVE_MAX_TRACKED) break;
    if (!r.notifyOn || (r.tone !== 'run' && r.tone !== 'queue') || knownIds.has(liveRowKey(r.id))) continue;
    const x = liveRowOf(r, board, now, hosts);
    if (!isFinalRow(x)) kept.push(x);
  }
  if (kept.length === 0) {
    if (prev === null || prev.rows.length === 0) return null;
    // everything is over and has had its time: the card closes listing the results (the newest knowledge of them, not what was last pushed)
    const results = [...rows].sort(liveRowOrder).slice(0, LIVE_MAX_ROWS);
    const state: LiveActivityState = {
      type: 'live',
      v: 2,
      rows: results.length === 0 ? prev.rows : results,
      waiting: 0,
      startedAt: prev.startedAt,
      updatedAt: now,
    };
    return { state, tracked: [], ended: true };
  }
  const active = kept.filter((r) => !isFinalRow(r));
  const etas = active.flatMap((r) => (r.etaAt === undefined ? [] : [r.etaAt]));
  const fastest = etas.length === 0 ? undefined : Math.min(...etas);
  const shown = [...kept].sort(liveRowOrder).slice(0, LIVE_MAX_ROWS);
  return {
    state: {
      type: 'live',
      v: 2,
      rows: shown,
      waiting: active.length,
      ...(fastest === undefined ? {} : { fastestEtaAt: fastest }),
      startedAt: prev?.startedAt ?? now,
      updatedAt: now,
    },
    tracked: kept,
    ended: false,
  };
}

/** What changed enough to be worth a push: everything but the clock. */
export function sameContent(a: LiveActivityState, b: LiveActivityState): boolean {
  return (
    a.waiting === b.waiting &&
    a.fastestEtaAt === b.fastestEtaAt &&
    a.rows.length === b.rows.length &&
    a.rows.every((r, i) => JSON.stringify(sortedKeys(r)) === JSON.stringify(sortedKeys(b.rows[i] as LiveRow)))
  );
}

const sortedKeys = (r: LiveRow): readonly (readonly [string, unknown])[] =>
  Object.entries(r).sort(([x], [y]) => (x < y ? -1 : x > y ? 1 : 0));

export class LivePlanner {
  /** `hosts`: GitHub Enterprise hosts a row may link to besides github.com (lower case). */
  constructor(private readonly hosts: readonly string[] = []) {}
  private current: LiveTrack | null = null;
  /** False after a handoff that did not say whether an activity runs: the first card seen is then continued with an update, not started. */
  private known = true;

  get track(): LiveTrack | null {
    return this.current;
  }

  get isKnown(): boolean {
    return this.known;
  }

  /** Restores what `track` returned (the agent keeps it between instances). */
  restore(t: LiveTrack | null): void {
    this.current = t;
    this.known = true;
  }

  /** Takes over from the previous holder; `undefined` (a handoff of an older build, which has no `liveSummary`) means the previous holder's activity is not known. */
  restoreHandoff(h: LiveHandoff | undefined): void {
    this.current = h?.track ?? null;
    this.known = h !== undefined;
  }

  reset(): void {
    this.current = null;
    this.known = true;
  }

  /** The next step for this board, or null for nothing to send. Advances its own memory only for a step it returns. */
  plan(board: BoardState, now: number): LiveStep | null {
    const cur = this.current;
    if (cur === null) {
      const wasKnown = this.known;
      // not knowing is settled by the first look: a card found now is taken to be the previous holder's activity
      this.known = true;
      // a CI that is already over when it is first seen is not worth an activity (`advanceLive` only takes in one that runs or waits)
      const first = advanceLive(null, null, board, now, this.hosts);
      if (first === null || first.ended) return null;
      const liveId = `live-${now.toString(36)}`;
      this.current = {
        liveId,
        state: first.state,
        tracked: first.tracked,
        pushedAt: now,
        ...(wasKnown ? { started: [] } : {}),
      };
      // an update goes only to phones that registered an activity token, so a phone that has no activity of this card gets nothing from it
      return { stage: wasKnown ? 'start' : 'update', liveId, state: first.state };
    }
    // the widget accepts a state only if `updatedAt` is strictly greater than the one it shows, and the wire keeps whole seconds
    const stamp = Math.max(now, (Math.floor(cur.state.updatedAt / 1000) + 1) * 1000);
    const next = advanceLive(cur.state, cur.tracked, board, stamp, this.hosts);
    if (next === null) {
      this.current = null;
      return null;
    }
    if (next.ended) {
      this.current = null;
      return { stage: 'end', liveId: cur.liveId, state: next.state };
    }
    if (sameContent(next.state, cur.state) || now - cur.pushedAt < LIVE_UPDATE_MIN_MS) {
      // nothing to send, but what the board says about the CIs that are not on the card is kept (a result that came in while hidden has its time from now)
      this.current = { ...cur, tracked: next.tracked };
      return null;
    }
    this.current = {
      liveId: cur.liveId,
      state: next.state,
      tracked: next.tracked,
      pushedAt: now,
      ...(cur.started === undefined ? {} : { started: cur.started }),
    };
    return { stage: 'update', liveId: cur.liveId, state: next.state };
  }

  /**
   * What each of `targets` is sent for `step` (null: nothing planned this round). A phone that was never sent this activity's `start` (it joined, or published
   * its key, while the activity ran) gets the current card as a `start` instead of an `update` (an update goes only to a phone that has an activity), also when
   * nothing else is planned. An `end` goes to everyone. Advances the memory of who was sent a start, so a round that did not reach the relay is rolled back with
   * `restore`.
   */
  deliveries(step: LiveStep | null, targets: readonly string[]): readonly LiveDelivery[] {
    if (step !== null && step.stage === 'end') return targets.map((target) => ({ target, step }));
    const cur = this.current;
    if (cur === null) return [];
    const started = cur.started;
    const has = (t: string): boolean => started === undefined || started.includes(t);
    const out = targets.flatMap((target): readonly LiveDelivery[] => {
      if (step !== null)
        return [
          { target, step: step.stage === 'update' && !has(target) ? { ...step, stage: 'start' } : step },
        ];
      return has(target) ? [] : [{ target, step: { stage: 'start', liveId: cur.liveId, state: cur.state } }];
    });
    if (out.length > 0)
      this.current = {
        ...cur,
        started: [...new Set([...(started ?? []), ...out.map((d) => d.target)])].sort(),
      };
    return out;
  }
}

/** What one phone is sent: the planned step, with its stage turned into `start` for a phone that was never sent this activity's start. */
export interface LiveDelivery {
  readonly target: string;
  readonly step: LiveStep;
}

export interface LiveDevice {
  readonly id: string;
  readonly isHuman: boolean;
  /** Only iPhones can show a Live Activity. */
  readonly isPhone?: boolean;
  readonly prefs: DevicePrefs;
}

/**
 * The devices that get a live stage: iPhones of the user that have "notify when done" on and are not muted, never the holder itself (an iPhone that holds
 * draws its own activity). Quiet hours do not apply: the activity makes no sound and the lock screen is where one looks for it.
 */
export function liveTargets(
  devices: readonly LiveDevice[],
  holderId: string,
  now: number,
): readonly string[] {
  return devices
    .filter(
      (d) =>
        d.isHuman &&
        d.isPhone === true &&
        d.id !== holderId &&
        d.prefs.notifyCIDone &&
        !(d.prefs.mutedUntil !== undefined && d.prefs.mutedUntil > now),
    )
    .map((d) => d.id)
    .sort();
}

/** One planned post: the holder seals `state` as the event body and sends `stage` in clear (relay DESIGN 7.2). */
export interface PlannedLive {
  readonly stage: LiveStage;
  readonly collapseId: string;
  /** Together with the collapse id they make the event id; unique per stage and clock tick, shows nothing about the row. */
  readonly dedupeKeys: readonly string[];
  readonly state: LiveActivityState;
  readonly targets: readonly string[];
}

export const plannedLive = (step: LiveStep, targets: readonly string[]): PlannedLive => ({
  stage: step.stage,
  collapseId: step.liveId,
  dedupeKeys: [`${step.liveId}:${step.stage}:${step.state.updatedAt}`],
  state: step.state,
  targets,
});
