// Which finished runs still need their jobs fetched, and how many requests one poll may spend on that (Gantt.swift `Backfill`).
import type { Interval } from './gantt';
import { formatISO } from './util';

export const BACKFILL_ROUND_CAP = 20;
export const BACKFILL_HOURLY_CEILING = 400;
/** Backfill runs at most this often, however fast the app is polling (seconds). */
export const BACKFILL_PACE = 60;
export const BACKFILL_LIST_AGAIN = 1800;

/** Requests this poll may spend: at most `roundCap`, a quarter of what is left under the hourly ceiling, nothing at or past it. */
export function backfillBudget(
  usedThisHour: number,
  roundCap: number = BACKFILL_ROUND_CAP,
  ceiling: number = BACKFILL_HOURLY_CEILING,
): number {
  return usedThisHour < ceiling ? Math.min(roundCap, Math.trunc((ceiling - usedThisHour) / 4)) : 0;
}

/** Whether a run that lasted from `start` to `end` overlaps a span nobody was watching. */
export const backfillOverlaps = (start: number, end: number, windows: readonly Interval[]): boolean =>
  windows.some((w) => start <= w.end && end >= w.start);

/** Runs finished since the first unwatched span began (a run created a little earlier may still have jobs in it). */
export const backfillListPath = (repo: string, since: number): string =>
  `repos/${repo}/actions/runs?status=completed&per_page=100&created=%3E%3D${formatISO(since)}`;

/** The first `budget` items to work on now and the rest for later. */
export function backfillTake<T>(
  pending: readonly T[],
  budget: number,
): { readonly now: readonly T[]; readonly later: readonly T[] } {
  const n = Math.max(0, Math.min(budget, pending.length));
  return { now: pending.slice(0, n), later: pending.slice(n) };
}
