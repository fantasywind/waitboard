// The scripted scenarios both engines run (DESIGN 8.2). They live as TypeScript so they stay readable, and are written to
// `scenarios/*.json`; the Swift recorder (`EngineGoldenTests`) and `golden.test.ts` read those files, never this module.
// Regenerate with `WB_WRITE_SCENARIOS=1 npx vitest run test/golden/scenarios.test.ts`.
import { formatISO } from '../../src/util';
import { t0 } from '../support/fakes';

export interface GoldenRoute {
  /** Substring of the absolute url; the first route that matches (and whose `body` is inside the request body) answers. */
  readonly url: string;
  readonly body?: string;
  readonly status?: number;
  readonly headers?: Readonly<Record<string, string>>;
  readonly json?: unknown;
}

export interface GoldenRound {
  readonly at: string;
  /** `poll`: a full cycle (Swift `poll`, TS `pollNow('board')`); `waiters`: the fast lane. */
  readonly do: 'poll' | 'waiters';
  readonly waiters?: readonly unknown[];
  readonly routes: readonly GoldenRoute[];
  /** A fresh engine takes over: it imports the handoff the previous one exported (Swift-parity part only). */
  readonly handoffBefore?: boolean;
}

export interface GoldenSession {
  readonly id: string;
  readonly name: string;
  readonly phase: string;
  readonly repo: string;
  readonly branch?: string;
  readonly prs: readonly number[];
  readonly updatedAt: string;
}

export interface GoldenScenario {
  readonly name: string;
  readonly description: string;
  /** `Prefs` as Swift writes it; keys left out keep their defaults. */
  readonly prefs: Readonly<Record<string, unknown>>;
  readonly sessions: readonly GoldenSession[];
  readonly rounds: readonly GoldenRound[];
}

const at = (sec: number): string => formatISO(t0 + sec * 1000);
const REPO = 'Acme/Widget';
const session = (over: Partial<GoldenSession> = {}): GoldenSession => ({
  id: 's1',
  name: 'Fix login',
  phase: 'working',
  repo: REPO,
  branch: 'feat-login',
  prs: [12],
  updatedAt: at(0),
  ...over,
});

// MARK: GitHub payloads

const rate = (remaining: number, resource: 'core' | 'graphql' = 'core'): Record<string, string> => ({
  'x-ratelimit-limit': '5000',
  'x-ratelimit-remaining': String(remaining),
  'x-ratelimit-reset': String(Math.floor(t0 / 1000) + 1800),
  'x-ratelimit-resource': resource,
});

interface Ctx {
  readonly name: string;
  readonly status: 'COMPLETED' | 'IN_PROGRESS' | 'QUEUED';
  readonly conclusion?: 'SUCCESS' | 'FAILURE' | 'CANCELLED';
  readonly start?: number;
  readonly end?: number;
}
const ctx = (c: Ctx): unknown => ({
  __typename: 'CheckRun',
  name: c.name,
  status: c.status,
  conclusion: c.conclusion ?? null,
  startedAt: c.start === undefined ? null : at(c.start),
  completedAt: c.end === undefined ? null : at(c.end),
  detailsUrl: `https://github.com/${REPO}/actions/runs/101/job/1`,
  checkSuite: {
    workflowRun: { url: `https://github.com/${REPO}/actions/runs/101`, workflow: { name: 'CI' } },
  },
});
const commit = (sha: string, contexts: readonly Ctx[]): unknown => ({
  oid: sha,
  messageHeadline: 'Fix the login redirect',
  committedDate: at(-600),
  statusCheckRollup: { state: 'PENDING', contexts: { nodes: contexts.map(ctx) } },
});
const prNode = (
  sha: string,
  contexts: readonly Ctx[],
  over: {
    state?: string;
    labels?: readonly string[];
    comments?: readonly { body: string; createdAt: string }[];
  } = {},
): unknown => ({
  pullRequest: {
    title: 'Fix the login redirect',
    url: `https://github.com/${REPO}/pull/12`,
    state: over.state ?? 'OPEN',
    isDraft: false,
    headRefName: 'feat-login',
    labels: { nodes: (over.labels ?? []).map((name) => ({ name })) },
    comments: { nodes: over.comments ?? [] },
    commits: { nodes: [{ commit: commit(sha, contexts) }] },
  },
});
const branchNode = (sha: string, contexts: readonly Ctx[]): unknown => ({
  ref: { target: commit(sha, contexts) },
});

