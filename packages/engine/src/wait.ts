// What the app and `waitboard wait` exchange (WaitModel.swift types, WaitEvaluator.swift verdict rules).
// File handling (`WaitFiles`, `WaitRequestStore`, `writeAtomically`) and argument parsing stay in the host.
import { repoFromSlug } from './repo';
import type { RepoRef } from './repo';
import { shortSHA } from './util';

export type WaitKind = 'run' | 'pr' | 'sha';

/** A `waitboard wait` request. Times are epoch ms. */
export interface WaitRequest {
  readonly id: string;
  readonly kind: WaitKind;
  readonly repo: string;
  readonly run?: number;
  readonly pr?: number;
  readonly sha?: string;
  readonly workflow?: string;
  readonly createdAt: number;
  readonly expiresAt: number;
}

export const waitRepoRef = (w: WaitRequest): RepoRef | null => repoFromSlug(w.repo);

export const WAIT_STATE_VERSION = 1;

export interface WaitRun {
  readonly repo: string;
  readonly id: number;
  readonly workflow: string;
  readonly headSha: string;
  readonly branch: string;
  readonly event: string;
  readonly pr?: number;
  /** queued | in_progress | completed | waiting ... */
  readonly status: string;
  /** success | failure | cancelled | ... */
  readonly conclusion?: string;
  readonly failedJobs: readonly string[];
  readonly url: string;
  readonly createdAt?: number;
  readonly updatedAt: number;
}

export const isRunComplete = (r: WaitRun): boolean => r.status === 'completed';

export interface WaitCounts {
  readonly pass: number;
  readonly fail: number;
  readonly run: number;
  readonly queue: number;
  readonly cancelled: number;
}

export const EMPTY_COUNTS: WaitCounts = { pass: 0, fail: 0, run: 0, queue: 0, cancelled: 0 };
export const countsTotal = (c: WaitCounts): number => c.pass + c.fail + c.run + c.queue + c.cancelled;

export interface WaitPR {
  readonly repo: string;
  readonly number: number;
  readonly headSha: string;
  readonly open: boolean;
  readonly url: string;
  readonly checks: WaitCounts;
  readonly failedChecks: readonly string[];
  readonly updatedAt: number;
}

export interface WaitQuota {
  readonly limit: number;
  readonly remaining: number;
  readonly resetAt?: number;
}

export interface WaitRate {
  readonly rest?: WaitQuota;
  readonly graphql?: WaitQuota;
}

/** What the app made of one request file; `notFound` means GitHub does not know the target. */
export interface WaitAck {
  readonly id: string;
  /** tracking | notFound */
  readonly status: string;
}

/** One merge train repo, as `waitboard train` prints it. */
export interface WaitTrain {
  readonly repo: string;
  /** idle | waiting | ci | failed | merging | deploying | released */
  readonly phase: string;
  readonly readable: boolean;
  readonly driver?: string;
  readonly trainPR?: number;
  readonly trainURL?: string;
  readonly ciDone?: number;
  readonly ciTotal?: number;
  readonly membersTotal?: number;
  readonly membersMerged?: number;
  readonly waiting: number;
  readonly removed: number;
  readonly stalled: boolean;
  readonly lastActivityAt?: number;
  readonly lastReleaseAt?: number;
  /** True: the deploy branch's newest commit; false: the latest closed train PR. */
  readonly releaseIsDeploy: boolean;
}

export interface WaitSource {
  /** "relay" | "local" */
  readonly mode: string;
  readonly holder?: string;
  readonly holderKind?: string;
  readonly degraded: boolean;
}

export interface WaitState {
  readonly version: number;
  readonly updatedAt: number;
  readonly pollInterval: number;
  /** The app's process id, so the CLI can tell a quit app from a quiet one. */
  readonly pid?: number;
  readonly runs: readonly WaitRun[];
  readonly prs: readonly WaitPR[];
  readonly rate: WaitRate;
  readonly waits: readonly WaitAck[];
  readonly trains: readonly WaitTrain[];
  readonly source?: WaitSource;
}

/**
 * State is trusted while it is younger than 3 minutes, or than one poll turn plus a minute when the app polls slower than that
 * (low quota stretches the turn to 5 minutes; falling back to `gh` then would spend more of the scarce quota, not less).
 */
export const isStateFresh = (s: WaitState, now: number): boolean =>
  (now - s.updatedAt) / 1000 <= Math.max(180, s.pollInterval + 60);

