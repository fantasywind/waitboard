// The relay-mode loop of a headless device (Sources/WaitBoardRelay/RelayRuntime.swift, DESIGN engine 5.1): lease client, holder polling and
// publishing, follower view applying, events, waits and manifests. Portable: no `node:*`, no timers of its own. Time, sleeping and logging are
// injected, so the Node agent and the cloud agent (DESIGN engine 6) run the same code, and tests run it on a fake clock against a fake relay.
//
// Differences from Swift, all deliberate:
// - every step is async and `tick()` runs one at a time (the host awaits it); the Swift loop blocked;
// - the engine decides when a board poll is due (`engine.tick()`); the runtime forces one only when this device becomes holder or a viewer appears;
// - an agent never rotates the vault (`rotationPending` is ignored) and has no local waiters;
// - `sessions` of manifests feed the engine only; there is no local session source (an agent has no sessions of its own).
import {
  base64urlDecode,
  codeOf,
  AGENT_CONDITIONS,
  isAgentKind,
  LeaseClient,
  liveKeyOf,
  sealLiveWidget,
  utf8,
  loggable,
  logSafe,
  eventAge,
  updatedAt,
  refreshVaultKey,
  type DeviceConditions,
  type DeviceKind,
  type DeviceRecord,
  type EnvelopeHeader,
  type Demand,
  type EventPost,
  type HandoffRef,
  type HeldLease,
  type LeaseGrant,
  type LeaseState,
  type RelaySession,
  type StopReason,
} from '@waitboard/relay-crypto';
import {
  decodeBody,
  decodePayload,
  changedSharedPrefs,
  defaultDevicePrefs,
  defaultSharedPrefs,
  encodeBody,
  encodeLiveSealed,
  encodeLiveState,
  sanitizeSharedPrefs,
  type DeviceManifest,
  type Engine,
  type LiveTrack,
  type PlannerDevice,
  type SessionManifest,
  type SharedPrefs,
  type WaitRequest,
} from '@waitboard/engine';
import { WireJson } from './wire';

export const RuntimeTiming = {
  tickEveryMs: 1_000,
  followerViewEveryMs: 5_000,
  eventsEveryMs: 5_000,
  /** The agent publishes its own manifest this often. */
  manifestEveryMs: 300_000,
  manifestsFetchEveryMs: 60_000,
  /** The shared preferences are read this often (an agent has no WebSocket to be told). */
  prefsEveryMs: 20_000,
  devicesEveryMs: 30_000,
  /** A view that did not change for this long does not count as a new viewer demand. */
  viewerFreshMs: 5_000,
  manifestMaxAgeMs: 7 * 86_400_000,
  /** The holder's periodic handoff may take this long (Swift `makeHandoff(budget: .seconds(10))`). */
  periodicHandoffBudgetMs: 10_000,
} as const;

export interface RuntimeClock {
  /** Wall clock, epoch ms. */
  now(): number;
  /** Monotonic ms that counts sleep: every lease deadline runs on this (requirement 16). */
  monotonic(): number;
}

export interface RuntimeDeps {
  readonly session: RelaySession;
  readonly engine: Engine;
  readonly kind: DeviceKind;
  readonly clock: RuntimeClock;
  /** Resolves after `ms` on the host's clock. */
  readonly delay: (ms: number) => Promise<void>;
  /** One line per notable step; never a secret or a header. */
  readonly log: (line: string) => void;
  readonly conditions?: () => DeviceConditions;
  /** The IANA zone this device reports in its manifest. */
  readonly timeZone?: string;
  /** `WB_LOG=debug`: log the path of every GitHub request (never a header or a body). */
  readonly debug?: boolean;
  /**
   * Called just before a view is published, with the snapshot as it will be once the view is out (its view sequence number already counted).
   * A host that can be killed between the publish and its own snapshot stores this one, so that the next instance never repeats a number.
   */
  readonly beforePublish?: (next: RuntimeSnapshot) => void;
}

/**
 * What a host that is evicted between steps (the cloud agent) keeps so that the next step carries on instead of starting over: the cursors, the
 * moments the periodic work last ran (wall clock, so comparable across steps), and the lease it holds. `null` where a field was never set.
 */
