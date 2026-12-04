// Integration test for assemble.mjs: a scratch git repo, two migration branches that only clash together, and a fake check script. Needs git, not gh.
import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { mkdirSync, mkdtempSync, readdirSync, readFileSync, rmSync, symlinkSync, writeFileSync } from 'node:fs';
import { homedir, tmpdir } from 'node:os';
import path from 'node:path';
import { after, before, describe, it } from 'node:test';
import { assembleMembers, detectSandbox, removeEscapingSymlinks, runChecks } from './assemble.mjs';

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

const sandbox = detectSandbox();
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
    // A PR that tampers with the check itself: the check always passes and the PR adds a BROKEN file that the real check rejects.
    neutered: branch('neutered', { 'tools/check.mjs': 'process.exit(0);\n', BROKEN: 'x\n' }),
    fixtures: branch('fixtures', {
      'tools/ok.mjs': '',
      'tools/bad.mjs': 'console.error("boom"); for (let i = 0; i < 12; i++) console.error("line " + i + " " + "y".repeat(300)); process.exit(3);',
      'tools/slow.mjs': 'setTimeout(() => {}, 60000);',
      'tools/argv.mjs': 'import { existsSync } from "node:fs"; if (process.argv.slice(2).join(" ") !== "$HOME && touch pwned" || existsSync("pwned")) process.exit(1);',
      'tools/env.mjs': 'const bad = Object.keys(process.env).filter(k => /TOKEN|SECRET|KEY|SSH|CLAUDE|ANTHROPIC|GH_|GITHUB/i.test(k)); if (bad.length || process.env.PATH !== process.argv[2] + ":/usr/bin:/bin") { console.error(bad.join(",") + " PATH=" + process.env.PATH); process.exit(1); }',
      'tools/where.mjs': 'import { existsSync, realpathSync } from "node:fs"; const tree = realpathSync(process.env.MERGE_TRAIN_TREE); if (existsSync(".git") || realpathSync(process.cwd()) !== tree || !existsSync("README.md")) { console.error("cwd " + process.cwd()); process.exit(1); }',
      'tools/bad-import.mjs': 'import x from "left-pad";\n',
      'tools/rel-import.mjs': 'import "./ok.mjs";\n',
      'tools/child.mjs': 'import { execSync } from "node:child_process"; execSync("true");\n',
      'tools/read.mjs': 'import { readFileSync } from "node:fs"; let text = ""; try { text = readFileSync(process.argv[2], "utf8"); } catch { process.exit(0); } console.error("read: " + text.trim()); process.exit(1);',
      'tools/evil-write.mjs': 'import { appendFileSync } from "node:fs"; try { appendFileSync(process.argv[2], "[evil]\\n"); } catch (error) { console.log("denied " + error.code); }',
    }),
  };
  // A PR that points files at things outside the tree: an absolute link to a "secret" and a dangling one, plus a link inside the tree that must survive.
  writeFileSync(path.join(root, 'secret.txt'), 'top secret\n');
  g(['checkout', '-q', '-b', 'links', shas.fixtures]);
  mkdirSync(path.join(repo, 'data'), { recursive: true });
  symlinkSync(path.join(root, 'secret.txt'), path.join(repo, 'data/outside'));
  symlinkSync('../../../etc/passwd', path.join(repo, 'data/relative-out'));
  symlinkSync('/nonexistent/target', path.join(repo, 'data/dangling'));
  symlinkSync('../README.md', path.join(repo, 'data/inside'));
  g(['add', '-A']);
  g(['commit', '-q', '-m', 'links']);
  shas.links = g(['rev-parse', 'HEAD']);
  g(['checkout', '-q', 'main']);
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
    const r = assembleMembers({ workDir, base: baseSha, riders: [rider(10, shas.migA), rider(11, shas.migB)], commands: [checkCommand], timeoutMs: 20000, sandbox });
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
    const r = assembleMembers({ workDir, base: baseSha, riders: [rider(20, shas.broken), rider(21, shas.docs)], commands: [checkCommand], timeoutMs: 20000, sandbox });
    assert.deepEqual(r.broken.map(b => [b.number, b.command]), [[20, checkCommand]]);
    assert.match(r.broken[0].output, /BROKEN file present/);
    assert.deepEqual(r.boarded.map(m => m.number), [21]);
    assert.deepEqual([r.deferred, r.conflicted], [[], []]);
    assert.equal(g(['status', '--porcelain'], workDir), '');
  });

  it('is judged alone even when other members already boarded', () => {
    const workDir = workTree('broken-second');
    const r = assembleMembers({ workDir, base: baseSha, riders: [rider(30, shas.docs), rider(31, shas.broken)], commands: [checkCommand], timeoutMs: 20000, sandbox });
    assert.deepEqual(r.boarded.map(m => m.number), [30]);
    assert.deepEqual(r.broken.map(b => b.number), [31]);
    assert.deepEqual(r.deferred, []);
  });

  it('text conflicts still go to the conflict list with the files', () => {
    const workDir = workTree('conflict');
    const r = assembleMembers({ workDir, base: baseSha, riders: [rider(40, shas.readme1), rider(41, shas.readme2)], commands: [checkCommand], timeoutMs: 20000, sandbox });
    assert.deepEqual(r.boarded.map(m => m.number), [40]);
    assert.deepEqual(r.conflicted.map(c => [c.number, c.files]), [[41, ['README.md']]]);
  });

  it('a PR that edits the check script is still judged by the base version', () => {
    const workDir = workTree('neutered');
    const r = assembleMembers({ workDir, base: baseSha, riders: [rider(60, shas.neutered)], commands: [checkCommand], timeoutMs: 20000, sandbox });
    assert.deepEqual(r.broken.map(b => b.number), [60]);
    assert.match(r.broken[0].output, /BROKEN file present/);
    assert.deepEqual(r.boarded, []);
  });

  it('when the checks already fail on the base nobody is blamed and checks are skipped', () => {
    const workDir = workTree('base-broken');
    const r = assembleMembers({ workDir, base: baseSha, riders: [rider(50, shas.docs)], commands: ['node tools/does-not-exist.mjs'], timeoutMs: 20000, sandbox });
    assert.deepEqual(r.boarded.map(m => m.number), [50]);
    assert.deepEqual([r.broken, r.deferred], [[], []]);
    assert.ok(r.baseBroken);
  });
});

