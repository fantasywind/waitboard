import { expect, test } from 'vitest';
import {
  parseActionJobs,
  parseActionRunners,
  queuePosition,
  runnerAccepts,
  runnerArch,
  smoothEstimate,
  startEstimate,
  vanishedIDs,
  isSelfHosted,
  isQueued,
} from '../src/actions';
import { isRunnerArchHidden, withRunnerArch, defaultPrefs } from '../src/prefs';
import { archOfLabels, normalizeArch } from '../src/runner';
import { makeJob, makeRunner, repoA } from './support/builders';

// Swift: QueueTests.testPositionByCreationTimeAndLabels
test('testPositionByCreationTimeAndLabels', () => {
  const jobs = [
    makeJob(1, 0),
    makeJob(2, 60),
    makeJob(3, 30, { labels: ['self-hosted', 'macOS'] }),
    makeJob(4, 120),
    makeJob(5, -60, { status: 'in_progress', runner: 'r1' }),
  ];
  const at = (i: number): number | undefined => queuePosition(jobs[i]!, jobs);
  expect(at(0)).toBe(1);
  expect(at(3), 'the other label set and the running job do not count').toBe(3);
  expect(at(2)).toBe(1);
  expect(at(4)).toBeUndefined();
});

// Swift: QueueTests.testStartEstimateFormula
test('testStartEstimateFormula', () => {
  const est = (ahead: number): number | undefined =>
    startEstimate({ ahead, runners: 2, medianJob: 540, samples: 8 });
  expect(est(4)).toBe(1080);
  expect(est(5), 'ceil(5/2)=3 waves').toBe(1620);
  expect(est(0), 'at least one wave').toBe(540);
});

// Swift: QueueTests.testNoGuessWithFewSamplesOrNoRunners
test('testNoGuessWithFewSamplesOrNoRunners', () => {
  expect(startEstimate({ ahead: 4, runners: 2, medianJob: 540, samples: 4 })).toBeUndefined();
  expect(startEstimate({ ahead: 4, runners: 0, medianJob: 540, samples: 9 })).toBeUndefined();
  expect(startEstimate({ ahead: 4, runners: 2, medianJob: null, samples: 9 })).toBeUndefined();
});

// Swift: QueueTests.testSmoothingKeepsNumberStable
test('testSmoothingKeepsNumberStable', () => {
  expect(smoothEstimate(600, 660)).toBe(600);
  expect(smoothEstimate(600, 780)).toBe(780);
  expect(smoothEstimate(undefined, 100)).toBe(100);
  expect(smoothEstimate(100, undefined)).toBeUndefined();
});

// Swift: QueueTests.testRunnerAccepts
test('testRunnerAccepts', () => {
  const r = makeRunner(1, 'r', false);
  expect(runnerAccepts(r, ['self-hosted', 'x64'])).toBe(true);
  expect(runnerAccepts(r, ['self-hosted', 'macOS'])).toBe(false);
  expect(runnerArch(r)).toBe('x64');
});

// Swift: QueueTests.testRunnerArchNormalization
test('testRunnerArchNormalization', () => {
  for (const name of [
    'Linux x64',
    'linux-x64',
    'X64',
    'x64',
    'amd64',
    'AMD64',
    'x86_64',
    'X86_64',
    'x86-64',
    'linux_amd64',
  ]) {
    expect(normalizeArch(name), name).toBe('x64');
  }
  for (const name of ['ARM64', 'arm64', 'aarch64', 'Linux ARM64', 'macos-arm64', 'AArch64']) {
    expect(normalizeArch(name), name).toBe('ARM64');
  }
  for (const name of ['', 'Linux', 'self-hosted', 'windows-2022', 'armv7', 'x86', 'i386', 'Other']) {
    expect(normalizeArch(name), name).toBe('Other');
  }
  expect(archOfLabels(['self-hosted', 'Linux', 'X64', 'default'])).toBe('x64');
  expect(archOfLabels(['self-hosted', 'ARM64', 'macOS'])).toBe('ARM64');
  expect(archOfLabels(['self-hosted', 'Linux x64'])).toBe('x64');
  expect(archOfLabels(['windows-2022', 'globex-windows'])).toBe('Other');
});

// Swift: QueueTests.testHiddenArchsAcceptStoredRawNames
test('testHiddenArchsAcceptStoredRawNames', () => {
  const p = { ...defaultPrefs(), hiddenRunnerArchs: ['Globex|Linux x64', 'Globex|x64', 'Globex|aarch64'] };
  expect(isRunnerArchHidden(p, 'Globex', 'x64')).toBe(true);
  expect(isRunnerArchHidden(p, 'Globex', 'ARM64')).toBe(true);
  expect(isRunnerArchHidden(p, 'Other', 'x64')).toBe(false);
  const shown = withRunnerArch(p, 'Globex', 'x64', true);
  expect(shown.hiddenRunnerArchs).toEqual(['Globex|ARM64']);
  expect(withRunnerArch(shown, 'Globex', 'x64', false).hiddenRunnerArchs).toEqual([
    'Globex|ARM64',
    'Globex|x64',
  ]);
});

// Swift: QueueTests.testParsersAndVanished
test('testParsersAndVanished', () => {
  const run = {
    id: 9,
    name: 'Required gates',
    run_number: 25,
    html_url: 'u',
    head_sha: 'abc',
    head_branch: 'b',
  };
  const jobsJSON = {
    jobs: [
      {
        id: 1,
        status: 'queued',
        name: 'gate/test',
        labels: ['self-hosted', 'X64'],
        created_at: '2026-12-02T10:00:00Z',
        runner_name: null,
      },
      { id: 2, status: 'completed', name: 'done', labels: [], created_at: '2026-12-02T10:00:00Z' },
    ],
  };
  const jobs = parseActionJobs(jobsJSON, repoA, run);
  expect(jobs.length, 'completed jobs are dropped').toBe(1);
  expect(jobs[0]?.runNumber).toBe(25);
  expect(jobs[0] !== undefined && isSelfHosted(jobs[0]) && isQueued(jobs[0])).toBe(true);
  const runnersJSON = {
    runners: [
      {
        id: 1,
        name: 'a',
        status: 'online',
        busy: true,
        labels: [{ name: 'self-hosted' }, { name: 'ARM64' }],
      },
    ],
  };
  expect(runnerArch(parseActionRunners(runnersJSON, 'Acme')[0]!)).toBe('ARM64');
  expect([...vanishedIDs(new Set([1, 2, 3]), new Set([2]))].sort()).toEqual([1, 3]);
});
