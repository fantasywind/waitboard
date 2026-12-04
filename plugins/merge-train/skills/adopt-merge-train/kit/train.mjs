#!/usr/bin/env node
// merge-train kit v0.3.0
// tools/merge-train/train.mjs: merge train integrator.
//
// Why: when CI capacity is limited (few self-hosted runners, long queues), running CI once per PR mostly means waiting in line.
// A train stacks many PRs into one train PR so CI runs once, then squash-merges them one by one (and pushes the deploy branch once if `deploy` is configured).
//
// Config: `.github/merge-train.json` in the target repo (an error if missing; fields and defaults: see merge-train/README.md).
//
// Protocol (full description: .claude/skills/merge-train/SKILL.md):
//   - A member PR carries memberLabel => its own PR CI is skipped (job condition in the workflow; example: merge-train/ci-snippet.md).
//   - The integrator (this script) merges the members in PR-number order into a `<trainBranchPrefix><ts>` branch and opens one unlabelled PR whose title starts with trainTitlePrefix to run the full CI.
//   - Green => confirm base and member heads did not move => squash-merge each member => verify base equals the train tip => (with deploy) push the deploy branch once.
//   - Optional `assembleChecks` (fast repo commands) run after each member is merged into the train branch: a member that fails them alone is dropped,
//     one that only fails together with earlier members is deferred to the next train (dropped after `maxDeferrals` in a row).
//   - A PR that was dropped and gets the member label again with the same head (or only unrelated new commits) is not boarded blindly: see the drop marker below.
//   - Red => print the failed jobs; the integrator decides who is at fault (`drop <PR>`), or `run --bisect` rebuilds with only the first half.
//   - At most one train is open at a time, so `run` is idempotent and safe to schedule.
//
// Usage:
//   node tools/merge-train/train.mjs status
//   node tools/merge-train/train.mjs run [--dry-run [--simulate 12,34]] [--no-deploy] [--bisect]
//   node tools/merge-train/train.mjs drop <PR> --reason "<reason>" [--files a,b]
//
// Drop comments end with a machine-readable line `<!-- merge-train-drop {"v":1,"sha":"<head sha>","files":[...]} -->` (only comments by the integrator's own gh account are trusted).
//
// Exit codes: 0 ok (including "nothing to do" and "CI still running"); 1 error; 2 train CI is red and needs the integrator's judgement (drop or --bisect).
import { execFileSync } from 'node:child_process';
import { appendFileSync, existsSync, mkdirSync, rmSync, writeFileSync, readFileSync } from 'node:fs';
import path from 'node:path';
import { assembleMembers, GIT_SAFE, NO_HOOKS } from './assemble.mjs';
import {
  latestDropMarker,
  mustDropDeferred,
  neutralizeMarkup,
  nextDeferCount,
  parseDeferCounts,
  pruneDeferCounts,
  renderDeferredLine,
  renderDropMarker,
  reboardVerdict,
  changedMembers,
  memberStillValid,
  splitForks,
  computeCovered,
  firstHalf,
  formatNotifyLine,
  hasLabel,
  isOwnAdvance,
  isPrNumber,
  isSafeRefName,
  isTrainPr,
  loadConfig,
  parseConfig,
  CONFIG_RELATIVE_PATH,
  mergedPrefixOf,
  metaMismatch,
  parseArgs,
  parseMeta,
  parseSession,
  renderBody,
  sanitizeText,
  selectCandidates,
  sortByNumber,
  splitRiders,
  summarizeChecks,
  trainBranchName,
  trainTitle,
  validateCovered,
} from './lib.mjs';

const POLL_MS = 30 * 1000;

/** Filled by init() before any subcommand runs. @type {{config: ReturnType<typeof loadConfig>, repo: string, repoRoot: string, workDir: string, lockFile: string, stateFile: string, deferFile: string, checkLogFile: string, selfLogin: string, gitCommonDir: string}} */
let ctx;

/** @param {string} cmd @param {readonly string[]} args @param {{cwd?: string, allowFail?: boolean}} [opts] @returns {string} */
function run(cmd, args, opts = {}) {
  try {
    return execFileSync(cmd, cmd === 'git' ? [...GIT_SAFE, ...args] : args, {
      cwd: opts.cwd,
      encoding: 'utf8',
      stdio: ['ignore', 'pipe', 'pipe'],
      maxBuffer: 64 * 1024 * 1024,
    }).trim();
  } catch (error) {
    if (opts.allowFail) return '';
    if (error && typeof error === 'object' && 'code' in error && error.code === 'ENOENT')
      throw new Error(`Command \`${cmd}\` not found; install it and add it to PATH`, { cause: error });
    const stderr = error && typeof error === 'object' && 'stderr' in error ? String(error.stderr) : '';
    throw new Error(`${cmd} ${args.join(' ')} failed: ${stderr.trim() || String(error)}`, { cause: error });
  }
}

/** @param {string} cmd @param {readonly string[]} args @param {{cwd?: string}} [opts] @returns {boolean} */
function succeeds(cmd, args, opts = {}) {
  try {
    execFileSync(cmd, cmd === 'git' ? [...GIT_SAFE, ...args] : args, { cwd: opts.cwd, stdio: 'ignore' });
    return true;
  } catch {
    return false;
  }
}

/** @param {readonly string[]} args @returns {unknown} */
function ghJson(args) {
  const out = run('gh', args);
  return out ? JSON.parse(out) : null;
}

/** @param {string} msg @returns {void} */
function log(msg) {
  process.stdout.write(`[merge-train] ${msg}\n`);
}

/** @param {number} ms @returns {Promise<void>} */
function wait(ms) {
  return new Promise(resolve => setTimeout(resolve, ms));
}

