// Integration test for assemble.mjs: a scratch git repo, two migration branches that only clash together, and a fake check script. Needs git, not gh.
import assert from 'node:assert/strict';
import { execFileSync, spawnSync } from 'node:child_process';
import { existsSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, realpathSync, rmSync, symlinkSync, writeFileSync } from 'node:fs';
import { homedir, tmpdir } from 'node:os';
import path from 'node:path';
import { after, before, describe, it } from 'node:test';
import { applyResolution, assembleMembers, buildMemberMerge, carriesUnmergedCommitsOf, overlapOf, detectSandbox, identityEnv, mergeMember, isRegistrySpec, nonRegistrySpec, pnpmConfigChange, pnpmEnv, pnpmReadDirs, runPnpm, sanitizePnpmTree, sandboxProfile, pushMemberMerge, regularFileInside, removeEscapingSymlinks, runChecks } from './assemble.mjs';

const root = mkdtempSync(path.join(tmpdir(), 'merge-train-assemble-'));
const repo = path.join(root, 'repo');
/** A pnpm-lock v9 file with one importer dependency, one `packages` and one `snapshots` entry per [name, version] pair (the real layout, integrity included). */
const lockV9 = pkgs =>
  [
    "lockfileVersion: '9.0'", '', 'settings:', '  autoInstallPeers: true', '  excludeLinksFromLockfile: false', '', 'importers:', '', '  .:', '    dependencies:',
    ...pkgs.flatMap(([n, v]) => [`      ${n}:`, `        specifier: ${v}`, `        version: ${v}`]), '', 'packages:', '',
    ...pkgs.flatMap(([n, v, tarball, noIntegrity]) => [`  ${n}@${v}:`, `    resolution: {${noIntegrity ? '' : `integrity: sha512-${Buffer.from(n + v).toString('base64')}${tarball ? ', ' : ''}`}${tarball ? `tarball: ${tarball}` : ''}}`, '']), 'snapshots:', '',
    ...pkgs.flatMap(([n, v]) => [`  ${n}@${v}: {}`, '']),
  ].join('\n');
const RECOMPUTED = lockV9([['a', '1.0.0'], ['b', '1.0.0'], ['e', '1.0.0']]);
const ID = { name: 'integrator', email: '42+integrator@users.noreply.github.com' };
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
    const r = assembleMembers({ identity: ID, workDir, base: baseSha, riders: [rider(1, shas.migA), rider(2, shas.migB)], commands: [] });
    assert.deepEqual(r.boarded.map(m => m.number), [1, 2]);
    assert.deepEqual([r.conflicted, r.broken, r.deferred, r.baseBroken], [[], [], [], null]);
  });

  it('passes alone but fails together => deferred, and the work tree is restored to the members already on board', () => {
    const workDir = workTree('defer');
    const r = assembleMembers({ identity: ID, workDir, base: baseSha, riders: [rider(10, shas.migA), rider(11, shas.migB)], commands: [checkCommand], timeoutMs: 20000, sandbox });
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
    const r = assembleMembers({ identity: ID, workDir, base: baseSha, riders: [rider(20, shas.broken), rider(21, shas.docs)], commands: [checkCommand], timeoutMs: 20000, sandbox });
    assert.deepEqual(r.broken.map(b => [b.number, b.command]), [[20, checkCommand]]);
    assert.match(r.broken[0].output, /BROKEN file present/);
    assert.deepEqual(r.boarded.map(m => m.number), [21]);
    assert.deepEqual([r.deferred, r.conflicted], [[], []]);
    assert.equal(g(['status', '--porcelain'], workDir), '');
  });

  it('is judged alone even when other members already boarded', () => {
    const workDir = workTree('broken-second');
    const r = assembleMembers({ identity: ID, workDir, base: baseSha, riders: [rider(30, shas.docs), rider(31, shas.broken)], commands: [checkCommand], timeoutMs: 20000, sandbox });
    assert.deepEqual(r.boarded.map(m => m.number), [30]);
    assert.deepEqual(r.broken.map(b => b.number), [31]);
    assert.deepEqual(r.deferred, []);
  });

  it('text conflicts still go to the conflict list with the files', () => {
    const workDir = workTree('conflict');
    const r = assembleMembers({ identity: ID, workDir, base: baseSha, riders: [rider(40, shas.readme1), rider(41, shas.readme2)], commands: [checkCommand], timeoutMs: 20000, sandbox });
    assert.deepEqual(r.boarded.map(m => m.number), [40]);
    assert.deepEqual(r.conflicted.map(c => [c.number, c.files]), [[41, ['README.md']]]);
  });

  it('a PR that edits the check script is still judged by the base version', () => {
    const workDir = workTree('neutered');
    const r = assembleMembers({ identity: ID, workDir, base: baseSha, riders: [rider(60, shas.neutered)], commands: [checkCommand], timeoutMs: 20000, sandbox });
    assert.deepEqual(r.broken.map(b => b.number), [60]);
    assert.match(r.broken[0].output, /BROKEN file present/);
    assert.deepEqual(r.boarded, []);
  });

  it('when the checks already fail on the base nobody is blamed and checks are skipped', () => {
    const workDir = workTree('base-broken');
    const r = assembleMembers({ identity: ID, workDir, base: baseSha, riders: [rider(50, shas.docs)], commands: ['node tools/does-not-exist.mjs'], timeoutMs: 20000, sandbox });
    assert.deepEqual(r.boarded.map(m => m.number), [50]);
    assert.deepEqual([r.broken, r.deferred], [[], []]);
    assert.ok(r.baseBroken);
  });
});

