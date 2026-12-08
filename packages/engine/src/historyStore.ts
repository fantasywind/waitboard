// Job and run durations, runner counts, backfill bookkeeping and notification de-duplication (History.swift), over the `series` port.
// The rows are mirrored in memory so every read is synchronous (medians and the board are read between awaits); writes go through to the host.
// Swift's `history.sqlite` rows are keyed by id with INSERT OR REPLACE; here a series key is the id and the newest row of a key wins.
import type { GanttJob, RunnerCountSample } from './history';
import type { NotifiedStore } from './notify';
import type { SeriesPort, SeriesRow, SeriesTable } from './ports';
import { median } from './util';

const DAY = 86_400_000;

const labelKey = (labels: readonly string[]): string =>
  labels
    .map((l) => l.toLowerCase())
    .sort()
    .join(',');

interface JobRow {
  readonly id: number;
  readonly repo: string;
  readonly labels: string;
  readonly workflow: string;
  readonly queuedAt: number;
  readonly startedAt: number;
  readonly completedAt: number;
  readonly seenAt: number;
  readonly runnerName?: string;
  readonly jobName?: string;
  readonly runID?: number;
  readonly headBranch?: string;
  readonly conclusion?: string;
}

interface RunRow {
  readonly id: number;
  readonly repo: string;
  readonly workflow: string;
  readonly duration: number;
  readonly success: boolean;
  readonly seenAt: number;
}

interface CountRow {
  readonly org: string;
  readonly arch: string;
  readonly ts: number;
  readonly online: number;
  readonly busy: number;
}

const parse = <T>(row: SeriesRow): T | null => {
  try {
    return JSON.parse(row.data) as T;
  } catch {
    return null;
  }
};

export class HistoryStore implements NotifiedStore {
  private jobs = new Map<number, JobRow>();
  private runs = new Map<number, RunRow>();
  private counts: CountRow[] = [];
  private notified = new Map<string, number>();
  private backfilled = new Map<number, number>();

  private constructor(
    private readonly series: SeriesPort,
    private readonly clock: () => number,
  ) {}

  /** Loads what the series holds (everything newer than `since`). */
  static async open(series: SeriesPort, clock: () => number, since: number): Promise<HistoryStore> {
    const h = new HistoryStore(series, clock);
    const load = (table: SeriesTable): Promise<readonly SeriesRow[]> => series.query(table, { from: since });
    const [jobs, runs, counts, notified, backfilled] = await Promise.all(
      (['jobs', 'runs', 'runnerCounts', 'notified', 'backfilled'] as const).map(load),
    );
    for (const r of jobs ?? []) {
      const j = parse<JobRow>(r);
      if (j !== null) h.jobs.set(j.id, { ...j, seenAt: r.at });
    }
    for (const r of runs ?? []) {
      const j = parse<RunRow>(r);
      if (j !== null) h.runs.set(j.id, { ...j, seenAt: r.at });
    }
    h.counts = (counts ?? []).flatMap((r) => {
      const c = parse<CountRow>(r);
      return c === null ? [] : [{ ...c, ts: r.at }];
    });
    for (const r of notified ?? []) h.notified.set(r.key, r.at);
    for (const r of backfilled ?? []) h.backfilled.set(Number(r.key), r.at);
    return h;
  }

  private write(table: SeriesTable, key: string, at: number, data: unknown): Promise<void> {
    return this.series.append(table, [{ key, at, data: JSON.stringify(data) }]);
  }

  // MARK: jobs and runs

  recordJob(args: {
    readonly id: number;
    readonly repo: string;
    readonly labels: readonly string[];
    readonly workflow: string;
    readonly queuedAt: number;
    readonly startedAt: number;
    readonly completedAt: number;
    readonly runnerName?: string;
    readonly jobName?: string;
    readonly runID?: number;
    readonly headBranch?: string;
    readonly conclusion?: string;
    readonly seenAt?: number;
  }): Promise<void> {
    const seenAt = args.seenAt ?? this.clock();
    const row: JobRow = {
      id: args.id,
      repo: args.repo,
      labels: labelKey(args.labels),
      workflow: args.workflow,
      queuedAt: args.queuedAt,
      startedAt: args.startedAt,
      completedAt: args.completedAt,
      seenAt,
      ...(args.runnerName === undefined ? {} : { runnerName: args.runnerName }),
      ...(args.jobName === undefined ? {} : { jobName: args.jobName }),
      ...(args.runID === undefined ? {} : { runID: args.runID }),
      ...(args.headBranch === undefined ? {} : { headBranch: args.headBranch }),
      ...(args.conclusion === undefined ? {} : { conclusion: args.conclusion }),
    };
    this.jobs.set(row.id, row);
    return this.write('jobs', String(row.id), seenAt, row);
  }

  recordRun(args: {
    readonly id: number;
    readonly repo: string;
    readonly workflow: string;
    readonly duration: number;
    readonly success: boolean;
  }): Promise<void> {
    const seenAt = this.clock();
    const row: RunRow = { ...args, seenAt };
    this.runs.set(row.id, row);
    return this.write('runs', String(row.id), seenAt, row);
  }

