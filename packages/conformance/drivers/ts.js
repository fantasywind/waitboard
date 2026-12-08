#!/usr/bin/env node
// Launcher for the TypeScript driver: bundles drivers/ts.ts with esbuild (the relay-crypto sources are extensionless TS) and runs it.
import { build } from 'esbuild';
import { mkdirSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';

const here = dirname(fileURLToPath(import.meta.url));
const out = join(here, '..', 'dist', 'ts-driver.mjs');
mkdirSync(dirname(out), { recursive: true });
await build({
  entryPoints: [join(here, 'ts.ts')],
  bundle: true,
  platform: 'node',
  format: 'esm',
  target: 'node24',
  outfile: out,
  logLevel: 'silent',
});
globalThis.__WB_DRIVER_MAIN = true;
await import(pathToFileURL(out).href);
