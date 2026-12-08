// Builds the single IIFE bundle (DESIGN 4.6, 9.4). `--check` rebuilds in memory and fails if the committed files differ.
import { build } from 'esbuild';
import { createHash } from 'node:crypto';
import { mkdirSync, readFileSync, writeFileSync, existsSync } from 'node:fs';
import { dirname, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';

const root = resolve(dirname(fileURLToPath(import.meta.url)), '..');
const outDir = resolve(root, '../../Sources/WaitBoardEngineJS/Resources');
const maxBytes = 400 * 1024;
const check = process.argv.includes('--check');

const result = await build({
  entryPoints: [resolve(root, 'src/bundle-entry.ts')],
  outfile: resolve(outDir, 'waitboard-engine.js'),
  bundle: true,
  write: false,
  format: 'iife',
  globalName: 'WaitBoardEngine',
  target: 'es2020',
  minifySyntax: true,
  legalComments: 'none',
  sourcemap: 'external',
  logLevel: 'warning',
});

const files = new Map(result.outputFiles.map((f) => [f.path.split('/').pop(), f.contents]));
const js = files.get('waitboard-engine.js');
const map = files.get('waitboard-engine.js.map');
if (!js || !map) throw new Error('esbuild produced no output');
const sha = `${createHash('sha256').update(js).digest('hex')}\n`;

if (js.byteLength > maxBytes) {
  console.error(`bundle is ${js.byteLength} bytes, limit ${maxBytes}`);
  process.exit(1);
}
const outputs = [
  ['waitboard-engine.js', js],
  ['waitboard-engine.js.map', map],
  ['waitboard-engine.sha256', Buffer.from(sha)],
];
if (check) {
  const stale = outputs.filter(([name, bytes]) => {
    const path = resolve(outDir, name);
    return !existsSync(path) || !Buffer.from(bytes).equals(readFileSync(path));
  });
  if (stale.length > 0) {
    console.error(
      `bundle is stale: ${stale.map(([n]) => n).join(', ')}. Run npm run bundle:engine and commit.`,
    );
    process.exit(1);
  }
  console.log(`bundle up to date (${js.byteLength} bytes)`);
} else {
  mkdirSync(outDir, { recursive: true });
  for (const [name, bytes] of outputs) writeFileSync(resolve(outDir, name), bytes);
  console.log(`wrote ${outDir} (${js.byteLength} bytes)`);
}
