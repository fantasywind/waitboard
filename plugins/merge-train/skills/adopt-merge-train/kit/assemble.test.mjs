// Integration test for assemble.mjs: a scratch git repo, two migration branches that only clash together, and a fake check script. Needs git, not gh.
import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { mkdirSync, mkdtempSync, readdirSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import path from 'node:path';
import { after, before, describe, it } from 'node:test';
import { assembleMembers, runChecks } from './assemble.mjs';

const root = mkdtempSync(path.join(tmpdir(), 'merge-train-assemble-'));
const repo = path.join(root, 'repo');
const g = (args, cwd = repo) =>
  execFileSync('git', ['-c', 'user.name=t', '-c', 'user.email=t@example.com', '-c', 'commit.gpgsign=false', ...args], {
    cwd,
    encoding: 'utf8',
    stdio: ['ignore', 'pipe', 'pipe'],
  }).trim();

// The fake check: every migrations/*.txt holds `seq=N` and no two files may share an N (a "merged, the sequence is no longer strictly increasing" stand-in).
// A file named BROKEN makes it fail on its own.
const CHECK = `
import { existsSync, readdirSync, readFileSync } from 'node:fs';
if (existsSync('BROKEN')) { console.error('BROKEN file present'); process.exit(1); }
const seen = new Map();
for (const file of existsSync('migrations') ? readdirSync('migrations').sort() : []) {
  const seq = readFileSync('migrations/' + file, 'utf8').trim();
  if (seen.has(seq)) { console.error('migration order: ' + file + ' repeats ' + seq + ' of ' + seen.get(seq)); process.exit(1); }
  seen.set(seq, file);
}
`;

/** Create a branch off main that adds the given files; returns its head SHA. */
function branch(name, files) {
  g(['checkout', '-q', '-b', name, 'main']);
  for (const [rel, text] of Object.entries(files)) {
    mkdirSync(path.dirname(path.join(repo, rel)), { recursive: true });
    writeFileSync(path.join(repo, rel), text);
  }
  g(['add', '-A']);
  g(['commit', '-q', '-m', name]);
  const sha = g(['rev-parse', 'HEAD']);
  g(['checkout', '-q', 'main']);
  return sha;
}

let baseSha;
let shas;
const checkCommand = 'node tools/check.mjs';

before(() => {
  mkdirSync(repo, { recursive: true });
  g(['init', '-q', '-b', 'main']);
  mkdirSync(path.join(repo, 'tools'));
  mkdirSync(path.join(repo, 'migrations'));
  writeFileSync(path.join(repo, 'tools/check.mjs'), CHECK);
  writeFileSync(path.join(repo, 'migrations/001-init.txt'), 'seq=1\n');
  writeFileSync(path.join(repo, 'README.md'), 'base\n');
  g(['add', '-A']);
  g(['commit', '-q', '-m', 'init']);
  baseSha = g(['rev-parse', 'HEAD']);
  shas = {
    // Each takes seq=2 under a different file name: clean to merge together, fine alone, clashing once both are in.
    migA: branch('mig-a', { 'migrations/002-a.txt': 'seq=2\n' }),
    migB: branch('mig-b', { 'migrations/002-b.txt': 'seq=2\n' }),
    broken: branch('own-fault', { BROKEN: 'x\n' }),
    docs: branch('docs', { 'docs.md': 'd\n' }),
    readme1: branch('readme-1', { 'README.md': 'one\n' }),
    readme2: branch('readme-2', { 'README.md': 'two\n' }),
  };
});

after(() => rmSync(root, { recursive: true, force: true }));

/** A fresh detached work tree at main for each scenario. */
function workTree(name) {
  const dir = path.join(root, `wt-${name}`);
  g(['worktree', 'add', '-q', '--detach', dir, 'main']);
  return dir;
}
const rider = (number, sha) => ({ number, sha, title: `pr ${number}` });
const migrations = dir => readdirSync(path.join(dir, 'migrations')).sort();

describe('assembleMembers', () => {
  it('without commands it is a plain merge loop (v0.2.x behaviour)', () => {
    const workDir = workTree('plain');
    const r = assembleMembers({ workDir, base: baseSha, riders: [rider(1, shas.migA), rider(2, shas.migB)], commands: [] });
    assert.deepEqual(r.boarded.map(m => m.number), [1, 2]);
    assert.deepEqual([r.conflicted, r.broken, r.deferred, r.baseBroken], [[], [], [], null]);
  });

  it('passes alone but fails together => deferred, and the work tree is restored to the members already on board', () => {
    const workDir = workTree('defer');
    const r = assembleMembers({ workDir, base: baseSha, riders: [rider(10, shas.migA), rider(11, shas.migB)], commands: [checkCommand], timeoutMs: 20000 });
    assert.deepEqual(r.boarded.map(m => m.number), [10]);
    assert.deepEqual(r.deferred.map(d => [d.number, d.blockedBy, d.command]), [[11, [10], checkCommand]]);
    assert.match(r.deferred[0].output, /migration order/);
    assert.deepEqual([r.broken, r.conflicted, r.baseBroken], [[], [], null]);
    assert.deepEqual(migrations(workDir), ['001-init.txt', '002-a.txt']);
    assert.equal(g(['status', '--porcelain'], workDir), '');
    assert.equal(g(['rev-list', '--count', `${baseSha}..HEAD`], workDir), '2'); // the merge commit and the member commit
  });

  it('fails alone => broken (a drop), and the members after it still board', () => {
    const workDir = workTree('broken');
    const r = assembleMembers({ workDir, base: baseSha, riders: [rider(20, shas.broken), rider(21, shas.docs)], commands: [checkCommand], timeoutMs: 20000 });
    assert.deepEqual(r.broken.map(b => [b.number, b.command]), [[20, checkCommand]]);
    assert.match(r.broken[0].output, /BROKEN file present/);
    assert.deepEqual(r.boarded.map(m => m.number), [21]);
    assert.deepEqual([r.deferred, r.conflicted], [[], []]);
    assert.equal(g(['status', '--porcelain'], workDir), '');
  });

  it('is judged alone even when other members already boarded', () => {
    const workDir = workTree('broken-second');
    const r = assembleMembers({ workDir, base: baseSha, riders: [rider(30, shas.docs), rider(31, shas.broken)], commands: [checkCommand], timeoutMs: 20000 });
    assert.deepEqual(r.boarded.map(m => m.number), [30]);
    assert.deepEqual(r.broken.map(b => b.number), [31]);
    assert.deepEqual(r.deferred, []);
  });

  it('text conflicts still go to the conflict list with the files', () => {
    const workDir = workTree('conflict');
    const r = assembleMembers({ workDir, base: baseSha, riders: [rider(40, shas.readme1), rider(41, shas.readme2)], commands: [checkCommand], timeoutMs: 20000 });
    assert.deepEqual(r.boarded.map(m => m.number), [40]);
    assert.deepEqual(r.conflicted.map(c => [c.number, c.files]), [[41, ['README.md']]]);
  });

  it('when the checks already fail on the base nobody is blamed and checks are skipped', () => {
    const workDir = workTree('base-broken');
    const r = assembleMembers({ workDir, base: baseSha, riders: [rider(50, shas.docs)], commands: ['node tools/does-not-exist.mjs'], timeoutMs: 20000 });
    assert.deepEqual(r.boarded.map(m => m.number), [50]);
    assert.deepEqual([r.broken, r.deferred], [[], []]);
    assert.ok(r.baseBroken);
  });
});

describe('runChecks', () => {
  it('runs without a shell: shell syntax is plain arguments', () => {
    const dir = workTree('noshell');
    writeFileSync(path.join(dir, 'argv.mjs'), 'if (process.argv.slice(2).join(" ") !== "$HOME && touch pwned") process.exit(1);');
    const r = runChecks({ workDir: dir, commands: ['node argv.mjs $HOME && touch pwned'], timeoutMs: 10000 });
    assert.equal(r.ok, true);
    assert.equal(readdirSync(dir).includes('pwned'), false);
  });
  it('stops at the first failure and returns its output', () => {
    const dir = workTree('first-fail');
    writeFileSync(path.join(dir, 'ok.mjs'), '');
    writeFileSync(path.join(dir, 'bad.mjs'), 'console.error("boom"); process.exit(3);');
    const r = runChecks({ workDir: dir, commands: ['node ok.mjs', 'node bad.mjs', 'node ok.mjs'], timeoutMs: 10000 });
    assert.equal(r.ok, false);
    assert.equal(r.command, 'node bad.mjs');
    assert.match(r.output, /exited with 3/);
    assert.match(r.output, /boom/);
  });
  it('kills a command that runs past the timeout', () => {
    const dir = workTree('timeout');
    writeFileSync(path.join(dir, 'slow.mjs'), 'setTimeout(() => {}, 60000);');
    const started = Date.now();
    const r = runChecks({ workDir: dir, commands: ['node slow.mjs'], timeoutMs: 500 });
    assert.equal(r.ok, false);
    assert.equal(r.timedOut, true);
    assert.match(r.output, /timed out/);
    assert.ok(Date.now() - started < 10000);
  });
  it('does not hand the integrator environment to the command', () => {
    const dir = workTree('env');
    writeFileSync(path.join(dir, 'env.mjs'), 'if (process.env.MERGE_TRAIN_TEST_SECRET || process.env.GH_TOKEN) { console.error("leak"); process.exit(1); }');
    process.env.MERGE_TRAIN_TEST_SECRET = 'value';
    try {
      assert.equal(runChecks({ workDir: dir, commands: ['node env.mjs'], timeoutMs: 10000 }).ok, true);
    } finally {
      delete process.env.MERGE_TRAIN_TEST_SECRET;
    }
  });
  it('a missing executable is a failure, not a crash', () => {
    const dir = workTree('enoent');
    const r = runChecks({ workDir: dir, commands: ['definitely-not-a-command-xyz'], timeoutMs: 5000 });
    assert.equal(r.ok, false);
    assert.match(r.output, /could not run/);
  });
});
