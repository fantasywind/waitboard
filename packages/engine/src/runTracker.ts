// Workflow runs for state.json: the recent runs of the watched repos plus whatever `waitboard wait` asked for (RunTracker.swift).
// Listing a repo's runs is an ETag request, so an unchanged list costs no quota. Not re-entrant: the engine drives it from one task.
import {
  buildCheckQuery,
  parseCheckData,
  prTarget,
  targetKey,
  failedChecks,
  unfinishedChecks,
} from './checkQuery';
import type { CheckSnapshot } from './checkQuery';
import type { GitHubClient, UsageCategory } from './github';
import { asInt, asObject, asString, objectsOf } from './json';
import type { JsonObject } from './json';
import { compareRepos, repoSlug } from './repo';
import type { RepoRef } from './repo';
import { isoOf, poolAttempt } from './util';
import { EMPTY_COUNTS, isRunComplete, runMatchesWait, waitRepoRef } from './wait';
import type { WaitAck, WaitCounts, WaitPR, WaitRequest, WaitRun } from './wait';

/** Finished runs stay in state.json this long (seconds). */
export const RUN_WINDOW = 2 * 3600;
/** A repo nobody is waiting on is listed at most this often unless something in it is running. */
const IDLE_LIST_EVERY = 300;
/** A repo with something running is listed at most this often for state.json. */
const HOT_LIST_EVERY = 60;
const FAILED_JOB_LOOKUPS_PER_POLL = 3;
const REFRESH_LOOKUPS_PER_POLL = 4;

/** `board`: the whole round (watched repos, unfinished runs, failed job names). `waitersOnly`: just the targets of `waitboard wait`. */
export type TrackerScope = 'board' | 'waitersOnly';

export function parseRun(j: JsonObject, repo: string, now: number): WaitRun | null {
  const id = asInt(j['id']);
  const status = asString(j['status']);
  if (id === undefined || status === undefined) return null;
  const pr = objectsOf(j['pull_requests'])
    .map((p) => asInt(p['number']))
    .find((n) => n !== undefined);
  const conclusion = asString(j['conclusion']);
  const createdAt = isoOf(j['created_at']);
  return {
    repo,
    id,
    workflow: asString(j['name']) ?? '',
    headSha: asString(j['head_sha']) ?? '',
    branch: asString(j['head_branch']) ?? '',
    event: asString(j['event']) ?? '',
    ...(pr === undefined ? {} : { pr }),
    status,
    ...(conclusion === undefined ? {} : { conclusion }),
    failedJobs: [],
    url: asString(j['html_url']) ?? '',
    ...(createdAt === undefined ? {} : { createdAt }),
    updatedAt: isoOf(j['updated_at']) ?? createdAt ?? now,
  };
}

export const parseRuns = (json: unknown, repo: string, now: number): readonly WaitRun[] =>
  objectsOf(asObject(json)?.['workflow_runs']).flatMap((r) => {
    const run = parseRun(r, repo, now);
    return run === null ? [] : [run];
  });

export const isFailureConclusion = (c: string | undefined): boolean =>
  c === 'failure' || c === 'timed_out' || c === 'startup_failure' || c === 'action_required';

export const prKey = (repo: string, n: number): string => `${repo.toLowerCase()}#${n}`;

/** A PR snapshot as state.json shows it: counts per check status and the names of the failed checks. */
export function prEntry(s: CheckSnapshot): WaitPR | null {
  if (s.target.kind !== 'pr') return null;
  const checks = s.checks.reduce<WaitCounts>((c, k) => ({ ...c, [k.status]: c[k.status] + 1 }), EMPTY_COUNTS);
  return {
    repo: repoSlug(s.target.repo),
    number: s.target.number,
    headSha: s.sha,
    open: s.prOpen,
    url: s.prURL ?? '',
    checks,
    failedChecks: failedChecks(s).map((c) => c.name),
    updatedAt: s.fetchedAt,
  };
}

/** Plain-data copy of the tracker, for handoff and checkpoints. */
export interface TrackerState {
  readonly runs: readonly WaitRun[];
  readonly failedJobs: ReadonlyMap<number, readonly string[]>;
  readonly prSnapshots: ReadonlyMap<string, CheckSnapshot>;
  readonly acks: ReadonlyMap<string, string>;
  readonly listedAt: ReadonlyMap<string, number>;
  readonly firstSeen: ReadonlyMap<number, number>;
}

