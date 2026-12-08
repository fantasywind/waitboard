// Builders shared by the engine tests (Swift `TestSupport.swift`, `WaitTestSupport.swift`).
import type { ActionJob, ActionRunner } from '../../src/actions';
import type { CheckItem, CheckSnapshot, CheckStatus } from '../../src/checkQuery';
import type { RepoRef } from '../../src/repo';
import type { Session, SessionPhase } from '../../src/session';
import { formatISO } from '../../src/util';
import type { WaitCounts, WaitPR, WaitRequest, WaitRun, WaitState } from '../../src/wait';
import { EMPTY_COUNTS } from '../../src/wait';
import { t0 } from './fakes';

export const repoA: RepoRef = { owner: 'Acme', name: 'Widget' };

export function makeSession(
  id: string = 's1',
  o: {
    name?: string;
    phase?: SessionPhase;
    prs?: readonly number[];
    repo?: RepoRef;
    updated?: number;
    finished?: number;
  } = {},
): Session {
  const repo = o.repo ?? repoA;
  return {
    id,
    name: o.name ?? 'Widget work',
    phase: o.phase ?? 'working',
    cwd: `/tmp/${id}`,
    children: (o.prs ?? []).map((n) => ({
      id: String(n),
      href: `https://github.com/${repo.owner}/${repo.name}/pull/${n}`,
      kind: 'pr',
    })),
    updatedAt: o.updated ?? t0,
    ...(o.finished === undefined ? {} : { lastTerminalAt: o.finished }),
    cliVersion: '2.1.0',
  };
}

export function check(
  name: string,
  status: CheckStatus,
  o: { start?: number; end?: number; wf?: string | null } = {},
): CheckItem {
  const wf = o.wf === undefined ? 'CI' : o.wf;
  return {
    name,
    status,
    ...(o.start === undefined ? {} : { startedAt: t0 + o.start * 1000 }),
    ...(o.end === undefined ? {} : { completedAt: t0 + o.end * 1000 }),
    ...(wf === null ? {} : { workflow: wf }),
    runURL: 'https://github.com/Acme/Widget/actions/runs/1',
  };
}

export function snapshot(
  pr: number,
  checks: readonly CheckItem[],
  o: { sha?: string; labels?: readonly string[]; open?: boolean; repo?: RepoRef; fetched?: number } = {},
): CheckSnapshot {
  const repo = o.repo ?? repoA;
  return {
    target: { kind: 'pr', repo, number: pr },
    prTitle: `PR ${pr}`,
    prURL: `https://github.com/${repo.owner}/${repo.name}/pull/${pr}`,
    prOpen: o.open ?? true,
    isDraft: false,
    headRef: `feat-${pr}`,
    labels: o.labels ?? [],
    comments: [],
    sha: o.sha ?? 'abc1234def',
    headline: 'msg',
    committedAt: t0 - 3_000_000,
    checks,
    fetchedAt: o.fetched ?? t0,
  };
}

export function makeJob(
  id: number,
  created: number,
  o: { status?: string; sha?: string; labels?: readonly string[]; runner?: string; repo?: RepoRef } = {},
): ActionJob {
  const status = o.status ?? 'queued';
  return {
    id,
    runID: 1,
    repo: o.repo ?? repoA,
    name: 'gate/test',
    labels: o.labels ?? ['self-hosted', 'Linux', 'X64'],
    status,
    createdAt: t0 + created * 1000,
    ...(status === 'in_progress' ? { startedAt: t0 + (created + 60) * 1000 } : {}),
    ...(o.runner === undefined ? {} : { runnerName: o.runner }),
    workflow: 'Required gates',
    runNumber: 25,
    runURL: 'https://github.com/Acme/Widget/actions/runs/1',
    headSHA: o.sha ?? 'abc1234def',
    headBranch: 'feat',
  };
}

export function makeRunner(
  id: number,
  name: string,
  busy: boolean,
  o: { labels?: readonly string[]; org?: string } = {},
): ActionRunner {
  return {
    id,
    org: o.org ?? 'Acme',
    name,
    online: true,
    busy,
    labels: o.labels ?? ['self-hosted', 'Linux', 'X64'],
  };
}

/** A workflow run as the REST API writes it. */
export function runJSON(
  id: number,
  o: {
    name?: string;
    sha?: string;
    status?: string;
    conclusion?: string | null;
    pr?: number;
    updated?: number;
  } = {},
): string {
  return JSON.stringify({
    id,
    name: o.name ?? 'CI',
    head_sha: o.sha ?? 'abc1234def5678abc1234def5678abc1234def56',
    head_branch: 'feat',
    event: 'push',
    status: o.status ?? 'in_progress',
    conclusion: o.conclusion ?? null,
    html_url: `https://github.com/Acme/Widget/actions/runs/${id}`,
    created_at: formatISO(t0 - 300_000),
    updated_at: formatISO(o.updated ?? t0),
    pull_requests: o.pr === undefined ? [] : [{ number: o.pr }],
  });
}