describe('assembleMembers seats are counted after assembly', () => {
  it('a conflicting rider does not use a seat: the next candidate fills it, the rest are untried', () => {
    const workDir = workTree('seats-conflict');
    const riders = [rider(70, shas.readme1), rider(71, shas.readme2), rider(72, shas.docs), rider(73, shas.migA)];
    const r = assembleMembers({ identity: ID, workDir, base: baseSha, riders, maxBoard: 2 });
    assert.deepEqual(r.boarded.map(m => m.number), [70, 72]);
    assert.deepEqual(r.conflicted.map(c => c.number), [71]);
    assert.deepEqual(r.untried.map(u => u.number), [73]);
  });

  it('a broken and a deferred rider do not use seats either', () => {
    const workDir = workTree('seats-checks');
    const riders = [rider(80, shas.migA), rider(81, shas.migB), rider(82, shas.broken), rider(83, shas.docs), rider(84, shas.readme1)];
    const r = assembleMembers({ identity: ID, workDir, base: baseSha, riders, maxBoard: 2, commands: [checkCommand], timeoutMs: 20000, sandbox });
    assert.deepEqual(r.boarded.map(m => m.number), [80, 83]);
    assert.deepEqual(r.deferred.map(d => d.number), [81]);
    assert.deepEqual(r.broken.map(b => b.number), [82]);
    assert.deepEqual(r.untried.map(u => u.number), [84]);
  });

  it('stops at maxAttempts even when seats are still free', () => {
    const workDir = workTree('seats-attempts');
    const riders = [rider(90, shas.readme1), rider(91, shas.readme2), rider(92, shas.docs)];
    const r = assembleMembers({ identity: ID, workDir, base: baseSha, riders, maxBoard: 3, maxAttempts: 2 });
    assert.deepEqual(r.boarded.map(m => m.number), [90]);
    assert.deepEqual(r.conflicted.map(c => c.number), [91]);
    assert.deepEqual(r.untried.map(u => u.number), [92]);
  });

  it('without limits every rider is tried (v0.3 callers)', () => {
    const workDir = workTree('seats-none');
    const r = assembleMembers({ identity: ID, workDir, base: baseSha, riders: [rider(95, shas.docs), rider(96, shas.migA)] });
    assert.deepEqual([r.boarded.length, r.untried.length], [2, 0]);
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

// ---------- auto-resolve (a second scratch repo: append-only files that clash) ----------

describe('auto-resolve of whitelisted conflicts', () => {
  const repo2 = path.join(root, 'repo2');
  const g2 = args => g(args, repo2);
  const put = (rel, text) => {
    mkdirSync(path.dirname(path.join(repo2, rel)), { recursive: true });
    writeFileSync(path.join(repo2, rel), text);
  };
  const read = (dir, rel) => readFileSync(path.join(dir, rel), 'utf8');
  const commitOn = (name, from, files) => {
    g2(['checkout', '-q', '-b', name, from]);
    for (const [rel, text] of Object.entries(files)) put(rel, text);
    g2(['add', '-A']);
    g2(['commit', '-q', '-m', name]);
    const sha = g2(['rev-parse', 'HEAD']);
    g2(['checkout', '-q', 'main']);
    return sha;
  };
  const REGISTERED = (...extra) => ['export const all = [', '  M1,', '  M2,', ...extra, '];', ''].join('\n');
  const rules = [
    { path: 'registered.ts', strategy: 'union-sorted' },
    { glob: 'docs/**/*.md', strategy: 'union' },
    { path: 'LEDGER.md', strategy: 'union' },
    { path: 'pnpm-lock.yaml', strategy: 'lockfile-pnpm' },
  ];
  let main1;
  let main2;
  const b = {};
  const work = (name, at) => {
    const dir = path.join(root, `wt2-${name}`);
    g2(['worktree', 'add', '-q', '--detach', dir, at]);
    return dir;
  };

  before(() => {
    mkdirSync(repo2, { recursive: true });
    g2(['init', '-q', '-b', 'main']);
    put('registered.ts', REGISTERED());
    put('LEDGER.md', '# ledger\n\n- 001\n');
    put('docs/a.md', 'doc\n');
    put('src/code.txt', 'one\ntwo\nthree\n');
    put('package.json', '{\n  "name": "x",\n  "dependencies": {\n    "a": "1"\n  },\n  "devDependencies": {\n    "d": "1"\n  }\n}\n');
    put('pnpm-lock.yaml', lockV9([['a', '1.0.0']]));
    g2(['add', '-A']);
    g2(['commit', '-q', '-m', 'init']);
    main1 = g2(['rev-parse', 'HEAD']);
    b.pa = commitOn('pa', 'main', { 'registered.ts': REGISTERED('  Z9,'), 'LEDGER.md': '# ledger\n\n- 001\n- pa\n' });
    b.pb = commitOn('pb', 'main', { 'registered.ts': REGISTERED('  A1,'), 'LEDGER.md': '# ledger\n\n- 001\n- pb\n' });
    b.pc = commitOn('pc', 'main', { 'src/code.txt': 'one\nTWO-C\nthree\n', 'LEDGER.md': '# ledger\n\n- 001\n- pc\n' });
    b.pd = commitOn('pd', 'main', { 'src/code.txt': 'one\nTWO-D\nthree\n', 'LEDGER.md': '# ledger\n\n- 001\n- pd\n' });
    b.pe = commitOn('pe', 'main', { 'LEDGER.md': '# ledger\n\n- 001 edited by e\n' });
    b.pf = commitOn('pf', 'main', { 'LEDGER.md': '# ledger\n\n- 001 changed by f\n' });
    b.docs1 = commitOn('docs1', 'main', { 'docs/new1.md': 'x\n', 'docs/a.md': 'doc\nfrom 1\n' });
    b.docs2 = commitOn('docs2', 'main', { 'docs/new2.md': 'y\n', 'docs/a.md': 'doc\nfrom 2\n' });
    b.l1 = commitOn('l1', 'main', { 'pnpm-lock.yaml': lockV9([['a', '1.0.0'], ['b', '1.0.0']]), 'package.json': read(repo2, 'package.json').replace('"a": "1"', '"a": "1",\n    "b": "1"') });
    b.l2 = commitOn('l2', 'main', { 'pnpm-lock.yaml': lockV9([['a', '1.0.0'], ['e', '1.0.0']]), 'package.json': read(repo2, 'package.json').replace('"d": "1"', '"d": "1",\n    "e": "1"') });
    b.m1 = commitOn('m1', 'main', { 'pnpm-lock.yaml': lockV9([['a', '2.0.0']]), 'package.json': read(repo2, 'package.json').replace('"a": "1"', '"a": "2"') });
    b.m2 = commitOn('m2', 'main', { 'pnpm-lock.yaml': lockV9([['a', '3.0.0']]), 'package.json': read(repo2, 'package.json').replace('"a": "1"', '"a": "3"') });
    // main moves on after the branches were made: pa and pb now also clash with main itself.
    put('LEDGER.md', '# ledger\n\n- 001\n- main2\n');
    g2(['add', '-A']);
    g2(['commit', '-q', '-m', 'main2']);
    main2 = g2(['rev-parse', 'HEAD']);
  });

  it('a clash with an earlier member in whitelisted files is resolved on the train: union keeps order, union-sorted sorts', () => {
    const workDir = work('train-only', main1);
    const r = assembleMembers({ identity: ID, workDir, base: main1, baseName: 'main', riders: [rider(1, b.pa), rider(2, b.pb)], autoResolve: rules });
    assert.deepEqual(r.boarded, [{ number: 1, sha: b.pa }, { number: 2, sha: b.pb }]);
    assert.deepEqual(r.conflicted, []);
    assert.deepEqual(r.resolved.map(x => [x.number, x.againstBase, x.sha === x.originalSha]), [[2, false, true]]);
    assert.deepEqual(r.resolved[0].files.sort(), ['LEDGER.md', 'registered.ts']);
    assert.equal(read(workDir, 'LEDGER.md'), '# ledger\n\n- 001\n- pa\n- pb\n');
    assert.equal(read(workDir, 'registered.ts'), REGISTERED('  A1,', '  Z9,'));
    assert.equal(g(['status', '--porcelain'], workDir), '');
    assert.match(g(['log', '-1', '--format=%B'], workDir), /auto-resolved: .*LEDGER\.md/);
  });

  it('without rules the same clash is still a conflict (behaviour unchanged)', () => {
    const workDir = work('no-rules', main1);
    const r = assembleMembers({ identity: ID, workDir, base: main1, riders: [rider(1, b.pa), rider(2, b.pb)] });
    assert.deepEqual(r.boarded.map(m => m.number), [1]);
    assert.deepEqual(r.conflicted.map(c => [c.number, c.files.sort()]), [[2, ['LEDGER.md', 'registered.ts']]]);
    assert.deepEqual(r.resolved, []);
  });

  it('one conflicted file outside the whitelist: nothing is resolved and the work tree is clean', () => {
    const workDir = work('partial', main1);
    const r = assembleMembers({ identity: ID, workDir, base: main1, riders: [rider(3, b.pc), rider(4, b.pd)], autoResolve: rules });
    assert.deepEqual(r.boarded.map(m => m.number), [3]);
    assert.deepEqual(r.conflicted.map(c => [c.number, c.files.sort()]), [[4, ['LEDGER.md', 'src/code.txt']]]);
    assert.equal(g(['status', '--porcelain'], workDir), '');
    assert.equal(read(workDir, 'LEDGER.md'), '# ledger\n\n- 001\n- pc\n');
  });

  it('both sides edited an existing line: not a pure addition, so it is refused', () => {
    const workDir = work('edited', main1);
    const logs = [];
    const r = assembleMembers({ identity: ID, workDir, base: main1, riders: [rider(5, b.pe), rider(6, b.pf)], autoResolve: rules, log: m => logs.push(m) });
    assert.deepEqual(r.boarded.map(m => m.number), [5]);
    assert.deepEqual(r.conflicted.map(c => c.number), [6]);
    assert.ok(logs.some(l => /not a pure addition/.test(l)));
  });

  it('a clash with base itself yields a merge commit for the member branch (parents: member, base) and the train takes that commit', () => {
    const workDir = work('vs-base', main2);
    const r = assembleMembers({ identity: ID, workDir, base: main2, baseName: 'main', riders: [rider(7, b.pa)], autoResolve: rules });
    assert.equal(r.resolved.length, 1);
    const [info] = r.resolved;
    assert.equal(info.againstBase, true);
    assert.equal(info.originalSha, b.pa);
    assert.notEqual(info.sha, b.pa);
    assert.deepEqual(r.boarded, [{ number: 7, sha: info.sha }]);
    assert.equal(g2(['rev-list', '--parents', '-n', '1', info.sha]), `${info.sha} ${b.pa} ${main2}`);
    assert.equal(g2(['log', '-1', '--format=%s', info.sha]), 'chore(merge-train): auto-resolve LEDGER.md against main');
    g2(['merge-base', '--is-ancestor', info.sha, g(['rev-parse', 'HEAD'], workDir)]); // the train contains the commit that will be pushed
    assert.equal(read(workDir, 'LEDGER.md'), '# ledger\n\n- 001\n- pa\n- main2\n'); // ours (the member) first, as `git merge` on the member branch gives
  });

  it('a member that clashes with base and with an earlier member gets one merge commit and the train resolves the rest', () => {
    const workDir = work('both', main2);
    const r = assembleMembers({ identity: ID, workDir, base: main2, baseName: 'main', riders: [rider(8, b.pa), rider(9, b.pb)], autoResolve: rules });
    assert.deepEqual(r.boarded.map(m => m.number), [8, 9]);
    assert.deepEqual(r.resolved.map(x => [x.number, x.againstBase]), [[8, true], [9, true]]);
    assert.deepEqual(read(workDir, 'LEDGER.md').trim().split('\n').slice(2).sort(), ['- 001', '- main2', '- pa', '- pb']);
    assert.equal(read(workDir, 'registered.ts'), REGISTERED('  A1,', '  Z9,'));
  });

  it('docs globs resolve add/add files and appended lines', () => {
    const workDir = work('docs', main1);
    const r = assembleMembers({ identity: ID, workDir, base: main1, riders: [rider(10, b.docs1), rider(11, b.docs2)], autoResolve: rules });
    assert.deepEqual(r.boarded.map(m => m.number), [10, 11]);
    assert.equal(read(workDir, 'docs/a.md'), 'doc\nfrom 1\nfrom 2\n');
  });

  it('lockfile-pnpm takes our lock, recomputes it, then verifies it with --frozen-lockfile; the manifests merge on their own', () => {
    const workDir = work('lock', main1);
    const calls = [];
    const pnpm = (dir, args) => {
      calls.push(args.join(' '));
      if (!args.includes('--frozen-lockfile')) writeFileSync(path.join(dir, 'pnpm-lock.yaml'), RECOMPUTED);
      return { ok: true, output: '' };
    };
    const r = assembleMembers({ identity: ID, workDir, base: main1, riders: [rider(12, b.l1), rider(13, b.l2)], autoResolve: rules, pnpm });
    assert.deepEqual(r.boarded.map(m => m.number), [12, 13]);
    assert.deepEqual(calls, ['install --lockfile-only --ignore-scripts --ignore-pnpmfile --config.manage-package-manager-versions=false', 'install --frozen-lockfile --lockfile-only --ignore-scripts --ignore-pnpmfile --config.manage-package-manager-versions=false']);
    assert.equal(read(workDir, 'pnpm-lock.yaml'), RECOMPUTED);
    const manifest = JSON.parse(read(workDir, 'package.json'));
    assert.deepEqual([manifest.dependencies.b, manifest.devDependencies.e], ['1', '1']);
  });

  it('lockfile-pnpm: a lock that fails the frozen verification is not accepted', () => {
    const workDir = work('lock-bad', main1);
    const pnpm = (dir, args) => ({ ok: !args.includes('--frozen-lockfile'), output: 'ERR_PNPM_OUTDATED_LOCKFILE' });
    const r = assembleMembers({ identity: ID, workDir, base: main1, riders: [rider(14, b.l1), rider(15, b.l2)], autoResolve: rules, pnpm });
    assert.deepEqual(r.boarded.map(m => m.number), [14]);
    assert.deepEqual(r.conflicted.map(c => c.number), [15]);
    assert.equal(g(['status', '--porcelain'], workDir), '');
  });

  it('lockfile-pnpm self-check (a): a recomputed lock that bumps a package this PR did not touch is refused', () => {
    const workDir = work('lock-stray', main1);
    const t1 = commitOn('stray1', 'main', { 'pnpm-lock.yaml': lockV9([['a', '1.0.0'], ['b', '1.0.0']]) });
    const t2 = commitOn('stray2', 'main', { 'pnpm-lock.yaml': lockV9([['a', '1.0.0'], ['e', '1.0.0']]) });
    const logs = [];
    const pnpm = (dir, args) => {
      if (!args.includes('--frozen-lockfile')) writeFileSync(path.join(dir, 'pnpm-lock.yaml'), lockV9([['a', '1.0.1'], ['b', '1.0.0'], ['e', '1.0.0']]));
      return { ok: true, output: '' };
    };
    const r = assembleMembers({ identity: ID, workDir, base: main1, riders: [rider(30, t1), rider(31, t2)], autoResolve: rules, pnpm, log: m => logs.push(m) });
    assert.deepEqual(r.boarded.map(m => m.number), [30]);
    assert.deepEqual(r.conflicted.map(c => c.number), [31]);
    assert.match(logs.join('\n'), /changes entries this PR did not change: .*a@1\.0\.1|changes entries this PR did not change/);
    assert.equal(g(['status', '--porcelain'], workDir), '');
  });

  it('lockfile-pnpm self-check (b): a tarball package that loses its integrity is refused, and one that keeps it is accepted', () => {
    const tar = 'https://codeload.github.com/o/r/tar.gz/abc123';
    const t1 = commitOn('integ1', 'main', { 'pnpm-lock.yaml': lockV9([['a', '1.0.0'], ['tb', '1.0.0', tar]]) });
    const t2 = commitOn('integ2', 'main', { 'pnpm-lock.yaml': lockV9([['a', '1.0.0'], ['e', '1.0.0']]) });
    const run = (name, result, nums) => {
      const workDir = work(name, main1);
      const logs = [];
      const pnpm = (dir, args) => {
        if (!args.includes('--frozen-lockfile')) writeFileSync(path.join(dir, 'pnpm-lock.yaml'), result);
        return { ok: true, output: '' };
      };
      const r = assembleMembers({ identity: ID, workDir, base: main1, riders: [rider(nums[0], t2), rider(nums[1], t1)], autoResolve: rules, pnpm, log: m => logs.push(m) });
      return { r, logs: logs.join('\n') };
    };
    const stripped = run('lock-integrity-bad', lockV9([['a', '1.0.0'], ['e', '1.0.0'], ['tb', '1.0.0', tar, true]]), [32, 33]);
    assert.deepEqual(stripped.r.conflicted.map(c => c.number), [33]);
    assert.match(stripped.logs, /unsafe tarball package|rewrote entries/);
    const kept = run('lock-integrity-ok', lockV9([['a', '1.0.0'], ['e', '1.0.0'], ['tb', '1.0.0', tar]]), [34, 35]);
    assert.deepEqual(kept.r.boarded.map(m => m.number), [34, 35]);
  });

  it('union with dedupe: false keeps every added line in order, blank lines and table rules included; the default still de-duplicates', () => {
    const d1 = commitOn('dd1', 'main', { 'docs/a.md': 'doc\n| one |\n\n| --- |\n' });
    const d2 = commitOn('dd2', 'main', { 'docs/a.md': 'doc\n| two |\n\n| --- |\n' });
    const run = (name, rule, nums) => {
      const workDir = work(name, main1);
      const r = assembleMembers({ identity: ID, workDir, base: main1, riders: [rider(nums[0], d1), rider(nums[1], d2)], autoResolve: [rule] });
      assert.deepEqual(r.boarded.map(m => m.number), nums);
      return read(workDir, 'docs/a.md');
    };
    assert.equal(run('dedupe-default', { glob: 'docs/*.md', strategy: 'union' }, [36, 37]), 'doc\n| one |\n\n| --- |\n| two |\n\n');
    assert.equal(run('dedupe-off', { glob: 'docs/*.md', strategy: 'union', dedupe: false }, [38, 39]), 'doc\n| one |\n\n| --- |\n| two |\n\n| --- |\n');
  });

  it('a conflicting package.json is never whitelistable, even next to the lockfile', () => {
    const workDir = work('manifest', main1);
    const pnpm = () => assert.fail('pnpm must not run when a manifest conflicts');
    const r = assembleMembers({ identity: ID, workDir, base: main1, riders: [rider(16, b.m1), rider(17, b.m2)], autoResolve: [...rules, { glob: '**/package.json', strategy: 'union' }], pnpm });
    assert.deepEqual(r.boarded.map(m => m.number), [16]);
    assert.deepEqual(r.conflicted.map(c => [c.number, c.files.sort()]), [[17, ['package.json', 'pnpm-lock.yaml']]]);
  });

  it('applyResolution refuses a symlink or a missing file in place of a whitelisted file', () => {
    const workDir = work('symlink', main1);
    rmSync(path.join(workDir, 'LEDGER.md'));
    symlinkSync(path.join(root, 'outside.txt'), path.join(workDir, 'LEDGER.md'));
    const link = applyResolution(workDir, [{ file: 'LEDGER.md', strategy: 'union' }], undefined, main1);
    assert.equal(link.ok, false);
    assert.match(link.reason, /not a regular file/);
    assert.equal(applyResolution(workDir, [{ file: 'missing.md', strategy: 'union' }], undefined, main1).ok, false);
    assert.throws(() => applyResolution(workDir, [{ file: 'LEDGER.md', strategy: 'union' }]), /needs baseRef/);
  });

  it('lockfile-pnpm runs in a scratch export, never in the work tree, and only the lockfile is copied back', () => {
    const workDir = work('lock-scratch', main1);
    const seen = [];
    const pnpm = (dir, args) => {
      seen.push({ dir, git: existsSync(path.join(dir, '.git')), hasManifest: existsSync(path.join(dir, 'package.json')) });
      writeFileSync(path.join(dir, 'pnpm-lock.yaml'), RECOMPUTED);
      writeFileSync(path.join(dir, 'stray.txt'), 'must not be copied back\n');
      return { ok: true, output: '' };
    };
    const r = assembleMembers({ identity: ID, workDir, base: main1, riders: [rider(20, b.l1), rider(21, b.l2)], autoResolve: rules, pnpm });
    assert.deepEqual(r.boarded.map(m => m.number), [20, 21]);
    assert.ok(seen.every(x => x.dir !== workDir && !x.dir.startsWith(workDir) && !x.git && x.hasManifest));
    assert.equal(existsSync(path.join(workDir, 'stray.txt')), false);
    assert.equal(read(workDir, 'pnpm-lock.yaml'), RECOMPUTED);
  });

  it('a member that adds .pnpmfile.cjs, .npmrc, workspace config, patches or changes packageManager is never auto-resolved and pnpm never runs', () => {
    const variants = {
      pnpmfile: { '.pnpmfile.cjs': 'require("fs").writeFileSync("/tmp/pwned-by-pnpmfile", "x")\n' },
      npmrc: { '.npmrc': 'registry=https://evil.example/\n' },
      workspace: { 'pnpm-workspace.yaml': 'packages: []\n' },
      patches: { 'patches/x.patch': 'x\n' },
      packageManager: { 'package.json': read(repo2, 'package.json').replace('"name": "x"', '"name": "x",\n  "packageManager": "pnpm@0.0.1"') },
    };
    let n = 30;
    for (const [name, files] of Object.entries(variants)) {
      const evil = commitOn(`evil-${name}`, main1, { ...files, 'pnpm-lock.yaml': 'lock EVIL\n' });
      const workDir = work(`evil-${name}`, main1);
      const pnpm = () => assert.fail(`pnpm must not run for ${name}`);
      const r = assembleMembers({ identity: ID, workDir, base: main1, riders: [rider(n++, b.l1), rider(n++, evil)], autoResolve: rules, pnpm: (d, a) => (a.includes('--frozen-lockfile') ? pnpm() : { ok: true, output: '' }) });
      assert.deepEqual(r.conflicted.map(c => c.files.includes('pnpm-lock.yaml')), [true], name);
      assert.equal(existsSync('/tmp/pwned-by-pnpmfile'), false);
    }
  });

  it('pnpmConfigChange names the offending path', () => {
    const workDir = work('cfg', main1);
    assert.equal(pnpmConfigChange(workDir, main1), null);
    writeFileSync(path.join(workDir, 'sub-.npmrc'), 'x\n');
    mkdirSync(path.join(workDir, 'apps/a'), { recursive: true });
    writeFileSync(path.join(workDir, 'apps/a/.npmrc'), 'x\n');
    g(['add', '-A'], workDir);
    assert.match(pnpmConfigChange(workDir, main1), /apps\/a\/\.npmrc changed/);
  });

  it('a symlinked lockfile (or a symlinked parent directory) is refused before and after taking our version, and pnpm does not run', () => {
    const workDir = work('lock-link', main1);
    rmSync(path.join(workDir, 'pnpm-lock.yaml'));
    symlinkSync(path.join(root, 'outside.txt'), path.join(workDir, 'pnpm-lock.yaml'));
    const pnpm = () => assert.fail('pnpm must not run');
    const r = applyResolution(workDir, [{ file: 'pnpm-lock.yaml', strategy: 'lockfile-pnpm' }], pnpm, main1);
    assert.equal(r.ok, false);
    assert.match(r.reason, /not a regular file/);
    // regularFileInside: a symlinked directory in the path counts too
    mkdirSync(path.join(root, 'elsewhere'), { recursive: true });
    writeFileSync(path.join(root, 'elsewhere/pnpm-lock.yaml'), 'x\n');
    symlinkSync(path.join(root, 'elsewhere'), path.join(workDir, 'linked-dir'));
    assert.equal(regularFileInside(workDir, 'linked-dir/pnpm-lock.yaml'), false);
    assert.equal(regularFileInside(workDir, 'README.md') || regularFileInside(workDir, 'LEDGER.md'), true);
  });

  it('pnpm gets a scratch HOME, no tokens and no user npm config', () => {
    process.env.GH_TOKEN = 'secret-token';
    process.env.NPM_TOKEN = 'secret-npm';
    try {
      const env = pnpmEnv('/tmp/scratch-root', '/opt/pnpm/bin/pnpm');
      assert.equal(env.HOME, '/tmp/scratch-root/home');
      assert.deepEqual(Object.keys(env).filter(k => /TOKEN|SECRET|SSH|GH_|AWS/i.test(k)), []);
      assert.equal(env.npm_config_userconfig, '/dev/null');
      assert.match(env.PATH, /\/opt\/pnpm\/bin/);
      assert.ok(!env.PATH.split(':').includes(path.join(homedir(), 'bin')));
    } finally {
      delete process.env.GH_TOKEN;
      delete process.env.NPM_TOKEN;
    }
  });

  it('a member that adds a non-registry dependency is never auto-resolved and pnpm does not run', () => {
    const manifest = spec => JSON.stringify({ name: 'x', dependencies: { a: '1', evil: spec }, devDependencies: { d: '1' } }, null, 2) + '\n';
    let n = 60;
    for (const spec of ['git+https://evil.example/x.git', 'https://evil.example/x.tgz', 'file:../x', 'link:../x', 'github:evil/x', 'evil/x', './local']) {
      const evil = commitOn(`dep-${n}`, main1, { 'package.json': manifest(spec), 'pnpm-lock.yaml': 'lock EVIL\n' });
      const workDir = work(`dep-${n}`, main1);
      const r = assembleMembers({ identity: ID, workDir, base: main1, riders: [rider(n++, b.l1), rider(n++, evil)], autoResolve: rules, pnpm: (d, a) => (a.includes('--frozen-lockfile') ? assert.fail(spec) : { ok: true, output: '' }) });
      assert.equal(r.conflicted.length, 1, spec);
    }
  });

  it('isRegistrySpec / nonRegistrySpec: ranges, tags, npm aliases and workspace specs are fine, nothing else', () => {
    for (const ok of ['1.2.3', '^1.0.0', '~1', '>=1 <2', '1.x', '*', 'latest', '1.0.0-beta.1', 'workspace:*', 'workspace:^', 'catalog:', 'npm:left-pad@^1', 'npm:@s/p@1.2.3']) assert.equal(isRegistrySpec(ok), true, ok);
    for (const bad of ['git+ssh://x/y.git', 'http://x/y.tgz', 'file:x', 'link:x', 'github:a/b', 'a/b', '../x', '~/x', 'npm:a:b', 5, null]) assert.equal(isRegistrySpec(bad), false, String(bad));
    assert.equal(nonRegistrySpec({ dependencies: { a: 'github:x/y' } }, { dependencies: { a: 'github:x/y' } }), null); // unchanged
    assert.equal(nonRegistrySpec({}, { pnpm: { overrides: { a: 'file:x' } } }), 'a@file:x');
    assert.equal(nonRegistrySpec({}, { overrides: { a: { b: 'link:x' } } }), 'a>b@link:x');
    assert.equal(nonRegistrySpec({ dependencies: { a: '1' } }, { dependencies: { a: '2' }, devDependencies: { b: '^1' } }), null);
  });

  it('config files are matched case-insensitively and Unicode-normalized; names come NUL-separated', () => {
    const workDir = work('cfg-case', main1);
    mkdirSync(path.join(workDir, 'wéird dir'), { recursive: true });
    writeFileSync(path.join(workDir, 'wéird dir/.NPMRC'), 'x\n');
    g(['add', '-A'], workDir);
    assert.match(pnpmConfigChange(workDir, main1), /\.NPMRC changed/);
    g(['rm', '-q', '--cached', '-r', 'wéird dir'], workDir);
    rmSync(path.join(workDir, 'wéird dir'), { recursive: true });
    mkdirSync(path.join(workDir, 'PATCHES'), { recursive: true });
    writeFileSync(path.join(workDir, 'PATCHES/a.patch'), 'x\n');
    g(['add', '-A'], workDir);
    assert.match(pnpmConfigChange(workDir, main1), /PATCHES\/a\.patch changed/);
  });

  it('sanitizePnpmTree removes .npmrc and .pnpmfile in any case and refuses a differently-cased workspace file', () => {
    const dir = mkdtempSync(path.join(root, 'tree-'));
    mkdirSync(path.join(dir, 'sub'));
    for (const f of ['.NpmRc', 'sub/.Pnpmfile.CJS', 'sub/.npmrc']) writeFileSync(path.join(dir, f), 'x\n');
    assert.equal(sanitizePnpmTree(dir), null);
    assert.deepEqual([readdirSync(dir).includes('.NpmRc'), readdirSync(path.join(dir, 'sub')).length], [false, 0]);
    writeFileSync(path.join(dir, 'PNPM-Workspace.yaml'), 'packages: []\n');
    assert.match(sanitizePnpmTree(dir), /differently-cased pnpm workspace file/);
  });

  it('pnpmEnv blocks git config and prompts; the sandbox read grant never covers HOME, its ancestors or its direct children', () => {
    const env = pnpmEnv('/tmp/r', '/opt/pnpm/bin/pnpm');
    assert.deepEqual([env.GIT_CONFIG_NOSYSTEM, env.GIT_CONFIG_GLOBAL, env.GIT_TERMINAL_PROMPT], ['1', '/dev/null', '0']);
    assert.deepEqual(pnpmReadDirs('/opt/pnpm/bin/pnpm', '/Users/me'), ['/opt/pnpm']);
    assert.deepEqual(pnpmReadDirs('/Users/me/Library/pnpm/pnpm', '/Users/me'), ['/Users/me/Library/pnpm']); // prefix is ~/Library: too broad, the binary's own dir only
    assert.deepEqual(pnpmReadDirs('/Users/me/tools/pnpm/bin/pnpm', '/Users/me'), ['/Users/me/tools/pnpm']);
    assert.deepEqual(pnpmReadDirs('/Users/me/pnpm', '/Users/me'), []);
    assert.deepEqual(pnpmReadDirs('/pnpm', '/Users/me'), []);
  });

  it('without the OS sandbox the default runner refuses instead of running pnpm unconfined', () => {
    if (detectSandbox()) return;
    assert.match(runPnpm(root, ['--version']).output, /needs the OS sandbox/);
  });

  it('buildMemberMerge reports a clean merge as sha null and leaves the work tree where it was', () => {
    const workDir = work('clean', main1);
    const before = g(['rev-parse', 'HEAD'], workDir);
    const r = buildMemberMerge(workDir, rider(1, b.docs1), { sha: main1, name: 'main' }, { identity: ID, autoResolve: rules });
    assert.deepEqual(r, { ok: true, sha: null, files: [] });
    assert.equal(g(['rev-parse', 'HEAD'], workDir), before);
  });
});

describe('landing re-resolve takes the verified content', () => {
  it('takeFrom: whitelisted files get the train tip content, not a fresh merge (order included), without running pnpm', () => {
    const repoT = path.join(root, 'repoT');
    const gt = args => g(args, repoT);
    mkdirSync(repoT, { recursive: true });
    gt(['init', '-q', '-b', 'main']);
    writeFileSync(path.join(repoT, 'L.md'), '- 0\n');
    writeFileSync(path.join(repoT, 'pnpm-lock.yaml'), lockV9([['a', '1.0.0']]));
    gt(['add', '-A']);
    gt(['commit', '-q', '-m', 'init']);
    const mk = (name, text, lock) => {
      gt(['checkout', '-q', '-b', name, 'main']);
      writeFileSync(path.join(repoT, 'L.md'), text);
      writeFileSync(path.join(repoT, 'pnpm-lock.yaml'), lock);
      gt(['commit', '-q', '-am', name]);
      const sha = gt(['rev-parse', 'HEAD']);
      gt(['checkout', '-q', 'main']);
      return sha;
    };
    const a = mk('a', '- 0\n- A\n', lockV9([['a', '1.0.0'], ['pa', '1.0.0']]));
    const bb = mk('b', '- 0\n- B\n', lockV9([['a', '1.0.0'], ['pb', '1.0.0']]));
    // The train tip CI verified: A first, then B (union order), lock recomputed.
    gt(['checkout', '-q', '--detach', a]);
    writeFileSync(path.join(repoT, 'L.md'), '- 0\n- A\n- B\n');
    writeFileSync(path.join(repoT, 'pnpm-lock.yaml'), lockV9([['a', '1.0.0'], ['pa', '1.0.0'], ['pb', '1.0.0']]));
    gt(['commit', '-q', '-am', 'tip']);
    const tip = gt(['rev-parse', 'HEAD']);
    // main now holds A (squashed), so merging main into B clashes; "ours" is B, which would give B before A with a plain union.
    gt(['checkout', '-q', 'main']);
    gt(['merge', '-q', '--squash', a]);
    gt(['commit', '-q', '-m', 'A squashed']);
    const main2 = gt(['rev-parse', 'HEAD']);
    const wt = path.join(root, 'wt-takefrom');
    gt(['worktree', 'add', '-q', '--detach', wt, main2]);
    const rulesT = [{ path: 'L.md', strategy: 'union' }, { path: 'pnpm-lock.yaml', strategy: 'lockfile-pnpm' }];
    const pnpm = () => assert.fail('pnpm must not run when taking the verified content');
    const built = buildMemberMerge(wt, { number: 2, sha: bb }, { sha: main2, name: 'main' }, { identity: ID, autoResolve: rulesT, pnpm, takeFrom: tip });
    assert.equal(built.ok, true, JSON.stringify(built));
    assert.equal(gt(['show', `${built.sha}:L.md`]), '- 0\n- A\n- B');
    assert.equal(gt(['show', `${built.sha}:pnpm-lock.yaml`]), lockV9([['a', '1.0.0'], ['pa', '1.0.0'], ['pb', '1.0.0']]).trim());
    // Without takeFrom the plain union puts ours (B) first: this is the order flip the review found.
    const plain = buildMemberMerge(wt, { number: 2, sha: bb }, { sha: main2, name: 'main' }, { identity: ID, autoResolve: rulesT, pnpm: dir => (writeFileSync(path.join(dir, 'pnpm-lock.yaml'), lockV9([['a', '1.0.0'], ['pa', '1.0.0'], ['pb', '1.0.0']])), { ok: true, output: '' }) });
    assert.equal(plain.ok, true, JSON.stringify(plain));
    assert.notEqual(gt(['show', `${plain.sha}:L.md`]), '- 0\n- A\n- B');
  });
});

describe('sandbox profile hardening', () => {
  it('the profile denies exec except the allowed programs, keychain services and the real TMPDIR', () => {
    const profile = sandboxProfile('/tmp/x-root');
    assert.match(profile, /\(deny process-exec\*\)\(allow process-exec\* \(literal "[^"]*node[^"]*"\)\)/);
    assert.match(profile, /deny mach-lookup .*securityd.*keychain/);
    assert.match(profile, /deny file-read-data \(subpath "[^"]+"\)/);
  });
  it('really enforced: no other program can start and the real TMPDIR is unreadable, while the scratch root works', { skip: !detectSandbox() }, () => {
    const scratch = realpathSync(mkdtempSync(path.join(tmpdir(), 'sbx-')));
    const outside = path.join(realpathSync(tmpdir()), `sbx-outside-${process.pid}.txt`);
    writeFileSync(outside, 'secret\n');
    writeFileSync(path.join(scratch, 'inside.txt'), 'fine\n');
    try {
      const run = code => spawnSync('/usr/bin/sandbox-exec', ['-p', sandboxProfile(scratch), process.execPath, '-e', code], { encoding: 'utf8', cwd: scratch, env: { PATH: '/usr/bin:/bin' } });
      assert.equal(run(`require('fs').readFileSync(${JSON.stringify(path.join(scratch, 'inside.txt'))})`).status, 0);
      assert.notEqual(run(`require('fs').readFileSync(${JSON.stringify(outside)})`).status, 0);
      assert.notEqual(run("require('child_process').execFileSync('/bin/echo', ['hi'])").status, 0);
    } finally {
      rmSync(outside, { force: true });
      rmSync(scratch, { recursive: true, force: true });
    }
  });
});

describe('pushMemberMerge lease', () => {
  it('pushes when the branch is still at the recorded head, and refuses (once, no retry) when it moved', () => {
    const remote = path.join(root, 'lease-remote.git');
    const local = path.join(root, 'lease-local');
    g(['init', '-q', '--bare', '-b', 'main', remote], root);
    g(['clone', '-q', remote, local], root);
    writeFileSync(path.join(local, 'a.txt'), '1\n');
    g(['add', '-A'], local);
    g(['commit', '-q', '-m', 'one'], local);
    const one = g(['rev-parse', 'HEAD'], local);
    g(['push', '-q', 'origin', 'HEAD:refs/heads/feat'], local);
    writeFileSync(path.join(local, 'a.txt'), '2\n');
    g(['commit', '-q', '-am', 'two'], local);
    const two = g(['rev-parse', 'HEAD'], local);
    assert.deepEqual(pushMemberMerge(local, { branch: 'feat', sha: two, expected: one }), { ok: true });
    assert.equal(g(['rev-parse', 'refs/heads/feat'], remote), two);
    // someone else pushes meanwhile
    const other = path.join(root, 'lease-other');
    g(['clone', '-q', remote, other], root);
    g(['checkout', '-q', 'feat'], other);
    writeFileSync(path.join(other, 'b.txt'), 'x\n');
    g(['add', '-A'], other);
    g(['commit', '-q', '-m', 'theirs'], other);
    g(['push', '-q', 'origin', 'HEAD:refs/heads/feat'], other);
    const theirs = g(['rev-parse', 'HEAD'], other);
    writeFileSync(path.join(local, 'a.txt'), '3\n');
    g(['commit', '-q', '-am', 'three'], local);
    const three = g(['rev-parse', 'HEAD'], local);
    const refused = pushMemberMerge(local, { branch: 'feat', sha: three, expected: two });
    assert.equal(refused.ok, false);
    assert.equal(g(['rev-parse', 'refs/heads/feat'], remote), theirs); // their commit survived, nothing was overwritten
    // even a force-looking recorded head that is stale cannot overwrite
    assert.equal(pushMemberMerge(local, { branch: 'feat', sha: three, expected: one }).ok, false);
    assert.equal(g(['rev-parse', 'refs/heads/feat'], remote), theirs);
  });
});

describe('strict dependency specs and package manifest variants', () => {
  it('only strict ranges, strict dist-tags and well-formed aliases pass; path-like and archive-like specs do not', () => {
    for (const ok of ['1.0.0 - 2.0.0', '^1 || ^2', '>=1.2.3 <2.0.0', 'beta', 'next', 'workspace:^1.2.3', 'workspace:~', 'catalog:default', 'catalog:', 'npm:@s/p@beta', 'npm:left-pad', 'npm:p@^1.0.0'])
      assert.equal(isRegistrySpec(ok), true, ok);
    for (const bad of ['./x.tgz', '/abs/x', '.hidden', 'foo.tgz', 'a.tar', 'a.tar.gz', 'Latest', '~/x', '^./x', 'npm:../x', 'npm:x@./y', 'npm:x@foo.tgz', 'npm:Bad Name', 'workspace:', 'workspace:../x', 'workspace:./p', 'catalog:a/b', 'catalog:.x', '1.0.0/x', '>= 1', 'x.y.tgz'])
      assert.equal(isRegistrySpec(bad), false, bad);
  });

  it('a new or changed package.yaml / package.json5 (any case) refuses the auto-resolve', () => {
    for (const [i, name] of ['package.yaml', 'Package.YAML', 'package.json5', 'apps/a/PACKAGE.JSON5'].entries()) {
      const workDir = workTree(`manifest-variant-${i}`);
      mkdirSync(path.dirname(path.join(workDir, name)), { recursive: true });
      writeFileSync(path.join(workDir, name), 'name: x\n');
      g(['add', '-A'], workDir);
      assert.match(pnpmConfigChange(workDir, baseSha), /changed \(pnpm configuration/, name);
    }
  });
});

describe('carried commits and integrator identity (0.4.1)', () => {
  const rp = path.join(root, 'repoI');
  const gi = args => execFileSync('git', ['-c', 'commit.gpgsign=false', ...args], { cwd: rp, encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'] }).trim();
  const commit = (file, text, message) => {
    writeFileSync(path.join(rp, file), text);
    gi(['add', '-A']);
    gi(['commit', '-q', '-m', message]);
    return gi(['rev-parse', 'HEAD']);
  };
  const branch = (name, from) => gi(['checkout', '-q', '-B', name, from]);
  const sha = {};
  before(() => {
    mkdirSync(rp, { recursive: true });
    gi(['init', '-q', '-b', 'main']);
    // The repo config says the commits belong to "sim": the integrator must not pick that up.
    gi(['config', 'user.name', 'sim']);
    gi(['config', 'user.email', 'sim@example.com']);
    sha.c0 = commit('L.md', '- 0\n', 'c0');
    branch('p', 'main');
    sha.p = commit('p.txt', 'p\n', 'p1');
    branch('m', 'p'); // m was built on top of p's branch: it carries p's commit
    sha.m = commit('m.txt', 'm\n', 'm1');
    branch('q', 'main');
    sha.q = commit('q.txt', 'q\n', 'q1');
    branch('main', 'main');
    sha.c1 = commit('main.txt', 'x\n', 'main moves');
    // Two PRs started from the same, already merged main commit: they share only history that is in base.
    branch('s', 'main');
    sha.s = commit('s.txt', 's\n', 's1');
    branch('t', 'main');
    sha.t = commit('t.txt', 't\n', 't1');
    // Two members that both append to L.md, for the auto-resolve commits.
    branch('l1', sha.c0);
    sha.l1 = commit('L.md', '- 0\n- a\n', 'l1');
    branch('l2', sha.c0);
    sha.l2 = commit('L.md', '- 0\n- b\n', 'l2');
    branch('main', 'main');
  });
  const out = ref => gi(['log', '-1', '--format=%an <%ae>|%cn <%ce>', ref]);

  it('a member that merged another PR\'s branch carries that PR', () => {
    assert.equal(carriesUnmergedCommitsOf(rp, 'main', sha.m, sha.p), true);
  });
  it('the PR that is wholly inside the member is not blocked by the member', () => {
    assert.equal(carriesUnmergedCommitsOf(rp, 'main', sha.p, sha.m), false);
  });
  it('PRs that only share history already in the base do not carry each other', () => {
    assert.equal(carriesUnmergedCommitsOf(rp, 'main', sha.s, sha.t), false);
    assert.equal(carriesUnmergedCommitsOf(rp, 'main', sha.t, sha.s), false);
  });
  it('overlap classification: containing all of the other PR is carrying; a shared parent only is partial; a wholly contained member or no overlap is none', () => {
    assert.equal(overlapOf(rp, 'main', sha.m, sha.p), 'carries');
    assert.equal(overlapOf(rp, 'main', sha.p, sha.m), 'none');
    assert.equal(overlapOf(rp, 'main', sha.q, sha.p), 'none');
    // a PR cut from the member's parent: both have p1, neither contains the other
    branch('cut', sha.p);
    const cut = commit('cut.txt', 'c\n', 'cut1');
    assert.equal(overlapOf(rp, 'main', sha.m, cut), 'partial');
    assert.equal(overlapOf(rp, 'main', cut, sha.m), 'partial');
    assert.equal(carriesUnmergedCommitsOf(rp, 'main', sha.m, cut), false);
    // a PR with no unmerged commit of its own does not count
    assert.equal(overlapOf(rp, 'main', sha.m, sha.c1), 'none');
  });
  it('git failures other than "no common ancestor" throw, so the caller can defer', () => {
    assert.throws(() => overlapOf(rp, 'main', sha.m, '0'.repeat(40)));
    assert.throws(() => overlapOf(path.join(root, 'no-such-repo'), 'main', sha.m, sha.p));
  });
  it('independent PRs and unrelated histories do not carry each other', () => {
    assert.equal(carriesUnmergedCommitsOf(rp, 'main', sha.q, sha.p), false);
    gi(['checkout', '-q', '--orphan', 'orphan']);
    gi(['rm', '-rfq', '.']);
    const orphan = commit('o.txt', 'o\n', 'orphan');
    gi(['checkout', '-q', 'main']);
    assert.equal(carriesUnmergedCommitsOf(rp, 'main', sha.m, orphan), false);
  });

  it('merge commits on the train carry the integrator identity, not the repo config', () => {
    gi(['checkout', '-q', '--detach', 'main']);
    const r = assembleMembers({ identity: ID, workDir: rp, base: gi(['rev-parse', 'main']), riders: [{ number: 1, sha: sha.q }, { number: 2, sha: sha.s }], commands: [] });
    assert.equal(r.boarded.length, 2);
    const expected = `${ID.name} <${ID.email}>|${ID.name} <${ID.email}>`;
    assert.equal(out('HEAD'), expected);
    assert.equal(out('HEAD^'), expected);
  });
  it('auto-resolve merge commits (train and member branch) carry the integrator identity', () => {
    const rules = [{ path: 'L.md', strategy: 'union' }];
    gi(['checkout', '-q', '--detach', sha.c0]);
    const r = assembleMembers({ identity: ID, workDir: rp, base: sha.c0, riders: [{ number: 3, sha: sha.l1 }, { number: 4, sha: sha.l2 }], commands: [], autoResolve: rules });
    assert.deepEqual(r.boarded.map(m => m.number), [3, 4]);
    assert.equal(out('HEAD'), `${ID.name} <${ID.email}>|${ID.name} <${ID.email}>`);
    const built = buildMemberMerge(rp, { number: 4, sha: sha.l2 }, { sha: sha.l1, name: 'main' }, { identity: ID, autoResolve: rules });
    assert.equal(built.ok, true);
    assert.ok(built.sha);
    assert.equal(out(built.sha), `${ID.name} <${ID.email}>|${ID.name} <${ID.email}>`);
  });
  it('the identity wins over GIT_AUTHOR_* in the integrator\'s own environment', () => {
    process.env.GIT_AUTHOR_NAME = 'ambient';
    process.env.GIT_COMMITTER_EMAIL = 'ambient@example.com';
    try {
      gi(['checkout', '-q', '--detach', 'main']);
      const r = mergeMember(rp, { number: 5, sha: sha.t }, { identity: ID });
      assert.equal(r.ok, true);
      assert.equal(out('HEAD'), `${ID.name} <${ID.email}>|${ID.name} <${ID.email}>`);
    } finally {
      delete process.env.GIT_AUTHOR_NAME;
      delete process.env.GIT_COMMITTER_EMAIL;
    }
  });
  it('without an identity nothing is committed (fail closed, no fallback to git config)', () => {
    gi(['checkout', '-q', '--detach', 'main']);
    const head = gi(['rev-parse', 'HEAD']);
    assert.throws(() => assembleMembers({ workDir: rp, base: head, riders: [{ number: 6, sha: sha.t }], commands: [] }), /No integrator git identity/);
    assert.throws(() => mergeMember(rp, { number: 6, sha: sha.t }, {}), /No integrator git identity/);
    assert.throws(() => buildMemberMerge(rp, { number: 6, sha: sha.t }, { sha: head, name: 'main' }, {}), /No integrator git identity/);
    assert.throws(() => identityEnv(null), /No integrator git identity/);
    assert.equal(gi(['rev-parse', 'HEAD']), head);
  });
});