const without = <K, V>(m: ReadonlyMap<K, V>, keep: (k: K, v: V) => boolean): Map<K, V> =>
  new Map([...m].filter(([k, v]) => keep(k, v)));

export class RunTracker {
  private runs = new Map<number, WaitRun>();
  private failedJobs = new Map<number, readonly string[]>();
  private prSnapshots = new Map<string, CheckSnapshot>();
  private acks = new Map<string, string>();
  private listedAt = new Map<string, number>();
  private firstSeen = new Map<number, number>();

  exportState(): TrackerState {
    return {
      runs: [...this.runs.values()],
      failedJobs: this.failedJobs,
      prSnapshots: this.prSnapshots,
      acks: this.acks,
      listedAt: this.listedAt,
      firstSeen: this.firstSeen,
    };
  }

  /** API paths of the runs still being asked about: unfinished ones, and finished ones inside the window (lower case). */
  livePaths(now: number): ReadonlySet<string> {
    const cutoff = now - RUN_WINDOW * 1000;
    return new Set(
      [...this.runs.values()]
        .filter((r) => !isRunComplete(r) || r.updatedAt >= cutoff)
        .flatMap((r) => {
          const base = `repos/${r.repo}/actions/runs/${r.id}`.toLowerCase();
          return [base, `${base}/jobs?per_page=100`];
        }),
    );
  }

  importState(s: TrackerState): void {
    this.runs = new Map(s.runs.map((r) => [r.id, r]));
    this.failedJobs = new Map(s.failedJobs);
    this.prSnapshots = new Map(s.prSnapshots);
    this.acks = new Map(s.acks);
    this.listedAt = new Map(s.listedAt);
    this.firstSeen = new Map(s.firstSeen);
  }

  /** True once the request needs no more polling: its run finished, its runs for the commit all finished, or its PR checks all finished. */
  satisfied(w: WaitRequest, now: number): boolean {
    switch (w.kind) {
      case 'run': {
        const r = w.run === undefined ? undefined : this.runs.get(w.run);
        return r !== undefined && isRunComplete(r);
      }
      case 'sha': {
        const mine = [...this.runs.values()].filter((r) => runMatchesWait(r, w));
        if (mine.length === 0 || !mine.every(isRunComplete)) return false;
        // sibling workflows of the same push appear a few seconds apart: give them 30 s unless one workflow was named
        if (w.workflow !== undefined) return true;
        const seen = mine.flatMap((r) => {
          const t = this.firstSeen.get(r.id);
          return t === undefined ? [] : [t];
        });
        return seen.length === 0 ? true : (now - Math.max(...seen)) / 1000 >= 30;
      }
      case 'pr': {
        const s = w.pr === undefined ? undefined : this.prSnapshots.get(prKey(w.repo, w.pr));
        return s !== undefined && (!s.prOpen || (s.checks.length > 0 && unfinishedChecks(s).length === 0));
      }
    }
  }

  hasPending(waiters: readonly WaitRequest[], now: number): boolean {
    return waiters.some((w) => !this.satisfied(w, now) && this.acks.get(w.id) !== 'notFound');
  }

  // MARK: polling