/** Targets of the one session: `t0` is PR 12, `t1` its branch head. */
const checksRoute = (
  sha: string,
  contexts: readonly Ctx[],
  remaining = 4900,
  over: Parameters<typeof prNode>[2] = {},
): GoldenRoute => ({
  url: '/graphql',
  body: 'pullRequest(number: 12)',
  headers: rate(remaining, 'graphql'),
  json: {
    data: {
      t0: prNode(sha, contexts, over),
      t1: branchNode(sha, contexts),
      rateLimit: { cost: 1, remaining, limit: 5000, resetAt: at(1800) },
    },
  },
});

const run = (
  id: number,
  status: string,
  conclusion: string | null,
  extra: Record<string, unknown> = {},
): unknown => ({
  id,
  name: 'Required gates',
  head_sha: 'a'.repeat(40),
  head_branch: 'feat-login',
  event: 'pull_request',
  status,
  conclusion,
  html_url: `https://github.com/${REPO}/actions/runs/${id}`,
  created_at: at(-300),
  updated_at: at(-10),
  run_started_at: at(-290),
  run_number: 25,
  pull_requests: [{ number: 12 }],
  ...extra,
});
const job = (
  id: number,
  runID: number,
  status: string,
  runner: string | null,
  extra: Record<string, unknown> = {},
): unknown => ({
  id,
  run_id: runID,
  name: 'gate/test',
  status,
  labels: ['self-hosted', 'Linux', 'X64'],
  created_at: at(-200),
  started_at: status === 'in_progress' ? at(-120) : null,
  runner_name: runner,
  head_sha: 'a'.repeat(40),
  html_url: `https://github.com/${REPO}/actions/runs/${runID}/job/${id}`,
  ...extra,
});
const runner = (id: number, name: string, busy: boolean): unknown => ({
  id,
  name,
  status: 'online',
  busy,
  labels: [{ name: 'self-hosted' }, { name: 'Linux' }, { name: 'X64' }],
});

const queueRoutes = (
  queuedRuns: readonly unknown[],
  activeRuns: readonly unknown[],
  jobs: Readonly<Record<number, readonly unknown[]>>,
  runners: readonly unknown[],
): readonly GoldenRoute[] => [
  { url: 'actions/runs?status=queued', headers: rate(4900), json: { workflow_runs: queuedRuns } },
  { url: 'actions/runs?status=in_progress', headers: rate(4900), json: { workflow_runs: activeRuns } },
  ...Object.entries(jobs).map(([id, list]): GoldenRoute => ({
    url: `actions/runs/${id}/jobs`,
    json: { jobs: list },
  })),
  { url: 'orgs/Acme/actions/runners', json: { runners } },
];
const trackerRoute = (runs: readonly unknown[], over: Partial<GoldenRoute> = {}): GoldenRoute => ({
  url: `repos/${REPO}/actions/runs?per_page=30`,
  json: { workflow_runs: runs },
  ...over,
});

const running: readonly Ctx[] = [
  { name: 'build', status: 'IN_PROGRESS', start: -120 },
  { name: 'test', status: 'QUEUED' },
];
const queueBusy = (): readonly GoldenRoute[] =>
  queueRoutes(
    [run(102, 'queued', null)],
    [run(101, 'in_progress', null)],
    { 101: [job(1, 101, 'in_progress', 'runner-1')], 102: [job(2, 102, 'queued', null)] },
    [runner(1, 'runner-1', true), runner(2, 'runner-2', false)],
  );

// MARK: scenarios

