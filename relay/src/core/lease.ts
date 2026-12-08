import {
  CLOUD_FREE_BEFORE_START,
  LEASE_TTL,
  MIN_HOLD,
  REACQUIRE_DEBOUNCE,
  SCORE_MARGIN,
  STATUS_FRESH,
} from './constants';
import type { DeviceKind, DeviceRow, LeaseRow, Tier } from './types';

/** Pure lease state machine pieces (DESIGN 4.3 to 4.6). No I/O: everything is passed in and patches come out. */

export interface Candidate {
  id: string;
  kind: DeviceKind;
  tier: Tier;
  score: number;
  /** eligible, status fresh, not debounced after an ineligible release */
  usable: boolean;
  /** offer was ignored recently */
  skipped: boolean;
}

const tierRank = (t: Tier): number => (t === 'human' ? 1 : 0);

/** Negative when a ranks ahead of b: higher tier, higher score, then smaller device id. */
export function compareCandidates(a: Candidate, b: Candidate): number {
  return tierRank(b.tier) - tierRank(a.tier) || b.score - a.score || (a.id < b.id ? -1 : a.id > b.id ? 1 : 0);
}

export function isFresh(row: DeviceRow, now: number): boolean {
  return row.status_at !== null && now - row.status_at <= STATUS_FRESH;
}

export function isDebounced(row: DeviceRow, now: number): boolean {
  if (row.debounce === 0) return false;
  return row.eligible_since === null || now < row.eligible_since + REACQUIRE_DEBOUNCE;
}

export function toCandidate(row: DeviceRow, now: number): Candidate {
  return {
    id: row.device_id,
    kind: row.kind,
    tier: row.tier,
    score: row.score,
    usable: row.revoked_at === null && row.eligible === 1 && isFresh(row, now) && !isDebounced(row, now),
    skipped: row.skip_until !== null && now < row.skip_until,
  };
}

/** Best usable, non-skipped candidate by (tier, score, id). */
export function bestCandidate(cands: readonly Candidate[]): Candidate | null {
  return cands.filter((c) => c.usable && !c.skipped).sort(compareCandidates)[0] ?? null;
}

/**
 * Who should take over from the holder right now, if anyone (4.6 rules 2 to 4).
 * Rule 1 (holder lost eligibility) is handled by the caller, which frees the lease instead.
 */
export function findChallenger(
  holder: Candidate,
  others: readonly Candidate[],
  heldMs: number,
): Candidate | null {
  const usable = others.filter((c) => c.id !== holder.id && c.usable).sort(compareCandidates);
  if (holder.tier === 'agent') {
    const human = usable.find((c) => c.tier === 'human');
    if (human) return human; // rule 2: no margin, no minimum hold
    if (holder.kind === 'agent-cf' && heldMs >= MIN_HOLD) {
      return usable.find((c) => c.kind === 'agent-vm' && c.score >= holder.score) ?? null; // rule 4
    }
    return null;
  }
  if (heldMs < MIN_HOLD) return null;
  return usable.find((c) => c.tier === 'human' && c.score >= holder.score + SCORE_MARGIN) ?? null; // rule 3
}

export function grantedPatch(lease: LeaseRow, now: number, deviceId: string): Partial<LeaseRow> {
  return {
    state: 'HELD',
    holder: deviceId,
    epoch: lease.epoch + 1,
    granted_at: now,
    expires_at: now + LEASE_TTL,
    successor: null,
    handoff_deadline: null,
    offered_to: null,
    offer_expires_at: null,
  };
}

export function freedPatch(
  now: number,
  reason: string,
  offer?: { to: string; expiresAt: number },
): Partial<LeaseRow> {
  return {
    state: 'FREE',
    holder: null,
    granted_at: null,
    expires_at: null,
    successor: null,
    handoff_deadline: null,
    offered_to: offer?.to ?? null,
    offer_expires_at: offer?.expiresAt ?? null,
    last_release_reason: reason,
    freed_at: now,
  };
}

export interface CloudInputs {
  enabled: boolean;
  hasBundle: boolean;
  leaseFree: boolean;
  freeForMs: number;
  anyUsableCandidate: boolean;
  viewers: number;
  waits: number;
  lastStartMs: number | null;
  now: number;
}

const IDLE_SWEEP_EVERY = 30 * 60_000;
const START_COOLDOWN = 60_000;

/** 8.3 STARTING condition. The relay only calls the AgentControl hook; the container lifecycle is phase 1b. */
export function cloudAgentDecision(i: CloudInputs): 'start' | 'none' {
  if (!i.enabled || !i.hasBundle || !i.leaseFree || i.anyUsableCandidate) return 'none';
  if (i.freeForMs < CLOUD_FREE_BEFORE_START) return 'none';
  if (i.lastStartMs !== null && i.now - i.lastStartMs < START_COOLDOWN) return 'none';
  const demand = i.viewers > 0 || i.waits > 0;
  const sweepDue = i.lastStartMs === null || i.now - i.lastStartMs >= IDLE_SWEEP_EVERY;
  return demand || sweepDue ? 'start' : 'none';
}
