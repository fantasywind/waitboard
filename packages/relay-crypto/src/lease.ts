// Device conditions and the score a device reports for the election (LeaseScore.swift), and the device side of the lease protocol
// (LeaseClient.swift, DESIGN relay 4.2, 4.4, 4.6, 4.10). Every deadline runs on the injected monotonic clock, never on wall time
// (requirement 16).
import { MAX_COUNTER } from './envelope';
import { isAgentKind, tierOf, type DeviceKind, type DeviceTier } from './identity';
import {
  sameDemand,
  type AcquireReply,
  type Demand,
  type HandoffRef,
  type LeaseInfo,
  NO_DEMAND,
  RelayApiError,
  type RelayApi,
  type StatusBody,
} from './relayApi';

export type Availability = 'available' | 'asleep' | 'background';
export type GitHubState = 'ok' | 'authFailed' | 'accountMismatch';
export type NetworkInterface = 'wifi' | 'ethernet' | 'cellular' | 'other';

export interface DeviceConditions {
  readonly availability: Availability;
  /** `null` for AC power, otherwise the battery percentage. */
  readonly batteryPercent: number | null;
  readonly lowPower: boolean;
  readonly thermalCritical: boolean;
  readonly network: {
    readonly satisfied: boolean;
    readonly interface: NetworkInterface;
    readonly isExpensive: boolean;
    readonly isConstrained: boolean;
  };
  readonly userActive: boolean;
  readonly viewing: boolean;
  readonly canRunInBackground: boolean;
  readonly github: GitHubState;
  readonly userAllowsPolling: boolean;
  readonly allowLowData: boolean;
}

/** An agent: always there, plugged in, nobody looking (requirement: agent conditions are constant). */
export const AGENT_CONDITIONS: DeviceConditions = {
  availability: 'available',
  batteryPercent: null,
  lowPower: false,
  thermalCritical: false,
  network: { satisfied: true, interface: 'wifi', isExpensive: false, isConstrained: false },
  userActive: false,
  viewing: false,
  canRunInBackground: true,
  github: 'ok',
  userAllowsPolling: true,
  allowLowData: false,
};

export type IneligibleReason =
  | 'asleep'
  | 'background'
  | 'github_auth'
  | 'account_mismatch'
  | 'offline'
  | 'thermal'
  | 'battery'
  | 'low_data'
  | 'disabled';

export interface ElectionStatus {
  readonly eligible: boolean;
  readonly score: number;
  readonly tier: DeviceTier;
  readonly viewing: boolean;
  readonly reason: IneligibleReason | null;
}

/** Changes of this value are reported immediately; other drift waits for the next heartbeat. */
export const statusSignature = (s: ElectionStatus): string =>
  `${s.eligible}|${Math.floor(s.score / 10)}|${s.viewing}`;

export const VM_AGENT_SCORE = 20;
export const CLOUD_AGENT_SCORE = 10;

function firstFailingGate(c: DeviceConditions, kind: DeviceKind): IneligibleReason | null {
  if (c.availability === 'asleep') return 'asleep';
  if (c.availability === 'background') return 'background';
  if (c.github === 'authFailed') return 'github_auth';
  if (c.github === 'accountMismatch') return 'account_mismatch';
  if (!c.network.satisfied) return 'offline';
  if (c.thermalCritical) return 'thermal';
  if (c.batteryPercent !== null && c.batteryPercent < 10) return 'battery';
  if (kind === 'ios' && c.network.isConstrained && !c.allowLowData) return 'low_data';
  if (!c.userAllowsPolling) return 'disabled';
  return null;
}

function scoreOf(c: DeviceConditions, kind: DeviceKind): number {
  if (kind === 'agent-vm') return VM_AGENT_SCORE;
  if (kind === 'agent-cf') return CLOUD_AGENT_SCORE;
  let s = kind === 'mac' ? 60 : 35;
  const p = c.batteryPercent;
  s += p === null ? 40 : p >= 50 ? 15 : p >= 20 ? 5 : -30;
  if (c.lowPower) s -= 30;
  if (c.network.interface === 'wifi' || c.network.interface === 'ethernet') s += 20;
  if (c.network.isExpensive) s -= 10;
  if (c.userActive) s += 15;
  if (c.canRunInBackground) s += 20;
  return s;
}