const coldStart: GoldenScenario = {
  name: 'cold-start-polling',
  description:
    'First poll with a PR and its branch running, a busy queue and two runners; then the same again 15 s later.',
  prefs: {},
  sessions: [session()],
  rounds: [
    {
      at: at(0),
      do: 'poll',
      routes: [checksRoute('sha1', running), ...queueBusy(), trackerRoute([run(101, 'in_progress', null)])],
    },
    {
      at: at(15),
      do: 'poll',
      routes: [checksRoute('sha1', running), ...queueBusy(), trackerRoute([run(101, 'in_progress', null)])],
    },
  ],
};

const etag304: GoldenScenario = {
  name: 'etag-304',
  description:
    'The runs list answers 200 with an ETag, then 304: nothing changes and the second request is free.',
  prefs: {},
  sessions: [session()],
  rounds: [
    {
      at: at(0),
      do: 'poll',
      routes: [
        checksRoute('sha1', running),
        ...queueBusy(),
        trackerRoute([run(101, 'in_progress', null)], { headers: { etag: '"runs-1"', ...rate(4890) } }),
      ],
    },
    {
      at: at(90),
      do: 'poll',
      routes: [
        checksRoute('sha1', running),
        ...queueBusy(),
        trackerRoute([], { status: 304, headers: rate(4890) }),
      ],
    },
  ],
};

const failed: readonly Ctx[] = [
  { name: 'build', status: 'COMPLETED', conclusion: 'FAILURE', start: -120, end: -30 },
  { name: 'test', status: 'COMPLETED', conclusion: 'SUCCESS', start: -120, end: -20 },
];
const ciFailure: GoldenScenario = {
  name: 'ci-failure',
  description: 'Checks run, then one fails: one ciFailed event; the same failure again raises nothing.',
  prefs: {},
  sessions: [session()],
  rounds: [
    { at: at(0), do: 'poll', routes: [checksRoute('sha1', running)] },
    { at: at(15), do: 'poll', routes: [checksRoute('sha1', failed)] },
    { at: at(30), do: 'poll', routes: [checksRoute('sha1', failed)] },
  ],
};

const passed: readonly Ctx[] = [
  { name: 'build', status: 'COMPLETED', conclusion: 'SUCCESS', start: -120, end: -30 },
  { name: 'test', status: 'COMPLETED', conclusion: 'SUCCESS', start: -120, end: -20 },
];
const ciSuccess: GoldenScenario = {
  name: 'ci-success',
  description: 'Checks run, then all pass: one ciPassed event.',
  prefs: {},
  sessions: [session()],
  rounds: [
    { at: at(0), do: 'poll', routes: [checksRoute('sha1', running)] },
    { at: at(15), do: 'poll', routes: [checksRoute('sha1', passed)] },
  ],
};

const cancelled: readonly Ctx[] = [
  { name: 'build', status: 'COMPLETED', conclusion: 'CANCELLED', start: -120, end: -30 },
  { name: 'test', status: 'COMPLETED', conclusion: 'CANCELLED', start: -120, end: -20 },
];
const ciCancel: GoldenScenario = {
  name: 'ci-cancel',
  description: 'Checks run, then both are cancelled: neither a pass nor a failure.',
  prefs: {},
  sessions: [session()],
  rounds: [
    { at: at(0), do: 'poll', routes: [checksRoute('sha1', running)] },
    { at: at(15), do: 'poll', routes: [checksRoute('sha1', cancelled)] },
  ],
};

const notifyDedupe: GoldenScenario = {
  name: 'notify-dedupe',
  description:
    'A failure is announced once; a new commit that fails again is announced anew; the closed PR drops off.',
  prefs: {},
  sessions: [session()],
  rounds: [
    { at: at(0), do: 'poll', routes: [checksRoute('sha1', running)] },
    { at: at(15), do: 'poll', routes: [checksRoute('sha1', failed)] },
    { at: at(30), do: 'poll', routes: [checksRoute('sha1', failed)] },
    { at: at(45), do: 'poll', routes: [checksRoute('sha2', running)] },
    { at: at(60), do: 'poll', routes: [checksRoute('sha2', failed)] },
    { at: at(75), do: 'poll', routes: [checksRoute('sha2', passed, 4900, { state: 'MERGED' })] },
  ],
};

