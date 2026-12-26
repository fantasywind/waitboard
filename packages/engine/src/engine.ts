// The coordinator (Engine.swift): loads sessions, polls GitHub in phases, keeps the latest snapshots and builds the board.
// The host drives `tick()`; the engine owns no timers. One call runs at a time (calls queue up), so the phases never interleave.
import {
  backfillBudget,
  backfillListPath,
  backfillOverlaps,
  backfillTake,
  BACKFILL_LIST_AGAIN,
  BACKFILL_PACE,
} from './backfill';
import {
  dueQueueRepos,
  fetchActionJobs,
  fetchActionRunners,
  isQueued,
  isSelfHosted,
  parseActionJobs,
  runnerArch,
  EMPTY_QUEUE,
  vanishedIDs,
} from './actions';
import type { ActionJob, ActionRunner, QueueSnapshot } from './actions';
import { buildBoard, firstPRNumber, latestTrainComment, trackedSessions } from './boardBuilder';
import type { BoardState } from './board';
import { buildCheckQuery, parseCheckData, targetKey, unfinishedChecks } from './checkQuery';
import type { CheckSnapshot, CheckTarget } from './checkQuery';
import { DeliveryPlanner } from './delivery';
import type { PlannedEvent, PlannerDevice } from './delivery';
import { trackerFromWire, trackerToWire } from './engineState';
import type { EngineState, EngineView } from './engineState';
import { LivePlanner, liveHostsOf, liveTargets, plannedLive } from './live';
import type { LiveDevice, LiveStage, LiveStep, LiveTrack, PlannedLive } from './live';
import { GitHubClient, UsageMeter, pollInterval, quotaOf } from './github';
import type { CategoryUsage, GitHubFailure, QuotaInfo, RateInfo, RequestRecord } from './github';
import { findGaps, GAP_THRESHOLD, shouldRecord } from './gantt';
import type { GanttJob, RunnerHistory } from './history';
import { makeRunnerHistory } from './history';
import { HistoryStore } from './historyStore';
import { asInt, asObject, asString, objectsOf } from './json';
import type { NoticeEvent } from './notice';
import { NotifyEngine } from './notify';
import type { HostPorts } from './ports';
import { defaultDevicePrefs, defaultPrefs, inQuietHours, isRunnerArchHidden } from './prefs';
import type { DevicePrefs, NotifyOn, Prefs, SharedPrefs } from './prefs';
import { compareRepos, repoFromSlug, repoSlug } from './repo';
import type { GitContext, RepoRef } from './repo';
import { prKey, RunTracker } from './runTracker';
import type { TrackerScope } from './runTracker';
import { sessionPRRefs } from './session';
import type { Session } from './session';
import { effectiveTrains, trainConfigFromContents, trainLabels } from './train';
import type { TrainConfig } from './train';
import type { TrainData } from './trainData';
import { trustedTrainAuthors } from './trainAuthors';
import { fetchTrain, isTrainDue } from './trainFetcher';
import { trainStatusRows, waitTrainOf } from './trainStatus';
import { HourlyUsageLogger } from './usageLog';
import { attempt, isoOf, poolAttempt, unwrap } from './util';
import { mergeSources } from './watch';
import { decodePayload, EngineSchemaError, encodePayload, payload } from './wire/v1';
import type { Payload, PayloadBodies, PayloadType } from './wire/v1';
import type { EngineMode, WatchInput } from './watch';
import { WAIT_STATE_VERSION, waitRepoRef } from './wait';
import type { WaitQuota, WaitRequest, WaitState } from './wait';

export interface EngineInit {
  /** `https://api.github.com`. */
  readonly githubAPI: string;
  readonly mode: EngineMode;
  /** `everyRound`: the state is written to KV after each tick and read back by `createEngine`. */
  readonly checkpoint: 'none' | 'everyRound';
}

export interface TickResult {
  readonly polled: 'none' | 'board' | 'waitersOnly';
  readonly viewChanged: boolean;
  /** Holder: raw candidates (open prefs). Standalone and degraded: the notices this device shows (its prefs, quiet hours and mute applied). */
  readonly events: readonly NoticeEvent[];
  /** Epoch ms; also passed to `scheduler.wakeAt`. */
  readonly nextWakeAt: number;
  readonly requests: readonly RequestRecord[];
}

export interface UsageStats {
  readonly graphqlPointsHour: number;
  readonly restCallsHour: number;
  readonly byCategory: readonly CategoryUsage[];
  readonly rest: RateInfo | null;
  readonly graphql: RateInfo | null;
  readonly quotaLow: boolean;
  /** The `usage.log` line for the hour that ended since the last tick; the host appends it. */
  readonly hourLine?: string;
}

export interface Engine {
  setMode(mode: EngineMode): void;
  setFence(fence: (() => boolean) | null): void;
  setPrefs(p: { readonly shared: SharedPrefs; readonly device: DevicePrefs }): void;
  setSources(s: WatchInput): void;
  setWaiters(local: readonly WaitRequest[], remote: readonly WaitRequest[]): void;
  setDemand(external: boolean): void;
  seenFailures(keys: readonly string[]): void;

  tick(): Promise<TickResult>;
  pollNow(scope: TrackerScope): Promise<TickResult>;

  board(): BoardState;
  waitState(): WaitState;
  view(): Payload<'view'>;
  usage(): UsageStats;
  /** The account quota for a screen; null until GitHub has answered. A follower returns the holder's. */
  quota(): QuotaInfo | null;
  nextIntervalMs(): number;
  runnerCatalog(): readonly { readonly org: string; readonly archs: readonly string[] }[];

  applyView(p: Payload<'view'>): void;
  exportHandoff(): Payload<'handoff'>;
  importHandoff(p: Payload<'handoff'>): void;
  localNotices(): readonly NoticeEvent[];
  planDeliveries(devices: readonly PlannerDevice[], notifyOn: NotifyOn): readonly PlannedEvent[];
  markDelivered(eventId: string): Promise<boolean>;
  /**
   * Holder: the Live Activity stage this board calls for (start, update or end), sealed by the host as an event with `live` set. At most one per stage per call (a
   * phone that was never sent the activity's start gets a `start` while the others get the update); none
   * when nothing changed enough, when the update throttle holds it back, or when no iPhone of the user wants it (`holderId` never counts).
   */
  planLive(devices: readonly LiveDevice[], holderId: string): readonly PlannedLive[];
  /** What the live planner remembers; a host that is recreated between rounds (the cloud agent) keeps it next to its other state. */
  liveTrack(): LiveTrack | null;
  restoreLiveTrack(t: LiveTrack | null): void;
}

const DAY = 86_400_000;

/** Payloads cross the engine boundary as objects; a schema number this engine does not know is rejected here, the shape was checked by `decodePayload`. */
function checked<T extends PayloadType>(type: T, p: Payload<T>): PayloadBodies[T] {
  if (p.schema !== 1) throw new EngineSchemaError(type, '$.schema', `unsupported schema ${String(p.schema)}`);
  return p.body;
}
const CHECKPOINT_KEY = 'engine/state';
const CHUNK = 100_000;
/** Each organization's runner list is fetched at most this often (seconds). */
const RUNNERS_EVERY = 30;
/** How often the targets of `waitboard wait` are looked at between board polls (seconds). */
export const WAITER_EVERY = 30;

