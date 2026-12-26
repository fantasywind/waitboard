#!/usr/bin/env node
// merge-train kit v0.4.1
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
//   - Optional `autoResolve` (whitelisted files, see the README): a member whose conflicts all fall on whitelisted files is merged with the conflicts resolved instead of being removed.
//     A clash with the base is fixed by a plain merge commit pushed to the member branch (GitHub squash-merges the member's own head); a clash with earlier members of the same train is
//     resolved on the train branch, and when the member lands (the earlier ones are in the base by then) the base is merged into its branch the same way.
//   - Seats are filled after assembly: members that conflict, break a check or are deferred do not use one of the `maxMembers` seats (at most maxMembers*3 are tried).
//   - Whenever a tick closes the train (voided, dropped, landed) it assembles the next one in the same tick. A green train idle for `greenIdleMinutes`, or a red one for `redIdleMinutes`, is reported by `status`.
//   - With `deploy.pipeline` the deploy branch is pushed after landing, the train is closed at once and the deploy is tracked in the background; the next train does not land before it succeeded.
//   - Red => print the failed jobs; the integrator decides who is at fault (`drop <PR>`), or `run --bisect` rebuilds with only the first half.
//   - At most one train is open at a time, so `run` is idempotent and safe to schedule.
//
// Usage:
//   node tools/merge-train/train.mjs status
//   node tools/merge-train/train.mjs run [--dry-run [--simulate 12,34]] [--no-deploy] [--bisect]
//   node tools/merge-train/train.mjs deploy-ack          (deploy.pipeline only: clear a failed background deploy after handling it by hand)
//   node tools/merge-train/train.mjs drop <PR> --reason "<reason>" [--files a,b]
//
// Drop comments end with a machine-readable line `<!-- merge-train-drop {"v":1,"sha":"<head sha>","files":[...]} -->` (only comments by the integrator's own gh account are trusted).
//
// Exit codes: 0 ok (including "nothing to do" and "CI still running"); 1 error; 2 train CI is red and needs the integrator's judgement (drop or --bisect).
import { execFileSync } from 'node:child_process';
import { appendFileSync, existsSync, mkdirSync, rmSync, writeFileSync, readFileSync } from 'node:fs';
import path from 'node:path';
import { assembleMembers, buildMemberMerge, overlapOf, detectSandbox, GIT_SAFE, NO_HOOKS, pushMemberMerge, runChecks } from './assemble.mjs';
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
  needsLandingResolve,
  renderAutoResolveComment,
  decideDeploy,
  deployGateVerdict,
  parseDeployRecord,
  renderDeployState,
  isReservedBranch,
  renderGreenWatchdogComment,
  hasWatchdogComment,
  renderWatchdogWarning,
  watchdogMarker,
  watchdogVerdict,
  withHeadOverrides,
  splitForks,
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
  ATTEMPT_FACTOR,
  identityFromGithub,
  renderCarriesComment,
  summarizeChecks,
  trainBranchName,
  trainTitle,
} from './lib.mjs';

const POLL_MS = 30 * 1000;
/** With deploy.pipeline, how long a train that is ready to land waits in one tick for the previous deploy to finish. */
const PIPELINE_WAIT_MS = 10 * 60 * 1000;