export function computeStatus(c: DeviceConditions, kind: DeviceKind): ElectionStatus {
  const reason = firstFailingGate(c, kind);
  return {
    eligible: reason === null,
    score: scoreOf(c, kind),
    tier: tierOf(kind),
    viewing: c.viewing && tierOf(kind) === 'human',
    reason,
  };
}

export function statusBody(s: ElectionStatus, statusEnv?: string | null): StatusBody {
  return {
    eligible: s.eligible,
    score: s.score,
    tier: s.tier,
    viewing: s.viewing,
    ...(s.reason === null ? {} : { ineligibleReason: s.reason }),
    protocol: 1,
    schema: 1,
    ...(statusEnv == null ? {} : { statusEnv }),
  };
}

/** Durations in milliseconds. */
export const LeaseTiming = {
  ttl: 45_000,
  /** Requirement 16: the TTL a relay may grant is never longer than the design's `LEASE_TTL`, so it cannot stretch the self-fencing deadline. */
  clampedTTL: (ms: number): number => (Number.isFinite(ms) ? Math.max(0, Math.min(ms, 45_000)) : 0),
  renewEvery: 15_000,
  fenceMargin: 15_000,
  /** The holder stops starting GitHub requests this long before the fence deadline. */
  fenceGuard: 2_000,
  statusEveryEligible: 15_000,
  statusEveryIdle: 60_000,
  handoffDeadline: 20_000,
  releaseHandoffBudget: 3_000,
  handoffPeriodic: 300_000,
  degradedAfter: 120_000,
  reacquireDebounce: 10_000,
  retryAfterFailure: 5_000,
  /** Requirement 15: a lease epoch the relay announces may be this far above the highest seen, plus `epochsPerSecondLimit` per elapsed second. */
  maxEpochJump: 1000,
  epochsPerSecondLimit: 0.2,
} as const;

/**
 * What a host that does not stay in memory between steps (the cloud agent, which a platform may evict after every alarm) keeps to carry a held
 * lease over to the next step. All times are on the host's monotonic clock, which must therefore be comparable across steps (a wall clock).
 */
export interface HeldLease {
  readonly epoch: number;
  readonly renewedAt: number;
  readonly ttl: number;
  readonly handoffAt: number;
  readonly waitsCursor: number;
}

export type LeaseState =
  'standalone' | 'connecting' | 'follower' | 'acquiring' | 'holder' | 'yielding' | 'degraded';
export type StopReason =
  'ineligible' | 'yielded' | 'fenced' | 'lost' | 'released' | 'relayUnreachable' | 'revoked';

export interface LeaseGrant {
  readonly epoch: number;
  readonly handoff?: HandoffRef;
}

export interface LeaseHooks {
  conditions(): DeviceConditions;
  didBecomeHolder?(grant: LeaseGrant): void | Promise<void>;
  didStopHolding?(reason: StopReason): void | Promise<void>;
  /** Upload a handoff within `budgetMs` and return its blob id, or null when none could be made. */
  prepareHandoff?(budgetMs: number): Promise<string | null>;
  periodicHandoff?(): void | Promise<void>;
  demandChanged?(d: Demand): void;
  waitsCursorChanged?(cursor: number): void;
  leaseChanged?(l: LeaseInfo): void;
  degradedChanged?(degraded: boolean): void;
  statusEnvelope?(c: DeviceConditions): string | null;
  rotationPending?(): void;
}

export type LeaseServerMessage =
  | { readonly kind: 'offer' }
  | { readonly kind: 'yield'; readonly successor?: string | null }
  | { readonly kind: 'lease'; readonly lease: LeaseInfo }
  | { readonly kind: 'demand'; readonly demand: Demand }
  | { readonly kind: 'revoked' };

const isSafeEpoch = (e: number): boolean => Number.isSafeInteger(e) && e >= 0;

export class LeaseClient {
  private _state: LeaseState = 'standalone';
  private epoch = 0;
  private ttl: number = LeaseTiming.ttl;
  private lastRenewSentAt: number | null = null;
  private lastRenewAttemptAt: number | null = null;
  private lastStatusAt: number | null = null;
  private lastStatusSignature: string | null = null;
  private lastAcquireAttemptAt: number | null = null;
  private lastHandoffAt: number | null = null;
  private lastSuccessAt: number | null = null;
  private yieldStartedAt: number | null = null;
  private wasEligible = false;
  private debounceUntil: number | null = null;
  private releasedForIneligibility = false;
  private pendingOffer = false;
  private lastLease: LeaseInfo | null = null;
  private highestEpoch: number | null = null;
  private highestEpochAt: number | null = null;
  private lastDemand: Demand = NO_DEMAND;
  private lastWaitsCursor = 0;
  /** Set by `resume`: the lease came from a snapshot, not from the relay, and is not believed until a renewal succeeds. */
  private unconfirmed = false;
  private queue: Promise<unknown> = Promise.resolve();

