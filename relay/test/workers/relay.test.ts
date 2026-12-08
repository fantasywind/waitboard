import { defineRelaySuite } from '../support/suite';
import { doHarness } from './harness';
import type { RelayConfig } from '../../src/core/ports';

defineRelaySuite('Durable Object in workerd', (config) => doHarness(config as Partial<RelayConfig>), {
  configurable: true,
});