/** Filled by init() before any subcommand runs. @type {{config: ReturnType<typeof loadConfig>, repo: string, repoRoot: string, workDir: string, lockFile: string, stateFile: string, deployFile: string, mismatchFile: string, deferFile: string, unverifiableFile: string, checkLogFile: string, selfLogin: string, identity: {name: string, email: string}, gitCommonDir: string}} */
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
  // messages carry titles, check names and errors from GitHub: no control characters, one line each
  process.stdout.write(`[merge-train] ${sanitizeText(msg, Infinity)}\n`);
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
  let selfId;
  try {
    [selfLogin, selfId] = run('gh', ['api', 'user', '--jq', '[.login, .id] | join("\t")']).split('\t');
  } catch (error) {
    throw new Error(`Cannot determine the integrator's gh identity (gh api user; GitHub App installation tokens are not supported, log in as a user or with a PAT): ${error instanceof Error ? error.message : String(error)}`, { cause: error });
  }
  if (!selfLogin) throw new Error('gh api user returned no login');
  // Commit identity: configured, else derived from the gh account, resolved once per tick. Never the git config of this machine: no identity => refuse to assemble.
  const identity = config.integratorIdentity ?? identityFromGithub(selfLogin, selfId ?? '');
  const gitCommonDir = path.resolve(repoRoot, run('git', ['rev-parse', '--git-common-dir']));
  ctx = {
    config,
    repo,
    repoRoot,
    gitCommonDir,
    workDir: path.join(gitCommonDir, 'merge-train-work'),
    lockFile: path.join(gitCommonDir, 'merge-train.lock'),
    stateFile: path.join(gitCommonDir, 'merge-train-state.json'),
    deployFile: path.join(gitCommonDir, 'merge-train-deploy.json'),
    mismatchFile: path.join(gitCommonDir, 'merge-train-mismatch.json'),
    deferFile: path.join(gitCommonDir, 'merge-train-defer.json'),
    unverifiableFile: path.join(gitCommonDir, 'merge-train-unverifiable.json'),
    checkLogFile: path.join(gitCommonDir, 'merge-train-checks.log'),
    selfLogin,
    identity,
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

/** @param {number} number @returns {{name: string, bucket: string, link: string, completedAt?: string}[]} */
function prChecks(number) {
  const out = run('gh', ['pr', 'checks', String(number), '--repo', ctx.repo, '--json', 'name,bucket,link,completedAt'], { allowFail: true });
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

/** @typedef {{base: string, members: {number: number, sha: string}[]}} LocalMeta */

/** Local state (next to the lock): written when assembling, authoritative when landing; the PR body is display only. @param {string} branch @param {LocalMeta} meta @returns {void} */
function saveState(branch, meta, landingHeads = {}, trainTip = null) {
  writeFileSync(ctx.stateFile, JSON.stringify({ branch, meta, landingHeads, trainTip }));
}

/**
 * Heads the integrator itself pushed to member branches while landing (a merge of the new base into the member, see `resolveBeforeLanding`), PR number -> SHA.
 * Kept next to `meta` in the local state, never in the PR body, so the meta comparison in `trustedMeta` is not affected. Malformed entries are dropped.
 * @returns {Record<string, string>}
 */
function landingHeads() {
  const heads = loadState()?.landingHeads;
  if (!heads || typeof heads !== 'object') return {};
  return Object.fromEntries(Object.entries(heads).filter(([n, sha]) => /^[0-9]+$/.test(n) && typeof sha === 'string' && /^[0-9a-f]{40,64}$/.test(sha)));
}

/** @param {number} number @returns {void} */
function clearLandingHead(number) {
  const state = loadState();
  if (!state) return;
  const { [String(number)]: _gone, ...rest } = landingHeads();
  writeFileSync(ctx.stateFile, JSON.stringify({ ...state, landingHeads: rest }));
}

/** @param {number} number @param {string} sha @returns {void} */
function recordLandingHead(number, sha) {
  const state = loadState();
  if (state) writeFileSync(ctx.stateFile, JSON.stringify({ ...state, landingHeads: { ...landingHeads(), [String(number)]: sha } }));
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
  if (ctx.config.deploy?.pipeline) {
    const record = loadDeploy();
    const live = record?.status === 'pending' ? observeDeploy(record) : null;
    log(`Deploy: ${renderDeployState(live ? { ...record, ...live.patch, status: live.status, detail: live.detail } : record, Date.now())}`);
  }
  if (!train) {
    log('No train is open');
    return;
  }
  const meta = parseMeta(train.body);
  const checks = prChecks(train.number);
  log(`train #${train.number} (${train.headRefName}) members: ${meta ? meta.members.map(m => `#${m.number}`).join(' ') : '(meta unreadable)'}`);
  log(`CI: ${summarizeChecks(checks)} — ${checks.map(c => `${c.name}=${c.bucket}`).join(', ')}`);
  const verdict = ctx.config.watchdog ? trainWatchdog(checks) : { kind: 'ok' };
  if (verdict.kind !== 'ok') log(renderWatchdogWarning(verdict, verdict.kind === 'green-idle' ? ctx.config.greenIdleMinutes : ctx.config.redIdleMinutes));
}

/** @param {{bucket: string, completedAt?: string}[]} checks @returns {ReturnType<typeof watchdogVerdict>} */
function trainWatchdog(checks) {
  return watchdogVerdict({ state: summarizeChecks(/** @type {any} */ (checks)), checks, now: Date.now(), greenIdleMinutes: ctx.config.greenIdleMinutes, redIdleMinutes: ctx.config.redIdleMinutes });
}

/**
 * Post a watchdog comment on the train PR once per kind.
 * @param {{number: number}} train @param {'green' | 'red' | 'deploy'} kind @param {string} text @returns {void}
 */
function watchdogComment(train, kind, text) {
  if (hasWatchdogComment(prComments(train.number), ctx.selfLogin, kind)) return;
  comment(train.number, `${text}\n\n${watchdogMarker(kind)}`);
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
 * @param {string} baseSha @returns {{commands: readonly string[], timeoutMs: number, maxDeferrals: number, autoResolve: ReturnType<typeof parseConfig>['autoResolve']}}
 */
function baseCheckSettings(baseSha) {
  const none = { commands: [], timeoutMs: 60 * 1000, maxDeferrals: ctx.config.maxDeferrals, autoResolve: /** @type {ReturnType<typeof parseConfig>['autoResolve']} */ ([]) };
  const text = run('git', ['show', `${baseSha}:${CONFIG_RELATIVE_PATH}`], { allowFail: true });
  if (!text) return none;
  try {
    const c = parseConfig(JSON.parse(text));
    return { commands: c.assembleChecks, timeoutMs: c.assembleCheckTimeoutSeconds * 1000, maxDeferrals: c.maxDeferrals, autoResolve: c.autoResolve };
  } catch (error) {
    log(`${CONFIG_RELATIVE_PATH} on ${baseSha.slice(0, 9)} is not usable (${error instanceof Error ? error.message : String(error)}); assemble checks are skipped`);
    return none;
  }
}

/** gh pr list returns at most this many open PRs; at the limit the list may be incomplete. */
const OPEN_PR_LIMIT = 2000;
/** After this many consecutive ticks in which an open PR's head cannot be verified, the log says so as a warning. */
const UNVERIFIABLE_WARN_TICKS = 6;

/**
 * Which members contain every unmerged commit of another open PR of this repo on the same base (members and non-members; fork PRs are ignored, they could be crafted
 * to block anyone). All open PRs are listed once and their heads fetched in one `git fetch`. This only guards against accidents: a member that cherry-picks the commits gets past it, so review of the diff stays necessary.
 * Fail closed without punishing the member: when git fails on a pair the member is `deferred` (it keeps its label and rides a later train); when the list may be incomplete nothing is assembled (`incomplete`).
 * An other PR whose head cannot be verified (pull ref stale, branch and commit not fetchable) is skipped for that tick and logged, with a warning after repeated ticks; it never stops the members.
 * @param {readonly {number: number}[]} members @param {ReadonlyMap<number, string>} heads @param {string} base sha of the base branch
 * @returns {{carried: Map<number, number[]>, deferred: Set<number>, incomplete: boolean}}
 */
function carriedBy(members, heads, base) {
  const open = /** @type {any[]} */ (ghJson(['pr', 'list', '--repo', ctx.repo, '--state', 'open', '--base', ctx.config.base, '--limit', String(OPEN_PR_LIMIT), '--json', 'number,headRefOid,title,headRefName,author,isCrossRepository'])) ?? [];
  const result = { carried: new Map(), deferred: new Set(), incomplete: open.length >= OPEN_PR_LIMIT };
  if (result.incomplete) {
    log(`${open.length} open PRs on ${ctx.config.base} reach the list limit (${OPEN_PR_LIMIT}); the check for carried commits may be incomplete, so no train is assembled this tick`);
    return result;
  }
  // Only same-repo PRs count. A fork PR can have any head (for example a member's `head~1`), so letting it block a member would let anyone keep members off the train.
  for (const pr of open.filter(p => p.isCrossRepository !== false)) log(`#${pr.number} comes from a fork (or its origin is unknown); not used to check whether members carry other PRs' commits`);
  const others = open.filter(pr => pr.isCrossRepository === false && isPrNumber(pr.number) && /^[0-9a-f]{40,64}$/.test(pr.headRefOid) && !isTrainPr(pr, ctx.config, ctx.selfLogin));
  if (others.length === 0) return result;
  // A member's head was already fetched and verified against headRefOid when the train was prepared (possibly from its branch, not its pull ref): no second fetch.
  const known = pr => heads.get(pr.number) === pr.headRefOid;
  const localRef = pr => `refs/merge-train/other-${pr.number}`;
  const verified = pr => run('git', ['rev-parse', '--verify', '--quiet', `${localRef(pr)}^{commit}`], { allowFail: true }) === pr.headRefOid;
  const specs = others.filter(pr => !known(pr)).map(pr => `+refs/pull/${pr.number}/head:${localRef(pr)}`);
  // One fetch for all; if it fails (one PR ref vanished), retry one by one so a single bad ref does not blind the check for the others.
  if (specs.length > 0 && !succeeds('git', ['fetch', '--quiet', 'origin', ...specs])) for (const spec of specs) run('git', ['fetch', '--quiet', 'origin', spec], { allowFail: true });
  const usable = others.filter(pr => {
    if (known(pr) || verified(pr)) return true;
    // The pull ref can be stale (a PR closed and reopened); fall back to the branch, then to the commit itself, as for members.
    if (isSafeRefName(pr.headRefName)) run('git', ['fetch', '--quiet', 'origin', `+refs/heads/${pr.headRefName}:${localRef(pr)}`], { allowFail: true });
    if (verified(pr)) return true;
    run('git', ['fetch', '--quiet', 'origin', `+${pr.headRefOid}:${localRef(pr)}`], { allowFail: true });
    return verified(pr);
  });
  // An other PR whose head cannot be verified is skipped (a deliberately crafted PR is not stopped by this check anyway, and it must not stall every train); only the members' own heads fail closed.
  const unverified = others.filter(pr => !usable.includes(pr));
  let counts = {};
  try {
    if (existsSync(ctx.unverifiableFile)) counts = JSON.parse(readFileSync(ctx.unverifiableFile, 'utf8') || '{}') ?? {};
  } catch {
    counts = {};
  }
  const nextCounts = /** @type {Record<string, number>} */ ({});
  for (const pr of unverified) {
    const n = (Number.isInteger(counts[pr.number]) ? counts[pr.number] : 0) + 1;
    nextCounts[pr.number] = n;
    log(`${n >= UNVERIFIABLE_WARN_TICKS ? 'WARNING: ' : ''}#${pr.number}: head ${pr.headRefOid.slice(0, 10)} cannot be fetched or does not match GitHub; not used to check members this tick (${n} tick${n === 1 ? '' : 's'} in a row)`);
  }
  writeFileSync(ctx.unverifiableFile, JSON.stringify(nextCounts));
  for (const m of members) {
    const sha = /** @type {string} */ (heads.get(m.number));
    try {
      const kinds = new Map(usable.filter(pr => pr.number !== m.number && pr.headRefOid !== sha).map(pr => [pr.number, overlapOf(ctx.repoRoot, base, sha, pr.headRefOid)]));
      for (const [n, kind] of kinds) if (kind === 'partial') log(`#${m.number} shares unmerged commits with #${n} without containing all of them; not grounds to remove it`);
      const list = [...kinds].filter(([, kind]) => kind === 'carries').map(([n]) => n).sort((x, y) => x - y);
      if (list.length > 0) result.carried.set(m.number, list);
    } catch (error) {
      log(`#${m.number}: cannot compare it with the other open PRs (${sanitizeText(error instanceof Error ? error.message : String(error), 200)}); it waits for a later train`);
      result.deferred.add(m.number);
    }
  }
  return result;
}

/**
 * @param {{dryRun: boolean, simulate: readonly number[]}} opts
 * @param {readonly number[] | null} only use only these members (for --bisect)
 * @param {readonly number[]} [excluded] members left out of this build (their auto-resolve push was refused)
 * @returns {void}
 */
function buildTrain(opts, only, excluded = []) {
  const { config, repo, workDir, gitCommonDir } = ctx;
  const { base: baseBranch, failedLabel, maxMembers } = config;
  fetchAll();
  const base = run('git', ['rev-parse', `origin/${baseBranch}`]);
  const everyone = opts.simulate.length > 0 ? opts.simulate.map(viewPr) : listMembers();
  const { allowed: pool, forks } = splitForks(everyone);
  for (const pr of forks) log(`#${pr.number} comes from a fork (or its origin is unknown); excluded from this train`);
  const unsafe = pool.filter(pr => !isSafeRefName(pr.headRefName) || !/^[0-9a-f]{40,64}$/.test(pr.headRefOid) || isReservedBranch(pr.headRefName, config));
  for (const pr of unsafe) log(`#${pr.number} has a branch name or head SHA with disallowed content, or its head branch is the base, the deploy branch or a train branch; excluded from this train`);
  const candidates = selectCandidates(
    pool.filter(pr => !unsafe.includes(pr) && !excluded.includes(pr.number)),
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
  // A member that contains all the unmerged commits of another open PR of this repo (a member or a non-member; fork PRs are ignored) must not board: landing it would land that PR's commits without their own
  // review and CI. Nothing is ever closed automatically; the member goes back to its author like a conflict.
  const { carried, deferred: unjudged, incomplete } = carriedBy(boardable, heads, base);
  if (incomplete) return;
  for (const [number, others] of carried) {
    log(`#${number} contains all unmerged commits of other open PR(s) ${others.map(n => `#${n}`).join(' ')}; removing`);
    if (!opts.dryRun) dropMember(number, renderCarriesComment(others), { sha: heads.get(number) });
  }
  for (const number of unjudged) log(`#${number} could not be checked against the other open PRs; it keeps its label and waits for a later train`);
  // Seats are counted after assembly: every eligible member is a candidate and the integrator stops once maxMembers have boarded (or maxMembers * ATTEMPT_FACTOR were tried).
  const riders = boardable.filter(pr => !carried.has(pr.number) && !unjudged.has(pr.number));

  prepareWorkTree(base);
  const checkSettings = baseCheckSettings(base);
  const assembled = assembleMembers({
    workDir,
    base,
    riders: riders.map(pr => ({ number: pr.number, sha: /** @type {string} */ (heads.get(pr.number)), title: pr.title })),
    baseName: baseBranch,
    identity: ctx.identity,
    autoResolve: checkSettings.autoResolve,
    maxBoard: maxMembers,
    maxAttempts: maxMembers * ATTEMPT_FACTOR,
    commands: checkSettings.commands,
    timeoutMs: checkSettings.timeoutMs,
    log,
    fullLog: text => appendFileSync(ctx.checkLogFile, `[${new Date().toISOString()}] ${text}`),
  });
  const { boarded, baseBroken } = assembled;
  const deferred = assembled.untried;
  if (deferred.length > 0) log(`${boarded.length >= maxMembers ? `All ${maxMembers} seats are taken` : `Stopped after ${maxMembers * ATTEMPT_FACTOR} attempts`}; the rest ride the next train: ${deferred.map(pr => `#${pr.number}`).join(' ')}`);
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

  // A member that clashed with base alone gets the integrator's merge commit on its own branch (GitHub squash-merges the member head, so resolving on the train alone would not help).
  const refusedPushes = /** @type {number[]} */ ([]);
  for (const item of assembled.resolved.filter(r => r.againstBase)) {
    const branchName = riders.find(pr => pr.number === item.number)?.headRefName;
    if (!branchName) continue;
    if (opts.dryRun) {
      log(`[dry-run] would push merge commit ${item.sha.slice(0, 9)} (auto-resolve ${item.files.join(', ')} against ${baseBranch}) to #${item.number} (${branchName})`);
      continue;
    }
    // Fast-forward only (the commit has the member head as its first parent), with a lease on the head recorded at assembly. A refused push means the author or
    // another agent pushed meanwhile: it is not retried, the member counts as changed.
    const pushed = pushMemberMerge(workDir, { branch: branchName, sha: item.sha, expected: item.originalSha });
    if (pushed.ok) {
      log(`#${item.number} auto-resolved ${item.files.join(', ')} against ${baseBranch}; pushed ${item.sha.slice(0, 9)} to ${branchName}`);
    } else {
      log(`#${item.number}: the auto-resolve push to ${branchName} was refused (the branch moved after assembly); not retrying: ${pushed.reason}`);
      refusedPushes.push(item.number);
    }
  }
  if (refusedPushes.length > 0) {
    // Deferred, not removed: it keeps its label, the new head is picked up by the next build. Members already pushed to keep their new heads, which a fresh build fetches.
    for (const number of refusedPushes)
      comment(number, `🚂 Merge train could not push its auto-resolve merge commit to this branch because the branch changed after the train was assembled (someone pushed). Nothing was overwritten. This PR keeps its \`${config.memberLabel}\` label and rides the next train with its new head; \`git pull\` before you push more.`);
    if (excluded.length === 0) {
      log(`Building again without ${refusedPushes.map(n => `#${n}`).join(' ')}`);
      buildTrain(opts, only, refusedPushes);
    }
    return;
  }

  const meta = { base, members: boarded };
  const branch = trainBranchName(config.trainBranchPrefix, new Date());
  const title = trainTitle(config.trainTitlePrefix, boarded);
  if (opts.dryRun) {
    log(`[dry-run] would create ${branch}: ${title}`);
    return;
  }
  run('git', [...NO_HOOKS, '-C', workDir, 'push', '--quiet', 'origin', `HEAD:refs/heads/${branch}`]);
  saveState(branch, meta, {}, run('git', ['-C', workDir, 'rev-parse', 'HEAD']));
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
  for (const item of assembled.resolved) {
    if (item.againstBase) comment(item.number, renderAutoResolveComment({ files: item.files, against: baseBranch, sha: item.sha, baseSha: base }));
    else
      comment(
        item.number,
        `🚂 This PR clashes with earlier members of train ${url} only in ${item.files.map(f => `\`${sanitizeText(f, 120).replace(/`/g, "'")}\``).join(', ')}; the integrator resolved it on the train branch, and when it lands it merges ${baseBranch} into your branch the same way (you will see one merge commit then).`,
      );
  }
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

/** @param {number} number @returns {string | null} GitHub's verdict: MERGEABLE, CONFLICTING or UNKNOWN (still computing) */
function prMergeable(number) {
  return /** @type {{mergeable?: string} | null} */ (ghJson(['pr', 'view', String(number), '--repo', ctx.repo, '--json', 'mergeable']))?.mergeable ?? null;
}

/**
 * `prMergeable`, retried while GitHub is still computing (UNKNOWN right after the previous member landed). Without autoResolve rules nothing is waited for.
 * @param {number} number @param {readonly unknown[]} rules @returns {Promise<string | null>}
 */
async function settledMergeable(number, rules) {
  if (rules.length === 0) return null;
  let verdict = prMergeable(number);
  for (let attempt = 0; attempt < 6 && (verdict === 'UNKNOWN' || verdict === null); attempt++) {
    await wait(10 * 1000);
    verdict = prMergeable(number);
  }
  return verdict;
}

/**
 * The commit on the train branch's first-parent chain that merged one member (subject `train: merge #N ...`, made by `mergeMember`). The train is built member by member, so
 * the tree of that commit is the base plus the members up to and including this one. Null when the chain has none.
 * @param {number} number @param {string} tip @param {string} base @returns {string | null}
 */
function trainCommitOf(number, tip, base) {
  const out = run('git', ['log', '--first-parent', '--format=%H%x09%s', `${base}..${tip}`], { allowFail: true });
  const prefix = `train: merge #${number}`;
  for (const line of out.split('\n')) {
    const [sha, subject] = line.split('\t');
    if (/^[0-9a-f]{40,64}$/.test(sha ?? '') && (subject === prefix || subject?.startsWith(`${prefix} `))) return sha;
  }
  return null;
}

/**
 * GitHub squash-merges the member's own head, so a clash with the base that only appeared now (the members before it just landed) has to be fixed on the member branch:
 * merge the current base into the member branch (a plain merge commit, no rebase, no force push; `--force-with-lease` on the head the train verified), resolving
 * only whitelisted files. The assemble checks must pass on the result. Then wait until GitHub has the new head and says MERGEABLE.
 * Only the tip content matters at the end: `landTrain` still compares the base with the train tip after the last merge.
 * @param {{number: number, sha: string}} member the head the train verified (or the one we pushed earlier)
 * @param {{headRefName: string}} pr
 * @param {{base: string}} meta @param {{headRefName: string, headRefOid: string}} train
 * @returns {Promise<{ok: true, sha: string} | {ok: false, reason: string, clean?: boolean}>}
 */
async function resolveBeforeLanding(member, pr, meta, train) {
  const { config, workDir } = ctx;
  fetchAll();
  const mainSha = run('git', ['rev-parse', `origin/${config.base}`]);
  if (fetchPrHead(/** @type {any} */ ({ number: member.number, headRefOid: member.sha, headRefName: pr.headRefName })) === null) return { ok: false, reason: 'cannot fetch the member head' };
  run('git', ['fetch', '--quiet', 'origin', `+refs/heads/${train.headRefName}:refs/merge-train/train-tip`]);
  if (run('git', ['rev-parse', 'refs/merge-train/train-tip']) !== train.headRefOid) return { ok: false, reason: 'the train branch moved or cannot be fetched' };
  prepareWorkTree(mainSha);
  // Settings (whitelist, checks) come from the base the train was verified against, never from the current main, which earlier members of this train may have changed.
  const settings = baseCheckSettings(meta.base);
  // Whitelisted files take the content of the train commit that merged this member (base + the members up to and including this one, verified by CI as part
  // of the train), never the train tip: that would carry the lines of later members, whose own changes are not in the base yet.
  const commit = trainCommitOf(member.number, train.headRefOid, meta.base);
  if (!commit) return { ok: false, reason: `the train branch has no merge commit for #${member.number}` };
  const built = buildMemberMerge(workDir, member, { sha: mainSha, name: config.base }, { identity: ctx.identity, autoResolve: settings.autoResolve, takeFrom: commit });
  if (!built.ok) return { ok: false, reason: built.reason ?? `conflicts outside the auto-resolve whitelist: ${built.files.join(', ')}` };
  if (built.sha === null) return { ok: false, clean: true, reason: 'GitHub reports a conflict but the merge is clean locally' };
  // The resolved member tree must be exactly the tree the train built for this member (base plus the members up to it), which CI verified.
  if (!succeeds('git', ['diff', '--quiet', built.sha, commit], { cwd: workDir })) return { ok: false, reason: `the resolved tree differs from the verified train commit ${commit.slice(0, 9)}` };
  const checked = runChecks({ repoDir: workDir, treeRef: built.sha, scriptRef: meta.base, commands: settings.commands, timeoutMs: settings.timeoutMs, sandbox: detectSandbox(), env: { MERGE_TRAIN_BASE: meta.base } });
  if (!checked.ok) return { ok: false, reason: `the resolved merge fails the assemble check \`${checked.command}\`: ${checked.output.split('\n')[0]}` };
  // Nothing may have moved the base while we built and checked: the squash must happen on the base the resolution was made against.
  fetchAll();
  if (run('git', ['rev-parse', `origin/${config.base}`]) !== mainSha) return { ok: false, reason: `${config.base} moved while the resolution was built` };
  // Record the new head first: if this process dies right after the push, the next tick must not mistake it for an author push.
  recordLandingHead(member.number, built.sha);
  const pushed = pushMemberMerge(workDir, { branch: pr.headRefName, sha: built.sha, expected: member.sha });
  if (!pushed.ok) {
    clearLandingHead(member.number);
    // Not retried: the branch moved after the train verified it, so the member counts as changed (the train is voided and it rides the next one with its new head).
    comment(member.number, `🚂 Merge train could not push its auto-resolve merge commit to this branch because it changed after the train was assembled (someone pushed). Nothing was overwritten; this PR rides the next train with its new head. \`git pull\` before you push more.`);
    return { ok: false, reason: `push to the member branch refused (the branch moved after assembly): ${pushed.reason}` };
  }
  recordLandingHead(member.number, built.sha);
  log(`#${member.number} auto-resolved ${built.files.join(', ')} against ${config.base} after the earlier members landed; pushed ${built.sha.slice(0, 9)}`);
  comment(member.number, renderAutoResolveComment({ files: built.files, against: config.base, sha: built.sha, baseSha: mainSha }));
  const deadline = Date.now() + 3 * 60 * 1000;
  for (;;) {
    const view = /** @type {{headRefOid: string, mergeable: string} | null} */ (ghJson(['pr', 'view', String(member.number), '--repo', ctx.repo, '--json', 'headRefOid,mergeable']));
    if (view?.headRefOid === built.sha && view.mergeable === 'MERGEABLE') return { ok: true, sha: built.sha };
    if (view?.headRefOid === built.sha && view.mergeable === 'CONFLICTING') return { ok: false, reason: 'GitHub still reports a conflict after the push' };
    if (Date.now() > deadline) return { ok: false, reason: 'GitHub did not recompute mergeability within 3 minutes' };
    await wait(POLL_MS / 6);
  }
}

/**
 * Everything the landing decision depends on, re-read: the train PR is still open, the base only advanced by this train's own merged leading members,
 * and no member changed (head, base, label, failed label). Called after every wait and before every member merge.
 * @param {{number: number}} train @param {NonNullable<ReturnType<typeof parseMeta>>} meta @returns {string | null} the reason to void the train, or null
 */
function landingProblem(train, meta) {
  const baseBranch = ctx.config.base;
  const state = /** @type {{state?: string} | null} */ (ghJson(['pr', 'view', String(train.number), '--repo', ctx.repo, '--json', 'state']))?.state;
  if (state !== 'OPEN') return `train #${train.number} is no longer open`;
  fetchAll();
  const main = run('git', ['rev-parse', `origin/${baseBranch}`]);
  const resumed = mergedPrefix(meta.members);
  if (main !== meta.base) {
    const advanced = run('git', ['rev-list', '--reverse', `${meta.base}..${main}`]).split('\n').filter(Boolean);
    if (!isOwnAdvance(advanced, resumed)) return `${baseBranch} moved (${main.slice(0, 9)}) other than by this train's own merges`;
  }
  const changed = changedMembers(withHeadOverrides(meta.members, landingHeads()), listMembers(), new Set(resumed.map(r => r.number)), baseBranch, ctx.config.failedLabel);
  return changed.length > 0 ? `members changed: ${changed.map(m => `#${m.number}`).join(' ')}` : null;
}

/**
 * @param {any} train
 * @param {NonNullable<ReturnType<typeof parseMeta>>} meta
 * @param {{dryRun: boolean, deploy: boolean}} opts
 * @returns {Promise<'landed' | 'voided' | 'dry' | 'blocked'>}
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
      return 'voided';
    }
    log(`${baseBranch} only advanced by this train's already merged ${resumed.map(r => `#${r.number}`).join(' ')}; resuming with the remaining members`);
  }
  const resumedNumbers = new Set(resumed.map(r => r.number));
  const members = listMembers();
  // Heads the integrator pushed itself while landing replace the assembled ones (an author push is still a change).
  const expected = withHeadOverrides(meta.members, landingHeads());
  const changed = changedMembers(expected, members, resumedNumbers, baseBranch, config.failedLabel);
  if (changed.length > 0) {
    log(`Members changed (new push or label removed): ${changed.map(m => `#${m.number}`).join(' ')}; voiding this train to reassemble`);
    if (!opts.dryRun) closeTrain(train, `Members ${changed.map(m => `#${m.number}`).join(' ')} changed while CI was running; the next tick reassembles.`);
    return 'voided';
  }
  const trainTip = train.headRefOid;
  const recordedTip = loadState()?.trainTip;
  if (typeof recordedTip === 'string' && recordedTip !== trainTip) {
    log(`The train branch is at ${trainTip.slice(0, 9)} but the integrator pushed ${recordedTip.slice(0, 9)}; someone changed it, voiding this train`);
    if (!opts.dryRun) closeTrain(train, `The train branch no longer matches what the integrator pushed (${recordedTip.slice(0, 9)} vs ${trainTip.slice(0, 9)}); voided, the next tick reassembles.`);
    return 'voided';
  }
  if (opts.dryRun) {
    log(`[dry-run] would squash-merge in order: ${meta.members.map(m => `#${m.number}`).join(' ')}`);
    return 'dry';
  }

  // With deploy.pipeline the previous deploy runs in the background: nothing may land before it succeeded.
  // `--no-deploy` skips pushing the deploy branch, not the check that the previous deploy succeeded.
  if (config.deploy?.pipeline && !(await deployGate(train))) return 'blocked';
  {
    const problem = landingProblem(train, meta);
    if (problem) {
      log(`${problem}; voiding this train to reassemble`);
      closeTrain(train, `${neutralizeMarkup(problem)} while the train waited to land; the next tick reassembles.`);
      return 'voided';
    }
  }

  const landed = resumed.map(r => r.number);
  for (const assembledMember of meta.members) {
    if (resumedNumbers.has(assembledMember.number)) continue;
    {
      const problem = landed.length > resumed.length ? landingProblem(train, meta) : null;
      if (problem) {
        log(`${problem}; voiding this train. Already merged: ${landed.map(n => `#${n}`).join(' ') || 'none'}`);
        closeTrain(train, `${neutralizeMarkup(problem)} before #${assembledMember.number} merged; the next tick reassembles. Already merged: ${landed.map(n => `#${n}`).join(' ') || 'none'}.`);
        return 'voided';
      }
    }
    let member = withHeadOverrides([assembledMember], landingHeads())[0];
    // Re-read the PR right before merging: a head, base or label change after the check above must void the train, not land.
    let pr = viewPr(member.number);
    const labels = { memberLabel: config.memberLabel, failedLabel: config.failedLabel };
    const landingRules = baseCheckSettings(meta.base).autoResolve;
    if (memberStillValid(pr, member, baseBranch, labels) && needsLandingResolve(await settledMergeable(member.number, landingRules), landingRules)) {
      // The earlier members of this train are in base now, so a clash that was resolved on the train branch only shows up on GitHub as CONFLICTING.
      const resolved = await resolveBeforeLanding(member, pr, meta, train);
      if (resolved.ok) {
        member = { ...member, sha: resolved.sha };
        pr = viewPr(member.number);
        // The resolution waited for GitHub (up to minutes): everything must still hold before the merge.
        const after = landingProblem(train, meta);
        if (after) {
          log(`${after} while #${member.number} was being resolved; voiding this train. Already merged: ${landed.map(n => `#${n}`).join(' ') || 'none'}`);
          closeTrain(train, `${neutralizeMarkup(after)} while #${member.number} was being resolved; the next tick reassembles. Already merged: ${landed.map(n => `#${n}`).join(' ') || 'none'}.`);
          return 'voided';
        }
      } else {
        if (resolved.clean) {
          // GitHub says CONFLICTING but the local merge is clean. Three times in a row for the same head: stop looping and remove the PR.
          const counts = existsSync(ctx.mismatchFile) ? parseDeferCounts(readFileSync(ctx.mismatchFile, 'utf8')) : {};
          const count = nextDeferCount(counts, member.number, member.sha);
          writeFileSync(ctx.mismatchFile, JSON.stringify(pruneDeferCounts({ ...counts, [String(member.number)]: { count, sha: member.sha } }, [member.number])));
          if (mustDropDeferred(count, 3)) {
            rmSync(ctx.mismatchFile, { force: true });
            dropMember(member.number, `GitHub reported a merge conflict ${count} times in a row while the integrator's local merge of ${baseBranch} was clean; it cannot be landed automatically. Merge ${baseBranch} into the branch yourself, push, then ride again.`, { sha: member.sha });
            closeTrain(train, `#${member.number} was removed after ${count} conflict verdicts GitHub and the local merge disagreed on; the next tick reassembles without it.`);
            return 'voided';
          }
        }
        log(`#${member.number} conflicts with ${baseBranch} after the earlier members landed and cannot be auto-resolved (${resolved.reason}); voiding this train. Already merged: ${landed.map(n => `#${n}`).join(' ') || 'none'}`);
        closeTrain(train, `#${member.number} conflicts with ${baseBranch} after the earlier members landed and could not be auto-resolved (${neutralizeMarkup(resolved.reason)}); the next tick reassembles and removes it with the conflicting files. Already merged: ${landed.map(n => `#${n}`).join(' ') || 'none'}.`);
        return 'voided';
      }
    }
    if (!memberStillValid(pr, member, baseBranch, labels)) {
      log(`#${member.number} changed (head, base, label or origin) since assembly; voiding this train to reassemble. Already merged: ${landed.map(n => `#${n}`).join(' ') || 'none'}`);
      closeTrain(train, `#${member.number} changed (head or base) just before its merge; the next tick reassembles. Already merged: ${landed.map(n => `#${n}`).join(' ') || 'none'}.`);
      return 'voided';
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
  if (config.deploy) {
    if (!opts.deploy) deployLine = `${config.deploy.branch} not pushed (--no-deploy).`;
    else deployLine = config.deploy.pipeline ? startPipelineDeploy(config.deploy, train.number, landed) : await deployBranch(config.deploy);
  }
  const suffix = deployLine ? ` ${deployLine}` : '';
  for (const number of landed)
    comment(number, `🚂 Squash-merged into ${baseBranch} by merge train #${train.number}. ${suffix}\n\nThis branch is retired; start follow-up work from a new branch off the latest ${baseBranch}.`);
  closeTrain(train, `All members merged. ${deployLine}`.trim());
  return 'landed';
}

/**
 * Fast-forward the deploy branch to the base tip. Refuses (with a message for the PR comment) when the deploy branch is not an ancestor of the base.
 * @param {{branch: string}} deploy @returns {{ok: true, sha: string} | {ok: false, message: string}}
 */
function pushDeployBranch(deploy) {
  const { config } = ctx;
  const { branch } = deploy;
  fetchAll();
  if (!succeeds('git', ['merge-base', '--is-ancestor', `origin/${branch}`, `origin/${config.base}`])) {
    return { ok: false, message: `⚠️ ${branch} is not an ancestor of ${config.base} (someone pushed ${branch} directly); ${branch} was not pushed. Please handle it manually.` };
  }
  const main = run('git', ['rev-parse', `origin/${config.base}`]);
  run('git', [...NO_HOOKS, 'push', '--quiet', 'origin', `origin/${config.base}:refs/heads/${branch}`]);
  log(`Pushed ${branch} ${main.slice(0, 9)}`);
  return { ok: true, sha: main };
}

// ---------- pipelined deploy (deploy.pipeline): the deploy is tracked in a state file while the next train builds ----------

/** @returns {import('./lib.mjs').DeployRecord | null} */
function loadDeploy() {
  return existsSync(ctx.deployFile) ? parseDeployRecord(readFileSync(ctx.deployFile, 'utf8')) : null;
}

/** @param {import('./lib.mjs').DeployRecord} record @returns {void} */
function saveDeploy(record) {
  writeFileSync(ctx.deployFile, JSON.stringify(record));
}

/**
 * Look at the background deploy once (one `gh run list`, and the healthcheck once the run succeeded) and return the judgement; nothing is written.
 * @param {import('./lib.mjs').DeployRecord} record @returns {ReturnType<typeof decideDeploy>}
 */
function observeDeploy(record) {
  const deploy = /** @type {NonNullable<typeof ctx.config.deploy>} */ (ctx.config.deploy);
  const listArgs = ['run', 'list', '--repo', ctx.repo, '--branch', record.branch, '--limit', '10', '--json', 'databaseId,headSha,status,conclusion'];
  if (deploy.workflow) listArgs.push('--workflow', deploy.workflow);
  const runs = /** @type {{databaseId: number, headSha: string, status: string, conclusion: string | null}[]} */ (ghJson(listArgs) ?? []);
  const found = runs.find(r => (record.runId ? String(r.databaseId) === record.runId : r.headSha === record.sha));
  const run_ = found ? { id: String(found.databaseId), status: found.status, conclusion: found.conclusion } : null;
  const health = run_?.status === 'completed' && run_.conclusion === 'success' && deploy.healthcheckUrl ? run('curl', ['-s', '-m', '20', deploy.healthcheckUrl], { allowFail: true }) : null;
  return decideDeploy({ record, run: run_, health, now: Date.now(), timeoutMinutes: deploy.timeoutMinutes, hasHealthcheck: Boolean(deploy.healthcheckUrl) });
}

/**
 * Observe a pending background deploy and persist the result; on success or failure tell every member PR that landed with it.
 * @returns {import('./lib.mjs').DeployRecord | null} the record after the update
 */
function refreshDeploy() {
  const record = loadDeploy();
  if (!record || record.status !== 'pending') return record;
  const verdict = observeDeploy(record);
  const next = { ...record, ...verdict.patch, status: verdict.status, detail: verdict.detail };
  saveDeploy(next);
  if (verdict.status !== 'pending') {
    log(`Background deploy ${verdict.status}: ${verdict.detail}`);
    const text = verdict.status === 'success' ? `${verdict.detail}; please verify your own changes.` : `⚠️ ${verdict.detail}. Please check manually; the next train will not land until this is resolved.`;
    for (const number of record.members) comment(number, `🚂 Deploy result of merge train #${record.train}: ${text}`);
  }
  return next;
}

/**
 * The previous deploy must have succeeded before another member is squash-merged. Pending: wait a bounded time in this tick (the lock is held), then give up for this tick.
 * Failed: re-check once (a re-run may have fixed it), otherwise block and say so on the train PR.
 * @param {{number: number}} train @returns {Promise<boolean>} true when landing may go on
 */
async function deployGate(train) {
  const deadline = Date.now() + PIPELINE_WAIT_MS;
  for (;;) {
    let record = loadDeploy();
    if (record && record.status === 'pending') {
      record = refreshDeploy();
    } else if (record && record.status === 'failed') {
      // Look at a failed deploy again: the run may have been re-run, or the healthcheck may be back. Only a success unblocks; a still-pending re-run keeps it blocked.
      const verdict = observeDeploy({ ...record, status: 'pending', successSeenAt: undefined });
      if (verdict.status === 'success') {
        record = { ...record, ...verdict.patch, status: 'success', detail: verdict.detail };
        saveDeploy(record);
        log(`The previously failed deploy has succeeded since: ${verdict.detail}`);
      }
    }
    const gate = deployGateVerdict(record);
    if (gate === 'open') return true;
    if (gate === 'blocked') {
      log(`Landing is blocked: the previous deploy failed (${record?.detail})`);
      watchdogComment(train, 'deploy', `⚠️ Merge train: landing is blocked because the previous deploy failed: ${record ? neutralizeMarkup(record.detail) : ''}. Fix the deploy (or re-run it to success), or run \`deploy-ack\` after handling it by hand; this train lands on the next tick.`);
      return false;
    }
    if (Date.now() > deadline) {
      log(`The previous deploy is still running (${record?.detail}); not landing in this tick`);
      return false;
    }
    log(`Waiting for the previous deploy before landing: ${record?.detail}`);
    await wait(POLL_MS);
  }
}

/**
 * Push the deploy branch and record it as pending; the train is closed right after, so the next train builds while this deploys.
 * A refused push (the deploy branch is not an ancestor of the base) is recorded as failed so that it blocks the next landing until a human handles it.
 * @param {{branch: string}} deploy @param {number} trainNumber @param {readonly number[]} members @returns {string} text for the PR comments
 */
function startPipelineDeploy(deploy, trainNumber, members) {
  const pushed = pushDeployBranch(deploy);
  const base = { branch: deploy.branch, pushedAt: Date.now(), train: trainNumber, members: [...members] };
  if (!pushed.ok) {
    saveDeploy({ ...base, sha: run('git', ['rev-parse', `origin/${ctx.config.base}`]), status: 'failed', detail: pushed.message.replace(/^⚠️ /, '') });
    return pushed.message;
  }
  saveDeploy({ ...base, sha: pushed.sha, status: 'pending', detail: 'waiting for the deploy run to start' });
  return `${deploy.branch} pushed \`${pushed.sha.slice(0, 9)}\`; the deploy runs in the background and its result is posted here when it finishes (the next train does not land before it succeeds).`;
}

/**
 * @param {{branch: string, workflow: string | null, healthcheckUrl: string | null, timeoutMinutes: number}} deploy
 * @returns {Promise<string>}
 */
async function deployBranch(deploy) {
  const { repo, config } = ctx;
  const { branch } = deploy;
  const pushed = pushDeployBranch(deploy);
  if (!pushed.ok) return pushed.message;
  const main = pushed.sha;
  log(`Waiting for the deploy`);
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

/**
 * One tick. Whenever this tick closes the train (voided, dropped, landed), the next train is assembled right away in the same tick instead of waiting for the next one.
 * @param {{dryRun: boolean, deploy: boolean, bisect: boolean, simulate: readonly number[]}} opts @returns {Promise<number>}
 */
async function tick(opts) {
  const outcome = await tickOnce(opts);
  if (outcome.rebuild && !opts.dryRun) {
    log('The train was closed; assembling the next one in this same tick');
    buildTrain(opts, null);
  }
  return outcome.code;
}

/** @param {{dryRun: boolean, deploy: boolean, bisect: boolean, simulate: readonly number[]}} opts @returns {Promise<{code: number, rebuild: boolean}>} */
async function tickOnce(opts) {
  if (ctx.config.deploy?.pipeline && !opts.dryRun) refreshDeploy();
  const train = findOpenTrain();
  if (!train) {
    buildTrain(opts, null);
    return { code: 0, rebuild: false };
  }
  const trusted = trustedMeta(train);
  if ('problem' in trusted) {
    log(`Meta of train #${train.number} is not trustworthy; not landing: ${trusted.problem}. Voiding this train; the next tick reassembles.`);
    if (!opts.dryRun) closeTrain(train, `Meta is not trustworthy (${trusted.problem}); voided, the next tick reassembles.`);
    return { code: 0, rebuild: true };
  }
  const meta = trusted.meta;
  const checks = prChecks(train.number);
  const state = summarizeChecks(checks);
  log(`train #${train.number} (${meta.members.map(m => `#${m.number}`).join(' ')}) CI: ${state}`);

  if (state === 'pending') {
    // If members change while CI runs, void early instead of wasting the run.
    const changed = changedMembers(withHeadOverrides(meta.members, landingHeads()), listMembers(), new Set(), ctx.config.base, ctx.config.failedLabel);
    if (changed.length > 0 && !opts.dryRun) {
      closeTrain(train, `Members ${changed.map(m => `#${m.number}`).join(' ')} changed; the next tick reassembles.`);
      return { code: 0, rebuild: true };
    }
    return { code: 0, rebuild: false };
  }
  const verdict = ctx.config.watchdog ? trainWatchdog(checks) : { kind: 'ok' };
  if (state === 'success') {
    if (verdict.kind === 'green-idle') {
      log(renderWatchdogWarning(verdict, ctx.config.greenIdleMinutes));
      const gate = ctx.config.deploy?.pipeline ? deployGateVerdict(loadDeploy()) : 'open';
      if (!opts.dryRun) watchdogComment(train, 'green', renderGreenWatchdogComment(verdict.minutes, gate));
    }
    const landed = await landTrain(train, meta, opts);
    return { code: 0, rebuild: landed !== 'dry' && landed !== 'blocked' };
  }

  const failed = checks.filter(c => c.bucket === 'fail' || c.bucket === 'cancel');
  log(`Failed jobs:\n${failed.map(c => `  - ${c.name}: ${c.link}`).join('\n')}`);
  if (verdict.kind === 'red-idle') {
    log(renderWatchdogWarning(verdict, ctx.config.redIdleMinutes));
    if (!opts.dryRun)
      watchdogComment(train, 'red', `🚂 Watchdog: this train's CI has been red for ${verdict.minutes} minutes with no drop or bisect. The integrator needs to attribute the failure (\`drop\`) or run \`run --bisect\`.`);
  }
  if (meta.members.length === 1) {
    if (!opts.dryRun) {
      dropMember(meta.members[0].number, `Train #${train.number} CI failed (${failed.map(c => c.name).join(', ')}); this was the only member on the train.`, { sha: meta.members[0].sha });
      closeTrain(train, 'CI failed; the only member was removed.');
      return { code: 0, rebuild: true };
    }
    return { code: 0, rebuild: false };
  }
  if (opts.bisect) {
    const half = firstHalf(meta.members).map(m => m.number);
    log(`--bisect: closing this train and reassembling with only the first half ${half.map(n => `#${n}`).join(' ')}`);
    if (!opts.dryRun) {
      closeTrain(train, `CI failed and the log does not say who is at fault; bisecting: first ride with only ${half.map(n => `#${n}`).join(' ')}.`);
      buildTrain(opts, half);
    }
    return { code: 0, rebuild: false };
  }
  log('Read the log above to decide which PR is responsible and remove it with `drop <PR> --reason` (this closes the train), then run `run` again at once (it assembles the next train). If you cannot tell, use `run --bisect`.');
  return { code: 2, rebuild: false };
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

/** @param {boolean} [soft] return null instead of throwing when another integrator holds the lock @returns {(() => void) | null} */
function acquireLock(soft = false) {
  const { lockFile } = ctx;
  if (existsSync(lockFile)) {
    const pid = Number(readFileSync(lockFile, 'utf8'));
    if (pid && succeeds('kill', ['-0', String(pid)])) {
      if (soft) return null;
      throw new Error(`Another integrator (pid ${pid}) is running; wait for it to finish and run this again`);
    }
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
    const release = acquireLock(true);
    if (!release) {
      log('Another integrator run holds the lock; nothing to do in this tick');
      return 0;
    }
    try {
      return await tick(args);
    } finally {
      release();
    }
  }
  if (args.command === 'deploy-ack') {
    // A failed background deploy blocks the next landing; after a human handled it, clear the record.
    init();
    const release = /** @type {() => void} */ (acquireLock());
    try {
      const record = loadDeploy();
      if (record?.status === 'pending') {
        const text = `deploy-ack refused: the ${record.branch} deploy of ${record.sha.slice(0, 9)} is still pending; acknowledge only a failed one`;
        appendFileSync(ctx.checkLogFile, `[${new Date().toISOString()}] ${text}\n`);
        throw new Error(text);
      }
      if (record?.status === 'success') {
        log('The last deploy succeeded; nothing to acknowledge');
        return 0;
      }
      appendFileSync(ctx.checkLogFile, `[${new Date().toISOString()}] deploy-ack cleared ${record ? `${record.branch} ${record.sha}` : 'nothing'}\n`);
      rmSync(ctx.deployFile, { force: true });
      log(record ? `Cleared the ${record.status} deploy record (${record.branch} ${record.sha.slice(0, 9)}); landing is no longer blocked by it` : 'No deploy record');
      return 0;
    } finally {
      release();
    }
  }
  if (args.command === 'drop') {
    if (!isPrNumber(args.dropNumber) || !args.reason) throw new Error('Usage: drop <PR> --reason "<reason>" [--files a,b]');
    init();
    const release = /** @type {() => void} */ (acquireLock());
    try {
      drop(args.dropNumber, args.reason, args.files);
    } finally {
      release();
    }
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
    process.stderr.write(`[merge-train] ${sanitizeText(error instanceof Error ? error.message : String(error), Infinity)}\n`);
    process.exit(1);
  },
);