  /**
   * The highest lease epoch this device recorded when it applied a view or handoff under the vault epoch it holds (persisted by the receiver);
   * seeds the baseline after a restart.
   */
  persistedEpochFloor: () => number | null = () => null;
  /** One line when an announced lease epoch is refused; never the relay's text. */
  log: (line: string) => void = () => undefined;

  /** `monotonicMs` counts sleep (requirement 16). */
  constructor(
    readonly deviceId: string,
    readonly kind: DeviceKind,
    private readonly api: RelayApi,
    private readonly monotonicMs: () => number,
    private readonly hooks: LeaseHooks,
  ) {}

  get state(): LeaseState {
    return this._state;
  }
  get leaseEpoch(): number {
    return this.epoch;
  }
  get lastKnownLease(): LeaseInfo | null {
    return this.lastLease;
  }
  get isDegraded(): boolean {
    return this._state === 'degraded';
  }

  /** The lease this client holds, for `resume` after a restart; null unless it is the holder. */
  get held(): HeldLease | null {
    if (this._state !== 'holder' || this.lastRenewSentAt === null) return null;
    return {
      epoch: this.epoch,
      renewedAt: this.lastRenewSentAt,
      ttl: this.ttl,
      handoffAt: this.lastHandoffAt ?? this.lastRenewSentAt,
      waitsCursor: this.lastWaitsCursor,
    };
  }

  /**
   * Take a lease this device held before a restart back as the holder, without asking the relay: only while the self-fence deadline of the last
   * renewal has not passed (the same rule `hold` applies) and the epoch is believable. The next `tick` renews it, or learns it was lost.
   * Call before the first `tick`; false (and nothing changed) when the lease cannot be resumed.
   */
  resume(h: HeldLease): Promise<boolean> {
    return this.serial(async () => {
      if (this._state !== 'connecting' && this._state !== 'follower') return false;
      const now = this.monotonicMs();
      if (!Number.isFinite(h.renewedAt) || h.renewedAt > now) return false;
      if (now >= h.renewedAt + h.ttl - LeaseTiming.fenceMargin - LeaseTiming.fenceGuard) return false;
      if (!this.acceptEpoch(h.epoch)) return false;
      // a snapshot can be older than what this device later learned: never go back to an epoch below the highest one known or persisted
      if (this.highestEpoch !== null && h.epoch < this.highestEpoch) return false;
      this.epoch = h.epoch;
      this.ttl = LeaseTiming.clampedTTL(h.ttl);
      this.lastRenewSentAt = h.renewedAt;
      // renew at the very next tick: the step that follows may be as far off as the alarm cadence, and the fence deadline is not far
      this.lastRenewAttemptAt = null;
      this.lastHandoffAt = h.handoffAt;
      this.lastWaitsCursor = h.waitsCursor;
      this.lastSuccessAt = now;
      this._state = 'holder';
      this.unconfirmed = true;
      this.releasedForIneligibility = false;
      return true;
    });
  }

  /** Runs `f` after everything queued before it: the Swift client holds one lock across each call, so a message never interleaves a tick. */
  private serial<T>(f: () => Promise<T>): Promise<T> {
    const next = this.queue.then(f, f);
    this.queue = next.catch(() => undefined);
    return next;
  }

  /** Leave standalone: the next `tick` connects. */
  start(): void {
    if (this._state !== 'standalone') return;
    this._state = 'connecting';
    this.lastSuccessAt = this.monotonicMs();
  }

  /** Back to standalone (the relay was left). A holder stops polling first. */
  stop(): Promise<void> {
    return this.serial(async () => {
      const wasHolding = this._state === 'holder' || this._state === 'yielding';
      if (wasHolding) await this.api.release(this.epoch, 'left', null).catch(() => undefined);
      this._state = 'standalone';
      if (wasHolding) await this.hooks.didStopHolding?.('released');
    });
  }