const cmp = (a: string, b: string): number => (a < b ? -1 : a > b ? 1 : 0);
const sorted = (xs: Iterable<string>): readonly string[] => [...xs].sort(cmp);
const recordOf = <V>(m: ReadonlyMap<string, V>): Readonly<Record<string, V>> =>
  Object.fromEntries([...m].sort(([a], [b]) => cmp(a, b)));
const opt = <K extends string, V>(key: K, v: V | undefined): { readonly [P in K]?: V } =>
  (v === undefined ? {} : { [key]: v }) as { readonly [P in K]?: V };
const targetOf = (s: CheckSnapshot): string =>
  s.target.kind === 'pr' ? prKey(repoSlug(s.target.repo), s.target.number) : targetKey(s.target);
const snapshotKey = (s: CheckSnapshot): string => targetKey(s.target);

interface BackfillRun {
  readonly repo: RepoRef;
  readonly id: number;
  readonly workflow: string;
  readonly branch: string;
  readonly createdAt: number;
}

/** Epoch ms to seconds for the quota shape of state.json. */
const quota = (r: RateInfo | null): WaitQuota | undefined =>
  r === null ? undefined : { limit: r.limit, remaining: r.remaining, ...opt('resetAt', r.resetAt) };

export async function createEngine(ports: HostPorts, init: EngineInit): Promise<Engine> {
  const now = ports.clock.now();
  const history = await HistoryStore.open(ports.series, () => ports.clock.now(), now - 30 * DAY);
  const meter = await UsageMeter.create(ports.series, now);
  const engine = new EngineImpl(ports, init, history, meter);
  if (init.checkpoint === 'everyRound') await engine.restore();
  return engine;
}

class EngineImpl implements Engine {
  private readonly client: GitHubClient;
  private readonly tracker = new RunTracker();
  private readonly notify: NotifyEngine;
  private readonly planner: DeliveryPlanner;
  private readonly livePlanner: LivePlanner;
  private readonly logger: HourlyUsageLogger;
  private requests: RequestRecord[] = [];

  private mode: EngineMode;
  private fence: (() => boolean) | null = null;
  private externalDemand = false;
  private seen = new Set<string>();
  private prefs: Prefs = defaultPrefs();
  private shared: SharedPrefs | null = null;
  private device: DevicePrefs = defaultDevicePrefs();
  private input: WatchInput = { manifests: [] };
  private load: { readonly sessions: readonly Session[]; readonly total: number; readonly failures: number } =
    { sessions: [], total: 0, failures: 0 };
  private allContexts: Readonly<Record<string, GitContext>> = {};
  private waiters: readonly WaitRequest[] = [];

  private discoveredTrains = new Map<string, { readonly config?: TrainConfig; readonly at: number }>();
  private knownArchs = new Map<string, ReadonlySet<string>>();
  private snapshots = new Map<string, CheckSnapshot>();
  private closedPRs = new Map<string, CheckTarget>();
  private trainSnapshots: readonly CheckSnapshot[] = [];
  private trainData = new Map<string, TrainData>();
  private trainAskedAt = new Map<string, number>();
  private queue: QueueSnapshot = EMPTY_QUEUE;
  private failure: GitHubFailure | undefined;
  private lastOK: number | undefined;
  private knownJobs = new Map<number, ActionJob>();
  private deadRepos = new Map<string, RepoRef>();
  private runnerOrgsGone = new Set<string>();
  private polledAt: number | undefined;
  private waiterPolledAt: number | undefined;
  private lastCounts = new Map<
    string,
    { readonly at: number; readonly online: number; readonly busy: number }
  >();
  private queueRepos: readonly RepoRef[] = [];
  private queueAskedAt = new Map<string, number>();
  private runnersAskedAt = new Map<string, number>();
  private pendingRuns: readonly BackfillRun[] = [];
  private listedAt = new Map<string, number>();
  private backfilledAt: number | undefined;
  private runnerHistories = new Map<string, RunnerHistory>();
  private appliedWaitState: WaitState | undefined;
  private appliedInterval: number | undefined;
  private appliedQuota: QuotaInfo | undefined;

  private localEvents: readonly NoticeEvent[] = [];
  private holderEvents: readonly NoticeEvent[] = [];
  private hourLine: string | undefined;
  private lastFailureEmitted: GitHubFailure | undefined;
  private chain: Promise<unknown> = Promise.resolve();

  constructor(
    private readonly ports: HostPorts,
    private readonly init: EngineInit,
    private readonly history: HistoryStore,
    meter: UsageMeter,
  ) {
    this.mode = init.mode;
    this.client = new GitHubClient({
      http: ports.http,
      tokens: ports.tokens,
      clock: ports.clock,
      usage: meter,
      baseURL: init.githubAPI,
      onRequest: (r) => {
        this.requests = [...this.requests, r];
      },
    });
    this.notify = new NotifyEngine(history);
    this.livePlanner = new LivePlanner(liveHostsOf(init.githubAPI));
    this.planner = new DeliveryPlanner(ports.zones);
    this.logger = new HourlyUsageLogger(
      meter,
      ports.clock.now(),
      () => ({ rest: this.client.restRate, graphql: this.client.graphqlRate }),
      (at) => ports.zones.offsetMinutes(this.device.timeZone, at) ?? 0,
    );
  }

  // MARK: configuration

  setMode(mode: EngineMode): void {
    // an activity this device started belongs to the lease it held: the next holder starts from the board
    if (mode === 'follower' && this.mode !== 'follower') this.livePlanner.reset();
    this.mode = mode;
  }

  setFence(fence: (() => boolean) | null): void {
    this.fence = fence;
  }

  setPrefs(p: { readonly shared: SharedPrefs; readonly device: DevicePrefs }): void {
    const { notifyOn: _n, ownerLogin: _o, ...rest } = p.shared;
    const { timeZone: _t, ...dev } = p.device;
    this.shared = p.shared;
    this.device = p.device;
    this.prefs = { ...rest, ...dev };
  }

  setSources(s: WatchInput): void {
    this.input = s;
    this.reloadSessions();
  }

  setWaiters(local: readonly WaitRequest[], remote: readonly WaitRequest[]): void {
    const seen = new Set<string>();
    this.waiters = [...local, ...remote].filter((w) => !seen.has(w.id) && seen.add(w.id) !== undefined);
  }

  setDemand(external: boolean): void {
    this.externalDemand = external;
  }

  seenFailures(keys: readonly string[]): void {
    this.seen = new Set(keys);
  }

  private reloadSessions(): void {
    const merged = mergeSources(this.input, this.ports.clock.now());
    this.load = merged.load;
    this.allContexts = merged.contexts;
  }

  // MARK: derived

  /** False for a follower and when the holder lost its lease: no request may leave. */
  private get mayPoll(): boolean {
    switch (this.mode) {
      case 'standalone':
      case 'degraded':
        return true;
      case 'holder':
        return this.fence?.() ?? true;
      case 'follower':
        return false;
    }
  }

  private tracked(now: number): readonly Session[] {
    return trackedSessions(this.load.sessions, now);
  }

  private contextsFor(sessions: readonly Session[]): Readonly<Record<string, GitContext>> {
    return Object.fromEntries(
      sessions.flatMap((s) =>
        this.allContexts[s.id] === undefined ? [] : [[s.id, this.allContexts[s.id] as GitContext] as const],
      ),
    );
  }

