// What the chart and the panel's usage line need for one organization (Gantt.swift types), and its construction.
import { estimateNow, utilization } from './gantt';
import { archOfLabels } from './runner';

/** A self-hosted job as the chart sees it: waiting (no `startedAt`), running (no `completedAt`) or finished. Times are epoch ms. */
export interface GanttJob {
  readonly id: number;
  /** "owner/name". */
  readonly repo: string;
  readonly labels: readonly string[];
  readonly workflow: string;
  readonly jobName: string;
  readonly branch: string;
  readonly runner: string;
  readonly conclusion?: string;
  readonly queuedAt: number;
  readonly startedAt?: number;
  readonly completedAt?: number;
}

export const jobArch = (j: GanttJob): string => archOfLabels(j.labels);
export const jobRepoName = (j: GanttJob): string =>
  j.repo
    .split('/')
    .filter((p) => p !== '')
    .pop() ?? j.repo;
export const isWaiting = (j: GanttJob): boolean => j.startedAt === undefined;
export const isRunning = (j: GanttJob): boolean => j.startedAt !== undefined && j.completedAt === undefined;
export const isFailureJob = (j: GanttJob): boolean =>
  j.conclusion === 'failure' || j.conclusion === 'timed_out' || j.conclusion === 'startup_failure';
/** Waiting time in seconds before the job got a runner (still counting for a waiting job). */
export const jobWait = (j: GanttJob, now: number): number =>
  Math.max(0, ((j.startedAt ?? now) - j.queuedAt) / 1000);

/** One reading of how many runners of an architecture were online, and how many of those were busy. */
export interface RunnerCountSample {
  readonly ts: number;
  readonly arch: string;
  readonly online: number;
  readonly busy: number;
}

/** Runners guessed for one architecture from the jobs seen. */
export interface EstimatedCapacity {
  readonly arch: string;
  readonly total: number;
  readonly busy: number;
}

export interface RunnerHistory {
  readonly org: string;
  readonly jobs: readonly GanttJob[];
  readonly counts: readonly RunnerCountSample[];
  readonly hiddenArchs: readonly string[];
  readonly now: number;
  /** Busy share of available capacity for each of the last 24 hours in 15 minute steps, oldest first; null where nothing was recorded. */
  readonly util: readonly (number | null)[];
  /** The runner list is not readable (no organization admin access): capacity comes from the jobs seen, not from runner counts. */
  readonly capacityEstimated: boolean;
  /** What the panel row shows in place of the capacity bars when `capacityEstimated`. */
  readonly estimatedNow: readonly EstimatedCapacity[];
}

export function makeRunnerHistory(args: {
  readonly org: string;
  readonly jobs: readonly GanttJob[];
  readonly counts: readonly RunnerCountSample[];
  readonly hiddenArchs?: readonly string[];
  readonly now: number;
  readonly util?: readonly (number | null)[];
  readonly capacityEstimated?: boolean;
}): RunnerHistory {
  const { org, jobs, counts, now } = args;
  const hiddenArchs = args.hiddenArchs ?? [];
  const capacityEstimated = args.capacityEstimated ?? false;
  return {
    org,
    jobs,
    counts,
    hiddenArchs,
    now,
    util: args.util ?? utilization({ jobs, counts, hiddenArchs, now, estimated: capacityEstimated }),
    capacityEstimated,
    estimatedNow: capacityEstimated ? estimateNow(jobs, hiddenArchs, now) : [],
  };
}
