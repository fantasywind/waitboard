// Golden replay (DESIGN 8.2): the TypeScript engine must reproduce what the Swift engine recorded for the same scripted scenarios.
import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import { describe, expect, it } from 'vitest';
import { runScenario } from './harness';
import type { GoldenOutput } from './harness';
import { GOLDEN_SCENARIOS } from './scenarios';

type Json = null | boolean | number | string | readonly Json[] | { readonly [k: string]: Json };

const key = (v: Json): string => JSON.stringify(v);
const byKey = (a: Json, b: Json): number => (key(a) < key(b) ? -1 : key(a) > key(b) ? 1 : 0);
const byField =
  (field: string) =>
  (a: Json, b: Json): number => {
    const x = (a as { [k: string]: Json })[field] as string | number;
    const y = (b as { [k: string]: Json })[field] as string | number;
    return x < y ? -1 : x > y ? 1 : 0;
  };
const targetKeyOf = (a: Json): string => key((a as { [k: string]: Json })['target'] ?? a);
const byTarget = (a: Json, b: Json): number =>
  targetKeyOf(a) < targetKeyOf(b) ? -1 : targetKeyOf(a) > targetKeyOf(b) ? 1 : 0;

/** Set-like arrays (Swift writes them in dictionary or set order) sorted by their key; fields that cannot match are dropped. */
function normalizeView(v: { [k: string]: Json }): { [k: string]: Json } {
  const sort = (name: string, cmp: (a: Json, b: Json) => number): Json =>
    [...((v[name] as readonly Json[]) ?? [])].sort(cmp);
  const wait = { ...(v['waitState'] as { [k: string]: Json }) };
  delete wait['pid'];
  delete wait['updatedAt'];
  return {
    ...v,
    snapshots: sort('snapshots', byTarget),
    closedPRs: sort('closedPRs', byKey),
    trainSnapshots: sort('trainSnapshots', byTarget),
    trainData: sort('trainData', byField('repo')),
    discoveredTrains: sort('discoveredTrains', byField('repo')),
    runnerHistories: (sort('runnerHistories', byField('org')) as readonly Json[]).map((h) => ({
      ...(h as { [k: string]: Json }),
      hiddenArchs: [...(((h as { [k: string]: Json })['hiddenArchs'] as readonly string[]) ?? [])].sort(),
    })),
    waitState: wait,
  };
}

function normalizeState(s: { [k: string]: Json }): { [k: string]: Json } {
  const tracker = s['tracker'] as { [k: string]: Json };
  return {
    ...s,
    view: normalizeView(s['view'] as { [k: string]: Json }),
    knownJobs: [...(s['knownJobs'] as readonly Json[])].sort(byField('id')),
    deadRepos: [...(s['deadRepos'] as readonly Json[])].sort(byKey),
    runnerOrgsGone: [...(s['runnerOrgsGone'] as readonly Json[])].sort(byKey),
    tracker: {
      ...tracker,
      runs: [...(tracker['runs'] as readonly Json[])].sort(byField('id')),
      prSnapshots: [...(tracker['prSnapshots'] as readonly Json[])].sort(byTarget),
    },
  };
}

/** `stall` is the structured twin of `stallText` that only the TypeScript engine writes (DESIGN 3.3). */
const withoutStall = (events: readonly unknown[]): Json =>
  events.map((e) =>
    Object.fromEntries(Object.entries(e as { [k: string]: Json }).filter(([k]) => k !== 'stall')),
  );

/** Doubles compare with a 1e-6 relative tolerance; everything else exactly. */
function same(a: Json, b: Json, path: string, diffs: string[]): void {
  if (typeof a === 'number' && typeof b === 'number') {
    if (Math.abs(a - b) > 1e-6 * Math.max(1, Math.abs(a), Math.abs(b))) diffs.push(`${path}: ${a} != ${b}`);
  } else if (Array.isArray(a) && Array.isArray(b)) {
    if (a.length !== b.length) diffs.push(`${path}: length ${a.length} != ${b.length}`);
    for (let i = 0; i < Math.min(a.length, b.length); i += 1)
      same(a[i] as Json, b[i] as Json, `${path}[${i}]`, diffs);
  } else if (
    typeof a === 'object' &&
    a !== null &&
    typeof b === 'object' &&
    b !== null &&
    !Array.isArray(a) &&
    !Array.isArray(b)
  ) {
    const o = a as { [k: string]: Json };
    const p = b as { [k: string]: Json };
    for (const k of new Set([...Object.keys(o), ...Object.keys(p)])) {
      if (!(k in o)) diffs.push(`${path}.${k}: missing in TypeScript`);
      else if (!(k in p)) diffs.push(`${path}.${k}: missing in Swift`);
      else same(o[k] as Json, p[k] as Json, `${path}.${k}`, diffs);
    }
  } else if (a !== b) diffs.push(`${path}: ${JSON.stringify(a)} != ${JSON.stringify(b)}`);
}

describe('golden replay', () => {
  for (const scenario of GOLDEN_SCENARIOS) {
    it(`${scenario.name} matches the Swift recording`, async () => {
      // Swift: EngineGoldenTests.testScenariosMatchTheGoldenFiles
      const want = JSON.parse(
        readFileSync(join(__dirname, `${scenario.name}.golden.json`), 'utf8'),
      ) as GoldenOutput;
      const got = JSON.parse(JSON.stringify(await runScenario(scenario))) as GoldenOutput;
      const diffs: string[] = [];
      expect(got.rounds.length).toBe(want.rounds.length);
      got.rounds.forEach((r, i) => {
        const w = want.rounds[i] as GoldenRound;
        same(r.requests as Json, w.requests as Json, `round${i}.requests`, diffs);
        same(
          normalizeView(r.view as { [k: string]: Json }),
          normalizeView(w.view as { [k: string]: Json }),
          `round${i}.view`,
          diffs,
        );
        same(withoutStall(r.events), withoutStall(w.events), `round${i}.events`, diffs);
        same(r.usage, w.usage, `round${i}.usage`, diffs);
        same(r.nextInterval, w.nextInterval, `round${i}.nextInterval`, diffs);
      });
      same(
        normalizeState(got.handoff as { [k: string]: Json }),
        normalizeState(want.handoff as { [k: string]: Json }),
        'handoff',
        diffs,
      );
      expect(diffs.slice(0, 40)).toEqual([]);
    });
  }
});

type GoldenRound = GoldenOutput['rounds'][number];