  private get trainConfigs(): ReadonlyMap<string, TrainConfig> {
    return effectiveTrains(
      [...this.discoveredTrains.values()].flatMap((d) => (d.config === undefined ? [] : [d.config])),
      this.prefs.trainRepos,
    );
  }

  private watchedRepos(
    sessions: readonly Session[],
    contexts: Readonly<Record<string, GitContext>>,
  ): readonly RepoRef[] {
    const set = new Map<string, RepoRef>();
    for (const s of sessions) {
      const c = contexts[s.id];
      if (c !== undefined) set.set(repoSlug(c.repo), c.repo);
    }
    for (const slug of this.prefs.extraRepos) {
      const r = repoFromSlug(slug);
      if (r !== null) set.set(repoSlug(r), r);
    }
    for (const slug of this.prefs.removedRepos) {
      const r = repoFromSlug(slug);
      if (r !== null) set.delete(repoSlug(r));
    }
    return [...set.values()].sort(compareRepos);
  }

  /** What to ask GitHub about: each tracked session's recent PRs and its branch head. */
  private plan(
    sessions: readonly Session[],
    contexts: Readonly<Record<string, GitContext>>,
  ): readonly CheckTarget[] {
    const seen = new Set<string>();
    const out: CheckTarget[] = [];
    const add = (t: CheckTarget): void => {
      const k = targetKey(t);
      if (!this.closedPRs.has(k) && !seen.has(k)) {
        seen.add(k);
        out.push(t);
      }
    };
    const rank = (s: Session): readonly [number, number] => [
      s.phase === 'done' ? 1 : 0,
      -(s.updatedAt ?? -Infinity),
    ];
    const ordered = [...sessions].sort((a, b) => {
      const [a0, a1] = rank(a);
      const [b0, b1] = rank(b);
      return a0 - b0 || (a1 < b1 ? -1 : a1 > b1 ? 1 : 0);
    });
    for (const s of ordered) {
      for (const r of sessionPRRefs(s).slice(-5)) add({ kind: 'pr', repo: r.repo, number: r.number });
      const c = contexts[s.id];
      if (c?.branch !== undefined) add({ kind: 'branch', repo: c.repo, branch: c.branch });
    }
    return out.slice(0, 80);
  }

  private hotRepos(): ReadonlySet<string> {
    const hot = new Set(this.queue.jobs.map((j) => repoSlug(j.repo).toLowerCase()));
    for (const j of this.knownJobs.values()) hot.add(repoSlug(j.repo).toLowerCase());
    for (const s of this.snapshots.values())
      if (unfinishedChecks(s).length > 0) hot.add(repoSlug(s.target.repo).toLowerCase());
    return hot;
  }

  private get active(): boolean {
    const now = this.ports.clock.now();
    return (
      [...this.snapshots.values()].some((s) => unfinishedChecks(s).length > 0) ||
      this.queue.jobs.length > 0 ||
      this.tracker.hasPending(this.waiters, now) ||
      this.externalDemand
    );
  }

  private get usedThisHour(): number {
    const u = this.client.usage.hourly(this.ports.clock.now());
    return u.graphqlPoints + u.restCalls;
  }

  /** Seconds. */
  private nextInterval(): number {
    if (this.mode === 'follower' && this.appliedInterval !== undefined) return this.appliedInterval;
    return pollInterval({
      active: this.active,
      rateFraction: this.client.rateFraction,
      usedThisHour: this.usedThisHour,
      activeSeconds: this.prefs.activePollSeconds,
      idleSeconds: this.prefs.idlePollSeconds,
    });
  }

  nextIntervalMs(): number {
    return this.nextInterval() * 1000;
  }

  /** True when a wait target is unfinished and its last look is `WAITER_EVERY` old; off below 10% of the account quota. */
  private waitersDue(now: number): boolean {
    if (!this.mayPoll || this.waiters.length === 0 || !this.tracker.hasPending(this.waiters, now))
      return false;
    if ((this.client.rateFraction ?? 1) <= 0.1) return false;
    return this.waiterPolledAt === undefined || (now - this.waiterPolledAt) / 1000 >= WAITER_EVERY - 0.5;
  }

  // MARK: tick

  tick(): Promise<TickResult> {
    return this.serial(() => this.run(undefined));
  }

  pollNow(scope: TrackerScope): Promise<TickResult> {
    return this.serial(() => this.run(scope));
  }

  private serial<T>(work: () => Promise<T>): Promise<T> {
    const next = this.chain.then(work, work);
    this.chain = next.catch(() => undefined);
    return next;
  }

  private async run(force: TrackerScope | undefined): Promise<TickResult> {
    this.requests = [];
    this.hourLine = undefined;
    const now = this.ports.clock.now();
    let polled: TickResult['polled'] = 'none';
    if (this.mayPoll) {
      const boardDue =
        this.polledAt === undefined || (now - this.polledAt) / 1000 >= this.nextInterval() - 0.5;
      if (force === 'board' || (force === undefined && boardDue)) {
        this.reloadSessions();
        await this.poll(now);
        polled = 'board';
      } else if (force === 'waitersOnly' ? this.waiters.length > 0 : this.waitersDue(now)) {
        await this.pollWaiters(now);
        polled = 'waitersOnly';
      }
    }
    const events = polled === 'board' ? this.collectEvents(now) : [];
    this.hourLine = this.logger.tick(now);
    await this.history.flush();
    const nextWakeAt = this.nextWake(now);
    this.ports.scheduler.wakeAt(this.mode === 'follower' ? null : nextWakeAt);
    const result: TickResult = {
      polled,
      viewChanged: polled !== 'none',
      events,
      nextWakeAt,
      requests: this.requests,
    };
    if (this.init.checkpoint === 'everyRound' && polled !== 'none') await this.checkpoint();
    if (this.failure?.kind !== this.lastFailureEmitted?.kind) {
      this.lastFailureEmitted = this.failure;
      this.ports.emit.emit({ type: 'failure', failure: this.failure ?? null });
    }
    this.ports.emit.emit({ type: 'tick', result });
    return result;
  }

  private nextWake(now: number): number {
    const board = this.polledAt === undefined ? now : this.polledAt + this.nextInterval() * 1000;
    const waiter =
      this.mayPoll &&
      this.waiters.length > 0 &&
      this.tracker.hasPending(this.waiters, now) &&
      (this.client.rateFraction ?? 1) > 0.1
        ? (this.waiterPolledAt ?? now) + (WAITER_EVERY - 0.5) * 1000
        : Infinity;
    return Math.max(now, Math.min(board, waiter));
  }

  private collectEvents(now: number): readonly NoticeEvent[] {
    const board = this.board();
    if (this.mode === 'holder') {
      const open: Prefs = {
        ...this.prefs,
        notifyCIFailed: true,
        notifyCIDone: true,
        notifyRunnerQueue: true,
        notifyTrainStall: true,
        ciScope: 'all',
      };
      this.holderEvents = this.notify.events(board, now, open, false);
      return this.holderEvents;
    }
    if (this.mode === 'follower') return [];
    const quiet = inQuietHours(this.prefs, now, this.ports.zones, this.device.timeZone);
    this.localEvents = this.notify.evaluate(board, now, this.prefs, quiet);
    return this.localEvents;
  }

