import { expect, test } from 'vitest';
import { ENGINE_VERSION } from '../src/index';

test('engine version is semver', () => {
  expect(ENGINE_VERSION).toMatch(/^\d+\.\d+\.\d+$/);
});