export interface RuntimeSnapshot {
  readonly waitsCursor: number;
  readonly knownWaitsCursor: number;
  readonly eventsCursor: number;
  readonly lastViewFetch: number | null;
  readonly lastEventsFetch: number | null;
  readonly lastManifestPublish: number | null;
  readonly lastManifestFetch: number | null;
  readonly lastDevicesFetch: number | null;
  readonly held: HeldLease | null;
  /** The view sequence number last used under the held lease (0 when none is held). */
  readonly viewSeq: number;
  /** What the Live Activity planner remembers, so a step that follows an eviction goes on with the activity instead of starting a second one. */
  readonly live?: LiveTrack | null;
}

export interface RuntimeStatus {
  readonly state: LeaseState;
  readonly holder: string | null;
  readonly leaseEpoch: number;
  readonly degraded: boolean;
  /** Epoch ms of the last board or wait poll this device made as holder. */
  readonly lastPollAt: number | null;
  readonly lastViewAt: number | null;
  /** GitHub requests (GraphQL points plus REST calls that were charged) in the last hour. */
  readonly githubRequestsThisHour: number;
}

/** What the manifests of the other devices said when this device last read them; a rotation makes them unreadable until their device seals again. */
export function mergeManifests(
  previous: ReadonlyMap<string, DeviceManifest>,
  fresh: ReadonlyMap<string, DeviceManifest>,
  trusted: ReadonlySet<string>,
  now: number,
  maxAgeMs: number = RuntimeTiming.manifestMaxAgeMs,
): ReadonlyMap<string, DeviceManifest> {
  const kept = [...previous].filter(
    ([id, old]) => !fresh.has(id) && trusted.has(id) && now - old.publishedAt <= maxAgeMs,
  );
  return new Map([...kept, ...fresh]);
}

const errorLine = (e: unknown): string => {
  const base = loggable(e);
  return base === '' ? logSafe(String(e)) : base;
};

export class AgentRuntime {
  readonly lease: LeaseClient;
  private readonly session: RelaySession;
  private readonly engine: Engine;
  private readonly clock: RuntimeClock;
  private readonly timeZone: string;
  private holding = false;
  private forcePoll = false;
  private waitsDue = false;
  private waitsCursor = 0;
  private knownWaitsCursor = 0;
  private eventsCursor = 0;
  private remoteWaiters: readonly WaitRequest[] = [];
  private manifests: ReadonlyMap<string, DeviceManifest> = new Map();
  private deviceRecords: readonly DeviceRecord[] = [];
  private sharedPrefs: SharedPrefs = defaultSharedPrefs();
  private prefsVersion = 0;
  private prefsRefused = 0;
  private lastPrefsFetch = Number.NEGATIVE_INFINITY;
  private holderByEpoch = new Map<number, string>();
  private lastViewFetch = Number.NEGATIVE_INFINITY;
  private lastEventsFetch = Number.NEGATIVE_INFINITY;
  private lastManifestPublish = Number.NEGATIVE_INFINITY;
  private lastManifestFetch = Number.NEGATIVE_INFINITY;
  private lastDevicesFetch = Number.NEGATIVE_INFINITY;
  private lastViewAt: number | null = null;
  private lastPollAt: number | null = null;
  private degradedNow = false;
  private demandExternal = false;
  private missedRotationLogged = false;
  private lastLeaseLine = '';

