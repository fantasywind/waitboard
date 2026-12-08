import { defineRelaySuite } from '../support/suite';
import { nodeHarness } from './harness';
import type { NodeHarnessOptions } from './harness';

for (const engine of ['better-sqlite3', 'node:sqlite'] as const) {
  defineRelaySuite(
    `node adapter (${engine})`,
    (config) => Promise.resolve(nodeHarness({ engine, config: config as NodeHarnessOptions['config'] })),
    { configurable: true },
  );
}
