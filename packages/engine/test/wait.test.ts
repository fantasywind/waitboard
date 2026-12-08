import { expect, test } from 'vitest';
import { evaluateWait } from '../src/wait';
import type { WaitVerdict } from '../src/wait';
import { t0 } from './support/fakes';
import { waitPR, waitReq, waitRun, waitState } from './support/builders';

const pendingText = (v: WaitVerdict): string => {
  if (v.kind !== 'pending') throw new Error(`expected pending, got ${JSON.stringify(v)}`);
  return v.progress;
};
const doneOf = (v: WaitVerdict): { code: number; line: string } => {
  if (v.kind !== 'done') throw new Error(`expected done, got ${JSON.stringify(v)}`);
  return v;
};

// Swift: WaitTests.testRunVerdicts
test('testRunVerdicts', () => {
  const w = waitReq('run', { run: 9 });
  expect(evaluateWait(w, waitState(), t0).kind, 'unknown run: keep waiting').toBe('pending');
  expect(pendingText(evaluateWait(w, waitState({ runs: [waitRun()] }), t0))).toContain('in_progress');
  expect(
    evaluateWait(w, waitState({ runs: [waitRun(9, { status: 'completed', conclusion: 'success' })] }), t0),
  ).toEqual({
    kind: 'done',
    code: 0,
    line: 'waitboard: Acme/Widget run 9 "CI": success in 4m10s; https://github.com/Acme/Widget/actions/runs/9',
  });
  expect(
    evaluateWait(
      w,
      waitState({
        runs: [waitRun(9, { status: 'completed', conclusion: 'failure', failed: ['build', 'test'] })],
      }),
      t0,
    ),
  ).toEqual({
    kind: 'done',
    code: 1,
    line: 'waitboard: Acme/Widget run 9 "CI": failure; failed jobs: build, test; https://github.com/Acme/Widget/actions/runs/9',
  });
  const code = (conclusion: string): number =>
    doneOf(evaluateWait(w, waitState({ runs: [waitRun(9, { status: 'completed', conclusion })] }), t0)).code;
  expect(code('cancelled'), 'cancelled is 3').toBe(3);
  expect(code('timed_out'), 'timed out run is a failure').toBe(1);
  expect(code('skipped'), 'skipped is fine').toBe(0);
  const missing = doneOf(evaluateWait(w, waitState({ waits: [{ id: w.id, status: 'notFound' }] }), t0));
  expect(missing.code).toBe(1);
  expect(missing.line).toContain('not found');
});

// Swift: WaitTests.testShaWaitsForTheRunToAppearThenForAllRuns
test('testShaWaitsForTheRunToAppearThenForAllRuns', () => {
  const w = waitReq('sha', { sha: 'abc1234', age: 20 });
  expect(pendingText(evaluateWait(w, waitState(), t0))).toContain('no run yet');
  const gone = waitReq('sha', { sha: 'abc1234', age: 700 });
  expect(doneOf(evaluateWait(gone, waitState(), t0)).code, 'nothing ever started: timeout code').toBe(4);
  const mixed = waitState({
    runs: [
      waitRun(1, { status: 'completed', conclusion: 'success' }),
      waitRun(2, { status: 'in_progress', workflow: 'Deploy' }),
    ],
  });
  expect(pendingText(evaluateWait(w, mixed, t0))).toContain('1 of 2 runs still going');
  const other = waitState({
    runs: [waitRun(3, { status: 'completed', conclusion: 'success', sha: 'ffff' })],
  });
  expect(evaluateWait(w, other, t0).kind, "another commit's run is not ours").toBe('pending');
  const done = waitState({
    runs: [
      waitRun(1, { status: 'completed', conclusion: 'success' }),
      waitRun(2, { status: 'completed', conclusion: 'failure', failed: ['lint'], workflow: 'Lint' }),
    ],
  });
  const verdict = doneOf(evaluateWait(w, done, t0));
  expect(verdict.code).toBe(1);
  expect(verdict.line).toContain('Lint failure (lint)');
  const named = waitReq('sha', { sha: 'abc1234', workflow: 'lint' });
  expect(doneOf(evaluateWait(named, done, t0)).code, 'workflow filter, case-insensitive').toBe(1);
});

// Swift: WaitTests.testShaGivesSiblingWorkflowsTimeToAppear
test('testShaGivesSiblingWorkflowsTimeToAppear', () => {
  const fresh = waitRun(1, { status: 'completed', conclusion: 'success', createdAt: t0 - 5000 });
  expect(
    evaluateWait(waitReq('sha', { sha: 'abc1234' }), waitState({ runs: [fresh] }), t0).kind,
    '5 s after the run appeared: wait for siblings',
  ).toBe('pending');
  expect(
    doneOf(evaluateWait(waitReq('sha', { sha: 'abc1234', workflow: 'CI' }), waitState({ runs: [fresh] }), t0))
      .code,
    'a named workflow needs no grace',
  ).toBe(0);
});

// Swift: WaitTests.testPRVerdicts
test('testPRVerdicts', () => {
  const w = waitReq('pr', { pr: 7 });
  const running = evaluateWait(w, waitState({ prs: [waitPR({ pass: 2, run: 1, queue: 1 })] }), t0);
  expect(pendingText(running)).toContain('2/4 checks done');
  expect(running.kind === 'pending' && running.head).toBe('abc1234def');
  const ok = doneOf(evaluateWait(w, waitState({ prs: [waitPR({ pass: 4 })] }), t0));
  expect(ok.code).toBe(0);
  expect(ok.line).toContain('all 4 checks passed');
  const bad = doneOf(
    evaluateWait(w, waitState({ prs: [waitPR({ pass: 3, fail: 1 }, { failed: ['test'] })] }), t0),
  );
  expect(bad.code).toBe(1);
  expect(bad.line).toContain('1 of 4 checks failed: test');
  expect(doneOf(evaluateWait(w, waitState({ prs: [waitPR({ pass: 3, cancelled: 1 })] }), t0)).code).toBe(3);
  expect(
    evaluateWait(w, waitState({ prs: [waitPR({})] }), t0).kind,
    'no checks yet: right after a push',
  ).toBe('pending');
  expect(
    doneOf(evaluateWait(waitReq('pr', { pr: 7, age: 400 }), waitState({ prs: [waitPR({})] }), t0)).code,
    'a PR without CI is not a hang',
  ).toBe(0);
  expect(
    doneOf(evaluateWait(w, waitState({ prs: [waitPR({ pass: 1 }, { open: false })] }), t0)).code,
    'merged or closed',
  ).toBe(3);
});