  constructor(private readonly deps: RuntimeDeps) {
    this.session = deps.session;
    this.engine = deps.engine;
    this.clock = deps.clock;
    this.timeZone = deps.timeZone ?? 'UTC';
    this.lease = new LeaseClient(
      deps.session.deviceId,
      deps.kind,
      deps.session.api,
      () => deps.clock.monotonic(),
      {
        conditions: () => (deps.conditions ?? ((): DeviceConditions => AGENT_CONDITIONS))(),
        didBecomeHolder: (g) => this.becameHolder(g),
        didStopHolding: (r) => this.stoppedHolding(r),
        prepareHandoff: (budget) => this.makeHandoff(budget),
        periodicHandoff: async () => {
          await this.makeHandoff(RuntimeTiming.periodicHandoffBudgetMs);
        },
        demandChanged: (d) => this.demand(d),
        waitsCursorChanged: (c) => {
          if (c > this.knownWaitsCursor) {
            this.knownWaitsCursor = c;
            this.waitsDue = true;
          }
        },
        degradedChanged: (d) => {
          this.degradedNow = d;
          if (deps.kind === 'mac') this.engine.setMode(d ? 'degraded' : this.holding ? 'holder' : 'follower');
        },
        // an agent can neither admit nor exclude anyone, so a pending rotation is an owner's business
        rotationPending: () => undefined,
      },
    );
    this.lease.log = (line) => this.log(line);
    this.lease.persistedEpochFloor = () => {
      const floor = this.session.receiver.leaseEpochFloor(this.session.keyring.epoch);
      return floor === null ? null : Number(floor);
    };
  }

  private log(line: string): void {
    this.deps.log(line);
  }

  // MARK: control

  start(): void {
    this.engine.setMode('follower');
    this.lease.start();
  }

  /** Leave relay mode (a holder stops polling first). */
  async stop(): Promise<void> {
    await this.lease.stop();
    this.holding = false;
    this.engine.setMode('standalone');
    this.engine.setFence(null);
    this.engine.setDemand(false);
  }

  /** Release the lease with a handoff within `LeaseTiming.releaseHandoffBudget` (SIGTERM, leave). */
  shutdown(): Promise<void> {
    return this.lease.releaseNow('released');
  }

  /** For `restore` in the next step; see `RuntimeSnapshot`. */
  snapshot(): RuntimeSnapshot {
    const at = (t: number): number | null => (Number.isFinite(t) ? t : null);
    return {
      waitsCursor: this.waitsCursor,
      knownWaitsCursor: this.knownWaitsCursor,
      eventsCursor: this.eventsCursor,
      lastViewFetch: at(this.lastViewFetch),
      lastEventsFetch: at(this.lastEventsFetch),
      lastManifestPublish: at(this.lastManifestPublish),
      lastManifestFetch: at(this.lastManifestFetch),
      lastDevicesFetch: at(this.lastDevicesFetch),
      held: this.lease.held,
      viewSeq: this.lease.held === null ? 0 : this.session.viewSeqOf(this.lease.held.epoch),
      live: this.engine.liveTrack(),
    };
  }

  /**
   * Carry on from `snapshot()` after the host was evicted, before the first `tick`. A lease that was held and can still be renewed is taken back
   * without a hand-over (the engine's own state comes from its checkpoint); otherwise the lease client starts as a follower as usual.
   */
  async restore(s: RuntimeSnapshot): Promise<void> {
    const from = (t: number | null): number => t ?? Number.NEGATIVE_INFINITY;
    this.waitsCursor = s.waitsCursor;
    this.knownWaitsCursor = s.knownWaitsCursor;
    this.eventsCursor = s.eventsCursor;
    this.lastViewFetch = from(s.lastViewFetch);
    this.lastEventsFetch = from(s.lastEventsFetch);
    this.lastManifestPublish = from(s.lastManifestPublish);
    // lastManifestFetch and lastDevicesFetch are not restored: the sources the engine watches and the device records that event delivery plans
    // against live in memory only, so a new instance reads both again before its first poll
    if (s.held !== null && (await this.lease.resume(s.held))) {
      this.holding = true;
      this.engine.setMode('holder');
      this.engine.setFence(() => this.lease.mayRequestGitHub);
      this.session.resetViewState();
      this.session.resumeViewSeq(s.held.epoch, s.viewSeq);
      this.engine.restoreLiveTrack(s.live ?? null);
      this.log(`lease: resumed epoch ${s.held.epoch}`);
    }
  }

  /** Something the holder should act on now. */
  pokePoll(): void {
    this.forcePoll = true;
  }