  // MARK: poll phases

  /** One full GitHub cycle. Failures are recorded per source; what was fetched earlier stays. */
  private async poll(now: number): Promise<void> {
    if (!this.mayPoll) return;
    this.polledAt = now;
    const sessions = this.tracked(now);
    const ctx = this.contextsFor(sessions);
    await this.pollChecks(sessions, ctx, now);
    if (this.failure?.kind === 'notLoggedIn' || !this.mayPoll) return;
    await this.pollTrain(now);
    if (!this.mayPoll) return;
    await this.pollQueue(this.watchedRepos(sessions, ctx), now);
    if (!this.mayPoll) return;
    await this.backfill(now);
    if (!this.mayPoll) return;
    await this.pollRuns(now);
    await this.refreshRunnerHistories(now);
    if (!this.mayPoll) return;
    // after everything on screen: a few lookups per poll, so the first poll is not held up
    await this.discoverTrains(this.watchedRepos(sessions, ctx), now);
    // after the discovery, so a repo that just turned out to have a train is shown in the same round
    if (!this.mayPoll) return;
    await this.pollTrainStatus(now);
    await this.history.purge(this.prefs.historyDays, now);
  }

  private async pollRuns(now: number): Promise<void> {
    if (this.failure?.kind === 'notLoggedIn') return;
    const sessions = this.tracked(now);
    const watched = this.watchedRepos(sessions, this.contextsFor(sessions));
    this.waiterPolledAt = now;
    await this.tracker.poll({
      client: this.client,
      repos: watched.slice(0, 12),
      hot: this.hotRepos(),
      waiters: this.waiters,
      now,
    });
  }

  /** Only the wait targets (the few runs or PRs somebody waits for, not the board). */
  private async pollWaiters(now: number): Promise<void> {
    if (this.waiters.length === 0 || this.failure?.kind === 'notLoggedIn' || !this.mayPoll) return;
    this.waiterPolledAt = now;
    await this.tracker.poll({
      client: this.client,
      repos: [],
      hot: new Set(),
      waiters: this.waiters,
      now,
      scope: 'waitersOnly',
    });
  }

  private async pollChecks(
    sessions: readonly Session[],
    contexts: Readonly<Record<string, GitContext>>,
    now: number,
  ): Promise<void> {
    const targets =
      this.load.total > 0 && this.load.sessions.length === 0
        ? await this.unreadableTargets()
        : this.plan(sessions, contexts);
    const chunks = Array.from({ length: Math.ceil(targets.length / 20) }, (_, i) =>
      targets.slice(i * 20, i * 20 + 20),
    );
    const answers = await poolAttempt(chunks, async (chunk) => ({
      chunk,
      data: await this.client.graphql(buildCheckQuery(chunk), 'pr-graphql'),
    }));
    const failed = answers.find((a) => !a.ok);
    if (failed !== undefined && !failed.ok) {
      this.failure = failed.failure;
      return;
    }
    const fetched = new Map<string, CheckSnapshot>();
    for (const a of answers) {
      const { chunk, data } = unwrap(a);
      for (const [k, v] of parseCheckData(data, chunk, now)) fetched.set(k, v);
    }
    this.failure = undefined;
    this.lastOK = now;
    const snapshots = new Map(this.snapshots);
    const closed = new Map(this.closedPRs);
    for (const t of targets) {
      const k = targetKey(t);
      const s = fetched.get(k);
      if (s !== undefined) {
        if (t.kind === 'pr' && !s.prOpen) closed.set(k, t);
        else snapshots.set(k, s);
      } else if (t.kind === 'branch') snapshots.delete(k);
    }
    const keep = new Set(targets.map(targetKey));
    this.closedPRs = closed;
    this.snapshots = new Map([...snapshots].filter(([k]) => keep.has(k) && !closed.has(k)));
  }

  /** With unreadable sessions there is nothing to map from: fall back to your open PRs in the watched repos. */
  private async unreadableTargets(): Promise<readonly CheckTarget[]> {
    const wanted = new Set(
      this.prefs.extraRepos.flatMap((s) => {
        const r = repoFromSlug(s);
        return r === null ? [] : [repoSlug(r)];
      }),
    );
    const a = await attempt(() =>
      this.client.graphql(
        'query { viewer { pullRequests(first: 30, states: OPEN, orderBy: {field: UPDATED_AT, direction: DESC}) { nodes { number repository { nameWithOwner } } } } }',
        'pr-graphql',
      ),
    );
    if (!a.ok) return [];
    const viewer = asObject(a.value['viewer']);
    const nodes = objectsOf(asObject(viewer?.['pullRequests'])?.['nodes']);
    return nodes.flatMap((n): readonly CheckTarget[] => {
      const num = asInt(n['number']);
      const slug = asString(asObject(n['repository'])?.['nameWithOwner']);
      const repo = slug === undefined ? null : repoFromSlug(slug);
      if (num === undefined || repo === null || !(wanted.size === 0 || wanted.has(repoSlug(repo)))) return [];
      return [{ kind: 'pr', repo, number: num }];
    });
  }

  /** Look for `.github/merge-train.json` in each watched repo, at most once an hour per repo (ETag keeps repeats free). */
  private async discoverTrains(repos: readonly RepoRef[], now: number): Promise<void> {
    const due = repos.filter((r) => {
      const d = this.discoveredTrains.get(repoSlug(r).toLowerCase());
      return d === undefined || (now - d.at) / 1000 >= 3600;
    });
    const answers = await poolAttempt(due.slice(0, 8), (repo) =>
      this.client.rest(`repos/${repoSlug(repo)}/contents/.github/merge-train.json`, 'discovery'),
    );
    const next = new Map(this.discoveredTrains);
    due.slice(0, 8).forEach((repo, i) => {
      const a = answers[i];
      if (a === undefined) return;
      const key = repoSlug(repo).toLowerCase();
      if (a.ok)
        next.set(key, {
          ...opt('config', trainConfigFromContents(a.value.json, repoSlug(repo)) ?? undefined),
          at: now,
        });
      else if (a.failure.kind === 'notFound') next.set(key, { at: now });
    });
    this.discoveredTrains = next;
  }

  /** Train PRs referenced by the latest train comment of a train-labelled PR ("Train #120"). */
  private async pollTrain(now: number): Promise<void> {
    const trains = this.trainConfigs;
    const wanted = new Map<string, CheckTarget>();
    for (const s of this.snapshots.values()) {
      const c = trains.get(repoSlug(s.target.repo).toLowerCase());
      if (!s.prOpen || c === undefined) continue;
      const labels = trainLabels(c);
      if (!s.labels.some((l) => labels.has(l))) continue;
      const trusted = trustedTrainAuthors(this.trainData.get(repoSlug(s.target.repo).toLowerCase()));
      const body = latestTrainComment(s, trusted)?.body;
      const n = body === undefined ? undefined : firstPRNumber(body);
      if (n !== undefined) {
        const t: CheckTarget = { kind: 'pr', repo: s.target.repo, number: n };
        wanted.set(targetKey(t), t);
      }
    }
    const targets = [...wanted.entries()].sort(([a], [b]) => cmp(a, b)).map(([, t]) => t);
    if (targets.length === 0) {
      this.trainSnapshots = [];
      return;
    }
    const a = await attempt(() => this.client.graphql(buildCheckQuery(targets), 'train'));
    if (a.ok) this.trainSnapshots = [...parseCheckData(a.value, targets, now).values()];
  }