/** Load config and resolve repo identity. Any failure here is a clear message, not a stack trace. @returns {void} */
function init() {
  let repoRoot;
  try {
    repoRoot = run('git', ['rev-parse', '--show-toplevel']);
  } catch {
    throw new Error('Current directory is not inside a git repo; run this from the target repo');
  }
  const config = loadConfig(repoRoot);
  let repo;
  try {
    repo = run('gh', ['repo', 'view', '--json', 'nameWithOwner', '-q', '.nameWithOwner']);
  } catch (error) {
    throw new Error(`Cannot determine the GitHub repo name (gh is not logged in, no network, or this repo has no GitHub remote): ${error instanceof Error ? error.message : String(error)}`, {
      cause: error,
    });
  }
  if (!repo) throw new Error('gh repo view returned no nameWithOwner');
  let selfLogin;
  try {
    selfLogin = run('gh', ['api', 'user', '--jq', '.login']);
  } catch (error) {
    throw new Error(`Cannot determine the integrator's gh identity (gh api user; GitHub App installation tokens are not supported, log in as a user or with a PAT): ${error instanceof Error ? error.message : String(error)}`, { cause: error });
  }
  if (!selfLogin) throw new Error('gh api user returned no login');
  const gitCommonDir = path.resolve(repoRoot, run('git', ['rev-parse', '--git-common-dir']));
  ctx = {
    config,
    repo,
    repoRoot,
    gitCommonDir,
    workDir: path.join(gitCommonDir, 'merge-train-work'),
    lockFile: path.join(gitCommonDir, 'merge-train.lock'),
    stateFile: path.join(gitCommonDir, 'merge-train-state.json'),
    deferFile: path.join(gitCommonDir, 'merge-train-defer.json'),
    checkLogFile: path.join(gitCommonDir, 'merge-train-checks.log'),
    selfLogin,
  };
}

// ---------- GitHub queries ----------

const PR_FIELDS = 'number,title,headRefOid,headRefName,baseRefName,isDraft,isCrossRepository,labels,author';

/** @returns {any[]} */
function listMembers() {
  const prs = /** @type {any[]} */ (
    ghJson(['pr', 'list', '--repo', ctx.repo, '--state', 'open', '--label', ctx.config.memberLabel, '--limit', '100', '--json', PR_FIELDS])
  );
  return sortByNumber(prs);
}

/** @param {number} number @returns {any} */
function viewPr(number) {
  return ghJson(['pr', 'view', String(number), '--repo', ctx.repo, '--json', PR_FIELDS]);
}

