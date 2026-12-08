// Bundles the Node relay into dist/server.js. better-sqlite3 is native and stays external.
import { build } from 'esbuild';

await build({
  entryPoints: ['src/node/server.ts'],
  outfile: 'dist/server.js',
  bundle: true,
  platform: 'node',
  target: 'node24',
  format: 'esm',
  external: ['better-sqlite3'],
  banner: {
    js: "import { createRequire as __cr } from 'node:module'; const require = __cr(import.meta.url);",
  },
  logLevel: 'info',
});