  /** Every merge train repo is looked at: each minute while a train is out or PRs wait, every 5 minutes otherwise. */
  private async pollTrainStatus(now: number): Promise<void> {
    const configs = this.trainConfigs;
    this.trainData = new Map([...this.trainData].filter(([k]) => configs.has(k)));
    this.trainAskedAt = new Map([...this.trainAskedAt].filter(([k]) => configs.has(k)));
    const due = [...configs.values()]
      .sort((a, b) => cmp(a.repo.toLowerCase(), b.repo.toLowerCase()))
      .filter((c) =>
        isTrainDue(
          this.trainData.get(c.repo.toLowerCase()),
          this.trainAskedAt.get(c.repo.toLowerCase()),
          now,
        ),
      )
      .slice(0, 6);
    const answers = await poolAttempt(due, (c) =>
      fetchTrain(this.client, c, this.trainData.get(c.repo.toLowerCase()), now),
    );
    due.forEach((c, i) => {
      const id = c.repo.toLowerCase();
      this.trainAskedAt.set(id, now);
      const a = answers[i];
      if (a === undefined || !a.ok) return;
      if (a.value.ok) this.trainData.set(id, a.value.data);
      else if (a.value.failure.kind === 'rateLimited') this.failure = a.value.failure;
    });
  }

  private async pollQueue(repos: readonly RepoRef[], now: number): Promise<void> {
    const liveRepos = repos.slice(0, 12).filter((r) => !this.deadRepos.has(repoSlug(r)));
    // a repo with nothing going on is asked about its queue only every few minutes; anything running or checking is asked every round
    const jobRepos = dueQueueRepos(liveRepos, this.hotRepos(), this.queueAskedAt, now);
    for (const r of jobRepos) this.queueAskedAt.set(repoSlug(r), now);
    const skipped = new Set(this.prefs.hiddenRunnerOrgs);
    const orgs = sorted(new Set(repos.map((r) => r.owner))).filter(
      (o) => !this.runnerOrgsGone.has(o) && !skipped.has(o),
    );
    // runner counts move slowly next to the 15 s CI pace: ask each organization at most every 30 s and show the last answer in between
    const orgsDue = orgs.filter((o) => {
      const at = this.runnersAskedAt.get(o);
      return at === undefined || (now - at) / 1000 >= RUNNERS_EVERY - 2;
    });
    for (const o of orgsDue) this.runnersAskedAt.set(o, now);
    // repos and orgs are independent of each other: ask for all of them at once, one failure only costs its own piece
    const [jobAnswers, runnerAnswers] = await Promise.all([
      poolAttempt(jobRepos, (repo) => fetchActionJobs(this.client, repo)),
      poolAttempt(orgsDue, (org) => fetchActionRunners(this.client, org)),
    ]);

    const jobs: ActionJob[] = [];
    jobRepos.forEach((repo, i) => {
      const a = jobAnswers[i];
      if (a === undefined) return;
      if (a.ok) jobs.push(...a.value);
      else if (a.failure.kind === 'notFound' || a.failure.kind === 'forbidden')
        this.deadRepos.set(repoSlug(repo), repo);
      else {
        if (a.failure.kind === 'rateLimited') this.failure = a.failure;
        // not looked at this time: keep what was known so those jobs do not read as finished
        jobs.push(...[...this.knownJobs.values()].filter((j) => repoSlug(j.repo) === repoSlug(repo)));
      }
    });
    const runners: ActionRunner[] = this.queue.runners.filter(
      (r) => orgs.includes(r.org) && !orgsDue.includes(r.org),
    );
    const denied: string[] = this.queue.runnerOrgsDenied.filter(
      (o) => orgs.includes(o) && !orgsDue.includes(o),
    );
    for (const [i, org] of orgsDue.entries()) {
      const a = runnerAnswers[i];
      if (a === undefined) continue;
      if (a.ok) {
        this.knownArchs.set(org, new Set([...(this.knownArchs.get(org) ?? []), ...a.value.map(runnerArch)]));
        await this.recordCounts(org, a.value, now);
        runners.push(...a.value);
      } else if (a.failure.kind === 'forbidden') denied.push(org);
      else if (a.failure.kind === 'notFound') this.runnerOrgsGone.add(org); // a user account, not an organization
    }
    this.queueRepos = liveRepos;
    await this.reconcile(jobs, now);
    this.queue = { jobs, runners, runnerOrgsDenied: denied, fetchedAt: now };
  }

  /** Jobs that left the queued/in-progress lists have finished: look each up once for its real timings. */
  private async reconcile(current: readonly ActionJob[], now: number): Promise<void> {
    void now;
    const cur = new Set(current.map((j) => j.id));
    const gone = vanishedIDs(new Set(this.knownJobs.keys()), cur);
    const ids = [...gone].sort((a, b) => a - b).slice(0, 8);
    const lookedUp = await poolAttempt(ids, async (id) => {
      const old = this.knownJobs.get(id);
      if (old === undefined) return null;
      const json = (await this.client.rest(`repos/${repoSlug(old.repo)}/actions/jobs/${id}`, 'reconcile'))
        .json;
      return { id, old, j: asObject(json) };
    });
    for (const a of lookedUp) {
      if (!a.ok || a.value === null || a.value.j === undefined) continue;
      const { id, old, j } = a.value;
      const start = isoOf(j['started_at']);
      const end = isoOf(j['completed_at']);
      if (start === undefined || end === undefined) continue;
      await this.history.recordJob({
        id,
        repo: repoSlug(old.repo),
        labels: old.labels,
        workflow: old.workflow,
        queuedAt: old.createdAt,
        startedAt: start,
        completedAt: end,
        ...opt('runnerName', asString(j['runner_name']) ?? old.runnerName),
        ...opt('jobName', asString(j['name']) ?? old.name),
        runID: old.runID,
        ...opt('headBranch', asString(j['head_branch']) ?? old.headBranch),
        ...opt('conclusion', asString(j['conclusion'])),
      });
    }
    const currentRuns = new Set(current.map((j) => j.runID));
    const goneRuns = new Set(
      [...this.knownJobs.values()]
        .filter((j) => gone.has(j.id) && !currentRuns.has(j.runID))
        .map((j) => j.runID),
    );
    const runIDs = [...goneRuns].sort((a, b) => a - b).slice(0, 6);
    const ranUp = await poolAttempt(runIDs, async (rid) => {
      const old = [...this.knownJobs.values()].find((j) => j.runID === rid);
      if (old === undefined) return null;
      const json = (await this.client.rest(`repos/${repoSlug(old.repo)}/actions/runs/${rid}`, 'reconcile'))
        .json;
      return { rid, old, r: asObject(json) };
    });
    for (const a of ranUp) {
      if (!a.ok || a.value === null || a.value.r === undefined) continue;
      const { rid, old, r } = a.value;
      const start = isoOf(r['run_started_at']);
      const end = isoOf(r['updated_at']);
      if (start === undefined || end === undefined) continue;
      await this.history.recordRun({
        id: rid,
        repo: repoSlug(old.repo),
        workflow: old.workflow,
        duration: (end - start) / 1000,
        success: asString(r['conclusion']) === 'success',
      });
    }
    this.knownJobs = new Map(current.map((j) => [j.id, j] as const));
  }