  /** `repos`: watched repos, listed when `hot` (something running there, lowercase slugs) or when their last listing is old. */
  async poll(args: {
    readonly client: GitHubClient;
    readonly repos: readonly RepoRef[];
    readonly hot: ReadonlySet<string>;
    readonly waiters: readonly WaitRequest[];
    readonly now: number;
    readonly scope?: TrackerScope;
  }): Promise<void> {
    const { client, repos, hot, waiters, now } = args;
    const board = (args.scope ?? 'board') === 'board';
    const live = waiters.filter((w) => w.expiresAt > now);
    this.acks = without(this.acks, (k) => live.some((w) => w.id === k));
    const pending = live.filter((w) => !this.satisfied(w, now));
    // a sha waiter with the full sha asks for exactly that commit's runs; anything else needs the repo's recent list
    const exactSHA = (w: WaitRequest): boolean => w.kind === 'sha' && Array.from(w.sha ?? '').length === 40;
    const waitRepos = new Map<string, RepoRef>(
      pending
        .filter((w) => board || (w.kind === 'sha' && !exactSHA(w)))
        .flatMap((w) => {
          const r = waitRepoRef(w);
          return r === null ? [] : [[repoSlug(r), r] as const];
        }),
    );

    // 1. recent runs of each repo (one ETag request each; an unchanged list answers 304 and costs nothing)
    const tracked = new Set(
      [...this.runs.values()].filter((r) => !isRunComplete(r)).map((r) => r.repo.toLowerCase()),
    );
    const toList = new Map(waitRepos);
    if (board) {
      for (const r of repos) {
        const s = repoSlug(r).toLowerCase();
        const every = hot.has(s) || tracked.has(s) ? HOT_LIST_EVERY : IDLE_LIST_EVERY;
        const at = this.listedAt.get(s);
        if (at === undefined || (now - at) / 1000 >= every - 2) toList.set(repoSlug(r), r);
      }
    }
    const paths: { readonly repo: RepoRef; readonly path: string; readonly category: UsageCategory }[] = [
      ...toList.values(),
    ]
      .sort(compareRepos)
      .map((r) => ({
        repo: r,
        path: `repos/${repoSlug(r)}/actions/runs?per_page=30`,
        category: waitRepos.has(repoSlug(r)) ? 'wait-target' : 'runs-list',
      }));
    for (const w of pending.filter(exactSHA)) {
      const r = waitRepoRef(w);
      if (r !== null && w.sha !== undefined) {
        paths.push({
          repo: r,
          path: `repos/${repoSlug(r)}/actions/runs?head_sha=${w.sha}&per_page=30`,
          category: 'wait-target',
        });
      }
    }
    const lists = await poolAttempt(paths, (p) => client.rest(p.path, p.category).then((x) => x.json));
    const listedNow = new Set<number>();
    const cutoff = now - RUN_WINDOW * 1000;
    lists.forEach((answer, i) => {
      const repo = (paths[i] as (typeof paths)[number]).repo;
      if (!answer.ok) return;
      if (board) this.listedAt.set(repoSlug(repo).toLowerCase(), now);
      // the list also holds old runs: only those inside the window are worth keeping unless somebody waits for them
      for (const r of parseRuns(answer.value, repoSlug(repo), now)) {
        if (!isRunComplete(r) || r.updatedAt >= cutoff || live.some((w) => runMatchesWait(r, w))) {
          this.absorb(r, now);
          listedNow.add(r.id);
        }
      }
    });

    // 2. runs that were unfinished and fell off the listing, and run ids somebody waits for that no listing showed
    const lookups: { readonly repo: string; readonly id: number; readonly category: UsageCategory }[] = board
      ? [...this.runs.values()]
          .filter((r) => !isRunComplete(r) && !listedNow.has(r.id))
          .sort((a, b) => a.id - b.id)
          .slice(0, REFRESH_LOOKUPS_PER_POLL)
          .map((r) => ({ repo: r.repo, id: r.id, category: 'run' }))
      : [];
    for (const w of live) {
      if (w.kind === 'run' && !this.satisfied(w, now) && this.acks.get(w.id) !== 'notFound') {
        const id = w.run;
        if (id !== undefined && !listedNow.has(id) && !lookups.some((l) => l.id === id)) {
          lookups.push({ repo: w.repo, id, category: 'wait-target' });
        }
      }
    }
    const singles = await poolAttempt(lookups, (l) =>
      client.rest(`repos/${l.repo}/actions/runs/${l.id}`, l.category).then((x) => x.json),
    );
    singles.forEach((answer, i) => {
      const { repo, id } = lookups[i] as (typeof lookups)[number];
      if (answer.ok) {
        const o = asObject(answer.value);
        const r = o === undefined ? null : parseRun(o, repo, now);
        if (r !== null) this.absorb(r, now);
      } else if (answer.failure.kind === 'notFound') {
        const w = live.find((x) => x.kind === 'run' && x.run === id);
        if (w !== undefined) this.acks.set(w.id, 'notFound');
        this.runs.delete(id);
      }
    });

    // 3. pull requests somebody waits for (one GraphQL request for all of them)
    const prTargets = pending.flatMap((w) => {
      const r = waitRepoRef(w);
      return w.kind === 'pr' && r !== null && w.pr !== undefined ? [{ w, r, n: w.pr }] : [];
    });
    if (prTargets.length > 0) {
      const targets = prTargets.map((t) => prTarget(t.r, t.n));
      const [answer] = await poolAttempt([0], () => client.graphql(buildCheckQuery(targets), 'wait-target'));
      if (answer !== undefined && answer.ok) {
        const parsed = parseCheckData(answer.value, targets, now);
        for (const t of prTargets) {
          const s = parsed.get(targetKey(prTarget(t.r, t.n)));
          if (s !== undefined) this.prSnapshots.set(prKey(repoSlug(t.r), t.n), s);
          else this.acks.set(t.w.id, 'notFound');
        }
      }
    }

    // 4. names of the failed jobs of failed runs inside the window, looked up once per run and kept
    const needJobs = [...this.runs.values()]
      .filter(
        (r) =>
          isRunComplete(r) &&
          isFailureConclusion(r.conclusion) &&
          !this.failedJobs.has(r.id) &&
          r.updatedAt >= cutoff &&
          (board || live.some((w) => runMatchesWait(r, w) || (w.kind === 'run' && w.run === r.id))),
      )
      .sort((a, b) => b.updatedAt - a.updatedAt || b.id - a.id)
      .slice(0, FAILED_JOB_LOOKUPS_PER_POLL);
    const jobCategory: UsageCategory = board ? 'jobs' : 'wait-target';
    const jobAnswers = await poolAttempt(needJobs, (r) =>
      client.rest(`repos/${r.repo}/actions/runs/${r.id}/jobs?per_page=100`, jobCategory).then((x) => x.json),
    );
    jobAnswers.forEach((answer, i) => {
      const r = needJobs[i] as WaitRun;
      if (answer.ok) {
        const jobs = objectsOf(asObject(answer.value)?.['jobs']);
        this.failedJobs.set(
          r.id,
          jobs
            .flatMap((j) => (isFailureConclusion(asString(j['conclusion'])) ? [asString(j['name'])] : []))
            .flatMap((n) => (n === undefined ? [] : [n])),
        );
      } else if (answer.failure.kind === 'notFound' || answer.failure.kind === 'forbidden') {
        this.failedJobs.set(r.id, []);
      }
    });

    // 5. forget what left the window
    this.runs = without(
      this.runs,
      (id, r) =>
        !isRunComplete(r) ||
        r.updatedAt >= cutoff ||
        live.some((w) => runMatchesWait(r, w) || (w.kind === 'run' && w.run === id)),
    );
    this.failedJobs = without(this.failedJobs, (k) => this.runs.has(k));
    this.firstSeen = without(this.firstSeen, (k) => this.runs.has(k));
    const keepPR = new Set(live.flatMap((w) => (w.pr === undefined ? [] : [prKey(w.repo, w.pr)])));
    this.prSnapshots = without(this.prSnapshots, (k) => keepPR.has(k));
  }

  private absorb(r: WaitRun, now: number): void {
    if (!this.firstSeen.has(r.id)) this.firstSeen.set(r.id, now);
    this.runs.set(r.id, r);
  }

  // MARK: output

  runEntries(now: number): readonly WaitRun[] {
    const cutoff = now - RUN_WINDOW * 1000;
    return [...this.runs.values()]
      .filter((r) => !isRunComplete(r) || r.updatedAt >= cutoff)
      .map((r): WaitRun => ({ ...r, failedJobs: this.failedJobs.get(r.id) ?? [] }))
      .sort((a, b) => b.updatedAt - a.updatedAt || b.id - a.id);
  }

  prEntries(): readonly WaitPR[] {
    return [...this.prSnapshots.values()]
      .flatMap((s) => {
        const e = prEntry(s);
        return e === null ? [] : [e];
      })
      .sort((a, b) => (a.repo < b.repo ? -1 : a.repo > b.repo ? 1 : 0) || a.number - b.number);
  }

  waitAcks(waiters: readonly WaitRequest[]): readonly WaitAck[] {
    return waiters.map((w) => ({ id: w.id, status: this.acks.get(w.id) ?? 'tracking' }));
  }
}
