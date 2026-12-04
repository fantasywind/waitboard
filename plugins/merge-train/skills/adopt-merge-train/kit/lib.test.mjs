import assert from 'node:assert/strict';
import { mkdtempSync, mkdirSync, readFileSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { describe, it } from 'node:test';
import {
  latestDropMarker,
  mustDropDeferred,
  neutralizeMarkup,
  nextDeferCount,
  normalizeFiles,
  parseDeferCounts,
  parseDropMarker,
  pruneDeferCounts,
  reboardVerdict,
  renderDeferredLine,
  renderDropMarker,
  splitCommand,
  parseCheckCommand,
  scanScriptImports,
  summarizeOutput,
  validateCommandList,
  changedMembers,
  memberStillValid,
  splitForks,
  computeCovered,
  firstHalf,
  formatNotifyLine,
  isOwnAdvance,
  isSafeRefName,
  isTrainPr,
  metaMismatch,
  sanitizeText,
  validateCovered,
  loadConfig,
  mergedPrefixOf,
  parseArgs,
  parseConfig,
  parseMeta,
  parseSession,
  renderBody,
  selectCandidates,
  splitRiders,
  summarizeChecks,
  trainBranchName,
  trainTitle,
} from './lib.mjs';

const pr = (number, labels = []) => ({ number, labels: labels.map(name => ({ name })) });

describe('parseConfig', () => {
  it('fills defaults for an empty object', () => {
    const c = parseConfig({});
    assert.equal(c.base, 'main');
    assert.equal(c.memberLabel, 'merge-train');
    assert.equal(c.maxMembers, 8);
    assert.deepEqual(c.deploy, { branch: 'staging', workflow: null, healthcheckUrl: null, timeoutMinutes: 45 });
  });
  it('deploy null disables deploy', () => assert.equal(parseConfig({ deploy: null }).deploy, null));
  it('merges partial deploy over defaults', () => {
    const c = parseConfig({ deploy: { branch: 'prod', healthcheckUrl: 'https://x/health' } });
    assert.deepEqual(c.deploy, { branch: 'prod', workflow: null, healthcheckUrl: 'https://x/health', timeoutMinutes: 45 });
  });
  it('accepts overrides', () => {
    const c = parseConfig({ base: 'develop', maxMembers: 3, trainBranchPrefix: 't/' });
    assert.equal(c.base, 'develop');
    assert.equal(c.maxMembers, 3);
    assert.equal(c.trainBranchPrefix, 't/');
  });
  it('rejects bad input', () => {
    assert.throws(() => parseConfig([]), /JSON object/);
    assert.throws(() => parseConfig({ maxMembers: 0 }), /maxMembers/);
    assert.throws(() => parseConfig({ maxMembers: 1.5 }), /maxMembers/);
    assert.throws(() => parseConfig({ base: '' }), /base/);
    assert.throws(() => parseConfig({ memberLabel: 'a', failedLabel: 'a' }), /must differ/);
    assert.throws(() => parseConfig({ deploy: 'x' }), /deploy/);
    assert.throws(() => parseConfig({ deploy: { timeoutMinutes: -1 } }), /timeoutMinutes/);
    assert.throws(() => parseConfig({ deploy: { branch: 'main' } }), /deploy\.branch/);
  });
  it('does not mutate shared defaults', () => {
    parseConfig({}).deploy.branch = 'changed';
    assert.equal(parseConfig({}).deploy.branch, 'staging');
  });
});

describe('loadConfig', () => {
  it('errors when the file is missing', () => {
    const dir = mkdtempSync(path.join(tmpdir(), 'mt-'));
    assert.throws(() => loadConfig(dir), /Config file not found/);
  });
  it('errors on invalid JSON and loads valid file', () => {
    const dir = mkdtempSync(path.join(tmpdir(), 'mt-'));
    mkdirSync(path.join(dir, '.github'));
    writeFileSync(path.join(dir, '.github/merge-train.json'), '{nope');
    assert.throws(() => loadConfig(dir), /not valid JSON/);
    writeFileSync(path.join(dir, '.github/merge-train.json'), '{"base":"trunk","deploy":null}');
    assert.equal(loadConfig(dir).base, 'trunk');
  });
});

describe('meta', () => {
  const config = { base: 'main', deploy: { branch: 'staging' } };
  const meta = { base: 'abc', members: [{ number: 1, sha: '1234567890abcdef' }], covered: { 5: 1 } };
  it('round-trips through renderBody and parseMeta', () => {
    assert.deepEqual(parseMeta(renderBody(meta, ['Next train: #9'], config)), meta);
  });
  it('keeps the meta block parseable after the English body text', () => {
    const body = renderBody(meta, ['Next train: #9'], config);
    assert.match(body, /^Merge train: /);
    assert.match(body, /- #1 `123456789`/);
    assert.deepEqual(parseMeta(body), meta);
  });
  it('mentions deploy branch only when configured', () => {
    assert.match(renderBody(meta, [], config), /staging/);
    assert.doesNotMatch(renderBody(meta, [], { base: 'main', deploy: null }), /pushed once/);
  });
  it('returns null for missing or broken meta', () => {
    assert.equal(parseMeta('no meta'), null);
    assert.equal(parseMeta('<!-- merge-train-meta\n{bad\n-->'), null);
    assert.equal(parseMeta('<!-- merge-train-meta\n{"a":1}\n-->'), null);
    assert.equal(parseMeta('<!-- merge-train-meta\n{"members":[]}'), null);
  });
});

describe('parseSession / notify', () => {
  it('parses the Session line', () => {
    assert.equal(parseSession('x\nSession: Release Helper  \ny'), 'Release Helper');
    assert.equal(parseSession('no session here'), null);
    assert.equal(parseSession('  Session: indented'), null);
  });
  it('formats the notify line', () => {
    assert.equal(formatNotifyLine(7, 'S1', 'a\n b'), 'MERGE_TRAIN_NOTIFY\t#7\tS1\ta b\n');
    assert.equal(formatNotifyLine(7, null, 'r'), 'MERGE_TRAIN_NOTIFY\t#7\t(unspecified)\tr\n');
    assert.equal(formatNotifyLine(7, 'S\n\u0007X', 'r').split('\t')[2], 'S X');
    assert.equal(formatNotifyLine(7, 'a'.repeat(200), 'r').split('\t')[2].length, 80);
    assert.equal(formatNotifyLine(7, 's', 'x'.repeat(500)).split('\t')[3].length, 301);
  });
});

describe('summarizeChecks', () => {
  it('summarizes buckets', () => {
    assert.equal(summarizeChecks([]), 'pending');
    assert.equal(summarizeChecks([{ bucket: 'pass' }, { bucket: 'skipping' }]), 'success');
    assert.equal(summarizeChecks([{ bucket: 'pass' }, { bucket: 'pending' }]), 'pending');
    assert.equal(summarizeChecks([{ bucket: 'pending' }, { bucket: 'fail' }]), 'failure');
    assert.equal(summarizeChecks([{ bucket: 'cancel' }]), 'failure');
  });
});

describe('members ordering and cap', () => {
  it('sorts by number, drops failed, restricts to only', () => {
    const pool = [pr(30), pr(10, ['train-failed']), pr(20), pr(5)];
    assert.deepEqual(selectCandidates(pool, 'train-failed', null).map(p => p.number), [5, 20, 30]);
    assert.deepEqual(selectCandidates(pool, 'train-failed', [30, 5]).map(p => p.number), [5, 30]);
  });
  it('splits riders and deferred and excludes covered', () => {
    const fresh = [1, 2, 3, 4, 5].map(n => pr(n));
    const { riders, deferred } = splitRiders(fresh, new Map([[2, 3]]), 3);
    assert.deepEqual(riders.map(p => p.number), [1, 3, 4]);
    assert.deepEqual(deferred.map(p => p.number), [5]);
  });
  it('firstHalf rounds up', () => {
    assert.deepEqual(firstHalf([1, 2, 3, 4, 5]), [1, 2, 3]);
    assert.deepEqual(firstHalf([1, 2]), [1]);
  });
});

describe('computeCovered', () => {
  const ancestors = new Set(['a>b', 'a>c', 'b>c']);
  const isAncestor = (x, y) => ancestors.has(`${x}>${y}`);
  const heads = new Map([[1, 'a'], [2, 'b'], [3, 'c'], [4, 'd']]);
  it('marks subsets once, with the first matching superset', () => {
    const covered = computeCovered([1, 2, 3, 4].map(n => ({ number: n })), heads, isAncestor);
    assert.deepEqual([...covered], [[1, 2], [2, 3]]);
  });
  it('ignores identical heads', () => {
    const same = new Map([[1, 'x'], [2, 'x']]);
    assert.equal(computeCovered([{ number: 1 }, { number: 2 }], same, () => true).size, 0);
  });
});

describe('landing helpers', () => {
  it('mergedPrefixOf stops at the first unmerged member', () => {
    const states = [
      { number: 1, state: 'MERGED', mergeCommit: 'm1' },
      { number: 2, state: 'MERGED', mergeCommit: 'm2' },
      { number: 3, state: 'OPEN', mergeCommit: null },
      { number: 4, state: 'MERGED', mergeCommit: 'm4' },
    ];
    assert.deepEqual(mergedPrefixOf(states).map(s => s.number), [1, 2]);
    assert.equal(mergedPrefixOf(states.slice(2, 3)).length, 0);
    assert.equal(mergedPrefixOf([{ number: 1, state: 'MERGED', mergeCommit: null }]).length, 0);
    assert.equal(mergedPrefixOf(states.slice(0, 2)).length, 2);
  });
  it('isOwnAdvance requires exactly the merged prefix in order', () => {
    const resumed = [{ mergeCommit: 'm1' }, { mergeCommit: 'm2' }];
    assert.equal(isOwnAdvance(['m1', 'm2'], resumed), true);
    assert.equal(isOwnAdvance(['m2', 'm1'], resumed), false);
    assert.equal(isOwnAdvance(['m1', 'm2', 'x'], resumed), false);
    assert.equal(isOwnAdvance(['x'], []), false);
  });
  it('changedMembers flags moved heads, missing PRs, and honors skip', () => {
    const meta = [{ number: 1, sha: 'a' }, { number: 2, sha: 'b' }, { number: 3, sha: 'c' }];
    const current = [{ number: 1, headRefOid: 'a' }, { number: 2, headRefOid: 'z' }];
    assert.deepEqual(changedMembers(meta, current).map(m => m.number), [2, 3]);
    assert.deepEqual(changedMembers(meta, current, new Set([3])).map(m => m.number), [2]);
  });
  it('changedMembers flags a member whose base is no longer the configured base', () => {
    const meta = [{ number: 1, sha: 'a' }, { number: 2, sha: 'b' }];
    const current = [{ number: 1, headRefOid: 'a', baseRefName: 'main' }, { number: 2, headRefOid: 'b', baseRefName: 'develop' }];
    assert.deepEqual(changedMembers(meta, current, new Set(), 'main').map(m => m.number), [2]);
    assert.deepEqual(changedMembers(meta, current).map(m => m.number), []);
  });
  it('splitForks excludes fork PRs and PRs with a missing origin field', () => {
    const { allowed, forks } = splitForks([
      { number: 1, isCrossRepository: false },
      { number: 2, isCrossRepository: true },
      { number: 3 },
    ]);
    assert.deepEqual(allowed.map(p => p.number), [1]);
    assert.deepEqual(forks.map(p => p.number), [2, 3]);
  });
  it('memberStillValid requires same head, same base and same-repo origin', () => {
    const ok = { headRefOid: 'a', baseRefName: 'main', isCrossRepository: false };
    assert.equal(memberStillValid(ok, { sha: 'a' }, 'main'), true);
    assert.equal(memberStillValid({ ...ok, headRefOid: 'z' }, { sha: 'a' }, 'main'), false);
    assert.equal(memberStillValid({ ...ok, baseRefName: 'dev' }, { sha: 'a' }, 'main'), false);
    assert.equal(memberStillValid({ ...ok, isCrossRepository: undefined }, { sha: 'a' }, 'main'), false);
    assert.equal(memberStillValid(null, { sha: 'a' }, 'main'), false);
  });
});

describe('naming', () => {
  it('builds branch and title', () => {
    assert.equal(trainBranchName('train/', new Date('2026-12-03T10:15:00.123Z')), 'train/20261203-101500');
    assert.equal(trainTitle('train:', [{ number: 3 }, { number: 9 }]), 'train: #3 #9');
  });
  it('trusts only own-identity, same-repo, prefixed train PRs', () => {
    const c = { trainTitlePrefix: 'train:', trainBranchPrefix: 'train/' };
    const ok = { title: 'train: #1', headRefName: 'train/x', isCrossRepository: false, author: { login: 'bot' } };
    assert.equal(isTrainPr(ok, c, 'bot'), true);
    assert.equal(isTrainPr({ ...ok, author: { login: 'mallory' } }, c, 'bot'), false);
    assert.equal(isTrainPr({ ...ok, author: null }, c, 'bot'), false);
    assert.equal(isTrainPr({ ...ok, isCrossRepository: true }, c, 'bot'), false);
    assert.equal(isTrainPr({ ...ok, isCrossRepository: undefined }, c, 'bot'), false);
    assert.equal(isTrainPr({ ...ok, headRefName: 'feat/x' }, c, 'bot'), false);
    assert.equal(isTrainPr({ ...ok, title: 'feat' }, c, 'bot'), false);
    assert.equal(isTrainPr(ok, c, ''), false);
  });
});

describe('external input hardening', () => {
  it('validateCovered accepts numeric maps among members', () => {
    assert.deepEqual(validateCovered({ 5: 1, 6: 2 }, [1, 2]), { 5: 1, 6: 2 });
    assert.deepEqual(validateCovered(undefined, [1]), {});
  });
  it('validateCovered rejects injection and non-members', () => {
    assert.throws(() => validateCovered({ '--repo=evil/x': 1 }, [1]), /invalid/);
    assert.throws(() => validateCovered({ 5: '1; rm' }, [1]), /invalid/);
    assert.throws(() => validateCovered({ 5: -1 }, [1]), /invalid/);
    assert.throws(() => validateCovered({ 5: 9 }, [1]), /not a member/);
    assert.throws(() => validateCovered({ 1: 2 }, [1, 2]), /must not also be/);
    assert.throws(() => validateCovered([1], [1]), /object/);
  });
  it('metaMismatch requires local state and equal content', () => {
    const local = { base: 'b', members: [{ number: 1, sha: 'a' }], covered: { 5: 1, 6: 1 } };
    assert.match(metaMismatch(null, local), /local state/);
    assert.match(metaMismatch(local, null), /Cannot read/);
    assert.equal(metaMismatch(local, { ...local, covered: { 6: 1, 5: 1 } }), null);
    assert.equal(metaMismatch({ ...local, covered: undefined }, { ...local, covered: {} }), null);
    assert.match(metaMismatch(local, { ...local, members: [{ number: 1, sha: 'evil' }] }), /does not match/);
    assert.match(metaMismatch(local, { ...local, base: 'x' }), /does not match/);
    assert.match(metaMismatch(local, { ...local, members: [...local.members, { number: 2, sha: 'c' }] }), /does not match/);
    assert.match(metaMismatch(local, { ...local, covered: { 5: 1 } }), /does not match/);
  });
  it('isSafeRefName rejects option-like and traversal names', () => {
    for (const ok of ['main', 'train/x', 'feat/a-b_c.d']) assert.equal(isSafeRefName(ok), true);
    for (const bad of ['-x', '--upload-pack=x', 'a..b', 'a b', 'a;b', '/abs', 'a//b', 'x.lock', '', 'a$(x)', 5]) assert.equal(isSafeRefName(bad), false);
  });
  it('sanitizeText strips control characters and caps length', () => {
    assert.equal(sanitizeText('a\u001b[31m\tb\nc', 50), 'a [31m b c');
    assert.equal(sanitizeText('x'.repeat(10), 4), 'xxxx');
  });
  it('notify line sanitizes a hostile session name', () => {
    const line = formatNotifyLine(1, 'evil\tname\u001b[2J', 'r');
    assert.equal(line.split('\t').length, 4);
    assert.doesNotMatch(line, /\u001b/);
  });
  it('config rejects unsafe refs, workflow names and urls', () => {
    assert.throws(() => parseConfig({ base: '--force' }), /base/);
    assert.throws(() => parseConfig({ trainBranchPrefix: 'a b/' }), /trainBranchPrefix/);
    assert.throws(() => parseConfig({ deploy: { branch: '-x' } }), /deploy\.branch/);
    assert.throws(() => parseConfig({ deploy: { workflow: '../x' } }), /workflow/);
    assert.throws(() => parseConfig({ deploy: { healthcheckUrl: 'file:///etc/passwd' } }), /http/);
    assert.equal(parseConfig({ deploy: { workflow: 'deploy.yml', healthcheckUrl: 'https://a/h' } }).deploy.workflow, 'deploy.yml');
  });
  it('parseArgs drops non-positive or fractional PR numbers', () => {
    assert.deepEqual(parseArgs(['run', '--dry-run', '--simulate', '1,-2,x,3.5,4']).simulate, [1, 4]);
  });
});

describe('parseArgs', () => {
  it('parses run flags', () => {
    const a = parseArgs(['run', '--dry-run', '--simulate', '12,34', '--no-deploy', '--bisect']);
    assert.deepEqual([a.command, a.dryRun, a.deploy, a.bisect, a.simulate], ['run', true, false, true, [12, 34]]);
  });
  it('parses drop', () => {
    const a = parseArgs(['drop', '42', '--reason', 'broken']);
    assert.deepEqual([a.dropNumber, a.reason], [42, 'broken']);
  });
  it('defaults', () => {
    const a = parseArgs(['status']);
    assert.deepEqual([a.dryRun, a.deploy, a.bisect, a.simulate], [false, true, false, []]);
  });
});

const SHA_A = 'a'.repeat(40);
const SHA_B = 'b'.repeat(40);

describe('assemble check config', () => {
  it('defaults to off so behaviour equals v0.2.x', () => {
    const c = parseConfig({});
    assert.deepEqual([c.assembleChecks, c.preBoardChecks, c.assembleCheckTimeoutSeconds, c.maxDeferrals], [[], [], 60, 3]);
  });
  it('accepts commands, a timeout and a deferral limit', () => {
    const c = parseConfig({ assembleChecks: ['node tools/a.mjs', '  node b.mjs --x  '], preBoardChecks: ['pnpm lint'], assembleCheckTimeoutSeconds: 30, maxDeferrals: 2 });
    assert.deepEqual(c.assembleChecks, ['node tools/a.mjs', 'node b.mjs --x']);
    assert.deepEqual([c.preBoardChecks, c.assembleCheckTimeoutSeconds, c.maxDeferrals], [['pnpm lint'], 30, 2]);
  });
  it('rejects bad command lists', () => {
    assert.throws(() => parseConfig({ assembleChecks: 'node a.mjs' }), /array/);
    assert.throws(() => parseConfig({ assembleChecks: [''] }), /non-empty/);
    assert.throws(() => parseConfig({ assembleChecks: ['   '] }), /non-empty/);
    assert.throws(() => parseConfig({ assembleChecks: [1] }), /non-empty/);
    assert.throws(() => parseConfig({ assembleChecks: ['node a.mjs\nnode b.mjs'] }), /newlines/);
    assert.throws(() => parseConfig({ preBoardChecks: ['a\rb'] }), /newlines/);
    assert.throws(() => parseConfig({ assembleChecks: ['x'.repeat(501)] }), /longer than/);
    assert.throws(() => parseConfig({ assembleChecks: Array.from({ length: 21 }, () => 'x') }), /at most/);
    assert.throws(() => parseConfig({ assembleChecks: ['node "unclosed'] }), /unbalanced/);
  });
  it('rejects a bad timeout or deferral limit', () => {
    assert.throws(() => parseConfig({ assembleCheckTimeoutSeconds: 0 }), /assembleCheckTimeoutSeconds/);
    assert.throws(() => parseConfig({ assembleCheckTimeoutSeconds: 601 }), /assembleCheckTimeoutSeconds/);
    assert.throws(() => parseConfig({ assembleCheckTimeoutSeconds: 1.5 }), /assembleCheckTimeoutSeconds/);
    assert.throws(() => parseConfig({ maxDeferrals: 0 }), /maxDeferrals/);
    assert.throws(() => parseConfig({ maxDeferrals: '3' }), /maxDeferrals/);
  });
  it('validateCommandList returns trimmed copies', () => assert.deepEqual(validateCommandList([' a '], 'k'), ['a']));
  it('the default lists are frozen', () => assert.throws(() => parseConfig({}).assembleChecks.push('x'), TypeError));
});

describe('splitCommand', () => {
  it('splits on spaces and honours quotes and escapes', () => {
    assert.deepEqual(splitCommand('node tools/check.mjs --flag'), ['node', 'tools/check.mjs', '--flag']);
    assert.deepEqual(splitCommand('node "a b/c.mjs" \'x y\' z\\ w'), ['node', 'a b/c.mjs', 'x y', 'z w']);
    assert.deepEqual(splitCommand('a "" b'), ['a', '', 'b']);
  });
  it('does not interpret shell syntax', () => {
    assert.deepEqual(splitCommand('echo $HOME && cat | tee > x; `id`'), ['echo', '$HOME', '&&', 'cat', '|', 'tee', '>', 'x;', '`id`']);
  });
  it('rejects unbalanced quotes', () => assert.throws(() => splitCommand("node 'x"), /unbalanced/));
});

describe('parseCheckCommand', () => {
  it('accepts node plus a relative .mjs path and arguments', () => {
    assert.deepEqual(parseCheckCommand('node tools/merge-train-checks/migration-order.mjs --strict'), { script: 'tools/merge-train-checks/migration-order.mjs', args: ['--strict'] });
  });
  it('rejects anything else', () => {
    for (const bad of ['pnpm lint', 'npx tsc', 'node -e 1', 'node a.js', 'node /abs/a.mjs', 'node ../a.mjs', 'node a/../../b.mjs', 'node -r x.mjs', 'sh a.mjs', 'node']) {
      assert.throws(() => parseCheckCommand(bad), /must be/, bad);
    }
    assert.throws(() => parseConfig({ assembleChecks: ['pnpm test'] }), /assembleChecks\[0\]/);
  });
  it('preBoardChecks may be any command', () => assert.deepEqual(parseConfig({ preBoardChecks: ['pnpm -r typecheck'] }).preBoardChecks, ['pnpm -r typecheck']));
});

describe('scanScriptImports', () => {
  it('accepts self-contained scripts using Node built-ins', () => {
    assert.equal(scanScriptImports("import { readFileSync } from 'node:fs';\nimport path from 'path';\nconst m = await import('node:os');").ok, true);
    assert.equal(scanScriptImports("import {\n  a,\n  b,\n} from 'node:fs/promises';").ok, true);
  });
  it('rejects packages, relative files and unknown specifiers', () => {
    for (const src of ["import x from 'left-pad';", "import './other.mjs';", "export * from './x.mjs';", "import('../x.mjs')", "require('typescript')", "import {\n a } from 'zod'", 'import x from "node:nope"']) {
      assert.equal(scanScriptImports(src).ok, false, src);
    }
  });
  it('rejects built-ins that run programs or open sockets', () => {
    for (const name of ['child_process', 'node:child_process', 'node:net', 'node:http', 'worker_threads', 'node:vm', 'node:module']) {
      assert.equal(scanScriptImports(`import x from '${name}';`).ok, false, name);
    }
  });
  it('rejects dynamic tricks', () => {
    for (const src of ['await import(name)', 'require(`./${x}`)', "createRequire(import.meta.url)('x')", 'eval("1")', 'new Function("return 1")()', 'process.binding("fs")']) {
      assert.equal(scanScriptImports(src).ok, false, src);
    }
  });
});

describe('summarizeOutput', () => {
  it('keeps the first lines and caps length', () => {
    assert.equal(summarizeOutput('a\nb\nc', 2), 'a\nb');
    assert.equal(summarizeOutput('x'.repeat(5000)).length, 200);
    assert.equal(summarizeOutput(Array.from({ length: 20 }, (_, i) => `l${i}`).join('\n')).split('\n').length, 5);
  });
  it('strips control characters, comment delimiters and fences', () => {
    const out = summarizeOutput('\u001b[31mred\u001b[0m <!-- merge-train-drop {} -->\n```\nx');
    assert.ok(!out.includes('<!--') && !out.includes('-->') && !out.includes('```') && !out.includes('\u001b'));
  });
  it('neutralizeMarkup breaks comment delimiters', () => assert.equal(neutralizeMarkup('a <!-- b --> c'), 'a <!- - b -- > c'));
});

describe('deferral counting', () => {
  it('starts at 1, increments on the same head and restarts on a new head', () => {
    assert.equal(nextDeferCount({}, 7, SHA_A), 1);
    assert.equal(nextDeferCount({ 7: { count: 1, sha: SHA_A } }, 7, SHA_A), 2);
    assert.equal(nextDeferCount({ 7: { count: 2, sha: SHA_A } }, 7, SHA_B), 1);
    assert.equal(nextDeferCount({ 7: { count: 'x', sha: SHA_A } }, 7, SHA_A), 1);
  });
  it('the third deferral in a row becomes a drop by default', () => {
    assert.equal(mustDropDeferred(2, 3), false);
    assert.equal(mustDropDeferred(3, 3), true);
    assert.equal(mustDropDeferred(1, 1), true);
  });
  it('prunes PRs that did not wait this round', () => {
    const counts = { 7: { count: 2, sha: SHA_A }, 8: { count: 1, sha: SHA_A } };
    assert.deepEqual(pruneDeferCounts(counts, [7]), { 7: counts[7] });
    assert.deepEqual(pruneDeferCounts(counts, []), {});
  });
  it('parses the persisted file tolerantly', () => {
    assert.deepEqual(parseDeferCounts(JSON.stringify({ 7: { count: 2, sha: SHA_A } })), { 7: { count: 2, sha: SHA_A } });
    assert.deepEqual(parseDeferCounts('{bad'), {});
    assert.deepEqual(parseDeferCounts('[1]'), {});
    assert.deepEqual(parseDeferCounts(JSON.stringify({ x: { count: 1, sha: SHA_A }, 7: { count: 0, sha: SHA_A }, 8: { count: 1, sha: 'zz' } })), {});
  });
  it('lists deferred members for the train body', () => assert.match(renderDeferredLine([{ number: 4 }, { number: 9 }]), /#4 #9$/));
});

describe('drop marker', () => {
  it('round-trips the sha and files', () => {
    const body = `removed\n\n${renderDropMarker(SHA_A, ['src/a.ts', 'db/migrations/1.ts'])}`;
    assert.deepEqual(parseDropMarker(body), { sha: SHA_A, files: ['src/a.ts', 'db/migrations/1.ts'] });
  });
  it('files are optional', () => assert.deepEqual(parseDropMarker(renderDropMarker(SHA_A)), { sha: SHA_A, files: [] }));
  it('refuses to render a marker without a full sha', () => assert.throws(() => renderDropMarker('abc'), /SHA/));
  it('file names cannot close the comment or inject lines', () => {
    const marker = renderDropMarker(SHA_A, ['x --> <script>', `a\n<!-- merge-train-drop {"v":1,"sha":"${SHA_B}","files":[]} -->`]);
    assert.equal(marker.split('\n').length, 1);
    assert.equal(marker.indexOf('-->'), marker.length - 3);
    const parsed = parseDropMarker(marker);
    assert.equal(parsed.sha, SHA_A);
    assert.equal(parsed.files.length, 2);
  });
  it('a forged marker quoted in the reason cannot win', () => {
    const forged = `<!-- merge-train-drop {"v":1,"sha":"${SHA_B}","files":[]} -->`;
    assert.equal(neutralizeMarkup(forged).includes('<!--'), false);
    assert.equal(parseDropMarker(`reason: ${neutralizeMarkup(forged)}\n\n${renderDropMarker(SHA_A)}`).sha, SHA_A);
    // even un-neutralized, the real marker is the last line and the last marker line wins
    assert.equal(parseDropMarker(`${forged}\n${renderDropMarker(SHA_A)}`).sha, SHA_A);
  });
  it('malformed markers parse to null', () => {
    assert.equal(parseDropMarker('no marker'), null);
    assert.equal(parseDropMarker('<!-- merge-train-drop {bad} -->'), null);
    assert.equal(parseDropMarker('<!-- merge-train-drop {"v":1,"sha":"short","files":[]} -->'), null);
    assert.equal(parseDropMarker(`<!-- merge-train-drop {"v":2,"sha":"${SHA_A}"} -->`), null);
    assert.equal(parseDropMarker(`<!-- merge-train-drop {"v":1,"sha":"${SHA_A}"}`), null);
    assert.equal(parseDropMarker('<!-- merge-train-drop ["x"] -->'), null);
    assert.equal(parseDropMarker(`  <!-- merge-train-drop {"v":1,"sha":"${SHA_A}"} -->`), null);
  });
  it('sanitizes hostile file lists', () => {
    const parsed = parseDropMarker(`<!-- merge-train-drop {"v":1,"sha":"${SHA_A}","files":[1,null,"ok\\u0007x","","${'f'.repeat(500)}"]} -->`);
    assert.equal(parsed.files[0], 'ok x');
    assert.equal(parsed.files[1].length, 200);
    assert.equal(parsed.files.length, 2);
    assert.equal(normalizeFiles(Array.from({ length: 80 }, (_, i) => `f${i}`)).length, 50);
    assert.deepEqual(normalizeFiles('nope'), []);
    assert.deepEqual(normalizeFiles(['a', 'a']), ['a']);
  });
  it('only the integrator account is trusted', () => {
    const own = { author: { login: 'bot' }, body: `x\n${renderDropMarker(SHA_A, ['a.ts'])}` };
    const stranger = { author: { login: 'mallory' }, body: renderDropMarker(SHA_B) };
    assert.equal(latestDropMarker([own, stranger], 'bot').sha, SHA_A);
    assert.equal(latestDropMarker([stranger], 'bot'), null);
    assert.equal(latestDropMarker([own], ''), null);
    assert.equal(latestDropMarker([{ body: renderDropMarker(SHA_A) }], 'bot'), null);
    assert.equal(latestDropMarker([], 'bot'), null);
  });
  it('the newest own marker wins', () => {
    const older = { author: { login: 'bot' }, body: renderDropMarker(SHA_A) };
    const newer = { author: { login: 'bot' }, body: renderDropMarker(SHA_B) };
    assert.equal(latestDropMarker([older, newer], 'bot').sha, SHA_B);
  });
  it('parseArgs reads --files', () => {
    assert.deepEqual(parseArgs(['drop', '9', '--reason', 'r', '--files', 'a.ts, b/c.ts,,a.ts']).files, ['a.ts', 'b/c.ts']);
    assert.deepEqual(parseArgs(['drop', '9', '--reason', 'r']).files, []);
  });
});

describe('re-board verdict', () => {
  const marker = { sha: SHA_A, files: ['db/migrations/2.ts'] };
  it('boards a PR that was never dropped', () => assert.deepEqual(reboardVerdict(null, SHA_B, null), { action: 'board' }));
  it('refuses when the head is unchanged', () => assert.deepEqual(reboardVerdict(marker, SHA_A, []), { action: 'refuse' }));
  it('boards with a note when no new commit touches the culprit files', () => {
    const v = reboardVerdict(marker, SHA_B, ['README.md']);
    assert.equal(v.action, 'board-with-note');
    assert.match(v.note, /db\/migrations\/2\.ts/);
  });
  it('boards normally when a culprit file changed', () => assert.deepEqual(reboardVerdict(marker, SHA_B, ['db/migrations/2.ts', 'x']), { action: 'board' }));
  it('boards normally without a file list or when the changes are unknown', () => {
    assert.deepEqual(reboardVerdict({ sha: SHA_A, files: [] }, SHA_B, ['x']), { action: 'board' });
    assert.deepEqual(reboardVerdict(marker, SHA_B, null), { action: 'board' });
  });
  it('the note cannot carry comment delimiters from file names', () => {
    assert.equal(reboardVerdict({ sha: SHA_A, files: ['a --> b'] }, SHA_B, []).note.includes('-->'), false);
  });
});

describe('kit version', () => {
  it('train.mjs and plugin.json carry the same version', () => {
    const here = path.dirname(fileURLToPath(import.meta.url));
    const stamp = /^\/\/ merge-train kit v(\S+)$/m.exec(readFileSync(path.join(here, 'train.mjs'), 'utf8'))?.[1];
    const plugin = JSON.parse(readFileSync(path.join(here, '../../../.claude-plugin/plugin.json'), 'utf8'));
    assert.equal(stamp, plugin.version);
  });
});
