import { describe, expect, it } from 'vitest';
import { parseRemote } from '../src/repo';
import { parseActionJobs } from '../src/actions';
import { repoA } from './support/builders';

describe('RepoResolverTests', () => {
  it('testParseRemoteForms', () => {
    // Swift: RepoResolverTests.testParseRemoteForms
    const want = { owner: 'Acme', name: 'Widget' };
    for (const u of [
      'https://github.com/Acme/Widget.git',
      'https://github.com/Acme/Widget',
      'git@github.com:Acme/Widget.git',
      'ssh://git@github.com/Acme/Widget.git',
      'https://x:token@github.com/Acme/Widget.git/',
    ])
      expect(parseRemote(u), u).toEqual(want);
    expect(parseRemote('https://gitlab.com/a/b.git')).toBeNull();
  });
});

describe('CompletedJobParsingTests', () => {
  const payload = {
    jobs: [
      {
        id: 1,
        status: 'completed',
        conclusion: 'failure',
        name: 'test',
        labels: ['self-hosted', 'X64'],
        created_at: '2026-12-03T10:00:00Z',
        started_at: '2026-12-03T10:02:00Z',
        completed_at: '2026-12-03T10:09:00Z',
        runner_name: 'acme-1',
        runner_id: 42,
      },
      { id: 2, status: 'queued', name: 'build', labels: ['self-hosted'], created_at: '2026-12-03T10:00:00Z' },
    ],
  };

  it('testQueueParsingStillSkipsFinishedJobs', () => {
    // Swift: CompletedJobParsingTests.testQueueParsingStillSkipsFinishedJobs
    expect(parseActionJobs(payload, repoA, { id: 9 }).map((j) => j.id)).toEqual([2]);
  });

  it('testFinishedJobsKeepTheirRunnerAndConclusion', () => {
    // Swift: CompletedJobParsingTests.testFinishedJobsKeepTheirRunnerAndConclusion
    const jobs = parseActionJobs(payload, repoA, { id: 9, head_branch: 'main' }, true);
    expect(jobs.map((j) => j.id)).toEqual([1, 2]);
    expect(jobs[0]?.conclusion).toBe('failure');
    expect(jobs[0]?.runnerID).toBe(42);
    expect(jobs[0]?.runnerName).toBe('acme-1');
    expect(jobs[0]?.completedAt).toBeDefined();
    expect(jobs[1]?.completedAt).toBeUndefined();
  });
});
