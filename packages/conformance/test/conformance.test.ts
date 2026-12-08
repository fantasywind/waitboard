// Runs every conformance case against the TypeScript driver, one test per case file.
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { runAll, startDriver, type CaseResult, type Driver } from '../harness/run';

const root = join(dirname(fileURLToPath(import.meta.url)), '..');
let driver: Driver;
let results: readonly CaseResult[] = [];

beforeAll(async () => {
  driver = startDriver(['node', 'drivers/ts.js'], root);
  results = await runAll(driver, root, 'ts');
});
afterAll(async () => {
  await driver.close();
});

describe('the TypeScript driver passes the conformance suite', () => {
  it('runs a non-trivial number of cases', () => {
    expect(results.length).toBeGreaterThan(250);
  });
  it('passes every case', () => {
    const failed = results
      .filter((r) => !r.passed)
      .map((r) => `${r.file} :: ${r.name}\n  ${r.failures.join('\n  ')}`);
    expect(failed).toEqual([]);
  });
});
