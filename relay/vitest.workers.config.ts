import { cloudflareTest } from '@cloudflare/vitest-plugin';
import { defineConfig } from 'vitest/config';
import { AGENT_SEAL_KEY } from './test/support/cloud-constants';
import { ScenarioGithub, loadScenario, serve } from './test/support/scenario-github';

/** The fake GitHub the cloud agent polls in the Workers tests (the ci-failure golden scenario); tests move it with POST /__round/<n>. */
const github = new ScenarioGithub(loadScenario('ci-failure'));

export default defineConfig({
  plugins: [
    cloudflareTest({
      wrangler: { configPath: './wrangler.jsonc' },
      miniflare: {
        bindings: {
          WB_SETUP_SECRET: 'test-setup-secret-0123456789abcdef0123456789',
          AGENT_SEAL_KEY,
          WB_GITHUB_API: 'http://127.0.0.1:9912',
          // the deployed relay turns the reset off (wrangler.jsonc); the tests cover it
          WB_ALLOW_RESET: 'true',
          // likewise the cloud agent, which wrangler.jsonc turns on for the deployment: tests that need it switch it on in their own config
          WB_CLOUD_AGENT: 'off',
        },
        outboundService: serve(github),
      },
    }),
  ],
  test: {
    include: ['test/workers/**/*.test.ts'],
    maxWorkers: 2,
    testTimeout: 30_000,
  },
});
