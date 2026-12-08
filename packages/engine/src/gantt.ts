// The runner Gantt chart: which job ran on which lane of which architecture, against the runner count at the time (Gantt.swift).
// Pure functions over `RunnerHistory`; the views only draw what `buildGantt` returns. `clockText`, tooltip strings and `rangeLine`
// are text and stay in the host (`ganttTipData` gives the numbers behind a tooltip).
import { isRunning, isWaiting, jobArch, jobRepoName, jobWait } from './history';
import type { EstimatedCapacity, GanttJob, RunnerCountSample, RunnerHistory } from './history';
import { archOrder, normalizeArch } from './runner';

/** Readings further apart than this mean the app was not running in between (seconds). */
export const GAP_THRESHOLD = 600;
export const PALETTE_SIZE = 6;
/** One chart step, seconds. */
export const STEP = 900;
/** Jobs that waited less than this are not queue pressure, only the time GitHub needs to assign a runner (seconds). */
export const QUEUE_NOISE = 20;
/** How far back each step of an estimate looks: a step's capacity is what the hour before its end shows (seconds). */
export const ESTIMATE_WINDOW = 3600;

const cmp = (a: number | string, b: number | string): number => (a < b ? -1 : a > b ? 1 : 0);

// MARK: capacity series

/** Runner count over time for one architecture: the latest reading wins until the next one, unless readings stopped coming. */
export class CapacitySeries {
  readonly arch: string;
  readonly points: readonly { readonly ts: number; readonly online: number }[];

  constructor(arch: string, samples: readonly RunnerCountSample[]) {
    this.arch = arch;
    this.points = samples
      .filter((s) => s.arch === arch)
      .sort((a, b) => a.ts - b.ts)
      .map((s) => ({ ts: s.ts, online: s.online }));
  }

  /** Runners online at `t`; undefined when the last reading is older than `threshold` (the app was not looking) or none exists yet. */
  valueAt(t: number, threshold: number = GAP_THRESHOLD): number | undefined {
    let lo = 0;
    let hi = this.points.length;
    while (lo < hi) {
      const mid = Math.floor((lo + hi) / 2);
      if ((this.points[mid] as { ts: number }).ts <= t) lo = mid + 1;
      else hi = mid;
    }
    const p = lo > 0 ? this.points[lo - 1] : undefined;
    return p !== undefined && (t - p.ts) / 1000 <= threshold ? p.online : undefined;
  }
}

export interface Interval {
  readonly start: number;
  readonly end: number;
}

export interface GanttSeg {
  readonly job: GanttJob;
  readonly lane: number;
  /** Clipped to the window. */
  readonly start: number;
  /** A running job ends at "now". */
  readonly end: number;
  /** 0..<PALETTE_SIZE for a coloured repo, PALETTE_SIZE for the grey "other". */
  readonly slot: number;
}

export interface GanttGroup {
  readonly arch: string;
  readonly lanes: number;
  readonly segs: readonly GanttSeg[];
  /** Runners available per 15 minute step, oldest first; undefined where nothing was recorded. */
  readonly capacity: readonly (number | undefined)[];
  /** Jobs waiting for a runner per step. */
  readonly queue: readonly number[];
  readonly series: CapacitySeries;
  /** `capacity` is a guess from the jobs seen (the runner list is not readable), not a count of runners. */
  readonly estimated: boolean;
}

const known = (xs: readonly (number | undefined)[]): readonly number[] =>
  xs.flatMap((x) => (x === undefined ? [] : [x]));
export const minCapacity = (g: GanttGroup): number | undefined => {
  const k = known(g.capacity);
  return k.length === 0 ? undefined : Math.min(...k);
};
export const maxCapacity = (g: GanttGroup): number | undefined => {
  const k = known(g.capacity);
  return k.length === 0 ? undefined : Math.max(...k);
};

export interface GanttLegendItem {
  /** The repo name; for the grey bucket (`other`) the host writes its own "Other". */
  readonly name: string;
  readonly slot: number;
  readonly seconds: number;
  readonly other: boolean;
}

export interface GanttChart {
  readonly hours: number;
  readonly from: number;
  readonly to: number;
  readonly groups: readonly GanttGroup[];
  /** Spans with no runner reading (the app was closed): drawn hatched. */
  readonly gaps: readonly Interval[];
  readonly legend: readonly GanttLegendItem[];
}

export const chartSteps = (c: GanttChart): number => c.hours * 4;
export const chartEstimated = (c: GanttChart): boolean => c.groups.some((g) => g.estimated);

// MARK: lanes

