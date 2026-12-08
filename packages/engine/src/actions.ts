// GitHub Actions: queued / in-progress jobs per repo, org runners, and queue estimates (Actions.swift).
import type { GitHubClient } from './github';
import { asBool, asInt, asObject, asString, objectsOf, stringsOf } from './json';
import type { JsonObject } from './json';
import { repoSlug, compareRepos } from './repo';
import type { RepoRef } from './repo';
import { archOfLabels } from './runner';
import { isoOf, poolAttempt, unwrap } from './util';

/** Swift `Date.distantPast`, epoch ms. */
export const DISTANT_PAST = -62_135_596_800_000;

export interface ActionJob {
  readonly id: number;
  readonly runID: number;
  readonly repo: RepoRef;
  readonly name: string;
  readonly labels: readonly string[];
  /** queued | in_progress | waiting */
  readonly status: string;
  /** Epoch ms. */
  readonly createdAt: number;
  readonly startedAt?: number;
  readonly runnerName?: string;
  readonly workflow: string;
  readonly runNumber: number;
  readonly runURL: string;
  readonly headSHA: string;
  readonly headBranch: string;
  // Only known for a job looked up after it finished (backfill and reconcile).
  readonly completedAt?: number;
  readonly runnerID?: number;
  readonly conclusion?: string;
}

export const isSelfHosted = (j: ActionJob): boolean =>
  j.labels.some((l) => l.toLowerCase() === 'self-hosted');
export const isQueued = (j: ActionJob): boolean => j.status !== 'in_progress';

export interface ActionRunner {
  readonly id: number;
  readonly org: string;
  readonly name: string;
  readonly online: boolean;
  readonly busy: boolean;
  readonly labels: readonly string[];
}

export const runnerArch = (r: ActionRunner): string => archOfLabels(r.labels);

export function runnerAccepts(r: ActionRunner, jobLabels: readonly string[]): boolean {
  const mine = new Set(r.labels.map((l) => l.toLowerCase()));
  return jobLabels.every((l) => mine.has(l.toLowerCase()));
}

export interface QueueSnapshot {
  readonly jobs: readonly ActionJob[];
  readonly runners: readonly ActionRunner[];
  /** Orgs where listing runners was refused. */
  readonly runnerOrgsDenied: readonly string[];
  readonly fetchedAt: number;
}

export const EMPTY_QUEUE: QueueSnapshot = {
  jobs: [],
  runners: [],
  runnerOrgsDenied: [],
  fetchedAt: DISTANT_PAST,
};

const opt = <K extends string, V>(key: K, v: V | undefined): { readonly [P in K]?: V } =>
  (v === undefined ? {} : { [key]: v }) as { readonly [P in K]?: V };

/** Jobs of a run; finished ones are skipped unless `includeCompleted` (the backfill wants exactly those). */
export function parseActionJobs(
  json: unknown,
  repo: RepoRef,
  run: JsonObject,
  includeCompleted: boolean = false,
): readonly ActionJob[] {
  const list = objectsOf(asObject(json)?.['jobs']);
  const runID = asInt(run['id']) ?? 0;
  return list.flatMap((j): readonly ActionJob[] => {
    const id = asInt(j['id']);
    const status = asString(j['status']);
    const created = isoOf(j['created_at']);
    if (
      id === undefined ||
      status === undefined ||
      !(includeCompleted || status !== 'completed') ||
      created === undefined
    )
      return [];
    return [
      {
        id,
        runID,
        repo,
        name: asString(j['name']) ?? '',
        labels: stringsOf(j['labels']) ?? [],
        status,
        createdAt: created,
        ...opt('startedAt', isoOf(j['started_at'])),
        ...opt('runnerName', asString(j['runner_name'])),
        workflow: asString(run['name']) ?? '',
        runNumber: asInt(run['run_number']) ?? 0,
        runURL: asString(run['html_url']) ?? '',
        headSHA: asString(run['head_sha']) ?? '',
        headBranch: asString(run['head_branch']) ?? asString(j['head_branch']) ?? '',
        ...opt('completedAt', isoOf(j['completed_at'])),
        ...opt('runnerID', asInt(j['runner_id'])),
        ...opt('conclusion', asString(j['conclusion'])),
      },
    ];
  });
}

export function parseActionRunners(json: unknown, org: string): readonly ActionRunner[] {
  return objectsOf(asObject(json)?.['runners']).flatMap((r): readonly ActionRunner[] => {
    const id = asInt(r['id']);
    const name = asString(r['name']);
    if (id === undefined || name === undefined) return [];
    const labels = objectsOf(r['labels']).flatMap((l) => {
      const n = asString(l['name']);
      return n === undefined ? [] : [n];
    });
    return [
      { id, org, name, online: asString(r['status']) === 'online', busy: asBool(r['busy']) ?? false, labels },
    ];
  });
}