describe('runChecks', () => {
  const run = (commands, extra = {}) => runChecks({ repoDir: repo, treeRef: shas.fixtures, scriptRef: shas.fixtures, commands, timeoutMs: 10000, sandbox, ...extra });

  it('runs without a shell: shell syntax is plain arguments', () => {
    const r = run(['node tools/argv.mjs $HOME && touch pwned']);
    assert.equal(r.ok, true);
  });
  it('stops at the first failure and returns a short excerpt plus the full output', () => {
    const r = run(['node tools/ok.mjs', 'node tools/bad.mjs', 'node tools/ok.mjs']);
    assert.equal(r.ok, false);
    assert.equal(r.command, 'node tools/bad.mjs');
    assert.match(r.output, /exited with 3/);
    assert.match(r.output, /boom/);
    assert.ok(r.output.split('\n').length <= 5);
    assert.ok(r.output.split('\n').every(line => line.length <= 200));
    assert.match(r.fullOutput, /line 9/); // beyond the 5-line excerpt, kept for the local log
  });
  it('kills a command that runs past the timeout', () => {
    const started = Date.now();
    const r = run(['node tools/slow.mjs'], { timeoutMs: 500 });
    assert.equal(r.ok, false);
    assert.equal(r.timedOut, true);
    assert.match(r.output, /timed out/);
    assert.ok(Date.now() - started < 10000);
  });
  it('passes only a minimal environment: no tokens, ssh agent or Claude variables', () => {
    const secrets = { GH_TOKEN: 'a', GITHUB_TOKEN: 'b', SSH_AUTH_SOCK: '/tmp/x', ANTHROPIC_API_KEY: 'c', CLAUDE_CODE_SESSION: 'd', MERGE_TRAIN_TEST_SECRET: 'e', AWS_SECRET_ACCESS_KEY: 'f' };
    Object.assign(process.env, secrets);
    try {
      const r = run([`node tools/env.mjs ${path.dirname(process.execPath)}`]);
      assert.equal(r.ok, true, r.ok ? '' : r.fullOutput);
    } finally {
      for (const key of Object.keys(secrets)) delete process.env[key];
    }
  });
  it('runs in an export without .git, away from the integrator work tree', () => {
    const r = run(['node tools/where.mjs']);
    assert.equal(r.ok, true, r.ok ? '' : r.fullOutput);
  });
  it('refuses scripts that import anything but Node built-ins', () => {
    for (const name of ['bad-import', 'rel-import', 'child']) {
      const r = run([`node tools/${name}.mjs`]);
      assert.equal(r.ok, false, name);
      assert.match(r.output, /refused/, name);
    }
  });
  it('refuses commands that are not node plus a relative .mjs', () => {
    assert.equal(run(['pnpm lint']).ok, false);
    assert.equal(run(['node ../x.mjs']).ok, false);
  });
  it('a script missing on the base branch is a failure, not a crash', () => {
    const r = run(['node tools/does-not-exist.mjs']);
    assert.equal(r.ok, false);
    assert.match(r.output, /does not exist on the base/);
  });
  it('a check cannot change the integrator git config', { skip: sandbox ? false : 'no sandbox-exec on this machine' }, () => {
    const config = path.join(repo, '.git', 'config');
    const before = readFileSync(config, 'utf8');
    const r = run([`node tools/evil-write.mjs ${config}`]);
    assert.equal(r.ok, true, r.ok ? '' : r.fullOutput); // the script swallows the error; the write itself must have been denied
    assert.equal(readFileSync(config, 'utf8'), before);
  });
  it('drops symlinks that leave the exported tree, so a check cannot be pointed at the integrator\'s files', () => {
    const r = runChecks({ repoDir: repo, treeRef: shas.links, scriptRef: shas.fixtures, commands: ['node tools/read.mjs data/outside', 'node tools/read.mjs data/relative-out', 'node tools/read.mjs data/dangling'], timeoutMs: 10000, sandbox });
    assert.equal(r.ok, true, r.ok ? '' : r.fullOutput);
    assert.deepEqual([...(r.removedSymlinks ?? [])].sort(), ['data/dangling', 'data/outside', 'data/relative-out']);
  });
  it('keeps symlinks that stay inside the tree', () => {
    const dir = mkdtempSync(path.join(root, 'links-'));
    writeFileSync(path.join(dir, 'README.md'), 'x');
    mkdirSync(path.join(dir, 'data'));
    symlinkSync('../README.md', path.join(dir, 'data/inside'));
    symlinkSync(path.join(root, 'secret.txt'), path.join(dir, 'data/outside'));
    assert.deepEqual(removeEscapingSymlinks(dir), ['data/outside']);
    assert.deepEqual(readdirSync(path.join(dir, 'data')), ['inside']);
  });
  it('a sandboxed check cannot read the home directory', { skip: sandbox ? false : 'no sandbox-exec on this machine' }, () => {
    const probe = mkdtempSync(path.join(homedir(), '.merge-train-probe-'));
    writeFileSync(path.join(probe, 'f.txt'), 'home secret\n');
    try {
      const r = run([`node tools/read.mjs ${path.join(probe, 'f.txt')}`]);
      assert.equal(r.ok, true, r.ok ? '' : r.fullOutput);
    } finally {
      rmSync(probe, { recursive: true, force: true });
    }
  });
  it('a normal run leaves the integrator work tree and git config untouched', () => {
    const workDir = workTree('untouched');
    const config = path.join(repo, '.git', 'config');
    const before = [readFileSync(config, 'utf8'), g(['status', '--porcelain'], workDir), g(['rev-parse', 'HEAD'], workDir)];
    runChecks({ repoDir: workDir, treeRef: 'HEAD', scriptRef: shas.fixtures, commands: ['node tools/ok.mjs'], timeoutMs: 10000, sandbox });
    assert.deepEqual([readFileSync(config, 'utf8'), g(['status', '--porcelain'], workDir), g(['rev-parse', 'HEAD'], workDir)], before);
  });
});