  get status(): RuntimeStatus {
    const l = this.lease.lastKnownLease;
    const own = this.lease.state === 'holder' || this.lease.state === 'yielding';
    const usage = this.engine.usage();
    return {
      state: this.lease.state,
      holder: own ? this.session.deviceId : l?.state === 'HELD' ? (l.holder ?? null) : null,
      leaseEpoch: this.lease.leaseEpoch,
      degraded: this.lease.isDegraded,
      lastPollAt: this.lastPollAt,
      lastViewAt: this.lastViewAt,
      githubRequestsThisHour: usage.graphqlPointsHour + usage.restCallsHour,
    };
  }

  /** Whether the relay is at a vault epoch this device missed: it has to be paired again. */
  get missedRotation(): boolean {
    return this.session.missedRotation;
  }

  /**
   * The loop: `tick()` about once a second until `stop` settles. A tick never throws; a failed step is logged and tried again on the next one.
   * `afterTick` runs after each tick (the host writes its status file there).
   */
  async run(
    stop: Promise<void>,
    afterTick: (status: RuntimeStatus) => void | Promise<void> = () => undefined,
  ): Promise<void> {
    let stopped = false;
    void stop.then(() => {
      stopped = true;
    });
    while (!stopped) {
      await this.tick();
      await afterTick(this.status);
      await Promise.race([this.deps.delay(RuntimeTiming.tickEveryMs), stop]);
    }
  }

  // MARK: the tick

  async tick(): Promise<void> {
    const now = this.clock.now();
    await this.guarded('lease', () => this.lease.tick());
    const l = this.lease.lastKnownLease;
    if (l !== null && l.state !== 'FREE' && typeof l.holder === 'string') {
      this.holderByEpoch.set(l.epoch, l.holder);
      if (this.holderByEpoch.size > 16) {
        const oldest = Math.min(...this.holderByEpoch.keys());
        this.holderByEpoch.delete(oldest);
      }
    }
    await this.guarded('reseal', () => this.resealAfterRotation(now));
    await this.guarded('devices', () => this.refreshDevices(now));
    await this.guarded('prefs', () => this.refreshSharedPrefs(now));
    switch (this.lease.state) {
      case 'holder':
        await this.guarded('holder', () => this.holderStep(now));
        break;
      case 'follower':
      case 'degraded':
      case 'acquiring':
      case 'yielding':
      case 'connecting':
        await this.guarded('follower', () => this.followerStep(now));
        break;
      case 'standalone':
        break;
    }
    await this.guarded('manifest', () => this.publishManifest(now));
    await this.guarded('events', () => this.fetchEvents(now));
    this.logLeaseChange();
  }

  private async guarded(step: string, f: () => Promise<void>): Promise<void> {
    try {
      await f();
    } catch (e) {
      this.log(`${step} step failed: ${errorLine(e)}`);
    }
  }

  private logLeaseChange(): void {
    const s = this.status;
    const line = `${s.state} epoch=${s.leaseEpoch} holder=${logSafe(s.holder ?? '-')}`;
    if (line === this.lastLeaseLine) return;
    this.lastLeaseLine = line;
    this.log(`lease: ${line}`);
  }

  // MARK: devices, trust, rotation

  private async refreshDevices(now: number): Promise<void> {
    if (now - this.lastDevicesFetch < RuntimeTiming.devicesEveryMs) return;
    this.lastDevicesFetch = now;
    const list = await this.session.api.devices().catch(() => null);
    if (list === null) return;
    this.deviceRecords = list.devices;
    this.session.updateTrust(list.devices);
    this.prefsRefused = 0; // an owner that was not trusted a moment ago may be now
    // a device that joined before this build kept no copy of its own name: take it from the relay while it can still be read
    if (this.session.ownMeta === null) {
      const me = list.devices.find((d) => d.deviceId === this.session.deviceId);
      const meta = me === undefined ? null : this.session.openMeta(me);
      if (meta !== null) this.session.rememberMeta(meta);
    }
    if (list.vaultEpoch > this.session.keyring.epoch)
      await refreshVaultKey(this.session).catch(() => undefined);
    const missed = this.session.missedRotation;
    if (missed && !this.missedRotationLogged)
      this.log(
        `missed a vault key update (the relay is at epoch ${list.vaultEpoch}, this device holds ${this.session.keyring.epoch} and has no wrap for the next one): pair this device again`,
      );
    this.missedRotationLogged = missed;
  }