  /** Give the lease up now (with a handoff when it can be uploaded in 3 s). */
  releaseNow(reason: string): Promise<void> {
    return this.serial(async () => {
      if (this._state !== 'holder' && this._state !== 'yielding') return;
      await this.releaseHeldLease(reason, LeaseTiming.releaseHandoffBudget, 'ineligible');
      this.releasedForIneligibility = true;
    });
  }

  /** Requirement 16: whether the holder may start a GitHub request batch right now. False for every other state. */
  get mayRequestGitHub(): boolean {
    if (this._state !== 'holder' || this.lastRenewSentAt === null || this.unconfirmed) return false;
    return (
      this.monotonicMs() < this.lastRenewSentAt + this.ttl - LeaseTiming.fenceMargin - LeaseTiming.fenceGuard
    );
  }

  conditionsChanged(): void {
    this.lastStatusSignature = null;
  }

  handle(message: LeaseServerMessage): Promise<void> {
    return this.serial(async () => {
      switch (message.kind) {
        case 'offer':
          this.pendingOffer = true;
          return;
        case 'yield':
          if (this._state === 'holder') this.beginYield();
          return;
        case 'lease':
          if (this.acceptEpoch(message.lease.epoch)) {
            this.lastLease = message.lease;
            this.hooks.leaseChanged?.(message.lease);
          }
          return;
        case 'demand':
          this.applyDemand(message.demand);
          return;
        case 'revoked':
          if (this._state === 'holder' || this._state === 'yielding') await this.stopHolding('revoked');
          this._state = 'standalone';
      }
    });
  }

  /** Do whatever is due. Call about once a second. */
  tick(): Promise<void> {
    return this.serial(async () => {
      const now = this.monotonicMs();
      const c = this.hooks.conditions();
      const status = computeStatus(c, this.kind);
      this.trackEligibility(status, now);
      switch (this._state) {
        case 'standalone':
          return;
        case 'connecting':
          await this.connect(status, c, now);
          break;
        case 'follower':
        case 'acquiring':
          await this.follow(status, c, now);
          break;
        case 'holder':
          await this.hold(status, c, now);
          break;
        case 'yielding':
          await this.yieldStep(status, c, now);
          break;
        case 'degraded':
          await this.recover(status, c, now);
          break;
      }
      await this.checkReachability(now);
    });
  }

  private trackEligibility(s: ElectionStatus, now: number): void {
    if (s.eligible && !this.wasEligible && this.releasedForIneligibility)
      this.debounceUntil = now + LeaseTiming.reacquireDebounce;
    this.wasEligible = s.eligible;
  }

  private async connect(status: ElectionStatus, c: DeviceConditions, now: number): Promise<void> {
    if (await this.sendStatus(status, c, now)) this._state = 'follower';
  }

  private async follow(status: ElectionStatus, c: DeviceConditions, now: number): Promise<void> {
    if (this.statusDue(status, now)) await this.sendStatus(status, c, now);
    if (this._state !== 'follower') return;
    if (!status.eligible || !this.canAcquire(now)) return;
    const wantsFree = this.lastLease?.state === 'FREE';
    const retryOK =
      this.lastAcquireAttemptAt === null || now - this.lastAcquireAttemptAt >= LeaseTiming.retryAfterFailure;
    if (this.pendingOffer || (wantsFree && retryOK)) await this.attemptAcquire(now);
    this.pendingOffer = false;
  }

  /**
   * Requirement 15: false (and a log line) when `e` is more than `maxEpochJump` plus the time-based allowance above the highest lease epoch seen,
   * or beyond what a receiver records at all (requirement 12). The first epoch ever seen sets the baseline when nothing was recorded before;
   * after a restart the baseline is what the receiver persisted.
   */
  private acceptEpoch(e: number): boolean {
    if (!isSafeEpoch(e) || BigInt(e) > MAX_COUNTER) {
      this.log('lease epoch refused: out of range');
      return false;
    }
    const now = this.monotonicMs();
    if (this.highestEpoch === null) {
      const floor = this.persistedEpochFloor();
      if (floor !== null && BigInt(floor) <= MAX_COUNTER) {
        this.highestEpoch = floor;
        this.highestEpochAt = now;
      }
    }
    if (this.highestEpoch !== null && this.highestEpochAt !== null && e > this.highestEpoch) {
      const elapsedSec = Math.max(0, (now - this.highestEpochAt) / 1000);
      const allowed =
        LeaseTiming.maxEpochJump + Math.floor(Math.min(elapsedSec * LeaseTiming.epochsPerSecondLimit, 1e12));
      if (e - this.highestEpoch > allowed) {
        this.log(`lease epoch refused: jumped from ${this.highestEpoch} to ${e}`);
        return false;
      }
    }
    if (this.highestEpoch === null || e > this.highestEpoch) {
      this.highestEpoch = e;
      this.highestEpochAt = now;
    }
    return true;
  }