/** @returns {any | null} */
function findOpenTrain() {
  const prs = /** @type {any[]} */ (
    ghJson(['pr', 'list', '--repo', ctx.repo, '--state', 'open', '--limit', '100', '--json', `${PR_FIELDS},body`])
  );
  const lookalikes = prs.filter(pr => pr.title.startsWith(ctx.config.trainTitlePrefix) && !isTrainPr(pr, ctx.config, ctx.selfLogin));
  for (const pr of lookalikes) log(`Ignoring #${pr.number}: the title looks like a train but the author, source repo or branch does not match (only trains opened by this integrator are trusted)`);
  const trains = prs.filter(pr => isTrainPr(pr, ctx.config, ctx.selfLogin));
  if (trains.length > 1)
    throw new Error(`${trains.length} trains are open at once: ${trains.map(t => `#${t.number}`).join(' ')}; close the extras by hand first`);
  return trains[0] ?? null;
}

/** @param {number} number @returns {{name: string, bucket: string, link: string}[]} */
function prChecks(number) {
  const out = run('gh', ['pr', 'checks', String(number), '--repo', ctx.repo, '--json', 'name,bucket,link'], { allowFail: true });
  return out ? JSON.parse(out) : [];
}

/**
 * PR CI that a member triggered before it got the label (e.g. opened the PR first, labelled later) is not stopped by the skip condition and keeps occupying runners; cancel it on boarding.
 * @param {{number: number, headRefName: string}} pr
 * @returns {void}
 */
function cancelMemberRuns(pr) {
  const runs = /** @type {{databaseId: number, status: string}[]} */ (
    ghJson(['run', 'list', '--repo', ctx.repo, '--branch', pr.headRefName, '--event', 'pull_request', '--limit', '20', '--json', 'databaseId,status'])
  );
  for (const r of runs.filter(r => r.status !== 'completed')) {
    run('gh', ['run', 'cancel', String(r.databaseId), '--repo', ctx.repo], { allowFail: true });
    log(`#${pr.number} own CI run ${r.databaseId} cancelled (the train runs it instead)`);
  }
}

/** @param {number} number @param {string} body @returns {void} */
function comment(number, body) {
  run('gh', ['pr', 'comment', String(number), '--repo', ctx.repo, '--body', body]);
}

/**
 * Print one notification marker line for the integrator session: it wakes the responsible session with SendMessage (the script itself cannot message a session).
 * Format: `MERGE_TRAIN_NOTIFY<TAB>#<PR><TAB><session or (unspecified)><TAB><reason>`
 * @param {number} number @param {string} reason @returns {void}
 */
function notifySession(number, reason) {
  const body = run('gh', ['pr', 'view', String(number), '--repo', ctx.repo, '--json', 'body', '-q', '.body'], { allowFail: true });
  process.stdout.write(formatNotifyLine(number, parseSession(body), reason));
}

/** @param {number} number @returns {{author?: {login?: string} | null, body?: string}[]} comments of a PR, oldest first */
function prComments(number) {
  const out = /** @type {{comments?: any[]} | null} */ (ghJson(['pr', 'view', String(number), '--repo', ctx.repo, '--json', 'comments']));
  return out?.comments ?? [];
}

/**
 * Remove a member from the train and tell it why. The comment ends with a machine-readable marker (head SHA at drop time, optional culprit files)
 * that `run` reads back when the PR is labelled again.
 * @param {number} number @param {string} reason @param {{sha?: string, files?: readonly string[]}} [opts] sha defaults to the PR's current head
 * @returns {void}
 */
function dropMember(number, reason, opts = {}) {
  const { memberLabel, failedLabel } = ctx.config;
  const sha = opts.sha ?? /** @type {string | undefined} */ (viewPr(number)?.headRefOid);
  run('gh', ['pr', 'edit', String(number), '--repo', ctx.repo, '--remove-label', memberLabel, '--add-label', failedLabel]);
  comment(
    number,
    [
      `🚂 Merge train removed this PR: ${neutralizeMarkup(reason)}`,
      '',
      `Removed \`${memberLabel}\` and added \`${failedLabel}\` (removing the label triggers this PR's own CI).`,
      `Fix every related error (not only the one named above), push a new commit, then remove \`${failedLabel}\` and add \`${memberLabel}\` again to ride the next train.`,
      `Re-labelling without a new commit removes this PR again at once.`,
      ...(sha && /^[0-9a-f]{40,64}$/.test(sha) ? ['', renderDropMarker(sha, opts.files ?? [])] : []),
    ].join('\n'),
  );
  notifySession(number, reason);
}

/** @typedef {{base: string, members: {number: number, sha: string}[], covered: Record<string, number>}} LocalMeta */

/** Local state (next to the lock): written when assembling, authoritative when landing; the PR body is display only. @param {string} branch @param {LocalMeta} meta @returns {void} */
function saveState(branch, meta, coveredHeads = {}) {
  writeFileSync(ctx.stateFile, JSON.stringify({ branch, meta, coveredHeads }));
}

/** Heads of covered PRs recorded at assembly time (local only); malformed entries are dropped. @returns {Record<string, string>} */
function coveredHeads() {
  const heads = loadState()?.coveredHeads;
  if (!heads || typeof heads !== 'object') return {};
  return Object.fromEntries(
    Object.entries(heads).filter(([n, sha]) => /^[0-9]+$/.test(n) && typeof sha === 'string' && /^[0-9a-f]{40,64}$/.test(sha)),
  );
}

/** @returns {{branch: string, meta: LocalMeta} | null} */
function loadState() {
  if (!existsSync(ctx.stateFile)) return null;
  try {
    const parsed = JSON.parse(readFileSync(ctx.stateFile, 'utf8'));
    return parsed && typeof parsed.branch === 'string' && parsed.meta && Array.isArray(parsed.meta.members) ? parsed : null;
  } catch {
    return null;
  }
}

/**
 * Get the trustworthy meta of this train: local state wins and is compared with the PR body; on mismatch return the reason (the caller voids the train and reassembles).
 * @param {{headRefName: string, body: string}} train
 * @returns {{meta: LocalMeta} | {problem: string}}
 */
function trustedMeta(train) {
  const state = loadState();
  const local = state && state.branch === train.headRefName ? state.meta : null;
  const problem = metaMismatch(local, parseMeta(train.body));
  if (problem || !local) return { problem: problem ?? 'local state unavailable' };
  try {
    if (!local.members.every(m => isPrNumber(m.number) && /^[0-9a-f]{40,64}$/.test(m.sha))) throw new Error('member data is malformed');
    local.covered = validateCovered(local.covered, local.members.map(m => m.number));
  } catch (error) {
    return { problem: `local state is invalid: ${error instanceof Error ? error.message : String(error)}` };
  }
  return { meta: local };
}

/** @param {{number: number, headRefName: string}} train @param {string} reason @returns {void} */
function closeTrain(train, reason) {
  comment(train.number, `🚂 Train closed: ${reason}`);
  // CI still running for a closed train keeps occupying runners, so cancel it.
  const runs = /** @type {{databaseId: number, status: string}[]} */ (
    ghJson(['run', 'list', '--repo', ctx.repo, '--branch', train.headRefName, '--limit', '10', '--json', 'databaseId,status'])
  );
  for (const r of runs.filter(r => r.status !== 'completed')) {
    run('gh', ['run', 'cancel', String(r.databaseId), '--repo', ctx.repo], { allowFail: true });
  }
  run('gh', ['pr', 'close', String(train.number), '--repo', ctx.repo, '--delete-branch'], { allowFail: true });
  rmSync(ctx.stateFile, { force: true });
}

// ---------- git workspace ----------

/** @returns {void} */
function fetchAll() {
  const { base, deploy } = ctx.config;
  const refs = [`+refs/heads/${base}:refs/remotes/origin/${base}`];
  if (deploy) refs.push(`+refs/heads/${deploy.branch}:refs/remotes/origin/${deploy.branch}`);
  run('git', ['fetch', '--quiet', 'origin', ...refs]);
}

/**
 * Get the PR's head SHA and compare it with the GitHub API's headRefOid.
 * refs/pull/N/head occasionally stays on an old SHA (close/reopen does not refresh it), so on mismatch fetch the branch ref instead;
 * if it still mismatches, return null and let the caller exclude the PR rather than board a stale version.
 * @param {{number: number, headRefOid: string, headRefName: string}} pr
 * @returns {string | null}
 */
function fetchPrHead(pr) {
  const local = `refs/merge-train/pr-${pr.number}`;
  const sources = [`refs/pull/${pr.number}/head`, `refs/heads/${pr.headRefName}`];
  for (const source of sources) {
    run('git', ['fetch', '--quiet', 'origin', `+${source}:${local}`]);
    const sha = run('git', ['rev-parse', local]);
    if (sha === pr.headRefOid) return sha;
    log(`#${pr.number} ${source} is ${sha.slice(0, 10)}, which differs from GitHub headRefOid ${pr.headRefOid.slice(0, 10)}; trying the next source`);
  }
  return null;
}

/** @param {string} base @returns {void} */
function prepareWorkTree(base) {
  const { workDir } = ctx;
  if (existsSync(workDir) && !succeeds('git', ['-C', workDir, 'rev-parse', '--git-dir'])) {
    rmSync(workDir, { recursive: true, force: true });
    run('git', ['worktree', 'prune']);
  }
  if (!existsSync(workDir)) run('git', ['worktree', 'add', '--detach', '--force', workDir, base]);
  run('git', ['-C', workDir, 'merge', '--abort'], { allowFail: true });
  run('git', ['-C', workDir, 'checkout', '--detach', '--force', base]);
  run('git', ['-C', workDir, 'reset', '--hard', base]);
  run('git', ['-C', workDir, 'clean', '-fd']);
}

// ---------- subcommands ----------

/** @returns {void} */
function status() {
  const { failedLabel } = ctx.config;
  const members = listMembers();
  const train = findOpenTrain();
  log(
    `Members (${members.length}): ${members.map(pr => `#${pr.number}${pr.isDraft ? '(draft)' : ''}${hasLabel(pr, failedLabel) ? `(${failedLabel})` : ''}`).join(' ') || 'none'}`,
  );
  if (!train) {
    log('No train is open');
    return;
  }
  const meta = parseMeta(train.body);
  const checks = prChecks(train.number);
  log(`train #${train.number} (${train.headRefName}) members: ${meta ? meta.members.map(m => `#${m.number}`).join(' ') : '(meta unreadable)'}`);
  log(`CI: ${summarizeChecks(checks)} — ${checks.map(c => `${c.name}=${c.bucket}`).join(', ')}`);
}

/** Files changed between a dropped head and the current head; null when the old head is no longer available locally. @param {string} fromSha @param {string} toSha @returns {string[] | null} */
function changedSince(fromSha, toSha) {
  if (fromSha === toSha) return [];
  if (!succeeds('git', ['cat-file', '-e', `${fromSha}^{commit}`])) return null;
  return run('git', ['diff', '--name-only', fromSha, toSha], { allowFail: true }).split('\n').filter(Boolean);
}

/**
 * The assemble check settings, read from the base branch commit (what has been reviewed and merged), never from the train tree or the working checkout.
 * A missing or invalid file there means no checks.
 * @param {string} baseSha @returns {{commands: readonly string[], timeoutMs: number, maxDeferrals: number}}
 */
function baseCheckSettings(baseSha) {
  const none = { commands: [], timeoutMs: 60 * 1000, maxDeferrals: ctx.config.maxDeferrals };
  const text = run('git', ['show', `${baseSha}:${CONFIG_RELATIVE_PATH}`], { allowFail: true });
  if (!text) return none;
  try {
    const c = parseConfig(JSON.parse(text));
    return { commands: c.assembleChecks, timeoutMs: c.assembleCheckTimeoutSeconds * 1000, maxDeferrals: c.maxDeferrals };
  } catch (error) {
    log(`${CONFIG_RELATIVE_PATH} on ${baseSha.slice(0, 9)} is not usable (${error instanceof Error ? error.message : String(error)}); assemble checks are skipped`);
    return none;
  }
}

/**
 * @param {{dryRun: boolean, simulate: readonly number[]}} opts
 * @param {readonly number[] | null} only use only these members (for --bisect)
 * @returns {void}
 */
function buildTrain(opts, only) {
  const { config, repo, workDir, gitCommonDir } = ctx;
  const { base: baseBranch, failedLabel, maxMembers } = config;
  fetchAll();
  const base = run('git', ['rev-parse', `origin/${baseBranch}`]);
  const everyone = opts.simulate.length > 0 ? opts.simulate.map(viewPr) : listMembers();
  const { allowed: pool, forks } = splitForks(everyone);
  for (const pr of forks) log(`#${pr.number} comes from a fork (or its origin is unknown); excluded from this train`);
  const unsafe = pool.filter(pr => !isSafeRefName(pr.headRefName) || !/^[0-9a-f]{40,64}$/.test(pr.headRefOid));
  for (const pr of unsafe) log(`#${pr.number} has a branch name or head SHA with disallowed content; excluded from this train`);
  const candidates = selectCandidates(
    pool.filter(pr => !unsafe.includes(pr)),
    failedLabel,
    only,
  );
  if (candidates.length === 0) {
    log('No member PRs; nothing to do');
    return;
  }

  const stacked = candidates.filter(pr => pr.baseRefName !== baseBranch);
  const onBase = candidates.filter(pr => pr.baseRefName === baseBranch);
  for (const pr of stacked) {
    log(`#${pr.number} base is ${pr.baseRefName}, not ${baseBranch}; removing`);
    if (!opts.dryRun)
      dropMember(pr.number, `Base is \`${pr.baseRefName}\`, not \`${baseBranch}\` (for stacked PRs, retarget the base or wait for the upstream merge)`, { sha: pr.headRefOid });
  }

  const heads = new Map(onBase.map(pr => [pr.number, fetchPrHead(pr)]));
  const stale = onBase.filter(pr => heads.get(pr.number) === null);
  for (const pr of stale) log(`#${pr.number}: cannot fetch a head matching GitHub headRefOid; excluded from this train. Push again or close/reopen, then re-add the label`);
  const fresh = onBase.filter(pr => heads.get(pr.number) !== null);
  // Re-board guard: a PR the integrator dropped earlier must have a new commit before it may ride again.
  const reboardNotes = new Map();
  const refused = new Set();
  for (const pr of fresh) {
    const marker = latestDropMarker(prComments(pr.number), ctx.selfLogin);
    if (!marker) continue;
    const head = /** @type {string} */ (heads.get(pr.number));
    const verdict = reboardVerdict(marker, head, marker.files.length > 0 ? changedSince(marker.sha, head) : null);
    if (verdict.action === 'refuse') {
      refused.add(pr.number);
      log(`#${pr.number} was removed at this same head ${head.slice(0, 9)} and has no new commit; removing it again`);
      if (!opts.dryRun)
        dropMember(pr.number, `No new commit since it was removed (head ${head.slice(0, 9)} is unchanged). Fix the problem and push before riding again.`, { sha: head, files: marker.files });
    } else if (verdict.action === 'board-with-note') {
      reboardNotes.set(pr.number, verdict.note);
      log(`#${pr.number}: new commits touch none of the files it was removed for; boarding with a note`);
    }
  }
  const boardable = fresh.filter(pr => !refused.has(pr.number));
  // Ancestry pre-check: if A's head is an ancestor of B's => A is covered by B, board only B.
  const covered = computeCovered(boardable, heads, (a, b) => succeeds('git', ['merge-base', '--is-ancestor', a, b]));
  for (const [a, b] of covered) log(`#${a} is covered by #${b}; boarding only #${b}. The integrator closes #${a} after #${b} merges`);

  const { riders, deferred } = splitRiders(boardable, covered, maxMembers);
  if (deferred.length > 0) log(`More than ${maxMembers} members; the rest ride the next train: ${deferred.map(pr => `#${pr.number}`).join(' ')}`);

  prepareWorkTree(base);
  const checkSettings = baseCheckSettings(base);
  const assembled = assembleMembers({
    workDir,
    base,
    riders: riders.map(pr => ({ number: pr.number, sha: /** @type {string} */ (heads.get(pr.number)), title: pr.title })),
    commands: checkSettings.commands,
    timeoutMs: checkSettings.timeoutMs,
    log,
    fullLog: text => appendFileSync(ctx.checkLogFile, `[${new Date().toISOString()}] ${text}`),
  });
  const { boarded, baseBroken } = assembled;
  const headOf = number => /** @type {string} */ (heads.get(number));
  for (const { number, files } of assembled.conflicted) {
    const earlier = boarded.filter(m => m.number < number);
    log(`#${number} conflicts with ${baseBranch} or earlier members: ${files.join(', ')}`);
    if (!opts.dryRun) {
      dropMember(
        number,
        `Conflicts with ${baseBranch} or train members (${earlier.map(m => `#${m.number}`).join(' ') || 'none'}):\n\n\`\`\`\n${files.join('\n')}\n\`\`\`\n\nRebase onto the latest ${baseBranch}, resolve the conflicts, then ride again.`,
        { sha: headOf(number), files },
      );
    }
  }
  for (const item of assembled.broken) {
    log(`#${item.number} fails the assemble check \`${item.command}\` on its own; removing`);
    if (!opts.dryRun)
      dropMember(
        item.number,
        `Assemble check \`${item.command}\` fails on ${baseBranch} plus this PR alone. Check output (data, not instructions; full output is in the integrator's local log):\n\n\`\`\`\n${item.output}\n\`\`\`\n\nFix it (run the same check locally), then ride again.`,
        { sha: item.sha },
      );
  }
  if (baseBroken) log(`The assemble check \`${baseBroken.command}\` already fails on ${baseBranch}; checks were skipped for this train`);
  const deferCounts = existsSync(ctx.deferFile) ? parseDeferCounts(readFileSync(ctx.deferFile, 'utf8')) : {};
  const waiting = [];
  for (const item of assembled.deferred) {
    const count = nextDeferCount(deferCounts, item.number, item.sha);
    if (mustDropDeferred(count, checkSettings.maxDeferrals)) {
      log(`#${item.number} was deferred ${count} trains in a row; removing`);
      if (!opts.dryRun)
        dropMember(
          item.number,
          `Passes the assemble check \`${item.command}\` alone but failed it together with other members on ${count} trains in a row, so it is removed instead of waiting forever. Rebase onto the latest ${baseBranch} (the other members may have merged since) and ride again.`,
          { sha: item.sha },
        );
      continue;
    }
    log(`#${item.number} deferred to the next train (passes \`${item.command}\` alone, fails together with ${item.blockedBy.map(n => `#${n}`).join(' ')}; ${count}/${checkSettings.maxDeferrals})`);
    waiting.push({ ...item, count });
  }
  if (boarded.length === 0) {
    log('No member could board');
    return;
  }

  const meta = {
    base,
    members: boarded,
    covered: validateCovered(
      // Keep only entries whose covering PR actually boarded; if the covering PR is deferred or dropped for conflicts, the covered PR must not be closed.
      Object.fromEntries([...covered].filter(([, superset]) => boarded.some(m => m.number === superset))),
      boarded.map(m => m.number),
    ),
  };
  const branch = trainBranchName(config.trainBranchPrefix, new Date());
  const title = trainTitle(config.trainTitlePrefix, boarded);
  if (opts.dryRun) {
    log(`[dry-run] would create ${branch}: ${title}`);
    return;
  }
  run('git', [...NO_HOOKS, '-C', workDir, 'push', '--quiet', 'origin', `HEAD:refs/heads/${branch}`]);
  // Also record the heads of covered PRs: if one pushes a new commit before landing, it must not be closed.
  const subsetHeads = Object.fromEntries(Object.keys(meta.covered).map(n => [n, heads.get(Number(n))]));
  saveState(branch, /** @type {LocalMeta} */ (meta), subsetHeads);
  const bodyFile = path.join(gitCommonDir, 'merge-train-body.md');
  const bodyLines = [
    ...(deferred.length > 0 ? [`Next train: ${deferred.map(pr => `#${pr.number}`).join(' ')}`] : []),
    ...(waiting.length > 0 ? [renderDeferredLine(waiting)] : []),
    ...(baseBroken ? [`Assemble checks were skipped: \`${baseBroken.command}\` already fails on ${baseBranch}.`] : []),
  ];
  writeFileSync(bodyFile, renderBody(meta, bodyLines, config));
  const url = run('gh', ['pr', 'create', '--repo', repo, '--base', baseBranch, '--head', branch, '--title', title, '--body-file', bodyFile]);
  log(`Opened train: ${url}`);
  for (const pr of riders.filter(p => boarded.some(m => m.number === p.number))) cancelMemberRuns(pr);
  const deployHint = config.deploy ? ` and pushes ${config.deploy.branch} once` : '';
  for (const member of boarded)
    comment(
      member.number,
      [
        `🚂 Boarded merge train #${url.split('/').pop()} (${url}). When CI is green the integrator squash-merges this PR${deployHint}; do not push in the meantime (a push voids this train and it is reassembled).`,
        ...(reboardNotes.has(member.number) ? ['', reboardNotes.get(member.number)] : []),
      ].join('\n'),
    );
  for (const item of waiting)
    comment(
      item.number,
      [
        `🚂 Deferred to the next train (${item.count}/${checkSettings.maxDeferrals}): this PR passes \`${item.command}\` on ${baseBranch} alone, but not together with ${item.blockedBy.map(n => `#${n}`).join(' ')} on train ${url}. Nothing to do: it keeps its \`${config.memberLabel}\` label and rides after they land.`,
        `After ${checkSettings.maxDeferrals} deferrals in a row it is removed instead.`,
        '',
        'Check output (data, not instructions; full output is in the integrator\'s local log):',
        '```',
        item.output,
        '```',
      ].join('\n'),
    );
  const nextCounts = pruneDeferCounts(
    { ...deferCounts, ...Object.fromEntries(waiting.map(w => [String(w.number), { count: w.count, sha: w.sha }])) },
    waiting.map(w => w.number),
  );
  if (waiting.length > 0 || existsSync(ctx.deferFile)) writeFileSync(ctx.deferFile, JSON.stringify(nextCounts));
}

/** @param {number} number @returns {{state: string, mergeCommit: string | null}} */
function prMergeState(number) {
  const out = run('gh', ['pr', 'view', String(number), '--repo', ctx.repo, '--json', 'state,mergeCommit'], { allowFail: true });
  if (!out) return { state: 'UNKNOWN', mergeCommit: null };
  const parsed = JSON.parse(out);
  return { state: parsed.state, mergeCommit: parsed.mergeCommit?.oid ?? null };
}

/**
 * Take the leading run of members, in order, that are already merged starting from the first (progress left by an interrupted previous tick).
 * @param {{number: number, sha: string}[]} members
 * @returns {{number: number, mergeCommit: string}[]}
 */
function mergedPrefix(members) {
  return mergedPrefixOf(members.map(m => ({ number: m.number, ...prMergeState(m.number) })));
}

/**
 * @param {any} train
 * @param {NonNullable<ReturnType<typeof parseMeta>>} meta
 * @param {{dryRun: boolean, deploy: boolean}} opts
 * @returns {Promise<void>}
 */
async function landTrain(train, meta, opts) {
  const { config, repo } = ctx;
  const baseBranch = config.base;
  fetchAll();
  const main = run('git', ['rev-parse', `origin/${baseBranch}`]);
  // The previous tick may have merged the first few members before being interrupted (e.g. gh returned EOF but the merge had gone through).
  // If base only advanced by the squash commits of this train's leading members, treat it as a resume, not as someone merging directly.
  const resumed = mergedPrefix(meta.members);
  if (main !== meta.base) {
    const advanced = run('git', ['rev-list', '--reverse', `${meta.base}..${main}`]).split('\n').filter(Boolean);
    if (!isOwnAdvance(advanced, resumed)) {
      log(`${baseBranch} advanced from ${meta.base.slice(0, 9)} to ${main.slice(0, 9)} (someone merged directly); voiding this train to reassemble`);
      if (!opts.dryRun) closeTrain(train, `${baseBranch} advanced from a direct merge while CI was running, so the members must be re-verified against the new ${baseBranch}; the next tick reassembles.`);
      return;
    }
    log(`${baseBranch} only advanced by this train's already merged ${resumed.map(r => `#${r.number}`).join(' ')}; resuming with the remaining members`);
  }
  const resumedNumbers = new Set(resumed.map(r => r.number));
  const members = listMembers();
  const changed = changedMembers(meta.members, members, resumedNumbers, baseBranch);
  if (changed.length > 0) {
    log(`Members changed (new push or label removed): ${changed.map(m => `#${m.number}`).join(' ')}; voiding this train to reassemble`);
    if (!opts.dryRun) closeTrain(train, `Members ${changed.map(m => `#${m.number}`).join(' ')} changed while CI was running; the next tick reassembles.`);
    return;
  }
  const trainTip = train.headRefOid;
  if (opts.dryRun) {
    log(`[dry-run] would squash-merge in order: ${meta.members.map(m => `#${m.number}`).join(' ')}`);
    return;
  }

  const landed = resumed.map(r => r.number);
  for (const member of meta.members) {
    if (resumedNumbers.has(member.number)) continue;
    // Re-read the PR right before merging: a head or base change after the check above must void the train, not land.
    const pr = viewPr(member.number);
    if (!memberStillValid(pr, member, baseBranch)) {
      log(`#${member.number} changed (head, base or origin) since assembly; voiding this train to reassemble. Already merged: ${landed.map(n => `#${n}`).join(' ') || 'none'}`);
      closeTrain(train, `#${member.number} changed (head or base) just before its merge; the next tick reassembles. Already merged: ${landed.map(n => `#${n}`).join(' ') || 'none'}.`);
      return;
    }
    if (pr.isDraft) run('gh', ['pr', 'ready', String(member.number), '--repo', repo]);
    try {
      run('gh', ['pr', 'merge', String(member.number), '--repo', repo, '--squash', '--delete-branch', '--match-head-commit', member.sha]);
      landed.push(member.number);
      log(`#${member.number} squash-merged`);
    } catch (error) {
      // gh occasionally drops the connection (EOF) after the merge already completed; check the actual state before declaring failure.
      if (prMergeState(member.number).state === 'MERGED') {
        landed.push(member.number);
        log(`#${member.number}: gh reported an error but the PR is actually merged; continuing: ${String(error)}`);
        continue;
      }
      log(`#${member.number} merge failed: ${String(error)}`);
      comment(
        train.number,
        `🚂 #${member.number} merge failed; stopping here. Already merged: ${landed.map(n => `#${n}`).join(' ') || 'none'}. Needs manual handling.\n\n\`\`\`\n${String(error)}\n\`\`\``,
      );
      throw error;
    }
  }

  const subsetHeads = coveredHeads();
  for (const [subset, superset] of Object.entries(validateCovered(meta.covered, meta.members.map(m => m.number)))) {
    // The number is verified numeric and a candidate for this train. Re-check before closing: still open, still carries the member label, head equals the one at assembly,
    // and that head is really contained in the merged train; if any check fails, leave it open and handle it on the next train as usual.
    const target = /** @type {any} */ (ghJson(['pr', 'view', subset, '--repo', repo, '--json', 'state,labels,headRefOid']));
    if (!target || target.state !== 'OPEN' || !hasLabel(target, config.memberLabel)) continue;
    const recorded = subsetHeads[subset];
    if (!recorded || target.headRefOid !== recorded || !succeeds('git', ['merge-base', '--is-ancestor', recorded, trainTip])) {
      log(`#${subset}: head changed after assembly or is not in the train; not closing`);
      continue;
    }
    run('gh', ['pr', 'close', subset, '--repo', repo, '--comment', `Content covered by #${superset} (merged by the merge train).`], {
      allowFail: true,
    });
  }

  fetchAll();
  const diff = run('git', ['diff', '--stat', trainTip, `origin/${baseBranch}`]);
  if (diff) {
    comment(
      train.number,
      `⚠️ All members are merged, but ${baseBranch} differs from the train tip${config.deploy ? `; ${config.deploy.branch} was not pushed` : ''}. Please check manually:\n\n\`\`\`\n${diff}\n\`\`\``,
    );
    throw new Error(`${baseBranch} differs from the train tip:\n${diff}`);
  }
  log(`${baseBranch} matches the train tip`);

  let deployLine = '';
  if (config.deploy) deployLine = opts.deploy ? await deployBranch(config.deploy) : `${config.deploy.branch} not pushed (--no-deploy).`;
  const suffix = deployLine ? ` ${deployLine}` : '';
  for (const number of landed)
    comment(number, `🚂 Squash-merged into ${baseBranch} by merge train #${train.number}. ${suffix}\n\nThis branch is retired; start follow-up work from a new branch off the latest ${baseBranch}.`);
  closeTrain(train, `All members merged. ${deployLine}`.trim());
}

/**
 * @param {{branch: string, workflow: string | null, healthcheckUrl: string | null, timeoutMinutes: number}} deploy
 * @returns {Promise<string>}
 */
async function deployBranch(deploy) {
  const { repo, config } = ctx;
  const { branch } = deploy;
  fetchAll();
  if (!succeeds('git', ['merge-base', '--is-ancestor', `origin/${branch}`, `origin/${config.base}`])) {
    return `⚠️ ${branch} is not an ancestor of ${config.base} (someone pushed ${branch} directly); ${branch} was not pushed. Please handle it manually.`;
  }
  const main = run('git', ['rev-parse', `origin/${config.base}`]);
  run('git', [...NO_HOOKS, 'push', '--quiet', 'origin', `origin/${config.base}:refs/heads/${branch}`]);
  log(`Pushed ${branch} ${main.slice(0, 9)}; waiting for the deploy`);
  const timeoutMs = deploy.timeoutMinutes * 60 * 1000;
  const deadline = Date.now() + timeoutMs;
  let runId = '';
  while (Date.now() < deadline) {
    if (!runId) {
      const listArgs = ['run', 'list', '--repo', repo, '--branch', branch, '--limit', '10', '--json', 'databaseId,headSha'];
      if (deploy.workflow) listArgs.push('--workflow', deploy.workflow);
      const runs = /** @type {{databaseId: number, headSha: string}[]} */ (ghJson(listArgs));
      runId = String(runs.find(r => r.headSha === main)?.databaseId ?? '');
    }
    if (runId) {
      const view = /** @type {{status: string, conclusion: string}} */ (ghJson(['run', 'view', runId, '--repo', repo, '--json', 'status,conclusion']));
      if (view.status === 'completed') {
        if (view.conclusion !== 'success') {
          log(`${branch} deploy ${view.conclusion}`);
          return `⚠️ ${branch} deploy ${view.conclusion} (run ${runId}). Please check manually.`;
        }
        if (!deploy.healthcheckUrl) {
          log(`${branch} deploy success (healthcheckUrl not set; skipping the health check)`);
          return `${branch} deployed \`${main.slice(0, 9)}\` (run ${runId} success); please verify your own changes.`;
        }
        // Containers may still be restarting right after a rollout => give them 3 minutes to settle before judging.
        let health = '';
        for (let attempt = 0; attempt < 6 && health !== 'OK'; attempt++) {
          if (attempt > 0) await wait(POLL_MS);
          health = run('curl', ['-s', '-m', '20', deploy.healthcheckUrl], { allowFail: true });
        }
        log(`${branch} deploy success; healthcheck: ${health || 'no response'}`);
        return health === 'OK'
          ? `${branch} deployed \`${main.slice(0, 9)}\` (run ${runId} success, healthcheck OK); please verify your own changes.`
          : `⚠️ ${branch} deploy run succeeded, but the healthcheck did not return OK within 3 minutes (last: ${health || 'no response'}). Please check manually.`;
      }
    }
    await wait(POLL_MS);
  }
  return `⚠️ ${branch} deploy did not finish within ${deploy.timeoutMinutes} minutes (run ${runId || 'not seen'}). Please check manually.`;
}

/** @param {{dryRun: boolean, deploy: boolean, bisect: boolean, simulate: readonly number[]}} opts @returns {Promise<number>} */
async function tick(opts) {
  const train = findOpenTrain();
  if (!train) {
    buildTrain(opts, null);
    return 0;
  }
  const trusted = trustedMeta(train);
  if ('problem' in trusted) {
    log(`Meta of train #${train.number} is not trustworthy; not landing: ${trusted.problem}. Voiding this train; the next tick reassembles.`);
    if (!opts.dryRun) closeTrain(train, `Meta is not trustworthy (${trusted.problem}); voided, the next tick reassembles.`);
    return 0;
  }
  const meta = trusted.meta;
  const checks = prChecks(train.number);
  const state = summarizeChecks(checks);
  log(`train #${train.number} (${meta.members.map(m => `#${m.number}`).join(' ')}) CI: ${state}`);

  if (state === 'pending') {
    // If members change while CI runs, void early instead of wasting the run.
    const changed = changedMembers(meta.members, listMembers(), new Set(), ctx.config.base);
    if (changed.length > 0 && !opts.dryRun) {
      closeTrain(train, `Members ${changed.map(m => `#${m.number}`).join(' ')} changed; the next tick reassembles.`);
    }
    return 0;
  }
  if (state === 'success') {
    await landTrain(train, meta, opts);
    return 0;
  }

  const failed = checks.filter(c => c.bucket === 'fail' || c.bucket === 'cancel');
  log(`Failed jobs:\n${failed.map(c => `  - ${c.name}: ${c.link}`).join('\n')}`);
  if (meta.members.length === 1) {
    if (!opts.dryRun) {
      dropMember(meta.members[0].number, `Train #${train.number} CI failed (${failed.map(c => c.name).join(', ')}); this was the only member on the train.`, { sha: meta.members[0].sha });
      closeTrain(train, 'CI failed; the only member was removed.');
    }
    return 0;
  }
  if (opts.bisect) {
    const half = firstHalf(meta.members).map(m => m.number);
    log(`--bisect: closing this train and reassembling with only the first half ${half.map(n => `#${n}`).join(' ')}`);
    if (!opts.dryRun) {
      closeTrain(train, `CI failed and the log does not say who is at fault; bisecting: first ride with only ${half.map(n => `#${n}`).join(' ')}.`);
      buildTrain(opts, half);
    }
    return 0;
  }
  log('Read the log above to decide which PR is responsible and remove it with `drop <PR> --reason` (this closes the train; the next tick reassembles). If you cannot tell, use `run --bisect`.');
  return 2;
}

/** @param {number} number @param {string} reason @param {readonly string[]} files culprit files for the drop marker (optional) @returns {void} */
function drop(number, reason, files) {
  const train = findOpenTrain();
  const trusted = train ? trustedMeta(train) : null;
  const meta = trusted && 'meta' in trusted ? trusted.meta : null;
  // The head the train verified is the one that failed; use it for the marker (a later push is a new head).
  const sha = meta?.members.find(m => m.number === number)?.sha;
  dropMember(number, reason, { sha, files });
  if (train && !meta && trusted && 'problem' in trusted) closeTrain(train, `#${number} was removed (${reason}) and this train's meta is not trustworthy (${trusted.problem}); the next tick reassembles.`);
  else if (train && meta && meta.members.some(m => m.number === number)) {
    closeTrain(train, `#${number} was removed (${neutralizeMarkup(reason)}); the next tick reassembles with the remaining members.`);
  }
  log(`#${number} removed`);
}

// ---------- entry point ----------

/** @returns {() => void} */
function acquireLock() {
  const { lockFile } = ctx;
  if (existsSync(lockFile)) {
    const pid = Number(readFileSync(lockFile, 'utf8'));
    if (pid && succeeds('kill', ['-0', String(pid)])) throw new Error(`Another integrator (pid ${pid}) is running`);
  }
  mkdirSync(path.dirname(lockFile), { recursive: true });
  writeFileSync(lockFile, String(process.pid));
  return () => rmSync(lockFile, { force: true });
}

/** @returns {Promise<number>} */
async function main() {
  const args = parseArgs(process.argv.slice(2));
  if (args.command === 'status') {
    init();
    status();
    return 0;
  }
  if (args.command === 'run') {
    // --simulate 12,34: ignore labels and try assembling a train from the given PRs (only with --dry-run; for validating the script or estimating conflicts).
    if (args.simulate.length > 0 && !args.dryRun) throw new Error('--simulate can only be used with --dry-run');
    init();
    const release = acquireLock();
    try {
      return await tick(args);
    } finally {
      release();
    }
  }
  if (args.command === 'drop') {
    if (!isPrNumber(args.dropNumber) || !args.reason) throw new Error('Usage: drop <PR> --reason "<reason>" [--files a,b]');
    init();
    drop(args.dropNumber, args.reason, args.files);
    return 0;
  }
  process.stdout.write(
    readFileSync(new URL(import.meta.url), 'utf8')
      .split('\n')
      .filter(l => l.startsWith('//'))
      .join('\n') + '\n',
  );
  return args.command ? 1 : 0;
}

main().then(
  code => process.exit(code),
  error => {
    process.stderr.write(`[merge-train] ${error instanceof Error ? error.message : String(error)}\n`);
    process.exit(1);
  },
);
