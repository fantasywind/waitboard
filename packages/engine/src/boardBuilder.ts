// Turns sessions + GitHub data into the board: rows, runner groups and the menu bar status (BoardBuilder.swift).
// Texts are descriptors; ordering, tones and estimates are decided here.
import {
  isQueued,
  isSelfHosted,
  queuePosition,
  runnerAccepts,
  runnerArch,
  startEstimate as queueStartEstimate,
} from './actions';
import type { ActionJob, ActionRunner, QueueSnapshot } from './actions';
import { emptyBoard, makeMenuStatus } from './board';
import type {
  Banner,
  BoardState,
  CheckRow,
  CIResult,
  CIRow,
  RunnerGroupRow,
  RunnerLine,
  RunnerMember,
  RunnerMemberJob,
  RunnerState,
  TrainRow,
} from './board';
import {
  failedChecks,
  snapshotFinishedAt,
  snapshotStartedAt,
  targetKey,
  unfinishedChecks,
} from './checkQuery';
import type { CheckSnapshot, CheckStatus, TrainComment } from './checkQuery';
import { desc, fmt, isBlank, list, literal } from './descriptor';
import type { Descriptor } from './descriptor';
import type { GitHubFailure } from './github';
import { isRunnerArchHidden } from './prefs';
import type { Prefs } from './prefs';
import { repoSlug } from './repo';
import type { GitContext, RepoRef } from './repo';
import { ARCH_OTHER, archOfLabels } from './runner';
import { archText, queueText } from './runnerSummary';
import { sessionPRRefs } from './session';
import type { Session } from './session';
import type { Tone } from './tone';
import { effectiveTrains } from './train';
import type { TrainConfig } from './train';
import type { TrainData } from './trainData';
import { trustedTrainAuthors } from './trainAuthors';
import { boardedText, dropReason, firstLine, isRemoval } from './trainNote';
import { trainStatusRows } from './trainStatus';

export interface Median {
  readonly median: number | null;
  readonly samples: number;
}

export interface BoardInput {
  /** Epoch ms. */
  readonly now: number;
  readonly sessions: readonly Session[];
  readonly formatUnreadable?: boolean;
  readonly cliVersions?: readonly string[];
  readonly contexts?: Readonly<Record<string, GitContext>>;
  readonly snapshots?: readonly CheckSnapshot[];
  readonly trainSnapshots?: readonly CheckSnapshot[];
  readonly queue: QueueSnapshot;
  readonly githubFailure?: GitHubFailure;
  readonly lastGitHubOK?: number;
  readonly prefs: Prefs;
  readonly seenFailures?: ReadonlySet<string>;
  readonly medianJob?: (labels: readonly string[]) => Median;
  readonly medianRun?: (repo: string, workflow: string) => Median;
  /** Merge train config per repo (lowercased slug); undefined: the hand-added repos in prefs. */
  readonly trains?: ReadonlyMap<string, TrainConfig>;
  readonly trainData?: readonly TrainData[];
  /** Known integrator accounts per repo (lowercased slug). */
  readonly trainIntegrators?: ReadonlyMap<string, readonly string[]>;
}

export const FAILURE_WINDOW = 6 * 3600;
/** How long a finished session's PRs stay on the board: long enough to see overnight CI results (seconds). */
export const FINISHED_SESSION_WINDOW = 24 * 3600;

const cmp = (a: string, b: string): number => (a < b ? -1 : a > b ? 1 : 0);
const sortBy = <T>(xs: readonly T[], key: (x: T) => string): readonly T[] =>
  [...xs].sort((a, b) => cmp(key(a), key(b)));
const times = (xs: readonly (number | undefined)[]): readonly number[] =>
  xs.flatMap((x) => (x === undefined ? [] : [x]));
const min = (xs: readonly number[]): number | undefined => (xs.length === 0 ? undefined : Math.min(...xs));
const lit = (s: string): Descriptor => literal(s);
const opt = <K extends string, V>(key: K, v: V | undefined): { readonly [P in K]?: V } =>
  v === undefined ? {} : ({ [key]: v } as { readonly [P in K]?: V });

