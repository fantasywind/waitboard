// Small shared helpers: ISO dates, median, short SHA, the async pool that replaces `Parallel`, and `attempt`.
// `Fmt.*` stays in the host (it renders localized text).
import { GitHubError } from './github';
import type { GitHubFailure } from './github';

const ISO_PATTERN = /^(\d{4})-(\d{2})-(\d{2})T(\d{2}):(\d{2}):(\d{2})(?:\.(\d+))?(Z|[+-]\d{2}:\d{2})$/;

const isLeapYear = (y: number): boolean => (y % 4 === 0 && y % 100 !== 0) || y % 400 === 0;

const daysInMonth = (y: number, m: number): number =>
  m === 2 ? (isLeapYear(y) ? 29 : 28) : m === 4 || m === 6 || m === 9 || m === 11 ? 30 : 31;

/**
 * ISO 8601 date-time to epoch milliseconds, or null.
 * Accepts `yyyy-MM-ddTHH:mm:ss` with optional fractional seconds (any number of digits, truncated to ms) and `Z` or `±hh:mm`,
 * which is what `ISO8601DateFormatter` (internet date-time, with and without fractional seconds) accepts.
 */
export function parseISO(s: string | null | undefined): number | null {
  if (s === null || s === undefined || s === '') return null;
  const m = ISO_PATTERN.exec(s);
  if (m === null) return null;
  const [year, month, day, hour, minute, second] = [m[1], m[2], m[3], m[4], m[5], m[6]].map((x) => Number(x));
  if (
    year === undefined ||
    month === undefined ||
    day === undefined ||
    hour === undefined ||
    minute === undefined ||
    second === undefined
  ) {
    return null;
  }
  if (month < 1 || month > 12 || day < 1 || day > daysInMonth(year, month)) return null;
  if (hour > 23 || minute > 59 || second > 59) return null;
  const zone = m[8] ?? 'Z';
  const offsetMinutes =
    zone === 'Z'
      ? 0
      : (zone.startsWith('-') ? -1 : 1) * (Number(zone.slice(1, 3)) * 60 + Number(zone.slice(4, 6)));
  if (zone !== 'Z' && (Number(zone.slice(1, 3)) > 23 || Number(zone.slice(4, 6)) > 59)) return null;
  const millis = m[7] === undefined ? 0 : Number(`${m[7]}000`.slice(0, 3));
  const date = new Date(0);
  date.setUTCFullYear(year, month - 1, day);
  date.setUTCHours(hour, minute, second, millis);
  return date.getTime() - offsetMinutes * 60_000;
}

/** Epoch ms to the wire v1 date form: seconds precision, UTC, `2026-12-05T03:04:05Z` (sub-second part dropped). */
export function formatISO(ms: number): string {
  return new Date(Math.floor(ms / 1000) * 1000).toISOString().replace('.000Z', 'Z');
}

export function median(xs: readonly number[]): number | null {
  if (xs.length === 0) return null;
  const s = [...xs].sort((a, b) => a - b);
  const n = s.length;
  const mid = Math.floor(n / 2);
  return n % 2 === 1 ? (s[mid] as number) : ((s[mid - 1] as number) + (s[mid] as number)) / 2;
}

export function shortSHA(sha: string): string {
  return sha.slice(0, 7);
}

/**
 * Runs `work` over `items` with at most `limit` in flight and returns the results in input order.
 * If `work` rejects, the pool rejects; use `poolAttempt` when one failure must only cost its own slot.
 */
export async function pool<T, R>(
  items: readonly T[],
  work: (item: T, index: number) => Promise<R>,
  limit: number = 6,
): Promise<readonly R[]> {
  const results: R[] = [];
  let next = 0;
  const worker = async (): Promise<void> => {
    for (;;) {
      const i = next;
      next += 1;
      if (i >= items.length) return;
      results[i] = await work(items[i] as T, i);
    }
  };
  const workers = Math.min(Math.max(limit, 1), items.length);
  await Promise.all(Array.from({ length: workers }, () => worker()));
  return results;
}

/** A throwing job captured as a value, so one failure does not stop its siblings. */
export type Attempt<R> =
  { readonly ok: true; readonly value: R } | { readonly ok: false; readonly failure: GitHubFailure };

/** `GitHubError` keeps its failure; anything else counts as `offline` (as Swift `attempt`). */
export async function attempt<R>(body: () => Promise<R>): Promise<Attempt<R>> {
  try {
    return { ok: true, value: await body() };
  } catch (e) {
    return { ok: false, failure: e instanceof GitHubError ? e.failure : { kind: 'offline' } };
  }
}

/** `pool` over jobs that may fail: each slot holds its own success or failure, order kept. */
export function poolAttempt<T, R>(
  items: readonly T[],
  work: (item: T, index: number) => Promise<R>,
  limit: number = 6,
): Promise<readonly Attempt<R>[]> {
  return pool(items, (item, index) => attempt(() => work(item, index)), limit);
}

/** `parseISO` of an unknown JSON value: a string that parses, else undefined. */
export function isoOf(v: unknown): number | undefined {
  return typeof v === 'string' ? (parseISO(v) ?? undefined) : undefined;
}

/** The value of a captured job, or its failure thrown again (Swift `Result.get()`). */
export function unwrap<R>(a: Attempt<R>): R {
  if (a.ok) return a.value;
  throw new GitHubError(a.failure);
}
