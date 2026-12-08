// End-to-end test of train.mjs against a fake GitHub: a local bare "origin", a scratch integrator clone and a fake `gh` on PATH that keeps its state in a JSON file.
// Nothing here talks to a real GitHub or touches a real repo; everything lives under the OS temp directory.
import assert from 'node:assert/strict';
import { execFileSync, spawnSync } from 'node:child_process';
import { chmodSync, existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { after, before, describe, it } from 'node:test';

const TRAIN = fileURLToPath(new URL('./train.mjs', import.meta.url));

// The fake gh. It implements only what train.mjs calls. Squash merges run against the bare origin through a temporary clone; mergeability comes from `git merge-tree`.
const FAKE_GH = String.raw`#!/usr/bin/env node
import { execFileSync, spawnSync } from 'node:child_process';
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import path from 'node:path';
const stateFile = process.env.FAKE_GH_STATE;
const origin = process.env.FAKE_GH_ORIGIN;
const state = JSON.parse(readFileSync(stateFile, 'utf8'));
const save = () => writeFileSync(stateFile, JSON.stringify(state, null, 1));
const git = (args, cwd = origin) => execFileSync('git', ['-c', 'user.name=gh', '-c', 'user.email=gh@example.com', '-c', 'commit.gpgsign=false', ...args], { cwd, encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'] }).trim();
const args = process.argv.slice(2);
const opt = name => { const i = args.indexOf(name); return i >= 0 ? args[i + 1] : undefined; };
const out = value => process.stdout.write(typeof value === 'string' ? value + '\n' : JSON.stringify(value) + '\n');
const head = pr => { try { return git(['rev-parse', 'refs/heads/' + pr.headRefName]); } catch { return ''; } };
const mergeable = pr => { if ((state.forceConflicting ?? []).includes(pr.number)) return 'CONFLICTING'; const r = spawnSync('git', ['merge-tree', '--write-tree', 'refs/heads/main', head(pr)], { cwd: origin }); return r.status === 0 ? 'MERGEABLE' : 'CONFLICTING'; };
const view = (pr, fields) => {
  const all = {
    number: pr.number, title: pr.title, headRefOid: pr.fakeOid ?? head(pr), headRefName: pr.headRefName, baseRefName: pr.baseRefName, isDraft: pr.isDraft, isCrossRepository: pr.isCrossRepository ?? false,
    labels: pr.labels.map(name => ({ name })), author: { login: pr.author }, body: pr.body, state: pr.state, mergeCommit: pr.mergeCommit ? { oid: pr.mergeCommit } : null,
    comments: pr.comments, mergeable: pr.state === 'OPEN' ? mergeable(pr) : 'UNKNOWN',
  };
  return Object.fromEntries(fields.split(',').map(f => [f, all[f]]));
};
const jq = (value, q) => (q ? q.slice(1).split('.').filter(Boolean).reduce((v, k) => v?.[k], value) : value);
const [cmd, sub] = args;
const log = (...parts) => state.calls.push(parts.join(' '));
if (cmd === 'repo') out('o/r');
else if (cmd === 'api') out(state.apiLogin === '' ? '' : (opt('--jq') ?? '').includes('join') ? 'bot\t42' : 'bot');
else if (cmd === 'pr' && sub === 'list') {
  const label = opt('--label');
  const onBase = opt('--base');
  const prs = Object.values(state.prs).filter(p => p.state === 'OPEN' && (!label || p.labels.includes(label)) && (!onBase || p.baseRefName === onBase));
  out(prs.map(p => view(p, opt('--json'))));
} else if (cmd === 'pr' && sub === 'view') {
  const pr = state.prs[args[2]];
  if (opt('--json') === 'headRefOid,mergeable' && state.advanceOnView && !state.advanced) {
    // Someone pushes to main directly while the integrator waits for GitHub after its resolve push.
    const tmp = mkdtempSync(path.join(tmpdir(), 'fake-gh-adv-'));
    try {
      git(['clone', '-q', origin, tmp], tmpdir());
      writeFileSync(path.join(tmp, 'direct.txt'), 'x\n');
      git(['add', '-A'], tmp);
      git(['commit', '-q', '-m', 'direct push'], tmp);
      git(['push', '-q', 'origin', 'HEAD:refs/heads/main'], tmp);
    } finally { rmSync(tmp, { recursive: true, force: true }); }
    state.advanced = true;
    save();
  }
  const v = view(pr, opt('--json'));
  const q = opt('-q') ?? opt('--jq');
  const r = jq(v, q);
  out(typeof r === 'string' ? r : r);
} else if (cmd === 'pr' && sub === 'comment') {
  state.prs[args[2]].comments.push({ author: { login: 'bot' }, body: opt('--body') });
  log('comment', args[2]);
  save();
} else if (cmd === 'pr' && sub === 'edit') {
  const pr = state.prs[args[2]];
  if (opt('--remove-label')) pr.labels = pr.labels.filter(l => l !== opt('--remove-label'));
  if (opt('--add-label')) pr.labels.push(opt('--add-label'));
  log('edit', args[2]);
  save();
} else if (cmd === 'pr' && sub === 'ready') {
  state.prs[args[2]].isDraft = false;
  save();
} else if (cmd === 'pr' && sub === 'create') {
  const number = state.next++;
  const branch = opt('--head');
  state.prs[number] = { number, title: opt('--title'), headRefName: branch, baseRefName: opt('--base'), isDraft: false, labels: [], author: 'bot', body: readFileSync(opt('--body-file'), 'utf8'), state: 'OPEN', comments: [] };
  state.checks[number] = [];
  log('create', number);
  save();
  out('https://github.com/o/r/pull/' + number);
} else if (cmd === 'pr' && sub === 'close') {
  const pr = state.prs[args[2]];
  pr.state = 'CLOSED';
  if (args.includes('--delete-branch')) spawnSync('git', ['update-ref', '-d', 'refs/heads/' + pr.headRefName], { cwd: origin });
  log('close', args[2]);
  save();
} else if (cmd === 'pr' && sub === 'checks') out(state.checks[args[2]] ?? []);
else if (cmd === 'pr' && sub === 'merge') {
  const pr = state.prs[args[2]];
  const match = opt('--match-head-commit');
  if (match && match !== head(pr)) { process.stderr.write('head commit does not match\n'); process.exit(1); }
  const tmp = mkdtempSync(path.join(tmpdir(), 'fake-gh-merge-'));
  try {
    git(['clone', '-q', origin, tmp], tmpdir());
    git(['checkout', '-q', 'main'], tmp);
    const r = spawnSync('git', ['-c', 'user.name=gh', '-c', 'user.email=gh@example.com', 'merge', '--squash', head(pr)], { cwd: tmp, encoding: 'utf8' });
    if (r.status !== 0) { process.stderr.write('Pull request is not mergeable\n'); process.exit(1); }
    git(['commit', '-q', '--allow-empty', '-m', pr.title + ' (#' + pr.number + ')'], tmp);
    pr.mergeCommit = git(['rev-parse', 'HEAD'], tmp);
    git(['push', '-q', 'origin', 'HEAD:refs/heads/main'], tmp);
  } finally { rmSync(tmp, { recursive: true, force: true }); }
  pr.state = 'MERGED';
  state.merges.push({ number: pr.number, head: match });
  for (const hook of state.afterMerge ?? []) {
    if (hook.number !== pr.number) continue;
    const target = state.prs[hook.pr];
    if (hook.removeLabel) target.labels = target.labels.filter(l => l !== hook.removeLabel);
    if (hook.addLabel) target.labels.push(hook.addLabel);
  }
  log('merge', args[2]);
  save();
} else if (cmd === 'run' && sub === 'list') {
  const branch = opt('--branch');
  out(state.runs.filter(r => !branch || r.branch === branch).map(r => Object.fromEntries(opt('--json').split(',').map(f => [f, f === 'headSha' && r[f] === 'MAIN' ? git(['rev-parse', 'refs/heads/main']) : r[f]]))));
} else if (cmd === 'run' && sub === 'view') {
  const r = state.runs.find(x => String(x.databaseId) === args[2]);
  out({ status: r.status, conclusion: r.conclusion });
} else if (cmd === 'run' && sub === 'cancel') log('run-cancel');
else { process.stderr.write('fake gh: unsupported ' + args.join(' ') + '\n'); process.exit(2); }
`;

const root = mkdtempSync(path.join(tmpdir(), 'merge-train-e2e-'));
after(() => rmSync(root, { recursive: true, force: true }));

const base = { name: 't', mail: 't@example.com' };
const git = (cwd, args) =>
  execFileSync('git', ['-c', `user.name=${base.name}`, '-c', `user.email=${base.mail}`, '-c', 'commit.gpgsign=false', ...args], { cwd, encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'] }).trim();

const REGISTERED = (...extra) => ['export const all = [', '  M1,', ...extra, '];', ''].join('\n');
const old = minutes => new Date(Date.now() - minutes * 60000).toISOString();

/** One scenario: bare origin, integrator clone, fake gh. */
function scenario(name, config) {
  const dir = path.join(root, name);
  const origin = path.join(dir, 'origin.git');
  const clone = path.join(dir, 'clone');
  const bin = path.join(dir, 'bin');
  const stateFile = path.join(dir, 'gh-state.json');
  mkdirSync(bin, { recursive: true });
  writeFileSync(path.join(bin, 'gh'), FAKE_GH);
  chmodSync(path.join(bin, 'gh'), 0o755);
  git(dir, ['init', '-q', '--bare', '-b', 'main', origin]);
  git(dir, ['clone', '-q', origin, clone]);
  mkdirSync(path.join(clone, '.github'), { recursive: true });
  writeFileSync(path.join(clone, '.github/merge-train.json'), JSON.stringify(config));
  writeFileSync(path.join(clone, 'LEDGER.md'), '# ledger\n\n- 001\n');
  writeFileSync(path.join(clone, 'registered.ts'), REGISTERED());
  writeFileSync(path.join(clone, 'src.txt'), 'one\ntwo\n');
  git(clone, ['add', '-A']);
  git(clone, ['commit', '-q', '-m', 'init']);
  git(clone, ['push', '-q', 'origin', 'HEAD:refs/heads/main']);
  git(clone, ['branch', '-q', '--set-upstream-to=origin/main']);
  writeFileSync(stateFile, JSON.stringify({ next: 100, prs: {}, checks: {}, runs: [], calls: [], merges: [] }));
  const readState = () => JSON.parse(readFileSync(stateFile, 'utf8'));
  const writeState = fn => {
    const s = readState();
    fn(s);
    writeFileSync(stateFile, JSON.stringify(s));
  };
  const env = { ...process.env, PATH: `${bin}:${process.env.PATH}`, FAKE_GH_STATE: stateFile, FAKE_GH_ORIGIN: origin, GIT_AUTHOR_NAME: 't', GIT_AUTHOR_EMAIL: 't@e.com', GIT_COMMITTER_NAME: 't', GIT_COMMITTER_EMAIL: 't@e.com' };
  const s = {
    dir, origin, clone, readState, writeState,
    /** Create a member PR whose branch is off `from` (default: the current origin main) with the given files. */
    member(number, files, { from = 'main', labels = ['merge-train'], fork = false, second = null } = {}) {
      const w = path.join(dir, `w-${number}`);
      git(dir, ['clone', '-q', origin, w]);
      git(w, ['checkout', '-q', '-b', `feat-${number}`, `origin/${from}`]);
      for (const [rel, text] of Object.entries(files)) {
        mkdirSync(path.dirname(path.join(w, rel)), { recursive: true });
        writeFileSync(path.join(w, rel), text);
      }
      git(w, ['add', '-A']);
      git(w, ['commit', '-q', '-m', `feat ${number}`]);
      if (second) {
        for (const [rel, text] of Object.entries(second)) writeFileSync(path.join(w, rel), text);
        git(w, ['add', '-A']);
        git(w, ['commit', '-q', '-m', `feat ${number} again`]);
      }
      git(w, ['push', '-q', 'origin', `HEAD:refs/heads/feat-${number}`, `HEAD:refs/pull/${number}/head`]);
      s.writeState(st => {
        st.prs[number] = { number, title: `feat ${number}`, headRefName: `feat-${number}`, baseRefName: 'main', isDraft: false, labels, author: 'dev', body: '', state: 'OPEN', comments: [], isCrossRepository: fork };
      });
      rmSync(w, { recursive: true, force: true });
    },
    /** Add a commit to an existing PR branch (the head moves, like an author push). */
    pushCommit(number, files) {
      const w = path.join(dir, `w-push-${number}`);
      git(dir, ['clone', '-q', origin, w]);
      git(w, ['checkout', '-q', '-B', `feat-${number}`, `origin/feat-${number}`]);
      for (const [rel, text] of Object.entries(files)) writeFileSync(path.join(w, rel), text);
      git(w, ['add', '-A']);
      git(w, ['commit', '-q', '-m', `feat ${number} more`]);
      git(w, ['push', '-q', 'origin', `HEAD:refs/heads/feat-${number}`, `HEAD:refs/pull/${number}/head`]);
      rmSync(w, { recursive: true, force: true });
    },
    /** Move origin main forward with the given files. */
    advanceMain(files) {
      const w = path.join(dir, 'w-main');
      git(dir, ['clone', '-q', origin, w]);
      for (const [rel, text] of Object.entries(files)) writeFileSync(path.join(w, rel), text);
      git(w, ['commit', '-q', '-am', 'advance main']);
      git(w, ['push', '-q', 'origin', 'HEAD:refs/heads/main']);
      rmSync(w, { recursive: true, force: true });
    },
    train: (...args) => {
      git(clone, ['fetch', '-q', 'origin']);
      const r = spawnSync(process.execPath, [TRAIN, ...args], { cwd: clone, env, encoding: 'utf8', timeout: 120000 });
      return { code: r.status, out: `${r.stdout}${r.stderr}` };
    },
    openTrains: () => Object.values(readState().prs).filter(p => p.author === 'bot' && p.state === 'OPEN'),
    originFile: (ref, file) => git(origin, ['show', `${ref}:${file}`]),
    originRev: ref => git(origin, ['rev-parse', ref]),
    setChecks(number, bucket, completedAt = old(1)) {
      s.writeState(st => {
        st.checks[number] = [{ name: 'ci', bucket, link: 'https://example.invalid/run', completedAt }];
      });
    },
  };
  return s;
}

const rulesConfig = {
  deploy: null,
  maxMembers: 3,
  autoResolve: [
    { path: 'registered.ts', strategy: 'union-sorted' },
    { path: 'LEDGER.md', strategy: 'union' },
  ],
};

describe('train.mjs against a fake GitHub: auto-resolve (B)', () => {
  let s;
  let assembledHeads;
  before(() => {
    s = scenario('b', rulesConfig);
    // main moves on after both branches were cut: both clash with main in the ledger, and with each other in both files.
    s.member(1, { 'LEDGER.md': '# ledger\n\n- 001\n- one\n', 'registered.ts': REGISTERED('  Z9,') });
    s.member(2, { 'LEDGER.md': '# ledger\n\n- 001\n- two\n', 'registered.ts': REGISTERED('  A1,') });
    s.member(3, { 'src.txt': 'one\nTWO\n' });
    s.advanceMain({ 'LEDGER.md': '# ledger\n\n- 001\n- main-moved\n' });
  });

  it('assembles: pushes a merge commit to the member branch that clashes with main, and records that head in the train', () => {
    const memberBefore = s.originRev('refs/heads/feat-1');
    const r = s.train('run');
    assert.equal(r.code, 0, r.out);
    const [train] = s.openTrains();
    assert.ok(train, r.out);
    const meta = JSON.parse(/merge-train-meta\n(.*)\n-->/s.exec(train.body)[1]);
    assert.deepEqual(meta.members.map(m => m.number), [1, 2, 3]);
    assembledHeads = Object.fromEntries(meta.members.map(m => [m.number, m.sha]));
    const head1 = s.originRev('refs/heads/feat-1');
    assert.notEqual(head1, memberBefore);
    assert.equal(meta.members[0].sha, head1);
    assert.equal(git(s.origin, ['rev-list', '--parents', '-n', '1', head1]).split(' ').length, 3); // a merge commit
    assert.match(git(s.origin, ['log', '-1', '--format=%s', head1]), /^chore\(merge-train\): auto-resolve LEDGER\.md against main$/);
    const comments = s.readState().prs[1].comments.map(c => c.body).join('\n');
    assert.match(comments, /auto-resolved conflicts.*git pull/s);
    assert.equal(s.originRev('refs/heads/feat-3'), meta.members[2].sha); // an untouched member keeps its head
  });

  it('lands: members that clash after the earlier ones merged are resolved against the new main, pushed, and merged with the new head', () => {
    const [train] = s.openTrains();
    const trainTip = s.originRev(`refs/heads/${train.headRefName}`);
    s.setChecks(train.number, 'pass');
    const r = s.train('run');
    assert.equal(r.code, 0, r.out);
    const st = s.readState();
    assert.deepEqual(st.merges.map(m => m.number), [1, 2, 3], r.out);
    // #2 was merged with --match-head-commit set to the head pushed at landing, not the one the train was assembled with (GitHub would have refused the old one)
    assert.equal(st.merges[1].head, s.originRev('refs/heads/feat-2') === st.merges[1].head ? st.merges[1].head : null);
    assert.notEqual(st.merges[1].head, assembledHeads[2]);
    assert.equal(st.merges[0].head, assembledHeads[1]); // #1 landed with its assembly-time head (the merge commit pushed then)
    assert.equal(st.prs[2].comments.filter(c => /auto-resolved conflicts/.test(c.body)).length >= 1, true);
    assert.equal(st.prs[train.number].state, 'CLOSED');
    assert.deepEqual(s.originFile('main', 'LEDGER.md').split('\n').slice(2).sort(), ['- 001', '- main-moved', '- one', '- two']);
    // Whitelisted files land exactly as the train CI verified them (the train tip's content), line order included.
    assert.equal(s.originFile('main', 'LEDGER.md'), s.originFile(trainTip, 'LEDGER.md'));
    assert.equal(s.originFile('main', 'registered.ts'), s.originFile(trainTip, 'registered.ts'));
    assert.equal(s.originFile('main', 'registered.ts'), REGISTERED('  A1,', '  Z9,').trim());
    assert.match(r.out, /main matches the train tip/);
  });
});

describe('train.mjs against a fake GitHub: re-validation while landing', () => {
  const landable = name => {
    const s = scenario(name, { deploy: null });
    s.member(1, { 'docs1.md': 'one\n' });
    s.member(2, { 'docs2.md': 'two\n' });
    s.train('run');
    s.setChecks(s.openTrains()[0].number, 'pass');
    return s;
  };
  it('a member whose label is removed after an earlier member merged is not merged', () => {
    const s = landable('reval-label');
    s.writeState(x => (x.afterMerge = [{ number: 1, pr: 2, removeLabel: 'merge-train' }]));
    const r = s.train('run');
    assert.equal(r.code, 0, r.out);
    assert.deepEqual(s.readState().merges.map(m => m.number), [1], r.out);
    assert.match(r.out, /voiding this train/);
  });
  it('a member that gets the failed label (label still on) is not merged either', () => {
    const s = landable('reval-failed');
    s.writeState(x => (x.afterMerge = [{ number: 1, pr: 2, addLabel: 'train-failed' }]));
    const r = s.train('run');
    assert.deepEqual(s.readState().merges.map(m => m.number), [1], r.out);
  });
  it('drop and run honour the lock: run exits 0 with a note, drop and deploy-ack fail', () => {
    const s = scenario('lock', { deploy: { branch: 'staging', pipeline: true, workflow: 'staging.yml' } });
    git(s.origin, ['branch', 'staging', 'main']);
    writeFileSync(path.join(s.clone, '.git/merge-train.lock'), String(process.pid));
    const run = s.train('run');
    assert.equal(run.code, 0, run.out);
    assert.match(run.out, /holds the lock/);
    assert.equal(s.train('drop', '1', '--reason', 'x').code, 1);
    assert.equal(s.train('deploy-ack').code, 1);
    rmSync(path.join(s.clone, '.git/merge-train.lock'));
  });
  it('the deploy gate also applies with --no-deploy', () => {
    const s = scenario('nodeploy-gate', { deploy: { branch: 'staging', pipeline: true, workflow: 'staging.yml' } });
    git(s.origin, ['branch', 'staging', 'main']);
    s.member(1, { 'docs1.md': 'one\n' });
    s.train('run');
    s.setChecks(s.openTrains()[0].number, 'pass');
    writeFileSync(path.join(s.clone, '.git/merge-train-deploy.json'), JSON.stringify({ branch: 'staging', sha: 'a'.repeat(40), pushedAt: Date.now(), status: 'failed', detail: 'x', train: 1, members: [9] }));
    const r = s.train('run', '--no-deploy');
    assert.deepEqual(s.readState().merges, [], r.out);
    assert.match(r.out, /Landing is blocked/);
  });
  it('deploy-ack refuses a pending deploy and clears a failed one', () => {
    const s = scenario('ack2', { deploy: { branch: 'staging', pipeline: true, workflow: 'staging.yml' } });
    const file = path.join(s.clone, '.git/merge-train-deploy.json');
    const rec = status => JSON.stringify({ branch: 'staging', sha: 'a'.repeat(40), pushedAt: Date.now(), status, detail: 'x', train: 1, members: [1] });
    writeFileSync(file, rec('pending'));
    assert.equal(s.train('deploy-ack').code, 1);
    assert.equal(existsSync(file), true);
    assert.match(readFileSync(path.join(s.clone, '.git/merge-train-checks.log'), 'utf8'), /deploy-ack refused/);
    writeFileSync(file, rec('failed'));
    assert.equal(s.train('deploy-ack').code, 0);
    assert.equal(existsSync(file), false);
  });
  it('GitHub says conflicting but the local merge is clean: the third time in a row the PR is removed', () => {
    const s = scenario('mismatch', rulesConfig);
    s.member(1, { 'docs1.md': 'one\n' });
    s.writeState(x => (x.forceConflicting = [1]));
    for (let attempt = 1; attempt <= 3; attempt++) {
      s.train('run');
      const train = s.openTrains()[0];
      if (!train) break;
      s.setChecks(train.number, 'pass');
      s.train('run');
    }
    const st = s.readState();
    assert.deepEqual(st.merges, []);
    assert.deepEqual(st.prs[1].labels, ['train-failed']);
    assert.match(st.prs[1].comments.at(-1).body, /3 times in a row/);
  });
  it('watchdog: false silences the idle warnings', () => {
    const s = scenario('nowatch', { deploy: null, watchdog: false });
    s.member(1, { 'docs1.md': 'one\n' });
    s.train('run');
    s.setChecks(s.openTrains()[0].number, 'pass', old(300));
    assert.ok(!/green for/.test(s.train('status').out));
  });
});

describe('train.mjs against a fake GitHub: landing takes the member commit, not the train tip', () => {
  it('a later member blocked before landing leaves none of its lines in main', () => {
    const s = scenario('member-commit', rulesConfig);
    s.member(1, { 'LEDGER.md': '# ledger\n\n- 001\n- A\n', 'registered.ts': REGISTERED('  A1,') });
    s.member(2, { 'LEDGER.md': '# ledger\n\n- 001\n- B\n', 'registered.ts': REGISTERED('  B1,') });
    s.member(3, { 'LEDGER.md': '# ledger\n\n- 001\n- C\n', 'registered.ts': REGISTERED('  C1,') });
    s.train('run');
    const [train] = s.openTrains();
    const tipLedger = s.originFile(`refs/heads/${train.headRefName}`, 'LEDGER.md');
    assert.match(tipLedger, /- A\n- B\n- C/); // the train tip holds all three
    s.setChecks(train.number, 'pass');
    s.writeState(x => (x.afterMerge = [{ number: 2, pr: 3, removeLabel: 'merge-train' }]));
    const r = s.train('run');
    assert.equal(r.code, 0, r.out);
    assert.deepEqual(s.readState().merges.map(m => m.number), [1, 2], r.out);
    const ledger = s.originFile('main', 'LEDGER.md');
    assert.match(ledger, /- A/);
    assert.match(ledger, /- B/);
    assert.ok(!/- C/.test(ledger), ledger);
    assert.ok(!/C1/.test(s.originFile('main', 'registered.ts')));
  });
});

describe('train.mjs against a fake GitHub: base and train branch checks at landing', () => {
  const threeOnLedger = name => {
    const s = scenario(name, rulesConfig);
    s.member(1, { 'LEDGER.md': '# ledger\n\n- 001\n- A\n' });
    s.member(2, { 'LEDGER.md': '# ledger\n\n- 001\n- B\n' });
    s.train('run');
    s.setChecks(s.openTrains()[0].number, 'pass');
    return s;
  };
  it('main pushed directly while the resolve waited: the member is not merged and the train is voided', () => {
    const s = threeOnLedger('main-moves-in-resolve');
    s.writeState(x => (x.advanceOnView = true));
    const r = s.train('run');
    assert.equal(r.code, 0, r.out);
    assert.deepEqual(s.readState().merges.map(m => m.number), [1], r.out);
    assert.match(r.out, /moved|voiding/);
  });
  it('someone pushed to the train branch: the train is voided and nothing lands', () => {
    const s = threeOnLedger('train-branch-pushed');
    const train = s.openTrains()[0];
    const w = path.join(s.dir, 'w-train');
    git(s.dir, ['clone', '-q', s.origin, w]);
    git(w, ['checkout', '-q', train.headRefName]);
    writeFileSync(path.join(w, 'sneaky.txt'), 'x\n');
    git(w, ['add', '-A']);
    git(w, ['commit', '-q', '-m', 'extra']);
    git(w, ['push', '-q', 'origin', `HEAD:refs/heads/${train.headRefName}`]);
    const r = s.train('run');
    assert.deepEqual(s.readState().merges, [], r.out);
    assert.match(r.out, /someone changed it/);
  });
});

describe('train.mjs against a fake GitHub: dry run', () => {
  it('--dry-run reports the merge commit it would push and writes nothing', () => {
    const s = scenario('dry', rulesConfig);
    s.member(1, { 'LEDGER.md': '# ledger\n\n- 001\n- one\n' });
    s.advanceMain({ 'LEDGER.md': '# ledger\n\n- 001\n- main-moved\n' });
    const head = s.originRev('refs/heads/feat-1');
    const r = s.train('run', '--dry-run');
    assert.equal(r.code, 0, r.out);
    assert.match(r.out, /\[dry-run\] would push merge commit .* \(auto-resolve LEDGER\.md against main\) to #1/);
    assert.equal(s.originRev('refs/heads/feat-1'), head);
    assert.deepEqual([s.openTrains().length, s.readState().calls.filter(c => /^(comment|edit|create|merge)/.test(c)).length], [0, 0]);
  });
});

describe('train.mjs against a fake GitHub: partial whitelist and the old path', () => {
  it('a conflict that includes a non-whitelisted file still drops the member, with the files', () => {
    const s = scenario('partial', rulesConfig);
    s.member(1, { 'LEDGER.md': '# ledger\n\n- 001\n- one\n', 'src.txt': 'one\nONE\n' });
    s.member(2, { 'LEDGER.md': '# ledger\n\n- 001\n- two\n', 'src.txt': 'one\nTWO\n' });
    const r = s.train('run');
    assert.equal(r.code, 0, r.out);
    const st = s.readState();
    assert.deepEqual(st.prs[2].labels, ['train-failed']);
    assert.match(st.prs[2].comments.at(-1).body, /src\.txt/);
    assert.deepEqual(JSON.parse(/merge-train-meta\n(.*)\n-->/s.exec(s.openTrains()[0].body)[1]).members.map(m => m.number), [1]);
  });

  it('without autoResolve the same clash is dropped as before (v0.3 behaviour)', () => {
    const s = scenario('legacy', { deploy: null });
    s.member(1, { 'LEDGER.md': '# ledger\n\n- 001\n- one\n' });
    s.member(2, { 'LEDGER.md': '# ledger\n\n- 001\n- two\n' });
    const r = s.train('run');
    assert.equal(r.code, 0, r.out);
    assert.deepEqual(s.readState().prs[2].labels, ['train-failed']);
  });
});

describe('train.mjs against a fake GitHub: seats are filled after assembly (A)', () => {
  it('a conflicting member does not leave its seat empty', () => {
    const s = scenario('seats', { deploy: null, maxMembers: 2 });
    s.member(1, { 'LEDGER.md': '# ledger\n\n- 001\n- one\n' });
    s.member(2, { 'LEDGER.md': '# ledger\n\n- 001\n- two\n' });
    s.member(3, { 'src.txt': 'one\nthree\n' });
    s.member(4, { 'docs.md': 'four\n' });
    const r = s.train('run');
    assert.equal(r.code, 0, r.out);
    const meta = JSON.parse(/merge-train-meta\n(.*)\n-->/s.exec(s.openTrains()[0].body)[1]);
    assert.deepEqual(meta.members.map(m => m.number), [1, 3]);
    assert.match(r.out, /All 2 seats are taken; the rest ride the next train: #4/);
    assert.deepEqual(s.readState().prs[4].labels, ['merge-train']); // untried, not dropped
  });
});

describe('train.mjs against a fake GitHub: same-tick rebuild and watchdog (D)', () => {
  it('a red single-member train is dropped and the next train is assembled in the same tick', () => {
    const s = scenario('red', { deploy: null });
    s.member(1, { 'docs1.md': 'one\n' });
    assert.equal(s.train('run').code, 0);
    const [first] = s.openTrains();
    s.member(2, { 'docs2.md': 'two\n' });
    s.setChecks(first.number, 'fail', old(5));
    const r = s.train('run');
    assert.equal(r.code, 0, r.out);
    const st = s.readState();
    assert.equal(st.prs[first.number].state, 'CLOSED');
    assert.deepEqual(st.prs[1].labels, ['train-failed']);
    const [second] = s.openTrains();
    assert.ok(second && second.number !== first.number, r.out);
    assert.deepEqual(JSON.parse(/merge-train-meta\n(.*)\n-->/s.exec(second.body)[1]).members.map(m => m.number), [2]);
    assert.match(r.out, /assembling the next one in this same tick/);
  });

  it('a member that pushed while CI ran voids the train and the next one is built in the same tick', () => {
    const s = scenario('void', { deploy: null });
    s.member(1, { 'docs1.md': 'one\n' });
    s.train('run');
    const [first] = s.openTrains();
    const w = path.join(s.dir, 'w-push');
    git(s.dir, ['clone', '-q', s.origin, w]);
    git(w, ['checkout', '-q', 'feat-1']);
    writeFileSync(path.join(w, 'more.md'), 'x\n');
    git(w, ['add', '-A']);
    git(w, ['commit', '-q', '-m', 'push after boarding']);
    git(w, ['push', '-q', 'origin', 'HEAD:refs/heads/feat-1']);
    const r = s.train('run');
    assert.equal(s.readState().prs[first.number].state, 'CLOSED', r.out);
    assert.equal(s.openTrains().length, 1, r.out);
  });

  it('status warns about a green train that sits and a red one that is not handled; run lands the green one and says so on the train PR', () => {
    const s = scenario('idle', { deploy: null, greenIdleMinutes: 20, redIdleMinutes: 30 });
    s.member(1, { 'docs1.md': 'one\n' });
    s.train('run');
    const [train] = s.openTrains();
    s.setChecks(train.number, 'pass', old(45));
    assert.match(s.train('status').out, /green for 4\d min \(limit 20\).*`run` lands it/);
    s.setChecks(train.number, 'fail', old(193));
    assert.match(s.train('status').out, /red for 193 min \(limit 30\)/);
    s.setChecks(train.number, 'pass', old(45));
    const r = s.train('run');
    assert.equal(r.code, 0, r.out);
    const st = s.readState();
    assert.ok(st.prs[train.number].comments.some(c => /Watchdog: this train has been green for 4\d minutes/.test(c.body)));
    assert.deepEqual(st.merges.map(m => m.number), [1]);
  });
});

describe('train.mjs against a fake GitHub: pipelined deploy (E)', () => {
  const deploy = { branch: 'staging', pipeline: true, workflow: 'staging.yml', healthcheckUrl: null, timeoutMinutes: 45 };

  it('lands, closes the train without waiting for the deploy, builds the next train in the same tick, and blocks its landing while the deploy fails', () => {
    const s = scenario('pipeline', { deploy });
    git(s.origin, ['branch', 'staging', 'main']);
    s.member(1, { 'docs1.md': 'one\n' });
    s.train('run');
    const [first] = s.openTrains();
    s.setChecks(first.number, 'pass');
    s.member(2, { 'docs2.md': 'two\n' });
    const r = s.train('run');
    assert.equal(r.code, 0, r.out);
    let st = s.readState();
    assert.deepEqual(st.merges.map(m => m.number), [1], r.out);
    assert.equal(st.prs[first.number].state, 'CLOSED');
    assert.equal(s.originRev('refs/heads/staging'), s.originRev('refs/heads/main')); // pushed
    const record = JSON.parse(readFileSync(path.join(s.clone, '.git/merge-train-deploy.json'), 'utf8'));
    assert.equal(record.status, 'pending');
    assert.deepEqual(record.members, [1]);
    const [second] = s.openTrains();
    assert.ok(second, r.out); // the next train is already building
    assert.match(r.out, /Pushed staging/);
    assert.ok(!/Waiting for the deploy/.test(r.out));
    assert.match(s.train('status').out, /Deploy: .*pending/);

    // The deploy fails; the next train goes green but must not land.
    s.writeState(x => {
      x.runs.push({ databaseId: 9, branch: 'staging', headSha: record.sha, status: 'completed', conclusion: 'failure' });
    });
    s.setChecks(second.number, 'pass');
    const blocked = s.train('run');
    assert.equal(blocked.code, 0, blocked.out);
    st = s.readState();
    assert.deepEqual(st.merges.map(m => m.number), [1], blocked.out); // nothing new landed
    assert.equal(st.prs[second.number].state, 'OPEN');
    assert.ok(st.prs[second.number].comments.some(c => /landing is blocked because the previous deploy failed/.test(c.body)));
    assert.ok(st.prs[1].comments.some(c => /Deploy result of merge train.*⚠️/s.test(c.body)));
    assert.match(s.train('status').out, /⚠️ staging .*blocked.*deploy-ack/);
    // Running again does not repeat the warning comment.
    s.train('run');
    assert.equal(s.readState().prs[second.number].comments.filter(c => /landing is blocked/.test(c.body)).length, 1);

    // A re-run that succeeds unblocks it without any manual step.
    s.writeState(x => {
      x.runs[0].conclusion = 'success';
    });
    const unblocked = s.train('run');
    assert.equal(unblocked.code, 0, unblocked.out);
    assert.deepEqual(s.readState().merges.map(m => m.number), [1, 2], unblocked.out);
  });

  it('deploy-ack clears a failed record', () => {
    const s = scenario('ack', { deploy });
    writeFileSync(path.join(s.clone, '.git/merge-train-deploy.json'), JSON.stringify({ branch: 'staging', sha: 'a'.repeat(40), pushedAt: Date.now(), status: 'failed', detail: 'x', train: 1, members: [1] }));
    assert.equal(s.train('deploy-ack').code, 0);
    assert.equal(existsSync(path.join(s.clone, '.git/merge-train-deploy.json')), false);
  });

  it('without pipeline the deploy is waited for inside the tick, as before', () => {
    const s = scenario('classic', { deploy: { branch: 'staging', pipeline: false, workflow: null, healthcheckUrl: null, timeoutMinutes: 1 } });
    git(s.origin, ['branch', 'staging', 'main']);
    s.member(1, { 'docs1.md': 'one\n' });
    s.train('run');
    const [first] = s.openTrains();
    s.setChecks(first.number, 'pass');
    s.writeState(x => {
      x.runs.push({ databaseId: 5, branch: 'staging', headSha: 'MAIN', status: 'completed', conclusion: 'success' });
    });
    const r = s.train('run');
    assert.equal(existsSync(path.join(s.clone, '.git/merge-train-deploy.json')), false, r.out);
    assert.match(r.out, /staging deployed .* \(run 5 success\)|Pushed staging/);
    assert.ok(s.readState().prs[1].comments.some(c => /staging deployed/.test(c.body)), r.out); // the result is in the member comment of the same tick
  });
});

describe('train.mjs against a fake GitHub: members carrying other PRs\' commits (0.4.1)', () => {
  it('a member that merged an unlabelled PR\'s branch is sent back; the other PR is left alone and nothing is closed', () => {
    const s = scenario('carries-nonmember', { deploy: null, maxMembers: 3 });
    s.member(1, { 'p.txt': 'p\n' }, { labels: [] }); // open PR, not a member
    s.member(2, { 'm.txt': 'm\n' }, { from: 'feat-1' }); // built on top of #1's branch
    s.member(3, { 'docs.md': 'three\n' });
    const r = s.train('run');
    assert.equal(r.code, 0, r.out);
    const st = s.readState();
    const meta = JSON.parse(/merge-train-meta\n(.*)\n-->/s.exec(s.openTrains()[0].body)[1]);
    assert.deepEqual(meta.members.map(m => m.number), [3]);
    assert.deepEqual(st.prs[2].labels, ['train-failed']);
    assert.match(st.prs[2].comments.map(c => c.body).join('\n'), /other open PR\(s\): #1\b/);
    assert.equal(st.prs[1].state, 'OPEN');
    assert.deepEqual(st.prs[1].labels, []);
    assert.deepEqual(st.prs[1].comments, []);
    assert.equal(st.calls.filter(c => c.startsWith('close')).length, 0);
  });

  it('a fork PR whose head is the member\'s parent commit does not keep the member off the train', () => {
    const s = scenario('carries-fork', { deploy: null, maxMembers: 3 });
    s.member(2, { 'm.txt': 'm\n' }, { second: { 'm2.txt': 'm2\n' } });
    s.member(1, { 'x.txt': 'x\n' }, { labels: [], fork: true, from: 'feat-2~1' }); // head of #1 is #2's head~1; its own commit is on top
    const r = s.train('run');
    assert.equal(r.code, 0, r.out);
    const meta = JSON.parse(/merge-train-meta\n(.*)\n-->/s.exec(s.openTrains()[0].body)[1]);
    assert.deepEqual(meta.members.map(m => m.number), [2]);
    assert.deepEqual(s.readState().prs[2].labels, ['merge-train']);
    assert.match(r.out, /#1 comes from a fork/);
  });

  it('partial overlap is not the member\'s fault: a PR cut from the member\'s parent, or stacked on it after the member moved on, does not block it', () => {
    const s = scenario('carries-partial', { deploy: null, maxMembers: 3 });
    s.member(2, { 'm.txt': 'm\n' }, { second: { 'm2.txt': 'm2\n' } });
    s.member(1, { 'x.txt': 'x\n' }, { labels: [], from: 'feat-2~1' }); // A: cut from #2's parent
    s.member(3, { 'y.txt': 'y\n' }, { labels: [], from: 'feat-2' }); // B: stacked on #2 ...
    s.pushCommit(2, { 'm3.txt': 'm3\n' }); // ... and #2 moved on afterwards (for example the integrator's merge of the base)
    const r = s.train('run');
    assert.equal(r.code, 0, r.out);
    const meta = JSON.parse(/merge-train-meta\n(.*)\n-->/s.exec(s.openTrains()[0].body)[1]);
    assert.deepEqual(meta.members.map(m => m.number), [2]);
    assert.deepEqual(s.readState().prs[2].labels, ['merge-train']);
    assert.match(r.out, /#2 shares unmerged commits with #1 without containing all of them/);
  });

  it('a PR wholly inside the member still blocks it', () => {
    const s = scenario('carries-whole', { deploy: null, maxMembers: 3 });
    s.member(1, { 'x.txt': 'x\n' }, { labels: [] });
    s.member(2, { 'm.txt': 'm\n' }, { from: 'feat-1', second: { 'm2.txt': 'm2\n' } });
    const r = s.train('run');
    assert.equal(r.code, 0, r.out);
    assert.deepEqual(s.readState().prs[2].labels, ['train-failed']);
    assert.equal(s.readState().prs[1].state, 'OPEN');
  });

  it('an open PR whose pull ref is stale is verified through its branch', () => {
    const s = scenario('carries-stale-pull', { deploy: null, maxMembers: 3 });
    s.member(1, { 'x.txt': 'x\n' }, { labels: [] });
    s.member(2, { 'm.txt': 'm\n' }, { from: 'feat-1', second: { 'm2.txt': 'm2\n' } }); // contains all of #1
    execFileSync('git', ['update-ref', 'refs/pull/1/head', s.originRev('main')], { cwd: s.origin }); // closed and reopened: the pull ref points at an old commit
    const r = s.train('run');
    assert.equal(r.code, 0, r.out);
    assert.deepEqual(s.readState().prs[2].labels, ['train-failed']); // still detected
  });

  it('an open PR whose head cannot be verified at all is skipped with a log and never stalls the train; the warning comes after repeated ticks', () => {
    const s = scenario('carries-unverifiable', { deploy: null, maxMembers: 3 });
    s.member(1, { 'x.txt': 'x\n' }, { labels: [] });
    s.member(2, { 'm.txt': 'm\n' });
    s.writeState(st => {
      st.prs[1].fakeOid = 'a'.repeat(40); // GitHub reports a head that exists nowhere we can fetch
    });
    const r = s.train('run');
    assert.equal(r.code, 0, r.out);
    assert.deepEqual(JSON.parse(/merge-train-meta\n(.*)\n-->/s.exec(s.openTrains()[0].body)[1]).members.map(m => m.number), [2]);
    assert.match(r.out, /#1: head aaaaaaaaaa cannot be fetched or does not match GitHub; not used to check members this tick \(1 tick in a row\)/);
    assert.doesNotMatch(r.out, /WARNING/);
  });

  it('the unverifiable-head log becomes a warning on the sixth tick in a row', () => {
    const s = scenario('carries-unverifiable-warn', { deploy: null, maxMembers: 3 });
    s.member(1, { 'x.txt': 'x\n' }, { labels: [] });
    s.member(2, { 'm.txt': 'm\n' });
    s.writeState(st => {
      st.prs[1].fakeOid = 'a'.repeat(40);
    });
    writeFileSync(path.join(s.clone, '.git', 'merge-train-unverifiable.json'), JSON.stringify({ 1: 5 }));
    const r = s.train('run');
    assert.match(r.out, /WARNING: #1: head aaaaaaaaaa cannot be fetched or does not match GitHub; not used to check members this tick \(6 ticks in a row\)/);
  });

  it('a member that merged another member\'s branch is sent back, the other member boards', () => {
    const s = scenario('carries-member', { deploy: null, maxMembers: 3 });
    s.member(1, { 'p.txt': 'p\n' });
    s.member(2, { 'm.txt': 'm\n' }, { from: 'feat-1' });
    const r = s.train('run');
    assert.equal(r.code, 0, r.out);
    const meta = JSON.parse(/merge-train-meta\n(.*)\n-->/s.exec(s.openTrains()[0].body)[1]);
    assert.deepEqual(meta.members.map(m => m.number), [1]);
    assert.deepEqual(s.readState().prs[2].labels, ['train-failed']);
    assert.equal(s.readState().prs[1].state, 'OPEN');
  });

  it('PRs that share only an already merged main commit are not blocked, whether the other PR is a member or not', () => {
    const s = scenario('carries-shared-base', { deploy: null, maxMembers: 3 });
    s.advanceMain({ 'src.txt': 'one\ntwo\nthree\n' });
    s.member(1, { 'p.txt': 'p\n' }, { labels: [] });
    s.member(2, { 'm.txt': 'm\n' });
    s.member(3, { 'n.txt': 'n\n' });
    const r = s.train('run');
    assert.equal(r.code, 0, r.out);
    const meta = JSON.parse(/merge-train-meta\n(.*)\n-->/s.exec(s.openTrains()[0].body)[1]);
    assert.deepEqual(meta.members.map(m => m.number), [2, 3]);
    assert.deepEqual(s.readState().prs[2].labels, ['merge-train']);
  });

  it('old state with `covered` is ignored when landing', () => {
    const s = scenario('old-covered', { deploy: null, maxMembers: 3 });
    s.member(1, { 'p.txt': 'p\n' });
    s.member(2, { 'm.txt': 'm\n' });
    assert.equal(s.train('run').code, 0);
    const train = s.openTrains()[0];
    const file = path.join(s.clone, '.git', 'merge-train-state.json');
    const state = JSON.parse(readFileSync(file, 'utf8'));
    state.meta.covered = { 9: 1 };
    state.coveredHeads = { 9: 'a'.repeat(40) };
    writeFileSync(file, JSON.stringify(state));
    s.setChecks(train.number, 'pass');
    const r = s.train('run');
    assert.equal(r.code, 0, r.out);
    assert.deepEqual(s.readState().merges.map(m => m.number), [1, 2]);
    assert.equal(s.readState().calls.filter(c => c.startsWith('close')).length, 1); // only the train itself
  });
});

describe('train.mjs against a fake GitHub: integrator git identity (0.4.1)', () => {
  const trainTip = s => {
    const branch = s.openTrains()[0].headRefName;
    return s.originRev(`refs/heads/${branch}`);
  };
  const author = (s, ref) => execFileSync('git', ['log', '-1', '--format=%an <%ae>|%cn <%ce>', ref], { cwd: s.origin, encoding: 'utf8' }).trim();

  it('train merge commits are made as the gh account (noreply email), not the repo config or the environment', () => {
    const s = scenario('identity-derived', { deploy: null, maxMembers: 3 });
    git(s.clone, ['config', 'user.name', 'sim']);
    git(s.clone, ['config', 'user.email', 'sim@example.com']);
    s.member(1, { 'p.txt': 'p\n' });
    s.member(2, { 'm.txt': 'm\n' });
    const r = s.train('run');
    assert.equal(r.code, 0, r.out);
    const who = 'bot <42+bot@users.noreply.github.com>';
    const tip = trainTip(s);
    assert.equal(author(s, tip), `${who}|${who}`);
    assert.equal(author(s, `${tip}^`), `${who}|${who}`);
  });

  it('integratorIdentity from the config wins over the gh account', () => {
    const s = scenario('identity-config', { deploy: null, maxMembers: 3, integratorIdentity: { name: 'Train Bot', email: 'train@example.com' } });
    s.member(1, { 'p.txt': 'p\n' });
    s.member(2, { 'm.txt': 'm\n' });
    const r = s.train('run');
    assert.equal(r.code, 0, r.out);
    const who = 'Train Bot <train@example.com>';
    assert.equal(author(s, trainTip(s)), `${who}|${who}`);
  });

  it('no usable identity: the integrator refuses to assemble and pushes nothing', () => {
    const s = scenario('identity-missing', { deploy: null, maxMembers: 3 });
    s.writeState(st => {
      st.apiLogin = '';
    });
    s.member(1, { 'p.txt': 'p\n' });
    const r = s.train('run');
    assert.notEqual(r.code, 0);
    assert.equal(s.openTrains().length, 0);
  });
});