export async function fetchActionJobs(client: GitHubClient, repo: RepoRef): Promise<readonly ActionJob[]> {
  // both run lists at once, then every run's jobs at once
  const lists = await poolAttempt(['queued', 'in_progress'], (status) =>
    client
      .rest(`repos/${repoSlug(repo)}/actions/runs?status=${status}&per_page=30`, 'queue-runs')
      .then((r) => r.json),
  );
  const seen = new Set<number>();
  const runs: { readonly id: number; readonly run: JsonObject }[] = [];
  for (const list of lists) {
    const json = unwrap(list);
    for (const run of objectsOf(asObject(json)?.['workflow_runs']).slice(0, 20)) {
      const id = asInt(run['id']);
      if (id === undefined || seen.has(id)) continue;
      seen.add(id);
      runs.push({ id, run });
    }
  }
  const details = await poolAttempt(runs, (r) =>
    client
      .rest(`repos/${repoSlug(repo)}/actions/runs/${r.id}/jobs?per_page=100`, 'queue-jobs')
      .then((x) => parseActionJobs(x.json, repo, r.run)),
  );
  return details.flatMap((d) => unwrap(d));
}

export async function fetchActionRunners(
  client: GitHubClient,
  org: string,
): Promise<readonly ActionRunner[]> {
  const r = await client.rest(`orgs/${org}/actions/runners?per_page=100`, 'runners');
  return parseActionRunners(r.json, org);
}

/** A repo with nothing running is asked at most this often (seconds). */
export const IDLE_QUEUE_EVERY = 300;

/** Which repos' queues to ask about this round. `lastAsked` is keyed by repo slug (as written), values epoch ms. */
export function dueQueueRepos(
  repos: readonly RepoRef[],
  hot: ReadonlySet<string>,
  lastAsked: ReadonlyMap<string, number>,
  now: number,
  idleEvery: number = IDLE_QUEUE_EVERY,
): readonly RepoRef[] {
  return repos.filter((r) => {
    const asked = lastAsked.get(repoSlug(r));
    return hot.has(repoSlug(r).toLowerCase()) || asked === undefined || (now - asked) / 1000 >= idleEvery;
  });
}

const labelKey = (labels: readonly string[]): string =>
  [...new Set(labels.map((l) => l.toLowerCase()))].sort().join('\u0000');

/** Queued jobs that compete for the same runners (same label set), oldest first. */
export function queueLine(job: ActionJob, jobs: readonly ActionJob[]): readonly ActionJob[] {
  const key = labelKey(job.labels);
  return jobs
    .filter((j) => isQueued(j) && labelKey(j.labels) === key)
    .sort((a, b) => a.createdAt - b.createdAt || a.id - b.id);
}

/** 1-based position, undefined when the job is not queued. */
export function queuePosition(job: ActionJob, jobs: readonly ActionJob[]): number | undefined {
  const i = queueLine(job, jobs).findIndex((j) => j.id === job.id);
  return i < 0 ? undefined : i + 1;
}

/** ceil(jobs ahead / usable runners) * median job duration. Fewer than `minSamples` samples: no estimate. */
export function startEstimate(args: {
  readonly ahead: number;
  readonly runners: number;
  readonly medianJob: number | null;
  readonly samples: number;
  readonly minSamples?: number;
}): number | undefined {
  const { ahead, runners, medianJob, samples, minSamples = 5 } = args;
  if (runners <= 0 || samples < minSamples || medianJob === null) return undefined;
  return Math.max(Math.ceil(ahead / runners), 1) * medianJob;
}

/** Keep the previous number when the new one moved less than two minutes, so the panel does not flicker. */
export function smoothEstimate(
  previous: number | undefined,
  next: number | undefined,
  threshold: number = 120,
): number | undefined {
  if (next === undefined) return undefined;
  return previous !== undefined && Math.abs(previous - next) < threshold ? previous : next;
}

/** What happened to jobs/runs between two polls: those that vanished have finished and are looked up once. */
export function vanishedIDs(
  previous: ReadonlySet<number>,
  current: ReadonlySet<number>,
): ReadonlySet<number> {
  return new Set([...previous].filter((id) => !current.has(id)));
}

export const sortRepos = (repos: readonly RepoRef[]): readonly RepoRef[] => [...repos].sort(compareRepos);