/** Lane of each span (input order): a job takes the lowest lane that is free at its start, so lanes equal concurrent jobs. */
export function assignLanes(spans: readonly Interval[]): readonly number[] {
  const laneEnds: number[] = [];
  const out: number[] = spans.map(() => 0);
  const order = spans
    .map((_, i) => i)
    .sort((a, b) => {
      const x = spans[a] as Interval;
      const y = spans[b] as Interval;
      return x.start - y.start || x.end - y.end || a - b;
    });
  for (const i of order) {
    const s = spans[i] as Interval;
    const free = laneEnds.findIndex((end) => end <= s.start);
    if (free >= 0) {
      laneEnds[free] = s.end;
      out[i] = free;
    } else {
      laneEnds.push(s.end);
      out[i] = laneEnds.length - 1;
    }
  }
  return out;
}

// MARK: gaps

const mergeAdjacent = (spans: readonly Interval[]): readonly Interval[] =>
  spans.reduce<Interval[]>((acc, s) => {
    const last = acc[acc.length - 1];
    if (last !== undefined && last.end >= s.start)
      acc[acc.length - 1] = { start: last.start, end: Math.max(last.end, s.end) };
    else acc.push(s);
    return acc;
  }, []);

/** Spans inside [from, to] where no reading arrived for longer than `threshold`; a gap starts at the last reading before it. */
export function findGaps(
  samples: readonly number[],
  from: number,
  to: number,
  threshold: number = GAP_THRESHOLD,
): readonly Interval[] {
  const sorted = [...samples].sort((a, b) => a - b);
  const out: Interval[] = [];
  let last: number | undefined = [...sorted].reverse().find((t) => t <= from);
  for (const t of sorted) {
    if (!(t > from && t <= to)) continue;
    if ((t - (last ?? from)) / 1000 > threshold) out.push({ start: Math.max(last ?? from, from), end: t });
    last = t;
  }
  if ((to - (last ?? from)) / 1000 > threshold) out.push({ start: Math.max(last ?? from, from), end: to });
  return mergeAdjacent(out);
}

// MARK: recording

/** Write a reading when the numbers changed or the last one is getting old; a steady count needs no row every poll. */
export function shouldRecord(args: {
  readonly previous?: { readonly at: number; readonly online: number; readonly busy: number };
  readonly online: number;
  readonly busy: number;
  readonly now: number;
  readonly heartbeat?: number;
}): boolean {
  const { previous: p, online, busy, now, heartbeat = 120 } = args;
  return p === undefined || p.online !== online || p.busy !== busy || (now - p.at) / 1000 >= heartbeat;
}

// MARK: building

export function visibleArchs(h: Pick<RunnerHistory, 'hiddenArchs' | 'counts' | 'jobs'>): readonly string[] {
  const hidden = new Set(h.hiddenArchs.map(normalizeArch));
  const all = new Set([...h.counts.map((c) => c.arch), ...h.jobs.map(jobArch)]);
  return [...all]
    .filter((a) => !hidden.has(normalizeArch(a)))
    .sort((a, b) => archOrder(a) - archOrder(b) || cmp(a, b));
}

function jobSpan(j: GanttJob, from: number, now: number): Interval | null {
  if (j.startedAt === undefined) return null;
  const start = Math.max(j.startedAt, from);
  const end = Math.min(j.completedAt ?? now, now);
  return end > start ? { start, end } : null;
}

