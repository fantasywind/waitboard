// Bundles the agent into one file for the image and the e2e run (DESIGN engine 5.1): `dist/waitboard-agent.mjs`, ESM for Node 24, no native addon.
import { build } from 'esbuild';
import { chmodSync } from 'node:fs';
import { dirname, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';

const root = resolve(dirname(fileURLToPath(import.meta.url)), '..');
const outfile = resolve(root, 'dist/waitboard-agent.mjs');

await build({
  entryPoints: [resolve(root, 'src/cli.ts')],
  outfile,
  bundle: true,
  platform: 'node',
  format: 'esm',
  target: 'node24',
  // `node:sqlite` is a built-in of Node 24; keep it (and every other `node:` module) out of the bundle
  external: ['node:*'],
  banner: { js: '#!/usr/bin/env node' },
  legalComments: 'none',
  logLevel: 'warning',
});
chmodSync(outfile, 0o755);
console.log(`wrote ${outfile}`);