  // MARK: runner history

  /** One row per architecture of the organization, read from the runner list this poll already fetched (no extra request). */
  private async recordCounts(org: string, runners: readonly ActionRunner[], now: number): Promise<void> {
    const present = runners.filter((r) => r.online || r.busy);
    const archs = sorted(new Set([...(this.knownArchs.get(org) ?? []), ...present.map(runnerArch)]));
    for (const arch of archs) {
      const mine = present.filter((r) => runnerArch(r) === arch);
      const key = `${org}|${arch}`;
      const busy = mine.filter((r) => r.busy).length;
      const previous = this.lastCounts.get(key);
      if (!shouldRecord({ ...(previous === undefined ? {} : { previous }), online: mine.length, busy, now }))
        continue;
      await this.history.recordRunnerCount(org, arch, mine.length, busy, now);
      this.lastCounts.set(key, { at: now, online: mine.length, busy });
    }
  }

  /**
   * Fill the spans the app was closed for: finished runs of the watched repos, their jobs fetched once and cached for good.
   * A poll spends at most `BACKFILL_ROUND_CAP` requests and none once the hour is nearly used, so the poll rate never drops for this.
   */
  private async backfill(now: number): Promise<void> {
    const frac = this.client.rateFraction;
    if (this.failure !== undefined || !(frac === null || frac > 0.3)) return;
    if (this.backfilledAt !== undefined && (now - this.backfilledAt) / 1000 < BACKFILL_PACE) return;
    let budget = backfillBudget(this.usedThisHour);
    if (budget <= 0) return;
    this.backfilledAt = now;
    const from = now - DAY;
    const windows = new Map<string, readonly { readonly start: number; readonly end: number }[]>();
    for (const org of sorted(new Set(this.queue.runners.map((r) => r.org)))) {
      const spans = findGaps(
        this.history.runnerCounts(org, from - GAP_THRESHOLD * 1000).map((c) => c.ts),
        from,
        now,
      );
      if (spans.length > 0) windows.set(org.toLowerCase(), spans);
    }
    if (windows.size === 0) {
      this.pendingRuns = [];
      return;
    }

    // 1. look for runs that finished inside a span nobody was watching (at most half the budget)
    const due = this.queueRepos.filter((r) => {
      if (!windows.has(r.owner.toLowerCase())) return false;
      const at = this.listedAt.get(repoSlug(r));
      return at === undefined || (now - at) / 1000 >= BACKFILL_LIST_AGAIN;
    });
    const listing = backfillTake(due, Math.max(1, Math.trunc(budget / 2))).now;
    budget -= listing.length;
    const lists = await poolAttempt(listing, async (repo) => {
      const spans = windows.get(repo.owner.toLowerCase()) ?? [];
      const since = spans.length === 0 ? from : Math.min(...spans.map((s) => s.start)) - 3 * 3600_000;
      return (await this.client.rest(backfillListPath(repoSlug(repo), since), 'backfill')).json;
    });
    let pending = [...this.pendingRuns];
    for (const [i, repo] of listing.entries()) {
      const a = lists[i];
      if (a === undefined) continue;
      if (!a.ok) {
        if (a.failure.kind === 'rateLimited')
          this.failure = { kind: 'rateLimited', ...opt('resetAt', this.client.restRate?.resetAt) };
        continue;
      }
      this.listedAt.set(repoSlug(repo), now);
      const runs = objectsOf(asObject(a.value)?.['workflow_runs']).flatMap((r): readonly BackfillRun[] => {
        const id = asInt(r['id']);
        const end = isoOf(r['updated_at']);
        const start = isoOf(r['run_started_at']) ?? isoOf(r['created_at']);
        if (id === undefined || end === undefined || start === undefined) return [];
        if (!backfillOverlaps(start, end, windows.get(repo.owner.toLowerCase()) ?? [])) return [];
        return [
          {
            repo,
            id,
            workflow: asString(r['name']) ?? '',
            branch: asString(r['head_branch']) ?? '',
            createdAt: start,
          },
        ];
      });
      const done = this.history.backfilledRuns(runs.map((r) => r.id));
      pending = [...pending, ...runs.filter((r) => !done.has(r.id) && !pending.some((p) => p.id === r.id))];
    }

    // 2. fetch the jobs of the pending runs with what is left of the budget
    const { now: batch, later } = backfillTake(pending, budget);
    pending = [...later];
    const fetched = await poolAttempt(
      batch,
      async (run) =>
        (
          await this.client.rest(
            `repos/${repoSlug(run.repo)}/actions/runs/${run.id}/jobs?per_page=100`,
            'backfill',
          )
        ).json,
    );
    for (const [i, run] of batch.entries()) {
      const a = fetched[i];
      if (a === undefined) continue;
      if (a.ok) {
        const jobs = parseActionJobs(
          a.value,
          run.repo,
          { id: run.id, name: run.workflow, head_branch: run.branch },
          true,
        );
        for (const j of jobs) {
          if (!isSelfHosted(j) || j.status !== 'completed') continue;
          if (
            j.startedAt === undefined ||
            j.completedAt === undefined ||
            j.runnerName === undefined ||
            j.runnerName.startsWith('GitHub Actions')
          )
            continue;
          await this.history.recordJob({
            id: j.id,
            repo: repoSlug(run.repo),
            labels: j.labels,
            workflow: run.workflow,
            queuedAt: j.createdAt,
            startedAt: j.startedAt,
            completedAt: j.completedAt,
            runnerName: j.runnerName,
            jobName: j.name,
            runID: run.id,
            headBranch: run.branch,
            ...opt('conclusion', j.conclusion),
            seenAt: j.completedAt,
          });
        }
        await this.history.markBackfilled(run.id, run.createdAt);
      } else if (a.failure.kind === 'notFound' || a.failure.kind === 'forbidden') {
        await this.history.markBackfilled(run.id, run.createdAt);
      } else {
        if (a.failure.kind === 'rateLimited')
          this.failure = { kind: 'rateLimited', ...opt('resetAt', this.client.restRate?.resetAt) };
        pending = [...pending, run];
      }
    }
    this.pendingRuns = pending;
  }

  /** Jobs and runner counts of the last day per organization, as the panel's usage line and the Gantt chart draw them. */
  private async refreshRunnerHistories(now: number): Promise<void> {
    const from = now - DAY;
    const refused = new Set(this.queue.runnerOrgsDenied);
    const out = new Map<string, RunnerHistory>();
    for (const org of sorted(new Set([...this.queue.runners.map((r) => r.org), ...refused]))) {
      const jobs = new Map<number, GanttJob>(
        this.history.ganttJobs(org, from).map((j) => [j.id, j] as const),
      );
      for (const j of this.queue.jobs) {
        if (
          !isSelfHosted(j) ||
          j.repo.owner.toLowerCase() !== org.toLowerCase() ||
          (j.runnerName ?? '').startsWith('GitHub Actions')
        )
          continue;
        jobs.set(j.id, {
          id: j.id,
          repo: repoSlug(j.repo),
          labels: j.labels,
          workflow: j.workflow,
          jobName: j.name,
          branch: j.headBranch,
          runner: j.runnerName ?? '',
          queuedAt: j.createdAt,
          ...(isQueued(j) ? {} : { startedAt: j.startedAt ?? j.createdAt }),
        });
      }
      // no runner list for a refused organization: the architectures come from its jobs
      const archs = new Set([
        ...(this.knownArchs.get(org) ?? []),
        ...[...jobs.values()].map((j) =>
          runnerArch({ id: 0, org, name: '', online: true, busy: false, labels: j.labels }),
        ),
      ]);
      const hidden = sorted(archs).filter((a) => isRunnerArchHidden(this.prefs, org, a));
      out.set(
        org,
        makeRunnerHistory({
          org,
          jobs: [...jobs.values()].sort((a, b) => a.queuedAt - b.queuedAt || a.id - b.id),
          counts: this.history.runnerCounts(org, from - GAP_THRESHOLD * 1000),
          hiddenArchs: hidden,
          now,
          capacityEstimated: refused.has(org),
        }),
      );
    }
    this.runnerHistories = out;
  }