  /**
   * The preferences the owners share (relay 8.5, type 6), read every `prefsEveryMs` whatever the lease state: the holder plans events and Live Activity stages with them.
   * What cannot be opened (not from a trusted owner, not sealed under this epoch, going back in time, from the future) is ignored and the values in use stay; a field that
   * fails its range check keeps its old value while the others are applied.
   */
  private async refreshSharedPrefs(now: number): Promise<void> {
    if (this.lease.state === 'standalone' || now - this.lastPrefsFetch < RuntimeTiming.prefsEveryMs) return;
    this.lastPrefsFetch = now;
    const stored = await this.session.api.sharedPrefs().catch(() => null);
    if (stored === null || stored.version === this.prefsVersion || stored.version === this.prefsRefused)
      return;
    // freshness is the order stamp sealed in the copy (rev, time, sender), not the relay's version: that one is not signed
    const data = base64urlDecode(stored.prefsEnv);
    const opened = data === null ? null : this.session.openStampedPrefs<unknown>(data, now);
    if (opened === null || opened.kind === 'unreadable' || opened.kind === 'rejected') {
      this.prefsRefused = stored.version;
      this.log(
        `shared preferences version ${stored.version} refused (not from a trusted owner, not stamped, or not readable)`,
      );
      return;
    }
    if (opened.kind === 'notNewer') {
      this.prefsVersion = stored.version;
      this.log(`shared preferences version ${stored.version} ignored (not newer than the one in use)`);
      return;
    }
    const body = opened.body;
    const next = sanitizeSharedPrefs(body, this.sharedPrefs);
    const changed = changedSharedPrefs(this.sharedPrefs, next);
    this.prefsVersion = stored.version;
    if (changed.length === 0) return;
    this.sharedPrefs = next;
    this.engine.setPrefs({ shared: next, device: defaultDevicePrefs(this.timeZone) });
    this.log(`shared preferences version ${stored.version} applied (${changed.join(', ')})`);
  }

  /** A new vault epoch was installed: seal this device's metadata and manifest again under it at once. */
  private async resealAfterRotation(now: number): Promise<void> {
    if (this.lease.state === 'standalone' || this.session.keyring.epoch === this.session.publishedEpoch)
      return;
    try {
      await this.session.resealAfterRotation(this.manifestWire(now));
      this.lastManifestPublish = now;
      this.lastDevicesFetch = Number.NEGATIVE_INFINITY;
      this.lastManifestFetch = Number.NEGATIVE_INFINITY;
      this.log(`sealed metadata and manifest again under vault epoch ${this.session.keyring.epoch}`);
    } catch (e) {
      this.log(`sealing again under the new vault epoch failed, retrying: ${errorLine(e)}`);
    }
  }

  // MARK: holder

  private async becameHolder(g: LeaseGrant): Promise<void> {
    this.holding = true;
    this.engine.setMode('holder');
    this.engine.setFence(() => this.lease.mayRequestGitHub);
    this.session.resetViewState();
    const ref = g.handoff;
    if (ref === undefined) this.log('hand-over: none, cold start');
    else await this.importHandoff(ref, g.epoch);
    this.forcePoll = true;
    this.waitsDue = true;
  }

  private async importHandoff(ref: HandoffRef, ownEpoch: number): Promise<void> {
    // the handoff must come from whoever held the lease of that epoch (as this device saw it), not from any trusted device
    const r = await this.session.downloadHandoff<unknown>(
      ref,
      this.holderByEpoch.get(ref.leaseEpoch) ?? null,
      ownEpoch,
    );
    if (r.kind === 'state') {
      try {
        this.engine.importHandoff(decodePayload('handoff', JSON.stringify({ schema: 1, body: r.state })));
        this.log(
          `hand-over: warm start from epoch ${ref.leaseEpoch} (${ref.size} bytes), quota interval ${Math.round(this.engine.nextIntervalMs() / 1000)} s`,
        );
        return;
      } catch {
        // an unreadable body is a cold start, like any handoff this device cannot use
      }
    }
    this.log('hand-over: previous state unusable, cold start');
  }