  /** Median execution time (seconds) of jobs with this label set over the past `days` days. */
  medianJob(
    labels: readonly string[],
    now: number,
    days = 7,
  ): { readonly median: number | null; readonly samples: number } {
    const key = labelKey(labels);
    const cutoff = now - days * DAY;
    const xs = [...this.jobs.values()]
      .filter((j) => j.labels === key && j.completedAt >= cutoff)
      .map((j) => (j.completedAt - j.startedAt) / 1000);
    return { median: median(xs), samples: xs.length };
  }

  /** Median duration of the last `last` successful runs of this workflow. */
  medianRun(
    repo: string,
    workflow: string,
    last = 20,
  ): { readonly median: number | null; readonly samples: number } {
    const xs = [...this.runs.values()]
      .filter((r) => r.repo === repo && r.workflow === workflow && r.success)
      .sort((a, b) => b.seenAt - a.seenAt)
      .slice(0, last)
      .map((r) => r.duration);
    return { median: median(xs), samples: xs.length };
  }

  // MARK: runner history (the Gantt chart)

  /** Finished self-hosted jobs of an organization that ended after `since`. */
  ganttJobs(org: string, since: number): readonly GanttJob[] {
    const prefix = `${org.toLowerCase()}/`;
    return [...this.jobs.values()]
      .filter(
        (j) =>
          j.completedAt >= since &&
          j.repo.toLowerCase().startsWith(prefix) &&
          j.labels.includes('self-hosted') &&
          !(j.runnerName ?? '').startsWith('GitHub Actions'),
      )
      .sort((a, b) => a.startedAt - b.startedAt)
      .map((j) => ({
        id: j.id,
        repo: j.repo,
        labels: j.labels === '' ? [] : j.labels.split(','),
        workflow: j.workflow,
        jobName: j.jobName ?? '',
        branch: j.headBranch ?? '',
        runner: j.runnerName ?? '',
        ...(j.conclusion === undefined ? {} : { conclusion: j.conclusion }),
        queuedAt: j.queuedAt,
        startedAt: j.startedAt,
        completedAt: j.completedAt,
      }));
  }

  /** One reading of how many runners of an architecture were online and busy. */
  recordRunnerCount(org: string, arch: string, online: number, busy: number, at: number): Promise<void> {
    const row: CountRow = { org, arch, ts: at, online, busy };
    this.counts = [...this.counts, row];
    return this.write('runnerCounts', `${org.toLowerCase()}|${arch}`, at, row);
  }

  runnerCounts(org: string, since: number): readonly RunnerCountSample[] {
    const o = org.toLowerCase();
    return this.counts
      .filter((c) => c.org.toLowerCase() === o && c.ts >= since)
      .sort((a, b) => a.ts - b.ts)
      .map((c) => ({ ts: c.ts, arch: c.arch, online: c.online, busy: c.busy }));
  }

  // MARK: backfill bookkeeping

  /** Of these workflow runs, the ones whose jobs were already fetched (a finished run never changes, so it is fetched once). */
  backfilledRuns(ids: readonly number[]): ReadonlySet<number> {
    return new Set(ids.filter((id) => this.backfilled.has(id)));
  }

  markBackfilled(runID: number, createdAt: number): Promise<void> {
    this.backfilled.set(runID, createdAt);
    return this.write('backfilled', String(runID), createdAt, { runID });
  }

  // MARK: notification de-duplication

  wasNotified(key: string): boolean {
    return this.notified.has(key);
  }

  markNotified(key: string, at: number): void {
    this.notified.set(key, at);
    this.pending.push(this.write('notified', key, at, {}));
  }

  /** Writes started by `markNotified` (a synchronous interface) that the engine awaits at the end of a round. */
  private pending: Promise<void>[] = [];
  async flush(): Promise<void> {
    const p = this.pending;
    this.pending = [];
    await Promise.all(p);
  }

  /** Keys of the last `windowMs` (relay 6.1 `notifiedKeys`). */
  notifiedKeys(now: number, windowMs: number): readonly string[] {
    return [...this.notified]
      .filter(([, at]) => at >= now - windowMs)
      .map(([k]) => k)
      .sort();
  }

  /**
   * Forget job and run durations (everything except notification de-duplication). The `notified` keys stay: dropping them would
   * re-announce every CI result still on the board.
   */
  async clearAll(): Promise<void> {
    this.jobs = new Map();
    this.runs = new Map();
    this.counts = [];
    this.backfilled = new Map();
    await Promise.all(
      (['jobs', 'runs', 'runnerCounts', 'backfilled'] as const).map((t) =>
        this.series.purge(t, Number.MAX_SAFE_INTEGER),
      ),
    );
  }

  async purge(olderThanDays: number, now: number): Promise<void> {
    const cutoff = now - olderThanDays * DAY;
    this.jobs = new Map([...this.jobs].filter(([, j]) => j.seenAt >= cutoff));
    this.runs = new Map([...this.runs].filter(([, r]) => r.seenAt >= cutoff));
    this.notified = new Map([...this.notified].filter(([, at]) => at >= cutoff));
    this.counts = this.counts.filter((c) => c.ts >= cutoff);
    this.backfilled = new Map([...this.backfilled].filter(([, at]) => at >= cutoff));
    await Promise.all(
      (['jobs', 'runs', 'notified', 'runnerCounts', 'backfilled'] as const).map((t) =>
        this.series.purge(t, cutoff),
      ),
    );
  }
}