// MARK: verdicts

export const WaitExit = { success: 0, failure: 1, usage: 2, cancelled: 3, timeout: 4 } as const;
export type WaitExitCode = (typeof WaitExit)[keyof typeof WaitExit];

export type WaitVerdict =
  /** Still going: a one-line progress text, and the PR head being followed (to notice a push). */
  | { readonly kind: 'pending'; readonly progress: string; readonly head?: string }
  | { readonly kind: 'done'; readonly code: WaitExitCode; readonly line: string };

/** How long a PR may show no checks at all before it counts as "has none", and how long a commit may show no run (seconds). */
export const NO_CHECKS_AFTER = 5 * 60;
export const NO_RUN_AFTER = 10 * 60;
/** A run of a commit is only final once its sibling workflows had time to appear. */
export const SIBLING_GRACE = 30;

const pad2 = (n: number): string => (n < 10 ? `0${n}` : String(n));

export function shortDuration(seconds: number): string {
  const s = Math.max(0, Math.round(seconds));
  if (s < 60) return `${s}s`;
  if (s < 3600) return `${Math.floor(s / 60)}m${pad2(s % 60)}s`;
  return `${Math.floor(s / 3600)}h${pad2(Math.floor((s % 3600) / 60))}m`;
}

function exitCodeFor(conclusion: string | undefined): WaitExitCode {
  switch (conclusion ?? '') {
    case 'success':
    case 'neutral':
    case 'skipped':
      return WaitExit.success;
    case 'cancelled':
      return WaitExit.cancelled;
    default:
      return WaitExit.failure;
  }
}

const describeRun = (r: WaitRun): string =>
  `${r.repo} run ${r.id}${r.workflow === '' ? '' : ` "${r.workflow}"`}`;

function finish(r: WaitRun): WaitVerdict {
  const code = exitCodeFor(r.conclusion);
  const line = [
    `waitboard: ${describeRun(r)}: ${r.conclusion ?? 'completed'}`,
    code === WaitExit.success && r.createdAt !== undefined
      ? ` in ${shortDuration((r.updatedAt - r.createdAt) / 1000)}`
      : '',
    r.failedJobs.length > 0 ? `; failed jobs: ${r.failedJobs.join(', ')}` : '',
    r.url !== '' ? `; ${r.url}` : '',
  ].join('');
  return { kind: 'done', code, line };
}

const done = (code: WaitExitCode, line: string): WaitVerdict => ({ kind: 'done', code, line });
const pending = (progress: string, head?: string): WaitVerdict =>
  head === undefined ? { kind: 'pending', progress } : { kind: 'pending', progress, head };

const sameRepoName = (a: string, b: string): boolean => a.toLowerCase() === b.toLowerCase();

/** Whether a run belongs to a sha-kind wait request (repo, commit prefix, optional workflow name). */
export function runMatchesWait(r: WaitRun, w: WaitRequest): boolean {
  const sha = w.sha?.toLowerCase();
  if (
    !sameRepoName(r.repo, w.repo) ||
    sha === undefined ||
    sha === '' ||
    !r.headSha.toLowerCase().startsWith(sha)
  )
    return false;
  return w.workflow === undefined || r.workflow.toLowerCase() === w.workflow.toLowerCase();
}

