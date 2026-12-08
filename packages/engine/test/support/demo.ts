// Synthetic data for tests (Swift `Demo`): three merge train repos and the generated runner history.
// The history generator uses 64-bit integer arithmetic, which the engine bundle may not (no BigInt), so it lives here.
import type { GanttJob, RunnerCountSample, RunnerHistory } from '../../src/history';
import { makeRunnerHistory } from '../../src/history';
import type { TrainData, TrainPassenger } from '../../src/trainData';
import { newTrainData } from '../../src/trainData';

const pr = (n: number, title: string, repo: string, now: number, ago: number): TrainPassenger => ({
  number: n,
  title,
  url: `https://github.com/${repo}/pull/${n}`,
  updatedAt: now - ago * 1000,
});

/** Three merge train repos: one running normally (CI 6/9, three PRs riding), one whose integrator stalled, one that cannot be read. */
export function demoTrainData(now: number): readonly TrainData[] {
  const running: TrainData = {
    ...newTrainData('acme/widget', now),
    driver: 'train-bot',
    train: {
      number: 120,
      title: 'train: #102 #125 #126',
      url: 'https://github.com/acme/widget/pull/120',
      author: 'train-bot',
      headSha: '9e8d7c6b5a',
      updatedAt: now - 90_000,
      members: [102, 125, 126],
    },
    ci: { done: 6, total: 9, failed: 0 },
    passengers: [
      pr(102, 'feat(web): add CSV export', 'acme/widget', now, 600),
      pr(125, 'fix(api): handle empty pages', 'acme/widget', now, 900),
      pr(126, 'chore: bump dependencies', 'acme/widget', now, 1200),
    ],
    removed: [pr(101, 'refactor(web): split the table', 'acme/widget', now, 7200)],
    lastRelease: now - 3 * 3600_000,
    releaseIsDeploy: true,
    lastComment: now - 120_000,
  };
  const stalled: TrainData = {
    ...newTrainData('acme/gadget', now),
    driver: 'train-bot',
    passengers: [
      pr(41, 'feat: export reports', 'acme/gadget', now, 3300),
      pr(43, 'fix: retry the upload', 'acme/gadget', now, 3000),
    ],
    lastRelease: now - 26 * 3600_000,
    releaseIsDeploy: false,
    lastComment: now - 3200_000,
  };
  const unreadable: TrainData = { ...newTrainData('initech/portal', now), readable: false };
  return [running, stalled, unreadable];
}

export interface ArchDef {
  readonly arch: string;
  readonly caps: readonly (readonly [number, number])[];
  readonly rate: number;
  readonly burst: number;
}

const MASK = (1n << 64n) - 1n;