  // MARK: observation

  board(): BoardState {
    const now = this.ports.clock.now();
    const sessions = this.load.sessions;
    const ctx = this.contextsFor(trackedSessions(sessions, now));
    const history = this.history;
    const board = buildBoard({
      now,
      sessions,
      formatUnreadable: this.load.total > 0 && sessions.length === 0,
      cliVersions: sorted(
        new Set(sessions.flatMap((s) => (s.cliVersion === undefined ? [] : [s.cliVersion]))),
      ),
      contexts: ctx,
      snapshots: [...this.snapshots.values()],
      trainSnapshots: this.trainSnapshots,
      queue: this.queue,
      ...opt('githubFailure', this.failure),
      ...opt('lastGitHubOK', this.lastOK),
      prefs: this.prefs,
      seenFailures: this.seen,
      medianJob: (labels) => history.medianJob(labels, now),
      medianRun: (repo, workflow) => history.medianRun(repo, workflow),
      trains: this.trainConfigs,
      trainData: [...this.trainData.values()],
    });
    return {
      ...board,
      runnerHistory: Object.fromEntries([...this.runnerHistories].sort(([a], [b]) => cmp(a, b))),
      ...opt('quota', this.quota() ?? undefined),
    };
  }

  waitState(): WaitState {
    const now = this.ports.clock.now();
    if (this.mode === 'follower' && this.appliedWaitState !== undefined) return this.appliedWaitState;
    const rest = quota(this.client.restRate);
    const graphql = quota(this.client.graphqlRate);
    return {
      version: WAIT_STATE_VERSION,
      updatedAt: now,
      pollInterval: this.nextInterval(),
      runs: this.tracker.runEntries(now),
      prs: this.tracker.prEntries(),
      rate: { ...opt('rest', rest), ...opt('graphql', graphql) },
      waits: this.tracker.waitAcks(this.waiters),
      trains: trainStatusRows([...this.trainData.values()], now, this.prefs).map((r) =>
        waitTrainOf(r, this.trainData.get(r.id)),
      ),
    };
  }

  view(): Payload<'view'> {
    return payload('view', this.viewBody());
  }

  private viewBody(): EngineView {
    const rates = { rest: this.client.restRate, graphql: this.client.graphqlRate };
    return {
      snapshots: [...this.snapshots.entries()].sort(([a], [b]) => cmp(a, b)).map(([, s]) => s),
      closedPRs: [...this.closedPRs.entries()].sort(([a], [b]) => cmp(a, b)).map(([, t]) => t),
      trainSnapshots: this.trainSnapshots,
      trainData: [...this.trainData.entries()].sort(([a], [b]) => cmp(a, b)).map(([, d]) => d),
      discoveredTrains: [...this.discoveredTrains.entries()]
        .sort(([a], [b]) => cmp(a, b))
        .flatMap(([, d]) => (d.config === undefined ? [] : [d.config])),
      queue: this.queue,
      knownArchs: Object.fromEntries(
        [...this.knownArchs].sort(([a], [b]) => cmp(a, b)).map(([k, v]) => [k, sorted(v)] as const),
      ),
      runnerHistories: [...this.runnerHistories.entries()].sort(([a], [b]) => cmp(a, b)).map(([, h]) => h),
      ...opt('failure', this.failure),
      ...opt('lastOK', this.lastOK),
      ...opt('polledAt', this.polledAt),
      nextInterval: this.nextInterval(),
      waitState: this.waitState(),
      ...opt('restRate', rates.rest ?? undefined),
      ...opt('graphqlRate', rates.graphql ?? undefined),
      quotaLow: (this.client.rateFraction ?? 1) <= 0.1,
      ...opt('quota', this.quota() ?? undefined),
    };
  }

  quota(): QuotaInfo | null {
    if (this.mode === 'follower') return this.appliedQuota ?? null;
    return quotaOf(this.client.restRate, this.client.graphqlRate, this.usedThisHour);
  }

  usage(): UsageStats {
    const now = this.ports.clock.now();
    const hour = this.client.usage.hourly(now);
    return {
      graphqlPointsHour: hour.graphqlPoints,
      restCallsHour: hour.restCalls,
      byCategory: this.client.usage.byCategory(now - 3_600_000, now + 1),
      rest: this.client.restRate,
      graphql: this.client.graphqlRate,
      quotaLow: (this.client.rateFraction ?? 1) <= 0.1,
      ...opt('hourLine', this.hourLine),
    };
  }

  runnerCatalog(): readonly { readonly org: string; readonly archs: readonly string[] }[] {
    const now = this.ports.clock.now();
    const sessions = this.tracked(now);
    const watched = this.watchedRepos(sessions, this.contextsFor(sessions));
    const orgs = new Set([...watched.map((r) => r.owner), ...this.knownArchs.keys()]);
    for (const g of this.runnerOrgsGone) orgs.delete(g);
    return sorted(orgs).map((org) => ({ org, archs: sorted(this.knownArchs.get(org) ?? []) }));
  }

  // MARK: relay

  applyView(p: Payload<'view'>): void {
    this.applyBody(checked('view', p));
  }

  private applyBody(v: EngineView): void {
    const now = this.ports.clock.now();
    this.snapshots = new Map(v.snapshots.map((s) => [snapshotKey(s), s] as const));
    this.closedPRs = new Map(v.closedPRs.map((t) => [targetKey(t), t] as const));
    this.trainSnapshots = v.trainSnapshots;
    this.trainData = new Map(v.trainData.map((d) => [d.repo.toLowerCase(), d] as const));
    this.discoveredTrains = new Map(
      v.discoveredTrains.map((c) => [c.repo.toLowerCase(), { config: c, at: now }] as const),
    );
    this.queue = v.queue;
    this.knownArchs = new Map(Object.entries(v.knownArchs).map(([k, a]) => [k, new Set(a)] as const));
    this.runnerHistories = new Map(v.runnerHistories.map((h) => [h.org, h] as const));
    this.failure = v.failure;
    this.lastOK = v.lastOK;
    this.polledAt = v.polledAt;
    this.client.seedRates({ rest: v.restRate ?? null, graphql: v.graphqlRate ?? null });
    this.appliedWaitState = v.waitState;
    this.appliedInterval = v.nextInterval;
    this.appliedQuota = v.quota;
  }

