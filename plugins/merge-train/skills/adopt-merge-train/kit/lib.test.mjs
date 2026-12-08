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
  ATTEMPT_FACTOR,
  checkRecomputedLock,
  parsePnpmLock,
  identityFromGithub,
  renderCarriesComment,
  validateIdentity,
  AUTO_RESOLVE_STRATEGIES,
  autoResolveSubject,
  classifyConflictFiles,
  globToRegExp,
  matchAutoResolve,
  needsLandingResolve,
  renderAutoResolveComment,
  resolveConflictMarkers,
  validateAutoResolve,
  decideDeploy,
  isReservedBranch,
  renderGreenWatchdogComment,
  deployGateVerdict,
  parseDeployRecord,
  renderDeployState,
  hasWatchdogComment,
  renderWatchdogWarning,
  watchdogMarker,
  watchdogVerdict,
  withHeadOverrides,
  parseCheckCommand,
  scanScriptImports,
  summarizeOutput,
  validateCommandList,
  changedMembers,
  memberStillValid,
  splitForks,
  firstHalf,
  formatNotifyLine,
  isOwnAdvance,
  isSafeRefName,
  isTrainPr,
  metaMismatch,
  sanitizeText,
  loadConfig,
  mergedPrefixOf,
  parseArgs,
  parseConfig,
  parseMeta,
  parseSession,
  renderBody,
  selectCandidates,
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
    assert.deepEqual(c.deploy, { branch: 'staging', workflow: null, healthcheckUrl: null, timeoutMinutes: 45, pipeline: false });
  });
  it('deploy null disables deploy', () => assert.equal(parseConfig({ deploy: null }).deploy, null));
  it('merges partial deploy over defaults', () => {
    const c = parseConfig({ deploy: { branch: 'prod', healthcheckUrl: 'https://x/health' } });
    assert.deepEqual(c.deploy, { branch: 'prod', workflow: null, healthcheckUrl: 'https://x/health', timeoutMinutes: 45, pipeline: false });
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
  const meta = { base: 'abc', members: [{ number: 1, sha: '1234567890abcdef' }] };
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
  it('firstHalf rounds up', () => {
    assert.deepEqual(firstHalf([1, 2, 3, 4, 5]), [1, 2, 3]);
    assert.deepEqual(firstHalf([1, 2]), [1]);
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
  it('metaMismatch requires local state and equal content', () => {
    const local = { base: 'b', members: [{ number: 1, sha: 'a' }] };
    assert.match(metaMismatch(null, local), /local state/);
    assert.match(metaMismatch(local, null), /Cannot read/);
    // a state file written by 0.4.0 may still carry `covered`: it is ignored
    assert.equal(metaMismatch({ ...local, covered: { 5: 1 } }, local), null);
    assert.equal(metaMismatch(local, { ...local, covered: { 6: 1 } }), null);
    assert.match(metaMismatch(local, { ...local, members: [{ number: 1, sha: 'evil' }] }), /does not match/);
    assert.match(metaMismatch(local, { ...local, base: 'x' }), /does not match/);
    assert.match(metaMismatch(local, { ...local, members: [...local.members, { number: 2, sha: 'c' }] }), /does not match/);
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

describe('attempt cap', () => {
  it('is three times the seats', () => assert.equal(8 * ATTEMPT_FACTOR, 24));
});

describe('carried PRs (0.4.1)', () => {
  it('the comment names the PRs and never offers to close anything', () => {
    const text = renderCarriesComment([3, 5]);
    assert.match(text, /#3, #5/);
    assert.match(text, /remove those commits|wait/);
    assert.doesNotMatch(text, /closed? (it|them|this)\b.*automatic/i);
  });
});

describe('integrator identity (0.4.1)', () => {
  it('is null by default and validated when configured', () => {
    assert.equal(parseConfig({}).integratorIdentity, null);
    assert.deepEqual(parseConfig({ integratorIdentity: { name: 'Train Bot', email: 'bot@example.com' } }).integratorIdentity, { name: 'Train Bot', email: 'bot@example.com' });
  });
  it('rejects malformed identities', () => {
    for (const bad of ['x', {}, { name: '', email: 'a@b.c' }, { name: 'a\nb', email: 'a@b.c' }, { name: 'a', email: 'nope' }, { name: 'a<b>', email: 'a@b.c' }, { name: 'a', email: 'a b@c.d' }])
      assert.throws(() => validateIdentity(bad), /identity/);
    assert.throws(() => parseConfig({ integratorIdentity: { name: 'a' } }), /integratorIdentity/);
  });
  it('derives the GitHub noreply identity from login and id', () => {
    assert.deepEqual(identityFromGithub('octocat', 583231), { name: 'octocat', email: '583231+octocat@users.noreply.github.com' });
    assert.deepEqual(identityFromGithub('merge-bot[bot]', '42'), { name: 'merge-bot[bot]', email: '42+merge-bot[bot]@users.noreply.github.com' });
  });
  it('refuses to derive from a missing or odd login or id', () => {
    assert.throws(() => identityFromGithub('', 1), /login/);
    assert.throws(() => identityFromGithub('a b', 1), /login/);
    assert.throws(() => identityFromGithub('octocat', ''), /id/);
    assert.throws(() => identityFromGithub('octocat', 'x1'), /id/);
  });
});


describe('autoResolve config', () => {
  it('defaults to off and the pipeline default is false', () => {
    assert.deepEqual(parseConfig({}).autoResolve, []);
    assert.equal(parseConfig({}).deploy.pipeline, false);
    assert.deepEqual(AUTO_RESOLVE_STRATEGIES, ['union', 'union-sorted', 'lockfile-pnpm']);
  });
  it('accepts path and glob rules', () => {
    const rules = [
      { path: 'pnpm-lock.yaml', strategy: 'lockfile-pnpm' },
      { path: 'apps/api/src/database/registered-migrations.ts', strategy: 'union-sorted' },
      { glob: '.claude/docs/**/*.md', strategy: 'union' },
    ];
    assert.deepEqual(parseConfig({ autoResolve: rules }).autoResolve, rules);
  });
  it('rejects bad rules', () => {
    for (const bad of [
      'x',
      [{ path: 'a', glob: 'b', strategy: 'union' }],
      [{ strategy: 'union' }],
      [{ path: 'a', strategy: 'ours' }],
      [{ path: '/etc/passwd', strategy: 'union' }],
      [{ path: '../a', strategy: 'union' }],
      [{ path: 'a b', strategy: 'union' }],
      [{ glob: 'a/../**', strategy: 'union' }],
      [{ path: 'yarn.lock', strategy: 'lockfile-pnpm' }],
      [{ glob: '**/pnpm-lock.yaml', strategy: 'lockfile-pnpm' }],
      Array.from({ length: 21 }, () => ({ path: 'a', strategy: 'union' })),
    ])
      assert.throws(() => parseConfig({ autoResolve: bad }), /autoResolve/, JSON.stringify(bad));
  });
  it('validates deploy.pipeline and the idle minutes', () => {
    assert.equal(parseConfig({ deploy: { pipeline: true, workflow: 'staging.yml' } }).deploy.pipeline, true);
    assert.throws(() => parseConfig({ deploy: { pipeline: true } }), /pipeline requires deploy.workflow/);
    assert.throws(() => parseConfig({ deploy: { pipeline: 'yes' } }), /pipeline/);
    assert.deepEqual([parseConfig({}).greenIdleMinutes, parseConfig({}).redIdleMinutes], [20, 30]);
    assert.equal(parseConfig({ greenIdleMinutes: 5 }).greenIdleMinutes, 5);
    assert.throws(() => parseConfig({ greenIdleMinutes: 0 }), /greenIdleMinutes/);
    assert.throws(() => parseConfig({ redIdleMinutes: 1.5 }), /redIdleMinutes/);
  });
  it('the default rule list is frozen', () => assert.throws(() => parseConfig({}).autoResolve.push({}), TypeError));
  it('validateAutoResolve returns frozen rules', () => assert.ok(Object.isFrozen(validateAutoResolve([{ path: 'a.md', strategy: 'union' }])[0])));
});

describe('conflict whitelist', () => {
  const rules = [
    { path: 'pnpm-lock.yaml', strategy: 'lockfile-pnpm' },
    { path: 'DISPATCH-ISSUE-LEDGER.md', strategy: 'union' },
    { glob: '.claude/docs/**/*.md', strategy: 'union' },
    { glob: '**/package.json', strategy: 'union' },
  ];
  it('globs: ** crosses directories and may match none, * and ? stay in a segment', () => {
    const re = globToRegExp('.claude/docs/**/*.md');
    assert.deepEqual(['.claude/docs/a.md', '.claude/docs/x/y/z.md'].map(f => re.test(f)), [true, true]);
    assert.deepEqual(['.claude/docsx/a.md', '.claude/docs/a.txt', 'x/.claude/docs/a.md'].map(f => re.test(f)), [false, false, false]);
    assert.equal(globToRegExp('a/*.md').test('a/b/c.md'), false);
    assert.equal(globToRegExp('a?.md').test('ab.md'), true);
    assert.equal(globToRegExp('a.b+c').test('aXb+c'), false);
  });
  it('matches by exact path or glob and never matches package.json', () => {
    assert.equal(matchAutoResolve(rules, 'pnpm-lock.yaml').strategy, 'lockfile-pnpm');
    assert.equal(matchAutoResolve(rules, '.claude/docs/n.md').strategy, 'union');
    assert.equal(matchAutoResolve(rules, 'apps/api/pnpm-lock.yaml'), null);
    assert.equal(matchAutoResolve(rules, 'apps/api/package.json'), null);
    assert.equal(matchAutoResolve(rules, 'package.json'), null);
  });
  it('resolves only when every conflicted file is whitelisted', () => {
    assert.deepEqual(classifyConflictFiles(['pnpm-lock.yaml', 'DISPATCH-ISSUE-LEDGER.md'], rules), {
      ok: true,
      plan: [{ file: 'pnpm-lock.yaml', strategy: 'lockfile-pnpm' }, { file: 'DISPATCH-ISSUE-LEDGER.md', strategy: 'union' }],
      unmatched: [],
    });
    const partial = classifyConflictFiles(['pnpm-lock.yaml', 'src/a.ts'], rules);
    assert.deepEqual([partial.ok, partial.unmatched], [false, ['src/a.ts']]);
    assert.equal(classifyConflictFiles([], rules).ok, false);
    assert.equal(classifyConflictFiles(['pnpm-lock.yaml'], []).ok, false);
  });
  it('landing resolve needs a CONFLICTING verdict (not UNKNOWN) and a non-empty whitelist', () => {
    assert.equal(needsLandingResolve('CONFLICTING', rules), true);
    assert.equal(needsLandingResolve('UNKNOWN', rules), false);
    assert.equal(needsLandingResolve('MERGEABLE', rules), false);
    assert.equal(needsLandingResolve('CONFLICTING', []), false);
    assert.equal(needsLandingResolve(undefined, rules), false);
  });
});

describe('resolveConflictMarkers', () => {
  const block = (ours, theirs, base = []) => ['<<<<<<< HEAD', ...ours, '||||||| base', ...base, '=======', ...theirs, '>>>>>>> sha'];
  const doc = (...parts) => parts.flat().join('\n');
  it('union: ours first, then the new lines of theirs; a shared line appears once; blank lines are kept', () => {
    const text = doc(['head'], block(['- a', '', '- shared'], ['- shared', '- b', '']), ['tail']);
    assert.deepEqual(resolveConflictMarkers(text, 'union'), { ok: true, text: doc(['head', '- a', '', '- shared', '- b', '', 'tail']), blocks: 1 });
  });
  it('union-sorted: sorts inside each block only, the rest of the file is untouched', () => {
    const text = doc(['z first,'], block(['  M9,', '  M3,'], ['  M5,']), ['middle,'], block(['  B,'], ['  A,']), ['end']);
    assert.equal(resolveConflictMarkers(text, 'union-sorted').text, doc(['z first,', '  M3,', '  M5,', '  M9,', 'middle,', '  A,', '  B,', 'end']));
  });
  it('refuses blocks where a side changed existing lines, lacks a base section, or is unterminated', () => {
    assert.match(resolveConflictMarkers(doc(block(['x'], ['y'], ['old'])), 'union').reason, /pure addition/);
    assert.match(resolveConflictMarkers(doc(['<<<<<<< HEAD', 'x', '=======', 'y', '>>>>>>> s']), 'union').reason, /base section/);
    assert.match(resolveConflictMarkers(doc(['<<<<<<< HEAD', 'x']), 'union').reason, /unterminated/);
    assert.match(resolveConflictMarkers('no markers here\n', 'union').reason, /no conflict markers/);
    assert.match(resolveConflictMarkers(doc(['<<<<<<< a', '<<<<<<< b']), 'union').reason, /nested/);
  });
  it('one bad block refuses the whole file', () => {
    assert.equal(resolveConflictMarkers(doc(block(['a'], ['b']), block(['x'], ['y'], ['old'])), 'union').ok, false);
  });
  it('keeps CRLF line endings and a trailing newline', () => {
    const text = '<<<<<<< HEAD\r\n- a\r\n||||||| base\r\n=======\r\n- b\r\n>>>>>>> s\r\n';
    assert.equal(resolveConflictMarkers(text, 'union').text, '- a\r\n- b\r\n');
  });
  it('a marker-looking line inside text is not a marker unless it has seven characters then a space or end', () => {
    const text = doc(block(['======== not a marker'], ['x']));
    assert.equal(resolveConflictMarkers(text, 'union').text, '======== not a marker\nx');
  });
});

describe('auto-resolve messages and head overrides', () => {
  it('commit subject names the files and the base, capped at five files', () => {
    assert.equal(autoResolveSubject(['a.md', 'b.md'], 'main'), 'chore(merge-train): auto-resolve a.md, b.md against main');
    assert.match(autoResolveSubject(['1', '2', '3', '4', '5', '6', '7'], 'main'), /1, 2, 3, 4, 5 \(\+2 more\) against main$/);
  });
  it('the PR comment lists files, the short sha and the pull advice, without raw backticks from file names', () => {
    const text = renderAutoResolveComment({ files: ['a.md', 'we`ird.md'], against: 'main', sha: 'abcdef0123456789' });
    assert.match(text, /abcdef012/);
    assert.match(text, /git pull/);
    assert.match(text, /- `we'ird.md`/);
  });
  it('a replaced head is what changedMembers and memberStillValid compare; the author head no longer matches', () => {
    const members = [{ number: 1, sha: 'a'.repeat(40) }, { number: 2, sha: 'b'.repeat(40) }];
    const pushed = { 1: 'c'.repeat(40) };
    const effective = withHeadOverrides(members, pushed);
    assert.deepEqual(effective.map(m => m.sha), ['c'.repeat(40), 'b'.repeat(40)]);
    assert.equal(members[0].sha, 'a'.repeat(40)); // the input is not mutated
    const current = [{ number: 1, headRefOid: 'c'.repeat(40), baseRefName: 'main' }, { number: 2, headRefOid: 'b'.repeat(40), baseRefName: 'main' }];
    assert.deepEqual(changedMembers(effective, current, new Set(), 'main'), []);
    assert.deepEqual(changedMembers(members, current, new Set(), 'main').map(m => m.number), [1]); // without the override the push would void the train
    assert.equal(memberStillValid({ headRefOid: 'c'.repeat(40), baseRefName: 'main', isCrossRepository: false }, effective[0], 'main'), true);
    assert.equal(memberStillValid({ headRefOid: 'a'.repeat(40), baseRefName: 'main', isCrossRepository: false }, effective[0], 'main'), false);
    const author = [{ number: 1, headRefOid: 'd'.repeat(40), baseRefName: 'main' }, current[1]];
    assert.deepEqual(changedMembers(effective, author, new Set(), 'main').map(m => m.number), [1]); // an author push after ours still voids
  });
});

describe('watchdog', () => {
  const NOW = Date.parse('2026-12-07T12:00:00Z');
  const ago = minutes => new Date(NOW - minutes * 60000).toISOString();
  const verdict = (state, checks, extra = {}) => watchdogVerdict({ state, checks, now: NOW, greenIdleMinutes: 20, redIdleMinutes: 30, ...extra });
  it('green: counts from the last finished check and warns at the limit', () => {
    const checks = [{ bucket: 'pass', completedAt: ago(50) }, { bucket: 'pass', completedAt: ago(19) }];
    assert.deepEqual(verdict('success', checks), { kind: 'ok' });
    assert.deepEqual(verdict('success', [{ bucket: 'pass', completedAt: ago(50) }, { bucket: 'pass', completedAt: ago(21) }]), { kind: 'green-idle', minutes: 21 });
    assert.deepEqual(verdict('success', checks, { greenIdleMinutes: 5 }), { kind: 'green-idle', minutes: 19 });
  });
  it('red: counts from the first failed check, 193 and 46 minute idles from the field data both warn', () => {
    const checks = [{ bucket: 'pass', completedAt: ago(5) }, { bucket: 'fail', completedAt: ago(193) }, { bucket: 'cancel', completedAt: ago(100) }];
    assert.deepEqual(verdict('failure', checks), { kind: 'red-idle', minutes: 193 });
    assert.deepEqual(verdict('failure', [{ bucket: 'fail', completedAt: ago(46) }]), { kind: 'red-idle', minutes: 46 });
    assert.deepEqual(verdict('failure', [{ bucket: 'fail', completedAt: ago(10) }]), { kind: 'ok' });
  });
  it('pending, and missing or zero timestamps, never warn', () => {
    assert.deepEqual(verdict('pending', [{ bucket: 'pending', completedAt: ago(500) }]), { kind: 'ok' });
    assert.deepEqual(verdict('success', [{ bucket: 'pass' }]), { kind: 'ok' });
    assert.deepEqual(verdict('success', [{ bucket: 'pass', completedAt: '0001-01-01T00:00:00Z' }]), { kind: 'ok' });
    assert.deepEqual(verdict('success', []), { kind: 'ok' });
    assert.deepEqual(verdict('failure', [{ bucket: 'pass', completedAt: ago(500) }]), { kind: 'ok' });
  });
  it('warning text names the minutes and the action', () => {
    assert.match(renderWatchdogWarning({ kind: 'green-idle', minutes: 25 }, 20), /green for 25 min.*`run` lands it/);
    assert.match(renderWatchdogWarning({ kind: 'red-idle', minutes: 46 }, 30), /red for 46 min.*drop.*--bisect/);
  });
  it('the comment marker is found only in the integrator\'s own comments, per kind', () => {
    const comments = [{ author: { login: 'bot' }, body: `x\n\n${watchdogMarker('green')}` }, { author: { login: 'other' }, body: watchdogMarker('red') }];
    assert.equal(hasWatchdogComment(comments, 'bot', 'green'), true);
    assert.equal(hasWatchdogComment(comments, 'bot', 'red'), false);
    assert.equal(hasWatchdogComment([], 'bot', 'green'), false);
  });
});

describe('pipelined deploy', () => {
  const SHA = 'a'.repeat(40);
  const NOW = 10_000_000_000;
  const rec = (extra = {}) => ({ branch: 'staging', sha: SHA, pushedAt: NOW - 60_000, status: 'pending', detail: '', train: 7, members: [1, 2], ...extra });
  const decide = (extra = {}, record = rec()) => decideDeploy({ record, run: null, health: null, now: NOW, timeoutMinutes: 45, hasHealthcheck: true, ...extra });
  const done = conclusion => ({ id: '9', status: 'completed', conclusion });

  it('pending until the run is seen, then while it runs', () => {
    assert.equal(decide().status, 'pending');
    assert.deepEqual(decide({ run: { id: '9', status: 'in_progress', conclusion: null } }).patch, { runId: '9' });
    assert.equal(decide({ run: { id: '9', status: 'queued', conclusion: null } }).status, 'pending');
  });
  it('fails when the run is not done in time (never seen, or still running)', () => {
    const old = rec({ pushedAt: NOW - 46 * 60_000 });
    assert.match(decide({}, old).detail, /did not finish within 45 minutes \(run not seen\)/);
    assert.equal(decide({ run: { id: '9', status: 'in_progress', conclusion: null } }, old).status, 'failed');
  });
  it('fails on a failed, cancelled or timed-out run', () => {
    for (const conclusion of ['failure', 'cancelled', 'timed_out']) assert.deepEqual([decide({ run: done(conclusion) }).status, /deploy/.test(decide({ run: done(conclusion) }).detail)], ['failed', true]);
  });
  it('succeeds without a healthcheck, or with OK', () => {
    assert.equal(decide({ run: done('success'), hasHealthcheck: false }).status, 'success');
    assert.match(decide({ run: done('success'), health: 'OK' }).detail, /healthcheck OK/);
  });
  it('a failing healthcheck is pending for three minutes after the run succeeded, then failed', () => {
    const first = decide({ run: done('success'), health: '' });
    assert.deepEqual([first.status, first.patch.successSeenAt], ['pending', NOW]);
    const soon = decide({ run: done('success'), health: 'down' }, rec({ successSeenAt: NOW - 2 * 60_000 }));
    assert.equal(soon.status, 'pending');
    const late = decide({ run: done('success'), health: 'down' }, rec({ successSeenAt: NOW - 3 * 60_000 }));
    assert.equal(late.status, 'failed');
    assert.match(late.detail, /healthcheck did not return OK within 3 minutes \(last: down\)/);
  });
  it('a finished record is not judged again', () => {
    assert.equal(decide({ run: done('failure') }, rec({ status: 'success', detail: 'ok' })).status, 'success');
  });

  it('the landing gate: open without a record or after success, wait while pending, blocked after a failure', () => {
    assert.equal(deployGateVerdict(null), 'open');
    assert.equal(deployGateVerdict(undefined), 'open');
    assert.equal(deployGateVerdict(rec({ status: 'success' })), 'open');
    assert.equal(deployGateVerdict(rec({ status: 'pending' })), 'wait');
    assert.equal(deployGateVerdict(rec({ status: 'failed' })), 'blocked');
  });
  it('parses the persisted record and rejects malformed ones', () => {
    assert.equal(parseDeployRecord(JSON.stringify(rec())).train, 7);
    for (const bad of ['', 'x', '{}', JSON.stringify(rec({ status: 'done' })), JSON.stringify(rec({ sha: 'zz' })), JSON.stringify(rec({ members: ['1'] })), JSON.stringify(rec({ pushedAt: 'x' }))])
      assert.equal(parseDeployRecord(bad), null, bad);
  });
  it('the status line tells a failed deploy blocks landing and how to clear it', () => {
    assert.match(renderDeployState(rec({ status: 'failed', detail: 'staging deploy failure (run 9)' }), NOW), /^⚠️ staging aaaaaaaaa.*blocked.*deploy-ack/);
    assert.match(renderDeployState(rec(), NOW), /pushed 1 min ago by train #7: pending/);
    assert.equal(renderDeployState(null, NOW), 'no background deploy');
  });
});

describe('v0.4 review fixes (lib)', () => {
  it('memberStillValid with labels: member label required, failed label refused', () => {
    const labels = { memberLabel: 'merge-train', failedLabel: 'train-failed' };
    const pr = names => ({ headRefOid: 'a', baseRefName: 'main', isCrossRepository: false, labels: names.map(name => ({ name })) });
    assert.equal(memberStillValid(pr(['merge-train']), { sha: 'a' }, 'main', labels), true);
    assert.equal(memberStillValid(pr([]), { sha: 'a' }, 'main', labels), false);
    assert.equal(memberStillValid(pr(['merge-train', 'train-failed']), { sha: 'a' }, 'main', labels), false);
    assert.equal(memberStillValid(pr([]), { sha: 'a' }, 'main'), true); // old callers unchanged
  });
  it('changedMembers flags a member that carries the failed label', () => {
    const current = [{ number: 1, headRefOid: 'a', baseRefName: 'main', labels: [{ name: 'merge-train' }, { name: 'train-failed' }] }];
    assert.equal(changedMembers([{ number: 1, sha: 'a' }], current, new Set(), 'main').length, 0);
    assert.equal(changedMembers([{ number: 1, sha: 'a' }], current, new Set(), 'main', 'train-failed').length, 1);
  });
  it('reserved head branches: base, deploy branch and train branches never board', () => {
    const config = { base: 'main', trainBranchPrefix: 'train/', deploy: { branch: 'staging' } };
    for (const name of ['main', 'staging', 'train/20261201-1']) assert.equal(isReservedBranch(name, config), true, name);
    assert.equal(isReservedBranch('feat/x', config), false);
    assert.equal(isReservedBranch('staging', { ...config, deploy: null }), false);
  });
  it('watchdog config: boolean, default on', () => {
    assert.equal(parseConfig({}).watchdog, true);
    assert.equal(parseConfig({ watchdog: false }).watchdog, false);
    assert.throws(() => parseConfig({ watchdog: 'no' }), /watchdog/);
  });
  it('the green comment says what actually holds the train', () => {
    assert.match(renderGreenWatchdogComment(30, 'open'), /landing it now/);
    assert.match(renderGreenWatchdogComment(30, 'wait'), /waiting for the previous deploy/);
    assert.match(renderGreenWatchdogComment(30, 'blocked'), /cannot land.*deploy-ack/);
  });
});

describe('union-sorted with sortKey', () => {
  const KEY = '(\\d{13})';
  const block = (ours, theirs) => ['<<<<<<< HEAD', ...ours, '||||||| base', '=======', ...theirs, '>>>>>>> s'].join('\n');
  it('array lines `  Class<13 digits>, // note` sort by timestamp, not by text (class names do not start with Migration)', () => {
    const text = block(
      ['  ZetaChange1794905979358, // z', '  AddressLegacyColumnsDrop1794905979360,'],
      ['  AlphaLate1794905979999, // a', '  MidName1794905979359,'],
    );
    assert.equal(
      resolveConflictMarkers(text, 'union-sorted', KEY).text,
      ['  ZetaChange1794905979358, // z', '  MidName1794905979359,', '  AddressLegacyColumnsDrop1794905979360,', '  AlphaLate1794905979999, // a'].join('\n'),
    );
    // plain text sort would have put Alpha and Address first
    assert.notEqual(resolveConflictMarkers(text, 'union-sorted').text.split('\n')[0], '  ZetaChange1794905979358, // z');
  });
  it('import lines sort by the same key', () => {
    const text = block(
      ["import { B1794905979400 } from './migrations/1794905979400-b';"],
      ["import { Zed1794905979100 } from './migrations/1794905979100-z';", "import { A1794905979500 } from './migrations/1794905979500-a';"],
    );
    assert.deepEqual(resolveConflictMarkers(text, 'union-sorted', KEY).text.split('\n').map(l => /(\d{13})/.exec(l)[1]), ['1794905979100', '1794905979400', '1794905979500']);
  });
  it('a comment or blank line stays attached to the entry above it; equal keys keep their order; a duplicate entry is not repeated', () => {
    const text = block(['  B1794905979400,', '  // note about B', '', '  A1794905979100,'], ['  A1794905979100,', '  C1794905979100,']);
    assert.equal(resolveConflictMarkers(text, 'union-sorted', KEY).text, ['  A1794905979100,', '  C1794905979100,', '  B1794905979400,', '  // note about B', ''].join('\n'));
  });
  it('the key is the last 13-digit run when a class name carries digits before the timestamp', () => {
    const KEY2 = '(\\d{13})(?!\\d)';
    const text = block(['  PermitNoRulesK9721793262739057,', '  Plain1793262739000,'], ['  Other1793262739500,']);
    // 1793262739057 < ...500: the leading 972 is not part of the key
    assert.deepEqual(resolveConflictMarkers(text, 'union-sorted', KEY2).text.split('\n'), ['  Plain1793262739000,', '  PermitNoRulesK9721793262739057,', '  Other1793262739500,']);
    assert.equal(parseConfig({ autoResolve: [{ path: 'a.ts', strategy: 'union-sorted', sortKey: KEY2 }] }).autoResolve[0].sortKey, KEY2);
  });
  it('refuses when our side starts with an unkeyed line too', () => {
    const text = block(['  // header of ours', '  A1794905979100,'], ['  B1794905979200,']);
    assert.match(resolveConflictMarkers(text, 'union-sorted', KEY).reason, /cannot be placed/);
  });
  it('refuses when the other side starts with lines it cannot place', () => {
    const text = block(['  A1794905979100,'], ['  // orphan comment', '  B1794905979200,']);
    assert.match(resolveConflictMarkers(text, 'union-sorted', KEY).reason, /cannot be placed/);
  });
  it('config: sortKey only on union-sorted, short, with a capture group, no quantified groups', () => {
    const ok = { path: 'a.ts', strategy: 'union-sorted', sortKey: KEY };
    assert.equal(parseConfig({ autoResolve: [ok] }).autoResolve[0].sortKey, KEY);
    for (const bad of [{ ...ok, strategy: 'union' }, { ...ok, sortKey: '\\d+' }, { ...ok, sortKey: '(' }, { ...ok, sortKey: '(a+)+' }, { ...ok, sortKey: 'x'.repeat(81) }, { ...ok, sortKey: '' }])
      assert.throws(() => parseConfig({ autoResolve: [bad] }), /sortKey/, JSON.stringify(bad));
  });
  it('classifyConflictFiles carries the sortKey into the plan', () => {
    const rules = [{ path: 'a.ts', strategy: 'union-sorted', sortKey: KEY }];
    assert.deepEqual(classifyConflictFiles(['a.ts'], rules).plan, [{ file: 'a.ts', strategy: 'union-sorted', sortKey: KEY }]);
  });
});

/** Fragments in the layout pnpm 9 writes (scoped keys quoted, peer suffixes in keys, a tarball dependency with integrity). */
const REAL_LOCK = ({ lodash = '4.17.21', react = '18.2.0', extra = '', tarballIntegrity = true } = {}) => `lockfileVersion: '9.0'

settings:
  autoInstallPeers: true
  excludeLinksFromLockfile: false

importers:

  .:
    dependencies:
      '@babel/core':
        specifier: ^7.24.0
        version: 7.24.0
      lodash:
        specifier: ^4.17.0
        version: ${lodash}
      react-dom:
        specifier: ^18.2.0
        version: 18.2.0(react@${react})
      widget-sdk:
        specifier: https://codeload.github.com/o/widget/tar.gz/abc123
        version: https://codeload.github.com/o/widget/tar.gz/abc123
${extra ? `      ${extra}:\n        specifier: ^1.0.0\n        version: 1.0.0\n` : ''}
packages:

  '@babel/core@7.24.0':
    resolution: {integrity: sha512-babel}
    engines: {node: '>=6.9.0'}

  lodash@${lodash}:
    resolution: {integrity: sha512-lodash${lodash.replaceAll('.', '')}}

  react-dom@18.2.0:
    resolution: {integrity: sha512-reactdom}
    peerDependencies:
      react: ^18.2.0

  widget-sdk@https://codeload.github.com/o/widget/tar.gz/abc123:
    resolution: {${tarballIntegrity ? 'integrity: sha512-widget, ' : ''}tarball: https://codeload.github.com/o/widget/tar.gz/abc123}
    version: 1.0.0
${extra ? `\n  ${extra}@1.0.0:\n    resolution: {integrity: sha512-${extra.replaceAll('-', '')}}\n` : ''}
snapshots:

  '@babel/core@7.24.0': {}

  lodash@${lodash}: {}

  react-dom@18.2.0(react@${react}): {}

  widget-sdk@https://codeload.github.com/o/widget/tar.gz/abc123: {}
${extra ? `\n  ${extra}@1.0.0: {}\n` : ''}`;

describe('pnpm lockfile self-check (0.4.1)', () => {
  it('splits a v9 lockfile into importers / packages / snapshots entries and other sections', () => {
    const { entries, resolutions, problems } = parsePnpmLock(REAL_LOCK());
    assert.ok(entries.has('packages/@babel/core@7.24.0'));
    assert.ok(entries.has('packages/widget-sdk@https://codeload.github.com/o/widget/tar.gz/abc123'));
    assert.ok(entries.has('snapshots/react-dom@18.2.0(react@18.2.0)'));
    assert.ok(entries.has('importers/.'));
    assert.match(entries.get('settings'), /autoInstallPeers: true/);
    assert.deepEqual(resolutions.get('packages/lodash@4.17.21'), { integrity: 'sha512-lodash41721' });
    assert.deepEqual(problems, []);
    assert.equal(parsePnpmLock("lockfileVersion: '6.0'\n"), null);
    assert.equal(parsePnpmLock('lock A\n'), null);
  });

  const mergeBase = REAL_LOCK();
  const member = REAL_LOCK({ extra: 'left-pad' });
  const other = REAL_LOCK({ lodash: '4.17.22' });
  const good = REAL_LOCK({ lodash: '4.17.22', extra: 'left-pad' });

  it('accepts a result that differs from the other side only in what the PR itself changed', () => {
    assert.equal(checkRecomputedLock({ other, member, mergeBase, result: good }), null);
  });
  it('(a) refuses a result that also changes something the PR did not touch', () => {
    const bumped = REAL_LOCK({ lodash: '4.17.23', extra: 'left-pad' });
    assert.match(checkRecomputedLock({ other, member, mergeBase, result: bumped }), /changes entries this PR did not change: .*lodash/);
    const reverted = REAL_LOCK({ extra: 'left-pad' }); // the other side's lodash bump silently undone
    assert.match(checkRecomputedLock({ other, member, mergeBase, result: reverted }), /did not change/);
  });
  it('(a) allows the importer entry both sides edited, when the PR edited it too', () => {
    const memberReact = REAL_LOCK({ react: '18.3.0' });
    assert.equal(checkRecomputedLock({ other, member: memberReact, mergeBase, result: REAL_LOCK({ lodash: '4.17.22', react: '18.3.0' }) }), null);
  });
  it('(b) refuses a tarball package whose integrity was stripped, keeps accepting one that retains it', () => {
    const stripped = REAL_LOCK({ lodash: '4.17.22', extra: 'left-pad', tarballIntegrity: false });
    // the PR itself "changed" the tarball entry, so (a) lets it through and only (b) catches it
    const memberWithTarballChange = REAL_LOCK({ extra: 'left-pad', tarballIntegrity: false });
    assert.match(checkRecomputedLock({ other, member: memberWithTarballChange, mergeBase, result: stripped }), /unsafe tarball package.*widget-sdk/);
    assert.equal(checkRecomputedLock({ other, member, mergeBase, result: good }), null);
    assert.ok(checkRecomputedLock({ other, member, mergeBase, result: stripped })); // refused either way
  });
  it('(b) also applies when only the other side had the tarball package', () => {
    const otherWithTarball = REAL_LOCK({ lodash: '4.17.22' });
    const memberWithout = REAL_LOCK({ extra: 'left-pad', tarballIntegrity: false });
    const stripped = REAL_LOCK({ lodash: '4.17.22', extra: 'left-pad', tarballIntegrity: false });
    assert.ok(checkRecomputedLock({ other: otherWithTarball, member: memberWithout, mergeBase: memberWithout, result: stripped }));
  });
  it('refuses when an input is not a v9 lockfile', () => {
    assert.match(checkRecomputedLock({ other: 'lock A\n', member, mergeBase, result: good }), /other lockfile is not a pnpm lockfile v9/);
    assert.match(checkRecomputedLock({ other, member, mergeBase, result: 'recomputed\n' }), /result lockfile is not/);
  });
});

describe('pnpm lockfile self-check: normal form and fail closed (0.4.1)', () => {
  const mergeBase = REAL_LOCK();
  const other = REAL_LOCK({ lodash: '4.17.22' });
  const tarballPkg = '  widget-sdk@https://codeload.github.com/o/widget/tar.gz/abc123:\n    resolution: {integrity: sha512-widget, tarball: https://codeload.github.com/o/widget/tar.gz/abc123}\n';
  const evilTarball = '  widget-sdk@https://codeload.github.com/o/widget/tar.gz/abc123:\n    resolution: {integrity: sha512-widget, tarball: https://evil.example/x.tgz}\n';
  const edit = (text, from, to) => {
    assert.ok(text.includes(from), from);
    return text.replace(from, to);
  };
  const good = REAL_LOCK({ lodash: '4.17.22' });

  it('(b) integrity written somewhere else in the entry does not count', () => {
    const forged = edit(REAL_LOCK({ lodash: '4.17.22' }), 'resolution: {integrity: sha512-widget, tarball:', "deprecated: 'integrity: sha512-fake'\n    resolution: {tarball:");
    const member = edit(mergeBase, 'resolution: {integrity: sha512-widget, tarball:', "deprecated: 'integrity: sha512-fake'\n    resolution: {tarball:");
    assert.match(checkRecomputedLock({ other, member, mergeBase, result: forged }), /unsafe tarball package.*widget-sdk/);
  });
  it('(b) a tarball package that exists only in the result needs an integrity too', () => {
    const add = text => `${text.replace(/\n\nsnapshots:/, '\n  extra@1.0.0:\n    resolution: {tarball: https://example.com/extra.tgz}\n\nsnapshots:')}`;
    const member = add(mergeBase);
    assert.match(checkRecomputedLock({ other, member, mergeBase, result: add(good) }), /extra@1\.0\.0/);
  });
  it('(b) block form resolution is parsed: integrity there counts, a missing one does not', () => {
    const block = text => edit(text, '    resolution: {integrity: sha512-widget, tarball: https://codeload.github.com/o/widget/tar.gz/abc123}', '    resolution:\n      integrity: sha512-widget\n      tarball: https://codeload.github.com/o/widget/tar.gz/abc123');
    assert.equal(checkRecomputedLock({ other, member: mergeBase, mergeBase, result: block(good) }), null);
    const noIntegrity = edit(good, 'resolution: {integrity: sha512-widget, tarball:', 'resolution: {tarball:');
    assert.ok(checkRecomputedLock({ other, member: mergeBase, mergeBase, result: noIntegrity }));
    const blockNo = edit(block(good), '      integrity: sha512-widget\n', '');
    assert.ok(checkRecomputedLock({ other, member: mergeBase, mergeBase, result: blockNo }));
  });
  it('(a) a member that only changes the spelling of an entry does not make it the PR\'s own entry', () => {
    const variants = [
      text => edit(text, tarballPkg, tarballPkg.replace('{integrity: sha512-widget, tarball:', '{tarball:').replace('abc123}', 'abc123, integrity: sha512-widget}')), // key order
      text => edit(text, tarballPkg, tarballPkg.replace(/\n$/, '   \n')), // trailing whitespace
      text => edit(text, tarballPkg, `${tarballPkg}\n`), // blank line
      text => edit(text, '    resolution: {integrity: sha512-widget, tarball: https://codeload.github.com/o/widget/tar.gz/abc123}', '    resolution:\n      integrity: sha512-widget\n      tarball: https://codeload.github.com/o/widget/tar.gz/abc123'), // block form
    ];
    for (const [i, respell] of variants.entries()) {
      const member = respell(mergeBase);
      const result = edit(good, tarballPkg, evilTarball); // the recompute changed the tarball URL: a semantic change nobody asked for
      assert.match(checkRecomputedLock({ other, member, mergeBase, result }), /did not change: .*widget-sdk|pnpm does not write/, `variant ${i}`);
    }
    // the same spelling changes alone are fine when the result keeps the semantics
    for (const respell of variants) assert.equal(checkRecomputedLock({ other, member: respell(mergeBase), mergeBase, result: good }), null);
  });
  it('fails closed on what pnpm does not write in the PR lockfile: comments, odd indentation, unknown flow structures', () => {
    const result = edit(good, tarballPkg, evilTarball);
    const bad = [
      text => edit(text, tarballPkg, `    # reviewed\n${tarballPkg}`.replace('    # reviewed\n  widget', '  widget') + '    # reviewed\n'),
      text => edit(text, '    engines: {node: \'>=6.9.0\'}', "    engines: {node: '>=6.9.0'} # old"),
      text => edit(text, '    resolution: {integrity: sha512-babel}', '     resolution: {integrity: sha512-babel}'),
      text => edit(text, '    resolution: {integrity: sha512-babel}', '    resolution: {integrity: sha512-babel, nested: {a: 1}}'),
      text => edit(text, "    engines: {node: '>=6.9.0'}", "    engines: {node: {a: [1]}}"),
      text => edit(text, '    resolution: {integrity: sha512-babel}', '\tresolution: {integrity: sha512-babel}'),
    ];
    for (const [i, make] of bad.entries()) {
      const member = make(mergeBase);
      const reason = checkRecomputedLock({ other, member, mergeBase, result });
      assert.match(reason ?? '', /pnpm does not write|unrecognised|cannot be compared/, `variant ${i}`);
    }
  });
});

describe('pnpm lockfile self-check: a tarball package without integrity that main already has (an xlsx tarball)', () => {
  const XLSX = 'https://cdn.sheetjs.com/xlsx-0.20.3/xlsx-0.20.3.tgz';
  const withPackage = (text, key, url) => text.replace('\n\nsnapshots:', `\n  ${key}:\n    resolution: {tarball: ${url}}\n    version: 0.20.3\n\nsnapshots:`).replace(/\n*$/, `\n\n  ${key}: {}\n`);
  const baseLock = withPackage(REAL_LOCK(), `xlsx@${XLSX}`, XLSX);
  const check = (member, result, other = baseLock) => checkRecomputedLock({ other, member, mergeBase: baseLock, result });

  it('is accepted when the PR changes some other package', () => {
    const member = withPackage(REAL_LOCK({ extra: 'left-pad' }), `xlsx@${XLSX}`, XLSX);
    assert.equal(check(member, member), null);
  });
  it('refuses a tarball package without integrity that the PR adds', () => {
    const newTar = 'https://example.com/new-1.0.0.tgz';
    const member = withPackage(baseLock, `newtar@${newTar}`, newTar);
    assert.match(check(member, member), /not unchanged from the base.*newtar|newtar.*not unchanged/);
  });
  it('refuses a PR that changes the URL of the existing xlsx tarball', () => {
    const member = baseLock.replaceAll(XLSX, 'https://evil.example/xlsx-0.20.3.tgz');
    assert.match(check(member, member), /unsafe tarball package|did not change|not unchanged/);
  });
  it('still refuses when an integrity that an input had is stripped', () => {
    const withIntegrity = baseLock.replace(`resolution: {tarball: ${XLSX}}`, `resolution: {integrity: sha512-xlsx, tarball: ${XLSX}}`);
    assert.match(check(withIntegrity, baseLock), /integrity removed|rewrote entries/);
  });
});

describe('pnpm lockfile self-check: an empty or odd integrity is no integrity', () => {
  const mergeBase = REAL_LOCK();
  const addTar = (text, integrity) => text.replace('\n\nsnapshots:', `\n  evil@1.0.0:\n    resolution: {${integrity === undefined ? '' : `integrity: ${integrity}, `}tarball: https://evil.example/e.tgz}\n\nsnapshots:`);
  for (const bad of ['""', "''", 'null', '~', '!!str x', '"sha512-abc"', 'sha512', 'md5-abc', 'sha512-a b']) {
    it(`refuses a new tarball package with integrity ${bad}`, () => {
      const member = addTar(mergeBase, bad);
      assert.ok(checkRecomputedLock({ other: mergeBase, member, mergeBase, result: member }), bad);
    });
  }
  it('accepts a well formed one', () => {
    const member = addTar(mergeBase, 'sha512-abcDEF123+/==');
    assert.equal(checkRecomputedLock({ other: mergeBase, member, mergeBase, result: member }), null);
  });
});

describe('pnpm lockfile parser: duplicate and quoted keys', () => {
  const base = REAL_LOCK();
  const dup = base.replace('\n\nsnapshots:', "\n  lodash@4.17.21:\n    resolution: {integrity: sha512-other}\n\nsnapshots:");
  it('a duplicate entry key is a problem', () => assert.match(parsePnpmLock(dup).problems.join(), /duplicate entry key/));
  it('a duplicate section is a problem', () => assert.match(parsePnpmLock(`${base}\npackages:\n`).problems.join(), /duplicate section/));
  it('a quoted top-level key is a problem', () => {
    assert.match(parsePnpmLock(base.replace('\npackages:', '\n"packages":')).problems.join(), /quoted top-level key/);
    assert.match(parsePnpmLock(base.replace('\nsnapshots:', "\n'snapshots':")).problems.join(), /quoted top-level key/);
  });
  it('the check refuses a PR lockfile with one of them', () => {
    assert.match(checkRecomputedLock({ other: base, member: dup, mergeBase: base, result: base }), /does not write/);
  });
  it('an ordinary lockfile has no problems', () => assert.deepEqual(parsePnpmLock(base).problems, []));
});

describe('pnpm lockfile self-check: packages without integrity are compared with the base branch itself', () => {
  const GIT_RES = '{commit: 0123456789abcdef0123456789abcdef01234567, repo: https://github.com/o/r.git, type: git}';
  const add = (text, key, resolution) => text.replace('\n\nsnapshots:', `\n  ${key}:\n    resolution: ${resolution}\n    version: 1.0.0\n\nsnapshots:`);
  const main = add(REAL_LOCK(), 'gitdep@1.0.0', GIT_RES);
  it('a git or directory resolution carried over from the base is fine', () => {
    const member = add(REAL_LOCK({ extra: 'left-pad' }), 'gitdep@1.0.0', GIT_RES);
    assert.equal(checkRecomputedLock({ other: main, member, mergeBase: main, result: member, base: main }), null);
  });
  it('one the PR adds is refused', () => {
    const member = add(main, 'dirdep@1.0.0', '{directory: ../x, type: directory}');
    assert.match(checkRecomputedLock({ other: main, member, mergeBase: main, result: member, base: main }), /dirdep@1.0.0: package without integrity that is not unchanged from the base/);
  });
  it('one an earlier member of the same train added is not "already in the base"', () => {
    const train = add(main, 'trainnew@1.0.0', '{tarball: https://example.com/t.tgz}'); // other = base + earlier members
    const member = add(REAL_LOCK({ extra: 'left-pad' }), 'gitdep@1.0.0', GIT_RES);
    const result = add(add(REAL_LOCK({ extra: 'left-pad' }), 'gitdep@1.0.0', GIT_RES), 'trainnew@1.0.0', '{tarball: https://example.com/t.tgz}');
    assert.match(checkRecomputedLock({ other: train, member, mergeBase: main, result, base: main }), /trainnew/);
  });
});

describe('pnpm lockfile self-check: the PR\'s own entries are not rewritten', () => {
  const mergeBase = REAL_LOCK();
  const other = REAL_LOCK({ lodash: '4.17.22' });
  const member = REAL_LOCK({ extra: 'left-pad' });
  it('refuses a result that changes an entry only the PR touched', () => {
    const tampered = REAL_LOCK({ lodash: '4.17.22', extra: 'left-pad' }).replace('sha512-leftpad', 'sha512-other');
    assert.match(checkRecomputedLock({ other, member, mergeBase, result: tampered }), /rewrote entries only this PR changed: .*left-pad/);
  });
  it('allows the importer that both sides changed to be merged', () => {
    const result = REAL_LOCK({ lodash: '4.17.22', extra: 'left-pad' });
    assert.equal(checkRecomputedLock({ other, member, mergeBase, result }), null);
    assert.ok(result !== member && result !== other);
  });
});

describe('union dedupe (0.4.1)', () => {
  const block = (ours, theirs) => `<<<<<<< HEAD\n${ours}||||||| base\n=======\n${theirs}>>>>>>> m\n`;
  const text = block('| one |\n\n| --- |\n', '| two |\n\n| --- |\n');
  it('default keeps the de-duplication of repeated non-blank lines', () => {
    assert.equal(resolveConflictMarkers(text, 'union').text, '| one |\n\n| --- |\n| two |\n\n');
  });
  it('dedupe false concatenates both sides unchanged, like git\'s union driver', () => {
    assert.equal(resolveConflictMarkers(text, 'union', undefined, false).text, '| one |\n\n| --- |\n| two |\n\n| --- |\n');
  });
  it('the config accepts dedupe only as a boolean on union and passes false through the plan', () => {
    const rules = parseConfig({ autoResolve: [{ path: 'a.md', strategy: 'union', dedupe: false }, { path: 'b.md', strategy: 'union', dedupe: true }, { path: 'c.md', strategy: 'union' }] }).autoResolve;
    assert.equal(rules[0].dedupe, false);
    assert.equal('dedupe' in rules[1], false);
    assert.deepEqual(classifyConflictFiles(['a.md', 'b.md'], rules).plan.map(p => p.dedupe), [false, undefined]);
    assert.throws(() => parseConfig({ autoResolve: [{ path: 'a.md', strategy: 'union-sorted', dedupe: false }] }), /dedupe applies to union only/);
    assert.throws(() => parseConfig({ autoResolve: [{ path: 'a.md', strategy: 'union', dedupe: 'no' }] }), /dedupe must be true or false/);
  });
});

describe('auto-resolve comment (0.4.1)', () => {
  it('names the resolved files and the merged base sha', () => {
    const text = renderAutoResolveComment({ files: ['a.md', 'b.ts'], against: 'main', sha: 'abcdef0123456789', baseSha: '0123456789abcdef0123456789abcdef01234567' });
    assert.match(text, /`a\.md`/);
    assert.match(text, /`b\.ts`/);
    assert.match(text, /merged main at `0123456789ab`/);
    assert.match(text, /merge commit `abcdef012`/);
  });
});