  private stoppedHolding(r: StopReason): void {
    this.log(`lease lost: ${r}`);
    this.holding = false;
    this.engine.setFence(null);
    this.engine.setMode(this.degradedNow && this.deps.kind === 'mac' ? 'degraded' : 'follower');
  }

  /** Upload the engine's state as a handoff; null when there is none to make or it did not finish within `budgetMs`. */
  private async makeHandoff(budgetMs: number): Promise<string | null> {
    if (!this.holding) return null;
    const body = this.engine.exportHandoff().body;
    const text = encodeBody('handoff', body);
    // sizes only: how big the handoff is and how much of it the ETag cache is
    const cacheBytes = new TextEncoder().encode(JSON.stringify(body.etagCache ?? [])).length;
    this.log(
      `hand-over: plaintext ${new TextEncoder().encode(text).length} bytes, etag cache ${cacheBytes} bytes`,
    );
    const upload = this.session
      .uploadHandoff(new WireJson(text), this.lease.leaseEpoch)
      .catch((): null => null);
    const timeout = this.deps.delay(budgetMs).then((): null => null);
    return Promise.race([upload, timeout]);
  }

  private demand(d: Demand): void {
    const had = this.demandExternal;
    this.demandExternal = d.viewers > 0 || d.waits > 0;
    this.engine.setDemand(this.demandExternal);
    const age = this.lastViewAt === null ? Number.POSITIVE_INFINITY : this.clock.now() - this.lastViewAt;
    if (d.viewers > 0 && !had && age > RuntimeTiming.viewerFreshMs) this.forcePoll = true;
  }

  private async holderStep(now: number): Promise<void> {
    if (!this.lease.mayRequestGitHub) return;
    // the sessions to watch come from the manifests: a holder keeps reading them, and one that was just restored has none yet
    await this.refreshManifestsIfDue(now);
    if (this.waitsDue) {
      this.waitsDue = false;
      await this.fetchWaits(now);
    }
    const forced = this.forcePoll;
    this.forcePoll = false;
    const result = forced ? await this.engine.pollNow('board') : await this.engine.tick();
    if (result.polled === 'none') return;
    this.lastPollAt = now;
    if (this.deps.debug === true)
      for (const r of result.requests)
        this.log(
          `request ${r.kind} ${logSafe(r.path)} ${r.category} status=${r.status}${r.notModified ? ' not-modified' : ''}`,
        );
    const s = this.status;
    this.log(
      `poll: requests this hour=${s.githubRequestsThisHour} interval=${Math.round(this.engine.nextIntervalMs() / 1000)} s mode=holder`,
    );
    await this.publish(now);
    if (result.polled === 'board') await this.plan();
  }

  private async publish(now: number): Promise<void> {
    if (!this.lease.mayRequestGitHub) return;
    if (this.deps.beforePublish !== undefined) {
      const s = this.snapshot();
      this.deps.beforePublish({ ...s, viewSeq: s.viewSeq + 1 });
    }
    await this.session.publishView(
      new WireJson(encodeBody('view', this.engine.view().body)),
      this.lease.leaseEpoch,
      now,
    );
    this.lastViewAt = now;
  }

  private async fetchWaits(now: number): Promise<void> {
    let r: { readonly waits: readonly unknown[]; readonly cursor: number };
    try {
      r = await this.session.fetchWaits<unknown>(this.waitsCursor, now);
    } catch {
      return;
    }
    this.waitsCursor = r.cursor;
    const decoded = r.waits.flatMap((w): readonly WaitRequest[] => {
      try {
        return [decodeBody('waitRequest', JSON.stringify(w))];
      } catch {
        return [];
      }
    });
    const have = new Set(this.remoteWaiters.map((w) => w.id));
    const fresh = decoded.filter((w) => w.expiresAt > now && !have.has(w.id));
    this.remoteWaiters = [...this.remoteWaiters, ...fresh].filter((w) => w.expiresAt > now);
    this.engine.setWaiters([], this.remoteWaiters);
    if (fresh.length > 0) {
      await this.engine.pollNow('waitersOnly');
      await this.publish(now);
    }
  }

  // MARK: events (holder side, relay 7.2 and 7.4)

