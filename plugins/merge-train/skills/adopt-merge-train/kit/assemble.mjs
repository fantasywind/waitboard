// merge-train/assemble.mjs: build the train workspace (merge the members one by one and run the assemble checks after each).
// Needs git and Node only (no gh), so assemble.test.mjs can exercise it in a scratch repo. Called by train.mjs.
import { execFileSync, spawnSync } from 'node:child_process';
import { mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import path from 'node:path';
import { sanitizeText, splitCommand, summarizeOutput } from './lib.mjs';

export const NO_HOOKS = ['-c', 'core.hooksPath=/dev/null'];

/** Environment variables a check may see. Everything else (tokens, cloud credentials, ...) is withheld. */
const ENV_ALLOWLIST = ['PATH', 'LANG', 'LC_ALL', 'LC_CTYPE', 'TERM', 'TMPDIR', 'SYSTEMROOT'];

/** @param {string} workDir @param {readonly string[]} args @returns {string} */
function git(workDir, args) {
  return execFileSync('git', [...NO_HOOKS, '-C', workDir, ...args], { encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'], maxBuffer: 64 * 1024 * 1024 }).trim();
}

/** @param {string} workDir @param {readonly string[]} args @returns {boolean} */
function gitOk(workDir, args) {
  try {
    git(workDir, args);
    return true;
  } catch {
    return false;
  }
}

/** @param {string} workDir @param {string} sha @returns {void} */
function resetTo(workDir, sha) {
  git(workDir, ['reset', '--hard', '--quiet', sha]);
  git(workDir, ['clean', '-fdxq']);
}

/**
 * Run the check commands in `workDir`, in order, stopping at the first failure.
 * Each command is split into argv and started with `spawn` semantics and `shell: false` (see `splitCommand`), under a timeout, with a scrubbed
 * environment (allowlisted variables plus an empty scratch HOME). This limits accidents; it is not a sandbox (see "Trust boundary" in README).
 * @param {{workDir: string, commands: readonly string[], timeoutMs: number, env?: Record<string, string>}} opts
 * @returns {{ok: true} | {ok: false, command: string, output: string, timedOut: boolean}}
 */
export function runChecks({ workDir, commands, timeoutMs, env = {} }) {
  const scratchHome = mkdtempSync(path.join(tmpdir(), 'merge-train-home-'));
  try {
    const baseEnv = Object.fromEntries(ENV_ALLOWLIST.filter(k => process.env[k] !== undefined).map(k => [k, /** @type {string} */ (process.env[k])]));
    for (const command of commands) {
      const [file, ...args] = splitCommand(command);
      const result = spawnSync(file, args, {
        cwd: workDir,
        shell: false,
        encoding: 'utf8',
        timeout: timeoutMs,
        killSignal: 'SIGKILL',
        maxBuffer: 8 * 1024 * 1024,
        stdio: ['ignore', 'pipe', 'pipe'],
        env: { ...baseEnv, ...env, HOME: scratchHome, CI: '1' },
      });
      if (result.error === undefined && result.status === 0) continue;
      const timedOut = result.error !== undefined && /** @type {NodeJS.ErrnoException} */ (result.error).code === 'ETIMEDOUT';
      const reason = timedOut
        ? `timed out after ${Math.round(timeoutMs / 1000)}s`
        : result.error
          ? `could not run: ${result.error.message}`
          : `exited with ${result.status ?? `signal ${result.signal}`}`;
      return { ok: false, command, output: summarizeOutput(`${reason}\n${result.stdout ?? ''}${result.stderr ?? ''}`), timedOut };
    }
    return { ok: true };
  } finally {
    rmSync(scratchHome, { recursive: true, force: true });
  }
}

/**
 * Merge one member into the work tree (a merge commit, no hooks). On conflict the merge is aborted.
 * @param {string} workDir @param {{number: number, sha: string, title?: string}} member
 * @returns {{ok: true} | {ok: false, files: string[]}}
 */
export function mergeMember(workDir, member) {
  const message = `train: merge #${member.number} ${sanitizeText(member.title ?? '', 120)}`.trim();
  if (gitOk(workDir, ['merge', '--no-ff', '--no-edit', '-m', message, member.sha])) return { ok: true };
  let files = '';
  try {
    files = git(workDir, ['diff', '--name-only', '--diff-filter=U']);
  } catch {
    // keep the empty list
  }
  gitOk(workDir, ['merge', '--abort']);
  return { ok: false, files: files.split('\n').filter(Boolean) };
}

/**
 * @typedef {{number: number, sha: string, title?: string}} Rider
 * @typedef {{command: string, output: string, timedOut: boolean}} CheckFailure
 */

/**
 * Merge the riders (already in PR-number order) into the work tree, which must be checked out at `base`, and run the assemble checks after each one.
 * A member whose check fails is judged alone: when `base + member` also fails it is `broken` (its own fault); when it passes alone it is `deferred`
 * (only fails together with the members already on board). Either way the work tree is reset to the state before the member.
 * With no commands this is a plain merge loop, identical to v0.2.x behaviour.
 * If the checks already fail on `base` itself they cannot judge anyone: checks are switched off for the rest of the round and `baseBroken` says why.
 * @param {{workDir: string, base: string, riders: readonly Rider[], commands?: readonly string[], timeoutMs?: number, log?: (msg: string) => void}} opts
 * @returns {{boarded: {number: number, sha: string}[], conflicted: {number: number, files: string[]}[], broken: (Rider & CheckFailure)[], deferred: (Rider & CheckFailure & {blockedBy: number[]})[], baseBroken: CheckFailure | null}}
 */
export function assembleMembers({ workDir, base, riders, commands = [], timeoutMs = 60 * 1000, log = () => {} }) {
  const boarded = [];
  const conflicted = [];
  const broken = [];
  const deferred = [];
  let baseBroken = null;
  let active = commands.length > 0;
  /** @type {boolean | undefined} */
  let baseHealthy;
  const check = () => {
    try {
      return runChecks({ workDir, commands, timeoutMs, env: { MERGE_TRAIN_BASE: base } });
    } finally {
      git(workDir, ['clean', '-fdxq']);
    }
  };

  for (const rider of riders) {
    const before = git(workDir, ['rev-parse', 'HEAD']);
    const merged = mergeMember(workDir, rider);
    if (!merged.ok) {
      conflicted.push({ number: rider.number, files: merged.files });
      continue;
    }
    const entry = { number: rider.number, sha: rider.sha };
    if (!active) {
      boarded.push(entry);
      continue;
    }
    const combined = check();
    if (combined.ok) {
      boarded.push(entry);
      continue;
    }
    log(`#${rider.number} fails the assemble check \`${combined.command}\` on the train; judging it alone`);
    resetTo(workDir, before);
    /** @type {{ok: true} | ({ok: false} & CheckFailure)} */
    let alone = combined;
    if (before !== base) {
      resetTo(workDir, base);
      const aloneMerge = mergeMember(workDir, rider);
      if (!aloneMerge.ok) {
        resetTo(workDir, before);
        conflicted.push({ number: rider.number, files: aloneMerge.files });
        continue;
      }
      alone = check();
      resetTo(workDir, before);
    }
    if (alone.ok) {
      deferred.push({ ...rider, command: combined.command, output: combined.output, timedOut: combined.timedOut, blockedBy: boarded.map(b => b.number) });
      continue;
    }
    if (baseHealthy === undefined) {
      resetTo(workDir, base);
      const onBase = check();
      baseHealthy = onBase.ok;
      if (!onBase.ok) baseBroken = onBase;
      resetTo(workDir, before);
    }
    if (!baseHealthy) {
      log(`The assemble checks also fail on ${base.slice(0, 9)} itself; checks are skipped for the rest of this round`);
      active = false;
      mergeMember(workDir, rider);
      boarded.push(entry);
      continue;
    }
    broken.push({ ...rider, command: alone.command, output: alone.output, timedOut: alone.timedOut });
  }
  return { boarded, conflicted, broken, deferred, baseBroken };
}