  private canAcquire(now: number): boolean {
    return this.debounceUntil === null || now >= this.debounceUntil;
  }

  private async attemptAcquire(now: number): Promise<void> {
    this._state = 'acquiring';
    this.lastAcquireAttemptAt = now;
    let reply: AcquireReply;
    try {
      reply = await this.api.acquire();
    } catch (e) {
      this._state = 'follower';
      if (e instanceof RelayApiError && !e.isUnreachable) this.noteSuccess();
      return;
    }
    this.noteSuccess();
    // the relay thinks this device holds the lease; without a believable epoch it will not act on it, and the grant runs out on its own
    if (!this.acceptEpoch(reply.epoch)) {
      this._state = 'follower';
      return;
    }
    this.epoch = reply.epoch;
    this.ttl = LeaseTiming.clampedTTL(reply.ttlMs);
    this.lastRenewSentAt = now;
    this.lastRenewAttemptAt = now;
    this.lastHandoffAt = now;
    this._state = 'holder';
    this.releasedForIneligibility = false;
    await this.hooks.didBecomeHolder?.({
      epoch: reply.epoch,
      ...(reply.handoff === undefined ? {} : { handoff: reply.handoff }),
    });
  }

  private async hold(status: ElectionStatus, c: DeviceConditions, now: number): Promise<void> {
    const sent = this.lastRenewSentAt;
    if (sent === null) return;
    // self-fence: the relay may hand the lease to someone else 15 s after this
    if (now >= sent + this.ttl - LeaseTiming.fenceMargin - LeaseTiming.fenceGuard) {
      await this.stopHolding('fenced');
      return;
    }
    if (!status.eligible) {
      await this.releaseHeldLease(
        status.reason ?? 'ineligible',
        LeaseTiming.releaseHandoffBudget,
        'ineligible',
      );
      this.releasedForIneligibility = true;
      return;
    }
    if (this.lastHandoffAt !== null && now - this.lastHandoffAt >= LeaseTiming.handoffPeriodic) {
      this.lastHandoffAt = now;
      await this.hooks.periodicHandoff?.();
    }
    const due = this.lastRenewAttemptAt === null || now - this.lastRenewAttemptAt >= LeaseTiming.renewEvery;
    const retry =
      this.lastRenewAttemptAt === null || now - this.lastRenewAttemptAt >= LeaseTiming.retryAfterFailure;
    if (!(due || (retry && now - sent >= LeaseTiming.renewEvery))) return;
    this.lastRenewAttemptAt = now;
    try {
      const reply = await this.api.renew(this.epoch, statusBody(status, this.hooks.statusEnvelope?.(c)));
      this.noteSuccess();
      this.unconfirmed = false;
      this.lastRenewSentAt = now;
      this.ttl = LeaseTiming.clampedTTL(reply.ttlMs);
      this.applyDemand(reply.demand);
      if (reply.waitsCursor !== undefined && reply.waitsCursor !== this.lastWaitsCursor) {
        this.lastWaitsCursor = reply.waitsCursor;
        this.hooks.waitsCursorChanged?.(reply.waitsCursor);
      }
      if (reply.yield) {
        this.beginYield();
        await this.yieldStep(status, c, now);
      }
    } catch (e) {
      const code = e instanceof RelayApiError ? e.relayCode : null;
      if (this.unconfirmed && code !== 'revoked') {
        // a resumed lease that the relay does not confirm at once (unreachable, 5xx, 429, unknown device) is dropped, never kept on trust
        await this.stopHolding('lost');
        return;
      }
      if (code === 'lease_lost' || code === 'stale_epoch' || code === 'not_holder')
        await this.stopHolding('lost');
      else if (code === 'revoked') {
        await this.stopHolding('revoked');
        this._state = 'standalone';
      }
    }
  }