export function buildGantt(h: RunnerHistory, hours: number): GanttChart {
  const now = h.now;
  const from = now - hours * 3600_000;
  const steps = hours * 4;
  const archs = visibleArchs(h);
  const spans = h.jobs.flatMap((j) => {
    if (!archs.includes(jobArch(j))) return [];
    const s = jobSpan(j, from, now);
    return s === null ? [] : [{ job: j, span: s }];
  });

  // repo colours by time occupied in this window, busiest first; past the palette everything is "other"
  const occupied = spans.reduce(
    (m, s) =>
      m.set(jobRepoName(s.job), (m.get(jobRepoName(s.job)) ?? 0) + (s.span.end - s.span.start) / 1000),
    new Map<string, number>(),
  );
  const ranked = [...occupied].sort((a, b) => b[1] - a[1] || cmp(a[0], b[0])).map(([k]) => k);
  const slotOf = new Map(ranked.map((name, i) => [name, Math.min(i, PALETTE_SIZE)] as const));

  const groups = archs.flatMap((arch): readonly GanttGroup[] => {
    const series = new CapacitySeries(arch, h.counts);
    const mine = spans.filter((s) => jobArch(s.job) === arch);
    const lanes = assignLanes(mine.map((s) => s.span));
    const segs: readonly GanttSeg[] = mine.map((s, i) => ({
      job: s.job,
      lane: lanes[i] as number,
      start: s.span.start,
      end: s.span.end,
      slot: slotOf.get(jobRepoName(s.job)) ?? PALETTE_SIZE,
    }));
    const archJobs = h.jobs.filter((j) => jobArch(j) === arch);
    const capacity: readonly (number | undefined)[] = h.capacityEstimated
      ? estimateCapacity(archJobs, from, steps, now)
      : Array.from({ length: steps }, (_, k) => series.valueAt(from + (k + 0.5) * STEP * 1000));
    const queue = Array.from({ length: steps }, (_, k) => {
      const t = from + (k + 0.5) * STEP * 1000;
      return archJobs.filter((j) => t >= j.queuedAt + QUEUE_NOISE * 1000 && t < (j.startedAt ?? now)).length;
    });
    const group: GanttGroup = {
      arch,
      lanes: Math.max(1, ...segs.map((s) => s.lane + 1), ...known(capacity)),
      segs,
      capacity,
      queue,
      series,
      estimated: h.capacityEstimated,
    };
    return segs.length === 0 && (maxCapacity(group) ?? 0) === 0 ? [] : [group];
  });

  const legend: GanttLegendItem[] = [...occupied]
    .filter(([k]) => (slotOf.get(k) ?? PALETTE_SIZE) < PALETTE_SIZE)
    .map(([k, seconds]) => ({ name: k, slot: slotOf.get(k) ?? 0, seconds, other: false }))
    .sort((a, b) => b.seconds - a.seconds || cmp(a.name, b.name));
  const other = [...occupied]
    .filter(([k]) => (slotOf.get(k) ?? PALETTE_SIZE) >= PALETTE_SIZE)
    .reduce((sum, [, v]) => sum + v, 0);
  if (other > 0) legend.push({ name: 'Other', slot: PALETTE_SIZE, seconds: other, other: true });

  // gaps are spans without a runner reading; an organization with no readable runner list has none to miss
  const gaps = h.capacityEstimated
    ? []
    : findGaps(
        h.counts.map((c) => c.ts),
        from,
        now,
      );
  return { hours, from, to: now, groups, gaps, legend };
}

/** Busy share of the available runners per 15 minute step over `hours`; null where no runner reading covers the step. */
export function utilization(args: {
  readonly jobs: readonly GanttJob[];
  readonly counts: readonly RunnerCountSample[];
  readonly hiddenArchs?: readonly string[];
  readonly now: number;
  readonly hours?: number;
  readonly estimated?: boolean;
}): readonly (number | null)[] {
  const { jobs, counts, now } = args;
  const hours = args.hours ?? 24;
  const estimated = args.estimated ?? false;
  const hidden = new Set((args.hiddenArchs ?? []).map(normalizeArch));
  const from = now - hours * 3600_000;
  const minutes = hours * 60;
  const series = estimated
    ? []
    : [...new Set(counts.map((c) => c.arch))]
        .filter((a) => !hidden.has(normalizeArch(a)))
        .map((a) => new CapacitySeries(a, counts));
  const guess = estimated
    ? estimateCapacity(
        jobs.filter((j) => !hidden.has(normalizeArch(jobArch(j)))),
        from,
        hours * 4,
        now,
      )
    : [];
  const busy: number[] = Array.from({ length: minutes }, () => 0);
  for (const j of jobs) {
    if (hidden.has(normalizeArch(jobArch(j)))) continue;
    const s = jobSpan(j, from, now);
    if (s === null) continue;
    const a = Math.max(0, Math.floor((s.start - from) / 60_000));
    const b = Math.min(minutes - 1, Math.ceil((s.end - from) / 60_000) - 1);
    for (let m = a; m <= b; m += 1) busy[m] = (busy[m] as number) + 1;
  }
  const perStep = STEP / 60;
  return Array.from({ length: Math.floor(minutes / perStep) }, (_, k) => {
    let cap = 0;
    let used = 0;
    let seen = false;
    for (let m = k * perStep; m < (k + 1) * perStep; m += 1) {
      const t = from + (m + 0.5) * 60_000;
      const g = guess[k];
      const values = estimated
        ? g === undefined || g === null
          ? []
          : [g]
        : known(series.map((s) => s.valueAt(t)));
      if (values.length === 0) continue;
      seen = true;
      const c = values.reduce((a, b) => a + b, 0);
      cap += c;
      used += Math.min(busy[m] as number, c);
    }
    if (!seen) return null;
    return cap > 0 ? used / cap : 0;
  });
}

// MARK: estimated capacity

/** A job that ran on one of the organization's own runners: GitHub-hosted runners ("GitHub Actions 12") are not capacity. */
export const countsAsCapacity = (j: GanttJob): boolean =>
  j.startedAt !== undefined &&
  j.labels.some((l) => l.toLowerCase() === 'self-hosted') &&
  !j.runner.startsWith('GitHub Actions');