const trainPrefs = {
  trainRepos: [
    {
      repo: REPO,
      memberLabel: 'merge-train',
      failedLabel: 'train-failed',
      trainTitlePrefix: 'train:',
      base: 'main',
      trainBranchPrefix: 'train/',
      deployBranch: 'staging',
    },
  ],
};
const pull = (n: number, over: Record<string, unknown> = {}): Record<string, unknown> => ({
  number: n,
  title: `Change ${n}`,
  html_url: `https://github.com/${REPO}/pull/${n}`,
  user: { login: 'dev' },
  updated_at: at(-300),
  labels: [{ name: 'merge-train' }],
  body: '',
  head: { ref: `feat-${n}`, sha: `sha${n}`, repo: { full_name: REPO } },
  ...over,
});
const trainPull = (n: number, members: readonly number[]): Record<string, unknown> =>
  pull(n, {
    title: 'train: 2 changes',
    user: { login: 'train-bot' },
    labels: [],
    body: `<!-- merge-train-meta ${JSON.stringify({ members: members.map((m) => ({ number: m })) })} -->`,
    head: { ref: `train/${n}`, sha: `train-sha-${n}`, repo: { full_name: REPO } },
  });
const trainRoutes = (o: {
  readonly pulls: readonly unknown[];
  readonly checkRuns?: readonly unknown[];
  readonly comment?: boolean;
  readonly deployAt?: number;
}): readonly GoldenRoute[] => [
  { url: `repos/${REPO}/pulls?state=open&base=main`, json: o.pulls },
  { url: 'train-sha-200/check-runs', json: { check_runs: o.checkRuns ?? [] } },
  {
    url: 'issues/comments?sort=created',
    json:
      o.comment === true
        ? [{ body: '🚂 Train 200 is rolling', created_at: at(-60), user: { login: 'train-bot' } }]
        : [],
  },
  ...(o.deployAt === undefined
    ? [{ url: 'branches/staging', status: 404, json: {} } satisfies GoldenRoute]
    : [
        {
          url: 'branches/staging',
          json: { commit: { commit: { committer: { date: at(o.deployAt) } } } },
        } satisfies GoldenRoute,
      ]),
  { url: `repos/${REPO}/pulls?state=closed&base=main`, json: [] },
];
const cr = (name: string, status: string, conclusion: string | null, done?: number): unknown => ({
  name,
  status,
  conclusion,
  completed_at: done === undefined ? null : at(done),
});
const trainPhases: GoldenScenario = {
  name: 'train-phases',
  description:
    'A merge train repo: people waiting, the train PR with CI pending, CI green, then released through the deploy branch.',
  prefs: trainPrefs,
  sessions: [],
  rounds: [
    { at: at(0), do: 'poll', routes: trainRoutes({ pulls: [pull(7), pull(8)], comment: true }) },
    {
      at: at(60),
      do: 'poll',
      routes: trainRoutes({
        pulls: [pull(7), pull(8), trainPull(200, [7, 8])],
        checkRuns: [cr('ci', 'in_progress', null), cr('lint', 'completed', 'success', -30)],
        comment: true,
      }),
    },
    {
      at: at(120),
      do: 'poll',
      routes: trainRoutes({
        pulls: [pull(7), pull(8), trainPull(200, [7, 8])],
        checkRuns: [cr('ci', 'completed', 'success', 60), cr('lint', 'completed', 'success', -30)],
        comment: true,
      }),
    },
    { at: at(180), do: 'poll', routes: trainRoutes({ pulls: [], comment: false, deployAt: 150 }) },
    { at: at(2400), do: 'poll', routes: trainRoutes({ pulls: [pull(9)], comment: false, deployAt: 150 }) },
  ],
};

