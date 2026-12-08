// How old a view is, from what the holder sealed and not only from what the relay says (RelaySession.swift `ViewFreshness`, DESIGN
// relay 4.8, 5.4). Requirement 7. Every number here is chosen by the relay or by a device it may impersonate, so none of it can overflow,
// move the clock more than the tolerated skew, or reach before 2020 or past a year ahead. All times are unix ms.

/** `RelayRuntime.eventClockSkew` (120 s): the skew the relay itself tolerates. */
export const EVENT_CLOCK_SKEW_MS = 120_000;
/** The holder posts a full envelope at least this often (`RelaySession.keepaliveEvery`). */
export const KEEPALIVE_EVERY_MS = 60_000;
export const FUTURE_TOLERANCE_MS = EVENT_CLOCK_SKEW_MS;
/** How long an envelope still vouches for the "nothing changed" posts that follow it. */
export const ALIVE_GRACE_MS = KEEPALIVE_EVERY_MS + 30_000;
export const EARLIEST_MS = 1_577_836_800_000; // 2020-01-01
export const FAR_FUTURE_MS = 365 * 86_400 * 1000;
/** What the relay may move a time by, in total: the holder's budget when sealing plus the follower's when reading is at most the skew. */
export const HOLDER_OFFSET_BUDGET_MS = 60_000;
export const FOLLOWER_OFFSET_BUDGET_MS = 60_000;

const limited = (offsetMs: number, budget: number): number => Math.max(-budget, Math.min(budget, offsetMs));

/** The relay-reported offset as a follower may use it when it reads a sealed time or shows one. */
export const clampOffset = (offsetMs: number): number => limited(offsetMs, FOLLOWER_OFFSET_BUDGET_MS);
/** The relay-reported offset as a holder may use it when it seals a time. */
export const clampOffsetForSealing = (offsetMs: number): number => limited(offsetMs, HOLDER_OFFSET_BUDGET_MS);

/** A time a relay or sender may claim: after 2020 and at most a year ahead of this device's clock. */
export function plausible(ms: bigint | number, nowMs: number): boolean {
  const v = typeof ms === 'bigint' ? ms : Number.isSafeInteger(ms) ? BigInt(ms) : null;
  if (v === null) return false;
  return v >= BigInt(EARLIEST_MS) && v <= BigInt(Math.round(nowMs) + FAR_FUTURE_MS);
}

/** Sealed ahead of the relay's clock by more than the tolerated skew, or not a plausible time at all (both count as refusable). */
export function isFuture(createdAtMs: bigint, nowMs: number, offsetMs: number): boolean {
  if (!plausible(createdAtMs, nowMs)) return true;
  const relayNow = BigInt(Math.round(nowMs) + clampOffset(offsetMs));
  return createdAtMs - relayNow > BigInt(FUTURE_TOLERANCE_MS);
}

/**
 * The time to show as "last updated", on the local clock: the older of the relay's `receivedAt` and what the holder sealed, never later than
 * the sealed time (plus the grace after a bare "nothing changed" post) and never later than `now`. Null when a value is implausible.
 */
export function updatedAt(
  sealedAtMs: bigint,
  receivedAtMs: number,
  alive: boolean,
  offsetMs: number,
  nowMs: number,
): number | null {
  if (!plausible(sealedAtMs, nowMs) || !plausible(receivedAtMs, nowMs)) return null;
  const sealed = Number(sealedAtMs);
  const ceiling = sealed + (alive ? ALIVE_GRACE_MS : 0);
  const shown = Math.min(ceiling, receivedAtMs) - clampOffset(offsetMs);
  return Math.min(Math.min(shown, ceiling), nowMs);
}

/** `RelayRuntime.staleEventAge` (10 min): an older event only counts toward the away summary. */
export const STALE_EVENT_AGE_MS = 600_000;
export type EventAge = 'fresh' | 'stale' | 'future';

/** Requirement 17 (`RelayRuntime.eventAge`): age from the `createdAt` the sender sealed, never the relay's `receivedAt`. */
export function eventAge(createdAtMs: bigint, nowMs: number): EventAge {
  const age = BigInt(Math.round(nowMs)) - createdAtMs;
  if (age < -BigInt(EVENT_CLOCK_SKEW_MS)) return 'future';
  return age > BigInt(STALE_EVENT_AGE_MS) ? 'stale' : 'fresh';
}