export function waitRun(
  id: number = 9,
  o: {
    status?: string;
    conclusion?: string;
    failed?: readonly string[];
    workflow?: string;
    sha?: string;
    createdAt?: number;
  } = {},
): WaitRun {
  return {
    repo: 'Acme/Widget',
    id,
    workflow: o.workflow ?? 'CI',
    headSha: o.sha ?? 'abc1234def',
    branch: 'feat',
    event: 'push',
    status: o.status ?? 'in_progress',
    ...(o.conclusion === undefined ? {} : { conclusion: o.conclusion }),
    failedJobs: o.failed ?? [],
    url: `https://github.com/Acme/Widget/actions/runs/${id}`,
    createdAt: o.createdAt ?? t0 - 250_000,
    updatedAt: t0,
  };
}

export function waitState(
  o: { runs?: readonly WaitRun[]; prs?: readonly WaitPR[]; waits?: WaitState['waits'] } = {},
): WaitState {
  return {
    version: 1,
    updatedAt: t0,
    pollInterval: 15,
    runs: o.runs ?? [],
    prs: o.prs ?? [],
    rate: {},
    waits: o.waits ?? [],
    trains: [],
  };
}

let waitSeq = 0;
export function waitReq(
  kind: WaitRequest['kind'],
  o: { run?: number; pr?: number; sha?: string; workflow?: string; age?: number } = {},
): WaitRequest {
  waitSeq += 1;
  return {
    id: `wait-${waitSeq}`,
    kind,
    repo: 'acme/widget',
    ...(o.run === undefined ? {} : { run: o.run }),
    ...(o.pr === undefined ? {} : { pr: o.pr }),
    ...(o.sha === undefined ? {} : { sha: o.sha }),
    ...(o.workflow === undefined ? {} : { workflow: o.workflow }),
    createdAt: t0 - (o.age ?? 10) * 1000,
    expiresAt: t0 + 3_600_000,
  };
}

export function waitPR(
  counts: Partial<WaitCounts>,
  o: { sha?: string; open?: boolean; failed?: readonly string[] } = {},
): WaitPR {
  return {
    repo: 'Acme/Widget',
    number: 7,
    headSha: o.sha ?? 'abc1234def',
    open: o.open ?? true,
    url: 'https://github.com/Acme/Widget/pull/7',
    checks: { ...EMPTY_COUNTS, ...counts },
    failedChecks: o.failed ?? [],
    updatedAt: t0,
  };
}

// MARK: train (Swift TrainTestSupport.swift)

import type { TrainCI, TrainData, TrainPassenger } from '../../src/trainData';
import { newTrainData } from '../../src/trainData';

export const trainPR = (n: number, title: string, ago = 600): TrainPassenger => ({
  number: n,
  title,
  url: `https://github.com/Acme/Widget/pull/${n}`,
  updatedAt: 1_800_000_000_000 - ago * 1000,
});

export function trainData(
  o: {
    train?: boolean;
    members?: readonly number[];
    passengers?: readonly number[];
    removed?: readonly number[];
    ci?: TrainCI;
    trainAge?: number;
    release?: number;
    comment?: number;
    passengerAge?: number;
  } = {},
): TrainData {
  const now = 1_800_000_000_000;
  const d = newTrainData('Acme/Widget', now);
  return {
    ...d,
    driver: 'bot',
    ...(o.train === true
      ? {
          train: {
            number: 120,
            title: 'train: #101 #102',
            url: 'https://github.com/Acme/Widget/pull/120',
            author: 'bot',
            headSha: 'abc',
            updatedAt: now - (o.trainAge ?? 60) * 1000,
            members: o.members ?? [101, 102],
          },
        }
      : {}),
    ...(o.ci === undefined ? {} : { ci: o.ci }),
    passengers: (o.passengers ?? []).map((n) => trainPR(n, `PR ${n}`, o.passengerAge ?? 3600)),
    removed: (o.removed ?? []).map((n) => trainPR(n, `PR ${n}`)),
    ...(o.release === undefined ? {} : { lastRelease: now - o.release * 1000 }),
    ...(o.comment === undefined ? {} : { lastComment: now - o.comment * 1000 }),
  };
}

// MARK: board input (Swift `input(sessions:snaps:now:queue:prefs:)`)

import type { QueueSnapshot } from '../../src/actions';
import { EMPTY_QUEUE } from '../../src/actions';
import type { BoardInput } from '../../src/boardBuilder';
import type { Prefs } from '../../src/prefs';
import { defaultPrefs } from '../../src/prefs';

export function boardInput(
  sessions: readonly Session[],
  o: { snaps?: readonly CheckSnapshot[]; now?: number; queue?: QueueSnapshot; prefs?: Prefs } = {},
): BoardInput {
  return {
    now: o.now ?? t0,
    sessions,
    snapshots: o.snaps ?? [],
    queue: o.queue ?? EMPTY_QUEUE,
    prefs: o.prefs ?? defaultPrefs(),
  };
}