/** Sessions whose CI should still be tracked: running ones, plus finished ones inside the window. */
export function trackedSessions(sessions: readonly Session[], now: number): readonly Session[] {
  return sessions.filter(
    (s) =>
      s.phase !== 'done' ||
      (now - (s.lastTerminalAt ?? s.updatedAt ?? -Infinity)) / 1000 < FINISHED_SESSION_WINDOW,
  );
}

/** "Related sessions: A, B, 1 more"; more than two names collapse into a count. */
export function related(names: readonly string[]): Descriptor | undefined {
  const unique = names.filter((n, i) => names.indexOf(n) === i);
  if (unique.length === 0) return undefined;
  const shown =
    unique.length > 2
      ? [...unique.slice(0, 2).map(lit), desc('%d more', unique.length - 2)]
      : unique.map(lit);
  return desc('Related sessions: %@', list(...shown));
}

export function trainConfigsOf(
  input: Pick<BoardInput, 'trains' | 'prefs'>,
): ReadonlyMap<string, TrainConfig> {
  return input.trains ?? effectiveTrains([], input.prefs.trainRepos);
}

export function latestTrainComment(s: CheckSnapshot, trusted: ReadonlySet<string>): TrainComment | undefined {
  return [...s.comments]
    .reverse()
    .find(
      (c) => c.author !== undefined && trusted.has(c.author.toLowerCase()) && c.body.trim().startsWith('🚂'),
    );
}

function trustedFor(input: BoardInput, repo: RepoRef): ReadonlySet<string> {
  const slug = repoSlug(repo).toLowerCase();
  return trustedTrainAuthors(
    input.trainData?.find((d) => d.repo.toLowerCase() === slug),
    input.trainIntegrators?.get(slug),
  );
}

