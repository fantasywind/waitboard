import { readFileSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { describe, expect, it } from 'vitest';
import { GOLDEN_SCENARIOS } from './scenarios';

const dir = join(__dirname, 'scenarios');
const text = (v: unknown): string => `${JSON.stringify(v, null, 2)}\n`;

describe('golden scenario files', () => {
  for (const s of GOLDEN_SCENARIOS) {
    it(`${s.name}.json matches scenarios.ts`, () => {
      // Swift: (no test; the scenarios are the shared input of EngineGoldenTests and golden.test.ts)
      const file = join(dir, `${s.name}.json`);
      if (process.env['WB_WRITE_SCENARIOS'] === '1') writeFileSync(file, text(s));
      expect(readFileSync(file, 'utf8')).toBe(text(s));
    });
  }
});