const waitTargets: GoldenScenario = {
  name: 'wait-targets',
  description:
    'Wait requests for a run, a PR and a commit: a board poll, then two fast-lane rounds as the run finishes.',
  prefs: {},
  sessions: [session()],
  rounds: [
    {
      at: at(0),
      do: 'poll',
      waiters: waitersFor(),
      routes: [
        checksRoute('sha1', running),
        ...queueBusy(),
        { url: 'actions/runs/77', json: run(77, 'in_progress', null) },
        trackerRoute([run(101, 'in_progress', null)]),
      ],
    },
    {
      at: at(30),
      do: 'waiters',
      waiters: waitersFor(),
      routes: [
        { url: 'actions/runs/77', json: run(77, 'in_progress', null) },
        trackerRoute([run(101, 'in_progress', null)]),
      ],
    },
    {
      at: at(60),
      do: 'waiters',
      waiters: waitersFor(),
      routes: [
        { url: 'actions/runs/77', json: run(77, 'completed', 'success') },
        trackerRoute([run(101, 'completed', 'success')]),
      ],
    },
  ],
};
function waitersFor(): readonly unknown[] {
  const base = { repo: REPO, createdAt: at(-10), expiresAt: at(3600) };
  return [
    { id: 'w-run', kind: 'run', run: 77, ...base },
    { id: 'w-pr', kind: 'pr', pr: 12, ...base },
    { id: 'w-sha', kind: 'sha', sha: 'a'.repeat(40), ...base },
  ];
}

const quotaProtection: GoldenScenario = {
  name: 'quota-protection',
  description:
    'The account quota falls under 10%: the interval stretches to 5 minutes, quotaLow is set and backfill and the fast lane stay off.',
  prefs: {},
  sessions: [session()],
  rounds: [
    {
      at: at(0),
      do: 'poll',
      routes: [
        checksRoute('sha1', running, 4000),
        ...queueBusy(),
        trackerRoute([run(101, 'in_progress', null)]),
      ],
    },
    {
      at: at(15),
      do: 'poll',
      routes: [
        checksRoute('sha1', running, 300),
        ...queueRoutes(
          [],
          [run(101, 'in_progress', null)],
          { 101: [job(1, 101, 'in_progress', 'runner-1')] },
          [runner(1, 'runner-1', true)],
        ).map((r) => ({ ...r, headers: { ...rate(300) } })),
        trackerRoute([run(101, 'in_progress', null)], { headers: rate(300) }),
      ],
    },
    {
      at: at(30),
      do: 'waiters',
      waiters: waitersFor().slice(0, 1),
      routes: [{ url: 'actions/runs/77', json: run(77, 'in_progress', null), headers: rate(290) }],
    },
  ],
};

const handoff: GoldenScenario = {
  name: 'handoff',
  description:
    'A holder polls twice; a new holder imports its exported state and polls again (pacing maps and waiters carry over).',
  prefs: trainPrefs,
  sessions: [session()],
  rounds: [
    {
      at: at(0),
      do: 'poll',
      waiters: waitersFor().slice(0, 1),
      routes: [
        checksRoute('sha1', running),
        ...queueBusy(),
        ...trainRoutes({ pulls: [pull(7)], comment: true }),
        { url: 'actions/runs/77', json: run(77, 'in_progress', null) },
        trackerRoute([run(101, 'in_progress', null)]),
      ],
    },
    {
      at: at(15),
      do: 'poll',
      waiters: waitersFor().slice(0, 1),
      routes: [
        checksRoute('sha1', failed),
        ...queueBusy(),
        ...trainRoutes({ pulls: [pull(7)], comment: true }),
        { url: 'actions/runs/77', json: run(77, 'in_progress', null) },
        trackerRoute([run(101, 'in_progress', null)]),
      ],
    },
    {
      at: at(30),
      do: 'poll',
      handoffBefore: true,
      waiters: waitersFor().slice(0, 1),
      routes: [
        checksRoute('sha1', failed),
        ...queueBusy(),
        ...trainRoutes({ pulls: [pull(7)], comment: true }),
        { url: 'actions/runs/77', json: run(77, 'completed', 'success') },
        trackerRoute([run(101, 'in_progress', null)]),
      ],
    },
  ],
};

export const GOLDEN_SCENARIOS: readonly GoldenScenario[] = [
  coldStart,
  etag304,
  ciFailure,
  ciSuccess,
  ciCancel,
  notifyDedupe,
  trainPhases,
  waitTargets,
  quotaProtection,
  handoff,
];