/**
 * Runners guessed for one window: the larger of the distinct runner names that held a job in it and the most jobs running at once.
 * undefined when no job ran in the window.
 */
export function estimateWindowCapacity(
  jobs: readonly GanttJob[],
  from: number,
  to: number,
  now: number,
): number | undefined {
  const spans = jobs.flatMap((j) => {
    if (!countsAsCapacity(j) || j.startedAt === undefined) return [];
    const start = Math.max(j.startedAt, from);
    const end = Math.min(j.completedAt ?? now, to);
    return end > start ? [{ job: j, start, end }] : [];
  });
  if (spans.length === 0) return undefined;
  const names = new Set(spans.map((s) => s.job.runner).filter((r) => r !== '')).size;
  // peak overlap: sweep the span edges, ends before starts at the same instant
  const edges = spans
    .flatMap(
      (s) =>
        [
          [s.start, 1],
          [s.end, -1],
        ] as const,
    )
    .sort((a, b) => a[0] - b[0] || a[1] - b[1]);
  const peak = edges.reduce((acc, e) => ({ now: acc.now + e[1], max: Math.max(acc.max, acc.now + e[1]) }), {
    now: 0,
    max: 0,
  }).max;
  return Math.max(names, peak);
}

/** Estimated runner count per 15 minute step, oldest first, for a runner list that cannot be read; undefined where no job ran in the hour before the step. */
export function estimateCapacity(
  jobs: readonly GanttJob[],
  from: number,
  steps: number,
  now: number,
): readonly (number | undefined)[] {
  return Array.from({ length: steps }, (_, k) => {
    const end = from + (k + 1) * STEP * 1000;
    return estimateWindowCapacity(jobs, end - ESTIMATE_WINDOW * 1000, Math.min(end, now), now);
  });
}

/** The panel row's stand-in for capacity bars: per visible architecture the estimate over the last hour and the jobs running now. */
export function estimateNow(
  jobs: readonly GanttJob[],
  hiddenArchs: readonly string[],
  now: number,
): readonly EstimatedCapacity[] {
  const hidden = new Set(hiddenArchs.map(normalizeArch));
  const archs = [...new Set(jobs.filter(countsAsCapacity).map(jobArch))].filter(
    (a) => !hidden.has(normalizeArch(a)),
  );
  return archs
    .sort((a, b) => archOrder(a) - archOrder(b) || cmp(a, b))
    .flatMap((arch): readonly EstimatedCapacity[] => {
      const mine = jobs.filter((j) => jobArch(j) === arch);
      const total = estimateWindowCapacity(mine, now - ESTIMATE_WINDOW * 1000, now, now);
      if (total === undefined) return [];
      const busy = mine.filter((j) => countsAsCapacity(j) && isRunning(j)).length;
      return [{ arch, total: Math.max(total, busy), busy }];
    });
}

// MARK: tooltip data

/** The numbers behind a hovered job's tooltip; the host writes the words. */
export interface GanttTipData {
  readonly repo: string;
  readonly kind: 'waiting' | 'running' | 'success' | 'cancelled' | 'failed' | 'other';
  /** For `other`: the raw conclusion ("" when GitHub gave none). */
  readonly conclusion: string;
  readonly workflow: string;
  readonly branch: string;
  /** Epoch ms of the first clock shown. */
  readonly clockAt: number;
  readonly tookSeconds: number;
  readonly running: boolean;
  readonly waitSeconds: number;
  readonly runner: string;
  readonly runnersOnline?: number;
}

export function ganttTipData(seg: GanttSeg, group: GanttGroup, now: number): GanttTipData {
  const j = seg.job;
  const kind: GanttTipData['kind'] = isWaiting(j)
    ? 'waiting'
    : isRunning(j)
      ? 'running'
      : j.conclusion === 'success'
        ? 'success'
        : j.conclusion === 'cancelled'
          ? 'cancelled'
          : j.conclusion === 'failure' || j.conclusion === 'timed_out' || j.conclusion === 'startup_failure'
            ? 'failed'
            : 'other';
  const count = group.series.valueAt(j.startedAt ?? now);
  return {
    repo: jobRepoName(j),
    kind,
    conclusion: j.conclusion ?? '',
    workflow: j.jobName === '' || j.jobName === j.workflow ? j.workflow : `${j.workflow} / ${j.jobName}`,
    branch: j.branch,
    clockAt: j.startedAt ?? j.queuedAt,
    tookSeconds: ((j.completedAt ?? now) - (j.startedAt ?? j.queuedAt)) / 1000,
    running: isRunning(j),
    waitSeconds: jobWait(j, now),
    runner: j.runner,
    ...(count === undefined ? {} : { runnersOnline: count }),
  };
}