  private async plan(): Promise<void> {
    const me = this.session.deviceId;
    const trusted = this.session.trustedDevices;
    const devices: readonly PlannerDevice[] = this.deviceRecords
      .filter((r) => r.revoked !== true && trusted.has(r.deviceId))
      .map((r) => ({
        id: r.deviceId,
        isHuman: !isAgentKind(r.kind),
        isPhone: r.kind === 'ios',
        prefs:
          r.deviceId === me
            ? defaultDevicePrefs(this.timeZone)
            : (this.manifests.get(r.deviceId)?.prefs ?? defaultDevicePrefs()),
        userActive: false,
      }));
    const planned = this.engine.planDeliveries(devices, this.sharedPrefs.notifyOn);
    const posts: EventPost[] = [];
    for (const p of planned) {
      try {
        const keys = p.event.dedupeKeys.length === 0 ? [p.event.id] : p.event.dedupeKeys;
        const post = this.session.makeEvent(
          new WireJson(encodeBody('event', p.event)),
          p.event.id,
          keys,
          p.targets,
          this.lease.leaseEpoch,
        );
        posts.push(post);
        if (p.targets.includes(me)) await this.engine.markDelivered(post.id);
      } catch {
        // an event that cannot be sealed is skipped (`try?`)
      }
    }
    // Live Activity stages (relay DESIGN 7.5). The clear `live` field only tells the relay which push token to use. The card is sealed once more for each phone
    // under that phone's own widget key (the widget cannot read the keychain), one post per phone because the target is part of the authenticated data.
    // A phone with no widget key in its metadata (an older build) is not a target: it could not draw the card, and the planner's memory must not count a
    // `start` it never got.
    const liveKeys = new Map<string, Uint8Array>();
    for (const r of this.deviceRecords) {
      const key = r.kind === 'ios' ? liveKeyOf(this.session.openMeta(r)) : null;
      if (key !== null) liveKeys.set(r.deviceId, key);
    }
    const liveDevices = devices.filter((d) => !d.isPhone || liveKeys.has(d.id));
    const sealedAt = Math.trunc(this.session.relayTime());
    const liveBefore = this.engine.liveTrack();
    const livePlans = this.engine.planLive(liveDevices, me);
    let liveSent = false;
    for (const l of livePlans) {
      for (const target of l.targets) {
        const key = liveKeys.get(target);
        if (key === undefined) continue;
        try {
          // the event id is made of the collapse id and the dedupe keys; the relay stores an id once, so each phone's post needs its own
          const post = this.session.makeEvent(
            new WireJson(encodeLiveState(l.state)),
            l.collapseId,
            [...l.dedupeKeys, `to:${target}`],
            [target],
            this.lease.leaseEpoch,
            l.stage,
          );
          const liveWidget = sealLiveWidget(key, utf8(encodeLiveSealed(l.state, sealedAt)), {
            target,
            collapseId: post.collapseId,
            stage: l.stage,
          });
          posts.push({ ...post, liveWidget });
          liveSent = true;
        } catch {
          // as above
        }
      }
    }
    // a stage no phone could be sealed for is planned again on the next round (the planner's memory is rolled back, as the Swift holder does)
    if (livePlans.length > 0 && !liveSent) this.engine.restoreLiveTrack(liveBefore);
    if (posts.length === 0) return;
    // a stage that did not reach the relay is planned again on the next round too
    const posted = await this.session.postEvents(posts, this.lease.leaseEpoch).then(
      () => true,
      () => false,
    );
    if (!posted && liveSent) this.engine.restoreLiveTrack(liveBefore);
  }

  // MARK: follower

  private async followerStep(now: number): Promise<void> {
    const s = this.lease.state;
    if (s !== 'follower' && s !== 'degraded' && s !== 'acquiring') return;
    if (now - this.lastViewFetch >= RuntimeTiming.followerViewEveryMs) {
      this.lastViewFetch = now;
      await this.fetchView(now);
    }
    await this.refreshManifestsIfDue(now);
  }

  private async refreshManifestsIfDue(now: number): Promise<void> {
    if (now - this.lastManifestFetch < RuntimeTiming.manifestsFetchEveryMs) return;
    this.lastManifestFetch = now;
    await this.fetchManifests(now);
  }

