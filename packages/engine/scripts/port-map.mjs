// Lists every Swift test of the ported suites and whether a TypeScript test carries its `// Swift: File.testName` comment (DESIGN 8.1).
import { readdirSync, readFileSync } from 'node:fs';
import { dirname, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';

const root = resolve(dirname(fileURLToPath(import.meta.url)), '../../..');
const dir = 'Tests/WaitBoardCoreTests';
// DESIGN 8.1: the suites ported whole, and the two split ones (their business half is ported).
const ported = [
  'Gantt',
  'Board',
  'TrainStatus',
  'Notify',
  'Wait',
  'Queue',
  'Usage',
  'TrainStall',
  'RepoDiscovery',
  'GitHub',
  'RunTracker',
  'EngineMode',
  'NoticeEvent',
  'TrainState',
  'Session',
  'Concurrency',
  'TrainConfig',
  'PollPolicy',
  'RepoResolver',
  'UsageLog',
];
// Tests whose subject stays in Swift (files, CLI, SQLite, text rendering) and whose wire or business part is ported under another test.
const staysInSwift = new Set(
  JSON.parse(readFileSync(resolve(dirname(fileURLToPath(import.meta.url)), 'port-map.stays.json'), 'utf8')),
);
const tsDir = resolve(root, 'packages/engine/test');
const walk = (d) =>
  readdirSync(d, { withFileTypes: true }).flatMap((e) =>
    e.isDirectory() ? walk(join(d, e.name)) : [join(d, e.name)],
  );
const mapped = new Set();
let comments = 0;
for (const f of walk(tsDir).filter((p) => p.endsWith('.ts'))) {
  for (const m of readFileSync(f, 'utf8').matchAll(/\/\/ Swift: ([^\n]+)/g)) {
    for (const ref of m[1].split(/[,;]/)) {
      const r = ref.trim().split(' ')[0];
      if (/^\w+\.test\w+$/.test(r)) mapped.add(r);
    }
    comments += 1;
  }
}
const missing = [];
let total = 0;
let stays = 0;
{
  for (const f of readdirSync(resolve(root, dir)).filter((n) =>
    ported.some((p) => n === `${p}Tests.swift`),
  )) {
    const text = readFileSync(resolve(root, dir, f), 'utf8');
    let cls = '';
    for (const line of text.split('\n')) {
      const c = line.match(/class (\w+)\s*:\s*\w+/);
      if (c) cls = c[1];
      const t = line.match(/func (test\w+)\(/);
      if (t) {
        total += 1;
        const id = `${cls}.${t[1]}`;
        if (staysInSwift.has(id)) stays += 1;
        else if (!mapped.has(id)) missing.push(id);
      }
    }
  }
}
console.log(
  `swift tests in ported files: ${total}, mapped: ${total - missing.length - stays}, left in Swift: ${stays}, unmapped: ${missing.length}, // Swift: comments in TS: ${comments}`,
);
if (process.argv.includes('--list')) console.log(missing.join('\n'));
if (missing.length > 0) process.exitCode = 1;
