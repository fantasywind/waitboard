import { defineConfig } from 'vitest/config';

export default defineConfig({
  test: {
    include: ['test/contract/**/*.test.ts', 'test/unit/**/*.test.ts'],
    maxWorkers: 2,
    testTimeout: 20_000,
  },
});