  private async fetchView(now: number): Promise<void> {
    const latest = await this.session.api.latestView().catch(() => null);
    if (latest === null) return;
    const data = base64urlDecode(latest.viewEnv) ?? new Uint8Array(0);
    const offset = this.session.api.clockOffsetMs;
    const holder = this.lease.lastKnownLease?.holder ?? null;
    try {
      const r = this.session.acceptView<unknown>(data, latest.receivedAt, holder, now);
      if (r === null) return;
      // "last updated" is the older of the relay's receive time and the time the holder sealed into the envelope
      const at = updatedAt(r.header.createdAt, latest.receivedAt, false, offset, now) ?? 0;
      this.engine.applyView(decodePayload('view', JSON.stringify({ schema: 1, body: r.view })));
      this.lastViewAt = at;
    } catch (e) {
      const code = codeOf(e);
      if (code === 'staleSequence') {
        // nothing new: the relay says the holder polled again. That only counts as far as the sealed time of the envelope we already have vouches for it
        const sealed = this.session.sealedTime(data, holder, now);
        const at = sealed === null ? null : updatedAt(sealed, latest.receivedAt, true, offset, now);
        if (at !== null) this.lastViewAt = at;
      } else if (code === 'futureDated') this.log('view refused: sealed in the future');
    }
  }

  private async fetchManifests(now: number): Promise<void> {
    try {
      const fresh = await this.session.fetchManifests<unknown>(RuntimeTiming.manifestMaxAgeMs, now);
      const decoded = new Map<string, DeviceManifest>();
      for (const [id, raw] of fresh) {
        try {
          decoded.set(id, decodeBody('manifest', JSON.stringify(raw)));
        } catch {
          // a manifest this build cannot read is left out
        }
      }
      this.manifests = mergeManifests(this.manifests, decoded, this.session.trustedDevices, now);
    } catch {
      // `try?`: the previous manifests stand
    }
    const macs = [...this.manifests.values()].flatMap((m): readonly SessionManifest[] =>
      m.sessions === undefined ? [] : [m.sessions],
    );
    this.engine.setSources({ manifests: macs });
  }

  // MARK: manifests

  private manifestWire(now: number): WireJson {
    const body: DeviceManifest = {
      prefs: defaultDevicePrefs(this.timeZone),
      timeZone: this.timeZone,
      publishedAt: now,
    };
    return new WireJson(encodeBody('manifest', body));
  }

  private async publishManifest(now: number): Promise<void> {
    if (now - this.lastManifestPublish < RuntimeTiming.manifestEveryMs || this.lease.state === 'standalone')
      return;
    this.lastManifestPublish = now;
    await this.session.publishManifest(this.manifestWire(now)).catch(() => undefined);
  }

  // MARK: events (receiver side, relay 7.3 and 7.6)

  private async fetchEvents(now: number): Promise<void> {
    if (this.lease.state === 'standalone' || now - this.lastEventsFetch < RuntimeTiming.eventsEveryMs) return;
    this.lastEventsFetch = now;
    const page = await this.session.api.events(this.eventsCursor, 100).catch(() => null);
    if (page === null) return;
    for (const stored of page.events) {
      this.eventsCursor = Math.max(this.eventsCursor, stored.cursor);
      let opened: { readonly header: EnvelopeHeader } | null;
      try {
        opened = this.session.openEvent<unknown>(stored.id, stored.eventEnv);
      } catch (e) {
        this.log(`event ${logSafe(stored.id)} refused: ${errorLine(e)}`);
        continue;
      }
      if (opened === null) continue;
      if (eventAge(opened.header.createdAt, now) === 'future') {
        this.log(`event ${logSafe(stored.id)} refused: dated in the future`);
        continue;
      }
      // one event is applied once, however often the relay lists it; an agent is never a target, so nothing is shown
      if (!(await this.engine.markDelivered(stored.id))) continue;
      this.log(`event ${logSafe(stored.id)} seen`);
    }
    if (page.more) this.lastEventsFetch = Number.NEGATIVE_INFINITY;
  }
}