  private beginYield(): void {
    if (this._state !== 'holder') return;
    this._state = 'yielding';
    this.yieldStartedAt = this.monotonicMs();
  }

  private async yieldStep(_status: ElectionStatus, _c: DeviceConditions, now: number): Promise<void> {
    if (this.yieldStartedAt === null) return;
    if (now - this.yieldStartedAt >= LeaseTiming.handoffDeadline) {
      // the relay returns the lease to HELD at the deadline; keep renewing like a holder
      this._state = 'holder';
      return;
    }
    await this.releaseHeldLease(
      'yield',
      LeaseTiming.handoffDeadline - (now - this.yieldStartedAt),
      'yielded',
    );
  }

  private async recover(status: ElectionStatus, c: DeviceConditions, now: number): Promise<void> {
    if (await this.sendStatus(status, c, now)) {
      this._state = 'follower';
      this.hooks.degradedChanged?.(false);
    }
  }

  private async releaseHeldLease(reason: string, budgetMs: number, stop: StopReason): Promise<void> {
    const blob = (await this.hooks.prepareHandoff?.(budgetMs)) ?? null;
    try {
      await this.api.release(this.epoch, reason, blob);
      this.noteSuccess();
    } catch {
      // an unreachable relay is noticed by checkReachability; the lease runs out on its own
    }
    await this.stopHolding(stop);
  }

  private async stopHolding(reason: StopReason): Promise<void> {
    const was = this._state === 'holder' || this._state === 'yielding';
    if (this._state !== 'standalone') this._state = 'follower';
    this.lastRenewSentAt = null;
    this.unconfirmed = false;
    this.pendingOffer = false;
    this.lastStatusSignature = null;
    if (was) await this.hooks.didStopHolding?.(reason);
  }

  private statusDue(s: ElectionStatus, now: number): boolean {
    if (this.lastStatusSignature !== statusSignature(s)) return true;
    if (this.lastStatusAt === null) return true;
    return (
      now - this.lastStatusAt >= (s.eligible ? LeaseTiming.statusEveryEligible : LeaseTiming.statusEveryIdle)
    );
  }

  private async sendStatus(s: ElectionStatus, c: DeviceConditions, now: number): Promise<boolean> {
    try {
      const reply = await this.api.postStatus(statusBody(s, this.hooks.statusEnvelope?.(c)));
      this.lastStatusAt = now;
      this.lastStatusSignature = statusSignature(s);
      this.noteSuccess();
      if (this.acceptEpoch(reply.lease.epoch)) {
        this.lastLease = reply.lease;
        this.hooks.leaseChanged?.(reply.lease);
      }
      if (reply.offer) this.pendingOffer = true;
      if (reply.pendingRotation === true) this.hooks.rotationPending?.();
      this.applyDemand(reply.demand);
      if (reply.waitsCursor !== undefined && reply.waitsCursor !== this.lastWaitsCursor) {
        this.lastWaitsCursor = reply.waitsCursor;
        this.hooks.waitsCursorChanged?.(reply.waitsCursor);
      }
      return true;
    } catch (e) {
      if (e instanceof RelayApiError) {
        if (e.relayCode === 'revoked' || e.relayCode === 'unknown_device') {
          if (this._state === 'holder') await this.stopHolding('revoked');
          this._state = 'standalone';
          this.hooks.degradedChanged?.(false);
          return false;
        }
        if (!e.isUnreachable) this.noteSuccess();
      }
      return false;
    }
  }

  private applyDemand(d: Demand): void {
    if (sameDemand(d, this.lastDemand)) return;
    this.lastDemand = d;
    this.hooks.demandChanged?.(d);
  }

  private noteSuccess(): void {
    this.lastSuccessAt = this.monotonicMs();
  }

  /** 4.10: unreachable for 120 s. Humans fall back to degraded polling for local demand; agents just stop (they never become holder here). */
  private async checkReachability(now: number): Promise<void> {
    if (this._state === 'standalone' || this._state === 'degraded' || this.lastSuccessAt === null) return;
    if (now - this.lastSuccessAt < LeaseTiming.degradedAfter) return;
    if (this._state === 'holder' || this._state === 'yielding') await this.stopHolding('relayUnreachable');
    if (isAgentKind(this.kind)) {
      this._state = 'connecting';
      return;
    }
    this._state = 'degraded';
    this.hooks.degradedChanged?.(true);
  }
}
