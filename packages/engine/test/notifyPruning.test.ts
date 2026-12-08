import { describe, expect, it } from 'vitest';
import { emptyBoard } from '../src/board';
import type { BoardState, CIResult } from '../src/board';
import { MemoryNotifiedStore, MAX_LAST_OUTCOMES, MAX_RUNNER_ALERTED, NotifyEngine } from '../src/notify';
import { defaultPrefs } from '../src/prefs';
import { t0 } from './support/fakes';

describe('NotifyMemoryPruning', () => {
  const res = (key: string, outcome: CIResult['outcome'], sha = 's1'): CIResult => ({
    key,
    label: key,
    sha,
    outcome,
    failedNames: [],
    checkCount: 1,
    sessionKey: 'S',
    sessionNames: ['S'],
  });
  const board = (rs: readonly CIResult[]): BoardState => ({ ...emptyBoard(t0), results: rs });

  it('bounds lastOutcome but keeps what is on the board, so nothing is announced twice', () => {
    const e = new NotifyEngine(new MemoryNotifiedStore());
    const prefs = defaultPrefs();
    const live = { ...res('Acme/Widget#1', 'failed'), finishedAt: t0 - 1000, startedAt: t0 - 100_000 };
    const first = e.evaluate(board([live]), t0, prefs, false);
    expect(first.length).toBe(1);
    for (let i = 0; i < MAX_LAST_OUTCOMES + 300; i++) {
      e.evaluate(board([live, res(`Acme/Old#${i}`, 'passed')]), t0 + (i + 1) * 1000, prefs, false);
    }
    const state = e.exportState();
    expect(Object.keys(state.lastOutcome).length).toBeLessThanOrEqual(MAX_LAST_OUTCOMES + 1);
    expect(state.lastOutcome['Acme/Widget#1']).toEqual({ sha: 's1', outcome: 'failed' });
    expect(
      e.evaluate(board([live]), t0 + 10_000_000, prefs, false),
      'same failure, not announced again',
    ).toEqual([]);
  });

  it('bounds runnerAlerted but keeps a group that is still queued', () => {
    const e = new NotifyEngine(new MemoryNotifiedStore());
    const prefs = defaultPrefs();
    const g = (id: string): BoardState['runners'][number] => ({
      ...(emptyBoard(t0).runners[0] as unknown as BoardState['runners'][number]),
      id,
      org: 'Acme',
      arch: 'x64',
      queued: 3,
      oldestWait: 7200,
    });
    const first = e.evaluate({ ...emptyBoard(t0), runners: [g('keep')] }, t0, prefs, false);
    expect(first.length).toBe(1);
    for (let i = 0; i < MAX_RUNNER_ALERTED + 50; i++) {
      e.evaluate(
        { ...emptyBoard(t0), runners: [g('keep'), g(`gone-${i}`)] },
        t0 + (i + 1) * 1000,
        prefs,
        false,
      );
    }
    e.evaluate({ ...emptyBoard(t0), runners: [g('keep')] }, t0 + 1_000_000, prefs, false);
    const alerted = e.exportState().runnerAlerted;
    expect(alerted.length).toBeLessThanOrEqual(MAX_RUNNER_ALERTED + 1);
    expect(alerted).toContain('keep');
    expect(e.evaluate({ ...emptyBoard(t0), runners: [g('keep')] }, t0 + 2_000_000, prefs, false)).toEqual([]);
  });
});