export function firstPRNumber(text: string): number | undefined {
  // "#104", or a PR URL ("…/pull/104") as older integrators wrote it.
  for (const re of [/#(\d+)/, /\/pull\/(\d+)/]) {
    const m = re.exec(text);
    if (m !== null) return Number(m[1]);
  }
  return undefined;
}

export function buildBoard(input: BoardInput): BoardState {
  const now = input.now;
  const snapshots = input.snapshots ?? [];
  const trainSnapshots = input.trainSnapshots ?? [];
  const tracked = trackedSessions(input.sessions, now);
  const unreadable = input.formatUnreadable ?? false;

  // 1. map each snapshot to the sessions that own it
  const owners = new Map<string, Session[]>();
  const own = (key: string, s: Session): void => {
    owners.set(key, [...(owners.get(key) ?? []), s]);
  };
  if (!unreadable) {
    for (const s of tracked) {
      for (const pr of sessionPRRefs(s).slice(-5))
        own(targetKey({ kind: 'pr', repo: pr.repo, number: pr.number }), s);
      const ctx = input.contexts?.[s.id];
      if (ctx?.branch !== undefined)
        own(targetKey({ kind: 'branch', repo: ctx.repo, branch: ctx.branch }), s);
    }
  }
  const trains = trainConfigsOf(input);
  const openPRs = snapshots.filter((s) => s.target.kind === 'pr' && s.prOpen);
  const isTrain = (s: CheckSnapshot): boolean => {
    const c = trains.get(repoSlug(s.target.repo).toLowerCase());
    return c !== undefined && s.labels.some((l) => l === c.memberLabel || l === c.failedLabel);
  };
  const redundantBranch = (s: CheckSnapshot): boolean => {
    const t = s.target;
    if (t.kind !== 'branch') return false;
    return openPRs.some(
      (o) => sameRepo(o.target.repo, t.repo) && (o.sha === s.sha || o.headRef === t.branch),
    );
  };

  const ordered = sortBy(snapshots, (s) => targetKey(s.target));
  const ciRows: CIRow[] = [];
  const results: CIResult[] = [];
  for (const snap of ordered) {
    if (snap.checks.length === 0 || isTrain(snap) || !snap.prOpen || redundantBranch(snap)) continue;
    const sessionList = owners.get(targetKey(snap.target)) ?? [];
    if (sessionList.length === 0 && !unreadable) continue;
    const label = labelFor(snap);
    results.push(makeResult(snap, sessionList, label));
    const row = makeCIRow(snap, sessionList, input);
    if (row !== null) ciRows.push(row);
  }
  // A merge train's own PR is a CI run too: one row per train, its sessions are those of the members riding it.
  for (const train of sortBy(trainSnapshots, (s) => targetKey(s.target))) {
    if (train.checks.length === 0 || train.target.kind !== 'pr') continue;
    const { repo, number } = train.target;
    const riders = ordered.filter((snap) => {
      const c = latestTrainComment(snap, trustedFor(input, snap.target.repo))?.body;
      return (
        snap.prOpen &&
        isTrain(snap) &&
        sameRepo(snap.target.repo, repo) &&
        c !== undefined &&
        firstPRNumber(c) === number
      );
    });
    const sessionList = riders.flatMap((r) => owners.get(targetKey(r.target)) ?? []);
    const row = makeCIRow(train, sessionList, input);
    if (row !== null) ciRows.push(row);
  }
  const rank = (t: Tone): number => (t === 'fail' ? 0 : t === 'queue' ? 1 : t === 'run' ? 2 : 3);
  const ci = [...ciRows].sort((a, b) => rank(a.tone) - rank(b.tone) || a.elapsedSort - b.elapsedSort);

  // 2. merge train
  const trainRows = ordered.flatMap((snap) => {
    if (!snap.prOpen || !isTrain(snap)) return [];
    const sessionList = owners.get(targetKey(snap.target));
    return sessionList === undefined || sessionList.length === 0
      ? []
      : [makeTrainRow(snap, sessionList, input, trains)];
  });
  const train = sortBy(trainRows, (r) => r.id);
  const trainRepos = [...new Set(train.map((t) => t.repo))].sort(cmp);

  const trainStatus = trainStatusRows(input.trainData ?? [], now, input.prefs);

  // 3. runners
  const runners = runnerGroups(input);
  const runnerFull = runners.some((r) => r.total > 0 && r.busy >= r.total && r.queued > 0);

  // 4. degradation banners
  const banners = makeBanners(input);

  // 5. menu bar item
  const seen = input.seenFailures ?? new Set<string>();
  const unseenFail = ci.some((r) => r.tone === 'fail' && !r.stale && !seen.has(r.failureKey ?? ''));
  const menu = makeMenuStatus({
    // One dot per CI run = one per CI row; a merge train has its own row, shared by all its members.
    running: ci.filter((r) => r.tone === 'run').length,
    queued: ci.filter((r) => r.tone === 'queue').length,
    unseenFailure: unseenFail,
    offline: input.githubFailure !== undefined,
  });

  return {
    ...emptyBoard(input.lastGitHubOK ?? now),
    ci,
    results,
    failureKeys: ci.flatMap((r) => (r.failureKey === undefined ? [] : [r.failureKey])),
    train,
    trainRepos,
    trainStatus,
    runners,
    runnerFull,
    banners,
    menu,
  };
}

const sameRepo = (a: RepoRef, b: RepoRef): boolean => a.owner === b.owner && a.name === b.name;

// MARK: CI rows

export function labelFor(s: CheckSnapshot): string {
  return s.target.kind === 'pr'
    ? `${s.target.repo.name} #${s.target.number}`
    : `${s.target.repo.name} ${s.target.branch}`;
}

const commitURL = (s: CheckSnapshot): string | undefined =>
  s.sha === '' ? undefined : `https://github.com/${repoSlug(s.target.repo)}/commit/${s.sha}`;

function makeResult(s: CheckSnapshot, sessions: readonly Session[], label: string): CIResult {
  const failed = failedChecks(s);
  const outcome =
    failed.length > 0
      ? 'failed'
      : unfinishedChecks(s).length > 0
        ? 'pending'
        : s.checks.every((c) => c.status === 'pass')
          ? 'passed'
          : 'other';
  return {
    key: targetKey(s.target),
    sha: s.sha,
    outcome,
    failedNames: failed.map((c) => c.name),
    checkCount: s.checks.length,
    ...opt('finishedAt', snapshotFinishedAt(s)),
    ...opt('startedAt', snapshotStartedAt(s)),
    sessionKey: sessions[0]?.name ?? s.target.repo.name,
    sessionNames: sessions.map((x) => x.name),
    label,
    ...opt('prURL', s.prURL ?? commitURL(s)),
    ...opt(
      'runURL',
      failed[0]?.runURL ?? s.checks.flatMap((c) => (c.runURL === undefined ? [] : [c.runURL]))[0],
    ),
  };
}

const orderRank = (s: CheckStatus): number =>
  s === 'fail' ? 0 : s === 'run' ? 1 : s === 'queue' ? 2 : s === 'pass' ? 3 : 4;
/** Progress bar order: passed, failed, running, queued. */
const segmentRank = (s: CheckStatus): number =>
  s === 'pass' ? 0 : s === 'fail' ? 1 : s === 'run' ? 2 : s === 'queue' ? 3 : 4;

/** The sessions related to a row. A session named like the repo is left out (the title says it already); empty hides the line. */
export function waitingParts(
  sessions: readonly Session[],
  repoName: string,
  ended: boolean,
): readonly Descriptor[] {
  if (sessions.length === 0) return [desc('No matching session')];
  const names = sessions.map((s) => s.name).filter((n) => n.trim().toLowerCase() !== repoName.toLowerCase());
  if (names.length === 0) return ended ? [desc('Related sessions ended')] : [];
  const r = related(names);
  return ended && r !== undefined ? [r, desc('Ended')] : r === undefined ? [] : [r];
}

/** Start estimate for a queued job from runners and history; `explain` is the "how it is computed" text. */
function startEstimateOf(
  job: ActionJob,
  position: number,
  input: BoardInput,
): { readonly start: number; readonly explain: Descriptor } | undefined {
  const usable = input.queue.runners.filter(
    (r) => r.online && r.org.toLowerCase() === job.repo.owner.toLowerCase() && runnerAccepts(r, job.labels),
  );
  const hist = input.medianJob?.(job.labels) ?? { median: null, samples: 0 };
  const start = queueStartEstimate({
    ahead: position - 1,
    runners: usable.length,
    medianJob: hist.median,
    samples: hist.samples,
  });
  if (start === undefined || hist.median === null) return undefined;
  return {
    start,
    explain: desc(
      '%1$d jobs ahead ÷ %2$d usable runners × median job %3$@ (last 7 days, same runner labels) ≈ starts in %4$@.',
      position - 1,
      usable.length,
      fmt('approx', hist.median),
      fmt('estimate', start),
    ),
  };
}

function makeCIRow(s: CheckSnapshot, sessions: readonly Session[], input: BoardInput): CIRow | null {
  const now = input.now;
  const failed = failedChecks(s);
  const unfinished = unfinishedChecks(s);
  const recentFail =
    failed.length > 0 &&
    (now - (snapshotFinishedAt(s) ?? s.committedAt ?? s.fetchedAt)) / 1000 < FAILURE_WINDOW;
  if (unfinished.length === 0 && !recentFail) return null;

  const jobs = input.queue.jobs;
  const queuedJobs = jobs.filter(
    (j) => sameRepo(j.repo, s.target.repo) && j.headSHA === s.sha && isQueued(j),
  );
  const tone: Tone = failed.length > 0 ? 'fail' : s.checks.some((c) => c.status === 'run') ? 'run' : 'queue';
  const start =
    min([...times([snapshotStartedAt(s)]), ...queuedJobs.map((j) => j.createdAt)]) ??
    s.committedAt ??
    s.fetchedAt;
  const passed = s.checks.filter((c) => c.status === 'pass').length;

  let parts: Descriptor[] = [];
  let rowParts: Descriptor[] = [];
  let eta: Descriptor | undefined;
  let etaSeconds: number | undefined;
  const positions = queuedJobs.flatMap((j) => {
    const p = queuePosition(j, jobs);
    return p === undefined ? [] : [p];
  });
  const passedText = desc('%d/%d passed', passed, s.checks.length);
  if (tone === 'fail') {
    const first = failed[0];
    parts = [
      desc('Failed'),
      failed.length === 1
        ? lit(first?.name ?? '')
        : desc('%1$@ and others (%2$d)', first?.name ?? '', failed.length),
    ];
    rowParts = parts.slice(0, 2);
    if (unfinished.length > 0) parts.push(desc('%d not finished', unfinished.length));
  } else if (tone === 'queue') {
    parts = [desc('Queued')];
    rowParts = [desc('Queued')];
    if (passed > 0) parts.push(passedText);
    const p = min(positions);
    const job = p === undefined ? undefined : queuedJobs.find((j) => queuePosition(j, jobs) === p);
    if (p !== undefined && job !== undefined) {
      parts.push(desc('#%d in queue', p));
      rowParts.push(desc('#%d in queue', p));
      const est = startEstimateOf(job, p, input);
      if (est !== undefined) {
        parts.push(desc('starts in %@', fmt('estimate', est.start)));
        eta = est.explain;
      }
    }
  } else {
    parts = [desc('Running'), passedText];
    rowParts = [desc('Running'), passedText];
    const wf =
      s.checks.find((c) => c.status === 'run')?.workflow ??
      s.checks.flatMap((c) => (c.workflow === undefined ? [] : [c.workflow]))[0];
    if (wf !== undefined) {
      const m = input.medianRun?.(repoSlug(s.target.repo), wf) ?? { median: null, samples: 0 };
      if (m.samples >= 5 && m.median !== null) {
        const remain = m.median - (now - start) / 1000;
        if (remain > 60) {
          parts.push(desc('done in %@', fmt('estimate', remain)));
          etaSeconds = remain;
        }
        eta = desc(
          "Estimated from the median of this workflow's last %1$d successful runs (%2$@).",
          m.samples,
          fmt('approx', m.median),
        );
      }
    }
  }

  const stale = input.githubFailure !== undefined;
  if (stale) {
    parts.push(desc('data as of %@', fmt('time', s.fetchedAt)));
    rowParts.push(desc('data as of %@', fmt('time', s.fetchedAt)));
  }
  const ended = sessions.length > 0 && sessions.every((x) => x.phase === 'done');
  const checks: readonly CheckRow[] = [...s.checks]
    .sort((a, b) => orderRank(a.status) - orderRank(b.status))
    .map((c) => {
      let time: Descriptor;
      switch (c.status) {
        case 'pass':
        case 'fail':
        case 'cancelled': {
          const d =
            c.startedAt !== undefined && c.completedAt !== undefined
              ? Math.max(0, (c.completedAt - c.startedAt) / 1000)
              : undefined;
          time = d === undefined ? lit('—') : desc('%@', fmt('clock', d));
          break;
        }
        case 'run':
          time =
            c.startedAt === undefined
              ? desc('Running')
              : desc('%@ so far', fmt('duration', (now - c.startedAt) / 1000));
          break;
        case 'queue':
          time = desc('queue.wait', fmt('duration', (now - start) / 1000));
          break;
      }
      return { name: c.name, status: c.status, time, ...opt('url', c.url) };
    });
  const title =
    s.target.kind === 'pr'
      ? `${s.target.repo.name} · #${s.target.number}`
      : `${s.target.repo.name} · ${s.target.branch}`;
  const key = targetKey(s.target);
  const oldestQueued = [...queuedJobs].sort((a, b) => a.createdAt - b.createdAt)[0];
  const arch = oldestQueued === undefined ? undefined : archOfLabels(oldestQueued.labels);
  return {
    id: key,
    sha: s.sha,
    title,
    subtitle: s.prTitle ?? s.headline,
    elapsedSeconds: (now - start) / 1000,
    status: parts,
    rowStatus: rowParts,
    tone,
    segments: s.checks.map((c) => c.status).sort((a, b) => segmentRank(a) - segmentRank(b)),
    sessions: waitingParts(sessions, s.target.repo.name, ended),
    checks,
    ...opt('eta', eta),
    ...opt('prURL', s.prURL ?? commitURL(s)),
    ...opt(
      'runURL',
      failed[0]?.runURL ??
        unfinished.flatMap((c) => (c.runURL === undefined ? [] : [c.runURL]))[0] ??
        s.checks.flatMap((c) => (c.runURL === undefined ? [] : [c.runURL]))[0],
    ),
    stale,
    notifyOn: input.prefs.markedTargets.includes(key),
    ...(tone === 'fail' ? { failureKey: `${key}:${s.sha}` } : {}),
    elapsedSort: -((now - start) / 1000),
    ...opt('etaSeconds', etaSeconds),
    ...opt('runnerLabel', arch === undefined || arch === ARCH_OTHER ? undefined : arch),
    ...opt(
      'waitedSeconds',
      oldestQueued === undefined ? undefined : Math.max(0, (now - oldestQueued.createdAt) / 1000),
    ),
  };
}

// MARK: train

function makeTrainRow(
  s: CheckSnapshot,
  sessions: readonly Session[],
  input: BoardInput,
  trains: ReadonlyMap<string, TrainConfig>,
): TrainRow {
  if (s.target.kind !== 'pr') throw new Error('train rows come from PR snapshots');
  const { repo, number } = s.target;
  const slug = repoSlug(repo);
  const failedLabel = trains.get(slug.toLowerCase())?.failedLabel ?? 'train-failed';
  const names = sessions.map((x) => x.name);
  const latest = latestTrainComment(s, trustedFor(input, repo));
  const sinceMs = latest?.at;
  const common = { prTitle: s.prTitle ?? s.headline, note: latest?.body ?? '' };
  const title = `${repo.name} · #${number}`;
  const note = latest === undefined ? undefined : firstLine(latest.body).trim();
  const base = {
    id: targetKey(s.target),
    title,
    ...opt('url', s.prURL),
    ...(sinceMs === undefined ? {} : { sinceSeconds: Math.max(0, (input.now - sinceMs) / 1000) }),
    repo: slug,
    prTitle: common.prTitle,
    note: common.note,
    sessionNames: names,
  };
  const out = s.labels.includes(failedLabel) || (note !== undefined && isRemoval(note));
  if (out) {
    const reason = note === undefined ? undefined : dropReason(note);
    return {
      ...base,
      position: 'removed',
      text: reason === undefined || isBlank(reason) ? [] : [reason],
      tone: 'warn',
    };
  }
  const parts: Descriptor[] = note === undefined ? [] : [boardedText(note)].filter((d) => !isBlank(d));
  let tone: Tone = 'run';
  const num = note === undefined ? undefined : firstPRNumber(note);
  const trainSnap =
    num === undefined
      ? undefined
      : input.trainSnapshots?.find((t) => t.target.kind === 'pr' && t.target.number === num);
  if (trainSnap !== undefined) {
    const done = trainSnap.checks.filter((c) => c.status === 'pass').length;
    if (failedChecks(trainSnap).length > 0) {
      parts.push(desc('CI %@', desc('Failed')));
      tone = 'fail';
    } else if (unfinishedChecks(trainSnap).length === 0 && trainSnap.checks.length > 0) {
      parts.push(desc('CI %@', desc('Passed')));
      tone = 'pass';
    } else {
      parts.push(desc('CI %@ %@', desc('Running'), desc('%d/%d passed', done, trainSnap.checks.length)));
    }
  }
  return { ...base, position: 'boarded', text: parts, tone };
}

// MARK: runners

/** The job a busy runner is running: the newest started job of that organization reported on a runner of that name. */
function runningJobOf(runner: ActionRunner, jobs: readonly ActionJob[]): RunnerMemberJob | undefined {
  const mine = jobs.filter(
    (j) =>
      !isQueued(j) && j.runnerName === runner.name && j.repo.owner.toLowerCase() === runner.org.toLowerCase(),
  );
  const newest = mine.reduce<ActionJob | undefined>((best, j) => {
    if (best === undefined) return j;
    const a = j.startedAt ?? j.createdAt;
    const b = best.startedAt ?? best.createdAt;
    return a > b || (a === b && j.id > best.id) ? j : best;
  }, undefined);
  return newest === undefined
    ? undefined
    : { repo: newest.repo.name, name: newest.name, startedAt: newest.startedAt ?? newest.createdAt };
}

const stateOf = (r: ActionRunner): RunnerState => (r.busy ? 'busy' : r.online ? 'idle' : 'offline');
const stateText = (s: RunnerState): Descriptor =>
  desc(s === 'busy' ? 'Busy' : s === 'idle' ? 'Idle' : 'Offline');
const byAge = (a: ActionJob, b: ActionJob): number => a.createdAt - b.createdAt || a.id - b.id;

function queueLines(jobs: readonly ActionJob[], now: number): readonly RunnerLine[] {
  return jobs.slice(0, 5).map((j, i) => ({
    left: lit(`${i + 1}  ${j.repo.name} #${j.runNumber} · ${j.name}`),
    right: desc('%@', fmt('duration', (now - j.createdAt) / 1000)),
  }));
}

function runnerGroups(input: BoardInput): readonly RunnerGroupRow[] {
  const now = input.now;
  const q = input.queue;
  const groups = new Map<string, ActionRunner[]>();
  for (const r of q.runners) {
    if (!(r.online || r.busy)) continue;
    const key = `${r.org}|${runnerArch(r)}`;
    groups.set(key, [...(groups.get(key) ?? []), r]);
  }
  const rows: RunnerGroupRow[] = [];
  const claimed = new Set<number>();
  for (const key of [...groups.keys()].sort(cmp)) {
    const members = groups.get(key) as ActionRunner[];
    const org = (members[0] as ActionRunner).org;
    const arch = runnerArch(members[0] as ActionRunner);
    const names = new Set(members.map((m) => m.name));
    const queued = q.jobs
      .filter(
        (j) =>
          isQueued(j) &&
          isSelfHosted(j) &&
          j.repo.owner.toLowerCase() === org.toLowerCase() &&
          members.some((m) => runnerAccepts(m, j.labels)),
      )
      .sort(byAge);
    queued.forEach((j) => claimed.add(j.id));
    const running = q.jobs.filter(
      (j) => !isQueued(j) && j.runnerName !== undefined && names.has(j.runnerName),
    );
    const busy = members.filter((m) => m.busy).length;
    const oldest = queued.length === 0 ? 0 : Math.max(...queued.map((j) => (now - j.createdAt) / 1000));
    const text = [
      archText(busy, members.length, arch),
      ...(queued.length === 0 ? [] : [queueText(queued.length, oldest)]),
    ];
    const tone: Tone = busy >= members.length && queued.length > 0 ? 'warn' : busy > 0 ? 'run' : 'neutral';
    const table: readonly RunnerMember[] = q.runners
      .filter((r) => r.org === org)
      .sort((a, b) => cmp(a.name, b.name))
      .map((r) => {
        const job = r.busy ? runningJobOf(r, q.jobs) : undefined;
        return { name: r.name, arch: runnerArch(r), state: stateOf(r), busy: r.busy, ...opt('job', job) };
      });
    const others: readonly RunnerLine[] = q.runners
      .filter((r) => r.org === org && !names.has(r.name))
      .map((r) => ({
        left: lit(r.name),
        right: desc('%@ · %@', desc(runnerArch(r)), stateText(stateOf(r))),
      }));
    rows.push({
      id: key,
      name: desc('%@ · %@', lit(org), lit(arch)),
      busy,
      total: members.length,
      queued: queued.length,
      oldestWait: oldest,
      text,
      tone,
      running: running.map((j) => ({
        left: lit(j.runnerName ?? ''),
        right: desc(
          '%@ · %@ · %@',
          lit(j.repo.name),
          lit(j.name),
          desc('%@ so far', fmt('duration', (now - (j.startedAt ?? j.createdAt)) / 1000)),
        ),
      })),
      queue: queueLines(queued, now),
      queueMore: Math.max(0, queued.length - 5),
      others,
      inferred: true,
      org,
      arch,
      members: table,
      queuedJobIDs: queued.map((j) => j.id),
      accessDenied: false,
    });
  }
  // queued self-hosted jobs of orgs whose runners we cannot read: show the line only
  const rest = q.jobs.filter((j) => isQueued(j) && isSelfHosted(j) && !claimed.has(j.id));
  const denied = new Set(q.runnerOrgsDenied.map((o) => o.toLowerCase()));
  const byOrg = rest.reduce(
    (m, j) => m.set(j.repo.owner, [...(m.get(j.repo.owner) ?? []), j]),
    new Map<string, ActionJob[]>(),
  );
  for (const org of [...byOrg.keys()].sort(cmp)) {
    const jobs = byOrg.get(org) as ActionJob[];
    const oldest = Math.max(...jobs.map((j) => (now - j.createdAt) / 1000));
    const sorted = [...jobs].sort(byAge);
    const refused = denied.has(org.toLowerCase());
    // a refused runner list is a permission fact, not a problem with the queue: no warning tone and no "unreadable"
    rows.push({
      id: `queue|${org}`,
      name: desc('%@ · %@', lit(org), desc('Queued')),
      busy: 0,
      total: 0,
      queued: jobs.length,
      oldestWait: oldest,
      text: refused
        ? [queueText(jobs.length, oldest)]
        : [queueText(jobs.length, oldest), desc('runners unreadable')],
      tone: refused ? 'neutral' : 'warn',
      running: [],
      queue: queueLines(sorted, now),
      queueMore: Math.max(0, jobs.length - 5),
      others: [],
      inferred: true,
      org,
      arch: '',
      members: [],
      queuedJobIDs: jobs.map((j) => j.id),
      accessDenied: refused,
    });
  }
  // a refused organization with nothing queued still gets its row, so the missing permission is visible where the runners would be
  const shown = new Set(rows.map((r) => r.org.toLowerCase()));
  for (const org of [...q.runnerOrgsDenied].sort(cmp)) {
    if (shown.has(org.toLowerCase())) continue;
    rows.push({
      id: `denied|${org}`,
      name: desc('%@ · %@', lit(org), desc('No runner list access')),
      busy: 0,
      total: 0,
      queued: 0,
      oldestWait: 0,
      text: [desc('No runner list access')],
      tone: 'neutral',
      running: [],
      queue: [],
      queueMore: 0,
      others: [],
      inferred: false,
      org,
      arch: '',
      members: [],
      queuedJobIDs: [],
      accessDenied: true,
    });
  }
  const hiddenOrgs = new Set(input.prefs.hiddenRunnerOrgs);
  return rows.filter((r) => !hiddenOrgs.has(r.org) && !isRunnerArchHidden(input.prefs, r.org, r.arch));
}

// MARK: banners

function makeBanners(input: BoardInput): readonly Banner[] {
  const out: Banner[] = [];
  const f = input.githubFailure;
  const ok = input.lastGitHubOK === undefined ? lit('—') : fmt('time', input.lastGitHubOK);
  if (f !== undefined) {
    if (f.kind === 'notLoggedIn') {
      out.push({
        kind: 'githubLogin',
        title: desc("Can't read GitHub: gh is not logged in"),
        text: desc(
          'Run the command below in a terminal to log in. WaitBoard reconnects on its own. Session status is not affected.',
        ),
        command: 'gh auth login',
      });
    } else if (f.kind === 'rateLimited') {
      out.push({
        kind: 'rateLimited',
        title:
          f.resetAt === undefined
            ? desc('GitHub API quota used up, back later')
            : desc('GitHub API quota used up, back at %@', fmt('time', f.resetAt)),
        text: desc('CI status is frozen at %@ and greyed out.', ok),
      });
    } else {
      out.push({
        kind: 'offline',
        title: desc("Can't reach GitHub"),
        text: desc('CI status is frozen at %@ and greyed out; sessions are unaffected.', ok),
      });
    }
  }
  if (input.formatUnreadable === true) {
    const v = input.cliVersions?.[input.cliVersions.length - 1];
    out.push({
      kind: 'sessionFormat',
      title: desc("Can't read session status"),
      text:
        v === undefined
          ? desc(
              'The format of ~/.claude/jobs may have changed. Session matching is paused; CI for watched repos is unaffected.',
            )
          : desc(
              'Claude Code %@ may have changed the format of ~/.claude/jobs. Session matching is paused; CI for watched repos is unaffected.',
              v,
            ),
    });
  }
  return out;
}