/** Port of `Demo.runnerHistory`: a day of synthetic activity for the usage line and the Gantt chart. */
export function demoRunnerHistory(
  org: string,
  now: number,
  seed: number,
  archs: readonly ArchDef[],
): RunnerHistory {
  let state = (BigInt(seed) * 6364136223846793005n + 1442695040888963407n) & MASK;
  const next = (): number => {
    state = (state * 6364136223846793005n + 1442695040888963407n) & MASK;
    return Number(state >> 33n) / 2 ** 31;
  };
  const repos = ['web-app', 'api', 'mobile', 'docs-site', 'shared-ui', 'infra', 'scripts', 'playground'];
  const weights = [28, 22, 14, 10, 8, 6, 7, 5];
  const flows: readonly (readonly [string, string])[] = [
    ['CI', 'test'],
    ['CI', 'build'],
    ['Lint', 'eslint'],
    ['E2E', 'playwright'],
    ['Deploy', 'deploy'],
    ['Release', 'publish'],
  ];
  const branches = ['main', 'feat/login', 'fix/cache', 'dev', 'release/1.4', 'feat/search'];
  const blind: readonly (readonly [number, number])[] = [
    [1080, 1230],
    [336, 378],
  ];
  const isBlind = (ago: number): boolean => blind.some(([a, b]) => ago >= a && ago <= b);
  const at = (ago: number): number => now - ago * 60_000;
  const jobs: GanttJob[] = [];
  const counts: RunnerCountSample[] = [];
  let nextID = seed > 100 ? 90_000 : 80_000;
  interface Pending {
    arrived: number;
    repo: string;
    flow: readonly [string, string];
    branch: string;
  }
  for (const def of archs) {
    let running: { end: number; job: GanttJob }[] = [];
    const pending: Pending[] = [];
    const pick = (): Pending => {
      let p = next() * weights.reduce((a, b) => a + b, 0);
      let r = repos[0] as string;
      for (let i = 0; i < weights.length; i += 1) {
        if (p < (weights[i] as number)) {
          r = repos[i] as string;
          break;
        }
        p -= weights[i] as number;
      }
      const flow = flows[Math.trunc(next() * flows.length)] as readonly [string, string];
      const branch = branches[Math.trunc(next() * branches.length)] as string;
      return { arrived: 0, repo: r, flow, branch };
    };
    const labels = ['self-hosted', 'Linux', def.arch];
    for (let ago = 1440; ago >= 1; ago -= 1) {
      const cap = (
        ([...def.caps].reverse().find((c) => c[0] >= ago) ?? def.caps[0]) as readonly [number, number]
      )[1];
      const finished = running.filter((r) => !(ago > r.end));
      running = running.filter((r) => ago > r.end);
      for (const f of finished) {
        if (!isBlind(Math.trunc((now - (f.job.startedAt ?? now)) / 60_000))) jobs.push(f.job);
      }
      let n = next() < def.rate ? 1 : 0;
      if (next() < def.rate * 0.06) n += 3;
      if (def.burst > 0 && ago === 40) n += def.burst;
      for (let i = 0; i < n; i += 1) pending.push({ ...pick(), arrived: ago });
      while (running.length < cap && pending.length > 0) {
        const p = pending.shift() as Pending;
        const dur = next() < 0.05 ? 40 + next() * 20 : 3 + Math.pow(next(), 1.8) * 28;
        nextID += 1;
        const fail = next() < 0.09;
        const job: GanttJob = {
          id: nextID,
          repo: `${org}/${p.repo}`,
          labels,
          workflow: p.flow[0],
          jobName: p.flow[1],
          branch: p.branch,
          runner: `${org.toLowerCase()}-${def.arch.toLowerCase()}-${running.length + 1}`,
          conclusion: fail ? 'failure' : 'success',
          queuedAt: at(p.arrived),
          startedAt: at(ago),
          completedAt: at(ago) + dur * 60_000,
        };
        running.push({ end: ago - Math.ceil(dur), job });
      }
      if (ago % 2 === 0 && !isBlind(ago))
        counts.push({ ts: at(ago), arch: def.arch, online: cap, busy: running.length });
    }
    for (const r of running) {
      const { conclusion: _c, completedAt: _e, ...rest } = r.job;
      jobs.push(rest);
    }
    for (const p of pending) {
      nextID += 1;
      jobs.push({
        id: nextID,
        repo: `${org}/${p.repo}`,
        labels,
        workflow: p.flow[0],
        jobName: p.flow[1],
        branch: p.branch,
        runner: '',
        queuedAt: at(p.arrived),
      });
    }
  }
  for (const a of archs)
    counts.push({ ts: now, arch: a.arch, online: a.caps[a.caps.length - 1]?.[1] ?? 0, busy: 0 });
  return makeRunnerHistory({ org, jobs, counts: counts.sort((a, b) => a.ts - b.ts), now });
}

/** The history of an organization whose runner list is refused: only jobs, no runner counts, capacity estimated. */
export function demoEstimatedHistory(org: string, now: number): RunnerHistory {
  const h = demoRunnerHistory(org, now, 31, [
    {
      arch: 'x64',
      caps: [
        [1440, 3],
        [700, 4],
      ],
      rate: 0.14,
      burst: 0,
    },
  ]);
  return makeRunnerHistory({ org, jobs: h.jobs, counts: [], now, capacityEstimated: true });
}
