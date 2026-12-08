// One line per whole hour in usage.log: what WaitBoard itself spent in the hour that just ended and what the account had left, so a drained
// quota can be traced to this app or to something else sharing the token (UsageLog.swift). The file append stays in the host.
import type { CategoryUsage, RateInfo, UsageMeter } from './github';

const pad = (n: number, width = 2): string => String(Math.abs(n)).padStart(width, '0');

/** ISO 8601 at second precision in a zone: `2026-12-04T14:00:00+08:00`, `Z` for UTC (as `ISO8601DateFormatter` with a colon separator). */
export function isoInZone(atMs: number, offsetMinutes: number): string {
  const d = new Date(atMs + offsetMinutes * 60_000);
  const zone =
    offsetMinutes === 0
      ? 'Z'
      : `${offsetMinutes < 0 ? '-' : '+'}${pad(Math.trunc(Math.abs(offsetMinutes) / 60))}:${pad(Math.abs(offsetMinutes) % 60)}`;
  return `${d.getUTCFullYear()}-${pad(d.getUTCMonth() + 1)}-${pad(d.getUTCDate())}T${pad(d.getUTCHours())}:${pad(d.getUTCMinutes())}:${pad(d.getUTCSeconds())}${zone}`;
}

/**
 * `2026-12-04T14:00:00+08:00 rest=123 graphql=456 account_rest=4210/5000 account_graphql=4980/5000 by=runs-list:80,jobs:20,pr-graphql:456`
 * `by=` lists what each category spent (REST requests, GraphQL points), busiest first; it is left out when nothing was spent.
 */
export function usageLogLine(args: {
  readonly hourStart: number;
  readonly rest: number;
  readonly graphql: number;
  readonly restRate: RateInfo | null;
  readonly graphqlRate: RateInfo | null;
  readonly categories?: readonly CategoryUsage[];
  readonly offsetMinutes?: number;
}): string {
  const quota = (r: RateInfo | null): string => (r === null ? 'n/a' : `${r.remaining}/${r.limit}`);
  const by = (args.categories ?? [])
    .filter((c) => c.rest + c.graphqlPoints > 0)
    .map((c) => `${c.category}:${c.rest + c.graphqlPoints}`)
    .join(',');
  return (
    `${isoInZone(args.hourStart, args.offsetMinutes ?? 0)} rest=${args.rest} graphql=${args.graphql} account_rest=${quota(args.restRate)} account_graphql=${quota(args.graphqlRate)}` +
    (by === '' ? '' : ` by=${by}`)
  );
}

/** Call `tick` often (every minute is plenty); it returns at most one line per whole hour, covering the hour that just ended. */
export class HourlyUsageLogger {
  private lastHour: number;

  constructor(
    private readonly meter: UsageMeter,
    start: number,
    private readonly rates: () => { readonly rest: RateInfo | null; readonly graphql: RateInfo | null },
    private readonly offsetMinutes: (atMs: number) => number = () => 0,
  ) {
    this.lastHour = hourOf(start);
  }

  tick(now: number): string | undefined {
    const current = hourOf(now);
    if (current <= this.lastHour) return undefined;
    this.lastHour = current;
    const from = (current - 1) * 3_600_000;
    const to = current * 3_600_000;
    const spent = this.meter.window(from, to, now);
    const r = this.rates();
    return usageLogLine({
      hourStart: from,
      rest: spent.restCalls,
      graphql: spent.graphqlPoints,
      restRate: r.rest,
      graphqlRate: r.graphql,
      categories: this.meter.byCategory(from, to),
      offsetMinutes: this.offsetMinutes(from),
    });
  }
}

const hourOf = (ms: number): number => Math.floor(ms / 3_600_000);