/** Decides what `waitboard wait` should say and return from a state.json (or an equivalent state built from `gh`). Pure. */
export function evaluateWait(w: WaitRequest, state: WaitState, now: number): WaitVerdict {
  const waited = (now - w.createdAt) / 1000;
  if (state.waits.find((a) => a.id === w.id)?.status === 'notFound') {
    return done(
      WaitExit.failure,
      `waitboard: ${w.repo} ${w.kind === 'pr' ? `PR #${w.pr ?? 0}` : `run ${w.run ?? 0}`} was not found`,
    );
  }
  switch (w.kind) {
    case 'run': {
      const r = state.runs.find((x) => x.id === w.run && sameRepoName(x.repo, w.repo));
      if (r === undefined)
        return pending(
          `waitboard: ${w.repo} run ${w.run ?? 0}: waiting for its first status (${shortDuration(waited)})`,
        );
      if (isRunComplete(r)) return finish(r);
      const since =
        r.createdAt === undefined ? shortDuration(waited) : shortDuration((now - r.createdAt) / 1000);
      return pending(`waitboard: ${describeRun(r)}: ${r.status} for ${since}`);
    }
    case 'sha': {
      const sha = (w.sha ?? '').toLowerCase();
      const mine = state.runs.filter(
        (r) =>
          sameRepoName(r.repo, w.repo) &&
          r.headSha.toLowerCase().startsWith(sha) &&
          (w.workflow === undefined || r.workflow.toLowerCase() === w.workflow.toLowerCase()),
      );
      if (mine.length === 0) {
        if (waited >= NO_RUN_AFTER) {
          return done(
            WaitExit.timeout,
            `waitboard: no workflow run appeared for ${w.repo}@${shortSHA(sha)}${w.workflow === undefined ? '' : ` (${w.workflow})`} after ${shortDuration(waited)}`,
          );
        }
        return pending(`waitboard: ${w.repo}@${shortSHA(sha)}: no run yet (${shortDuration(waited)})`);
      }
      const open = mine.filter((r) => !isRunComplete(r));
      const created = mine.flatMap((r) => (r.createdAt === undefined ? [] : [r.createdAt]));
      const newest = created.length === 0 ? undefined : Math.max(...created);
      const settling =
        w.workflow === undefined && newest !== undefined && (now - newest) / 1000 < SIBLING_GRACE;
      if (open.length > 0 || settling) {
        const names = (open.length === 0 ? mine : open)
          .map((r) => (r.workflow === '' ? String(r.id) : r.workflow))
          .join(', ');
        return pending(
          `waitboard: ${w.repo}@${shortSHA(sha)}: ${open.length} of ${mine.length} runs still going (${names})`,
        );
      }
      const first = mine[0];
      if (mine.length === 1 && first !== undefined) return finish(first);
      const codes = mine.map((r) => exitCodeFor(r.conclusion));
      const overall: WaitExitCode = codes.includes(WaitExit.failure)
        ? WaitExit.failure
        : codes.includes(WaitExit.cancelled)
          ? WaitExit.cancelled
          : WaitExit.success;
      const bad = mine.filter((r) => exitCodeFor(r.conclusion) !== WaitExit.success);
      const lines = bad.map(
        (r) =>
          `; ${r.workflow === '' ? String(r.id) : r.workflow} ${r.conclusion ?? ''}${r.failedJobs.length === 0 ? '' : ` (${r.failedJobs.join(', ')})`}`,
      );
      const url = (bad[0] ?? mine[0])?.url;
      const line = `waitboard: ${w.repo}@${shortSHA(sha)}: ${mine.length} runs, ${overall === WaitExit.success ? 'all succeeded' : `${bad.length} not successful`}${lines.join('')}${url !== undefined && url !== '' ? `; ${url}` : ''}`;
      return done(overall, line);
    }
    case 'pr': {
      const p = state.prs.find((x) => x.number === w.pr && sameRepoName(x.repo, w.repo));
      if (p === undefined)
        return pending(
          `waitboard: ${w.repo}#${w.pr ?? 0}: waiting for its first status (${shortDuration(waited)})`,
        );
      const c = p.checks;
      const total = countsTotal(c);
      const head = shortSHA(p.headSha);
      const tag = `waitboard: ${w.repo}#${p.number} @${head}`;
      if (!p.open)
        return done(WaitExit.cancelled, `waitboard: ${w.repo}#${p.number} is no longer open; ${p.url}`);
      if (total === 0) {
        if (waited >= NO_CHECKS_AFTER) return done(WaitExit.success, `${tag}: no checks reported; ${p.url}`);
        return pending(`${tag}: no checks yet (${shortDuration(waited)})`, p.headSha);
      }
      if (c.run + c.queue > 0) {
        return pending(
          `${tag}: ${c.pass + c.fail + c.cancelled}/${total} checks done${c.fail > 0 ? `, ${c.fail} failed` : ''}`,
          p.headSha,
        );
      }
      if (c.fail > 0)
        return done(
          WaitExit.failure,
          `${tag}: ${c.fail} of ${total} checks failed: ${p.failedChecks.join(', ')}; ${p.url}`,
        );
      if (c.cancelled > 0)
        return done(WaitExit.cancelled, `${tag}: ${c.cancelled} of ${total} checks cancelled; ${p.url}`);
      return done(WaitExit.success, `${tag}: all ${total} checks passed; ${p.url}`);
    }
  }
}