  exportHandoff(): Payload<'handoff'> {
    return payload('handoff', this.stateBody());
  }

  private stateBody(): EngineState {
    const now = this.ports.clock.now();
    return {
      view: this.viewBody(),
      trainAskedAt: recordOf(this.trainAskedAt),
      queueAskedAt: recordOf(this.queueAskedAt),
      runnersAskedAt: recordOf(this.runnersAskedAt),
      listedAt: recordOf(this.listedAt),
      ...opt('waiterPolledAt', this.waiterPolledAt),
      ...opt('backfilledAt', this.backfilledAt),
      knownJobs: [...this.knownJobs.values()].sort((a, b) => a.id - b.id),
      deadRepos: [...this.deadRepos.entries()].sort(([a], [b]) => cmp(a, b)).map(([, r]) => r),
      runnerOrgsGone: sorted(this.runnerOrgsGone),
      waiters: this.waiters,
      tracker: trackerToWire(this.tracker.exportState()),
      etagCache: this.client.exportCache(this.etagKeeper(now)),
      notify: this.notify.exportState(),
      notifiedKeys: this.history.notifiedKeys(now, 48 * 3600_000),
      // an engine that does not know about the activity passes that on, so the next holder does not take "nothing" for "none"
      ...(this.livePlanner.isKnown
        ? { liveSummary: { ...opt('track', this.livePlanner.track ?? undefined) } }
        : {}),
    };
  }

  /** Whether a cached path will still be asked for: run-specific paths only while the run is live, other repo paths only for watched repos. */
  private etagKeeper(now: number): (path: string) => boolean {
    const sessions = this.tracked(now);
    const repos = new Set(
      this.watchedRepos(sessions, this.contextsFor(sessions)).map((r) => repoSlug(r).toLowerCase()),
    );
    for (const w of this.waiters) {
      const r = waitRepoRef(w);
      if (r !== null) repos.add(repoSlug(r).toLowerCase());
    }
    const live = this.tracker.livePaths(now);
    return (path) => {
      const p = path.toLowerCase();
      const m = /^repos\/([^/?]+\/[^/?]+)(\/.*)?$/.exec(p);
      if (m === null) return true; // org runners and the like
      if (!repos.has(m[1] as string)) return false;
      const rest = m[2] ?? '';
      if (/^\/actions\/runs\/\d+/.test(rest)) return live.has(p);
      if (/^\/actions\/jobs\/\d+/.test(rest)) return false;
      if (rest.startsWith('/actions/runs?') && /[?&](head_sha|created)=/.test(rest)) return false;
      return true;
    };
  }

  importHandoff(p: Payload<'handoff'>): void {
    const s = checked('handoff', p);
    const now = this.ports.clock.now();
    this.applyBody(s.view);
    this.trainAskedAt = new Map(Object.entries(s.trainAskedAt));
    this.queueAskedAt = new Map(Object.entries(s.queueAskedAt));
    this.runnersAskedAt = new Map(Object.entries(s.runnersAskedAt));
    this.listedAt = new Map(Object.entries(s.listedAt));
    this.waiterPolledAt = s.waiterPolledAt;
    this.backfilledAt = s.backfilledAt;
    this.knownJobs = new Map(s.knownJobs.map((j) => [j.id, j] as const));
    this.deadRepos = new Map(s.deadRepos.map((r) => [repoSlug(r), r] as const));
    this.runnerOrgsGone = new Set(s.runnerOrgsGone);
    this.waiters = s.waiters;
    this.tracker.importState(trackerFromWire(s.tracker, targetOf));
    if (s.etagCache !== undefined) this.client.importCache(s.etagCache);
    if (s.notify !== undefined) this.notify.importState(s.notify);
    for (const k of s.notifiedKeys ?? []) if (!this.history.wasNotified(k)) this.history.markNotified(k, now);
    this.livePlanner.restoreHandoff(s.liveSummary);
    this.appliedWaitState = undefined;
    this.appliedInterval = undefined;
    this.appliedQuota = undefined;
  }

  localNotices(): readonly NoticeEvent[] {
    return this.localEvents;
  }

  planDeliveries(devices: readonly PlannerDevice[], notifyOn: NotifyOn): readonly PlannedEvent[] {
    const events = this.holderEvents;
    this.holderEvents = [];
    return this.planner.plan({
      events,
      devices,
      notifyOn,
      markedTargets: new Set(this.shared?.markedTargets ?? this.prefs.markedTargets),
      now: this.ports.clock.now(),
    });
  }

  planLive(devices: readonly LiveDevice[], holderId: string): readonly PlannedLive[] {
    const now = this.ports.clock.now();
    const targets = liveTargets(devices, holderId, now);
    // nobody to draw it (or the device list is not loaded yet): the planner's memory stays as it is, so a hand-over is not undone by a gap
    if (targets.length === 0) return [];
    const step = this.livePlanner.plan(this.board(), now);
    // one planned post per stage: a phone that never got this activity's start is sent a `start`, the others the planned stage
    const byStage = new Map<LiveStage, { step: LiveStep; targets: string[] }>();
    for (const d of this.livePlanner.deliveries(step, targets)) {
      const group = byStage.get(d.step.stage) ?? { step: d.step, targets: [] };
      group.targets.push(d.target);
      byStage.set(d.step.stage, group);
    }
    return [...byStage.values()].map((g) => plannedLive(g.step, g.targets));
  }

  liveTrack(): LiveTrack | null {
    return this.livePlanner.track;
  }

  restoreLiveTrack(t: LiveTrack | null): void {
    this.livePlanner.restore(t);
  }

  async markDelivered(eventId: string): Promise<boolean> {
    const key = `delivered:${eventId}`;
    if (this.history.wasNotified(key)) return false;
    this.history.markNotified(key, this.ports.clock.now());
    await this.history.flush();
    return true;
  }

  // MARK: checkpoint

  private async checkpoint(): Promise<void> {
    const text = encodePayload('handoff', this.exportHandoff());
    const parts = Array.from({ length: Math.ceil(text.length / CHUNK) }, (_, i) =>
      text.slice(i * CHUNK, (i + 1) * CHUNK),
    );
    const old = await this.ports.kv.list(`${CHECKPOINT_KEY}/`);
    await Promise.all(
      parts.map((p, i) => this.ports.kv.put(`${CHECKPOINT_KEY}/${String(i).padStart(4, '0')}`, p)),
    );
    await Promise.all(
      old
        .filter((k) => !parts.some((_, i) => k === `${CHECKPOINT_KEY}/${String(i).padStart(4, '0')}`))
        .map((k) => this.ports.kv.delete(k)),
    );
  }

  /** Reads the last checkpoint back, if any (a damaged one is ignored: the engine starts cold, as the Mac app does). */
  async restore(): Promise<void> {
    const keys = [...(await this.ports.kv.list(`${CHECKPOINT_KEY}/`))].sort();
    if (keys.length === 0) return;
    const parts = await Promise.all(keys.map((k) => this.ports.kv.get(k)));
    if (parts.some((p) => p === null)) return;
    try {
      this.importHandoff(decodePayload('handoff', parts.join('')));
      this.appliedWaitState = undefined;
      this.appliedInterval = undefined;
      this.appliedQuota = undefined;
    } catch {
      this.ports.log.log('warn', 'checkpoint.unreadable');
    }
  }
}
