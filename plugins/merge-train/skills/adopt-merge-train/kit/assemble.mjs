// merge-train/assemble.mjs: build the train workspace (merge the members one by one and run the assemble checks after each).
// Needs git and Node only (no gh), so assemble.test.mjs can exercise it in a scratch repo. Called by train.mjs.
//
// Checks never run in the integrator's work tree. For each run the train tip is exported with `git archive` into a scratch directory without `.git`,
// the check scripts are copied from the base branch (never from the train), and they run there with a minimal environment and, where available, an OS sandbox.
import { execFileSync, spawnSync } from 'node:child_process';
import { existsSync, lstatSync, mkdirSync, mkdtempSync, readdirSync, realpathSync, rmSync, unlinkSync, writeFileSync } from 'node:fs';
import { homedir, tmpdir } from 'node:os';
import path from 'node:path';
import { parseCheckCommand, sanitizeText, scanScriptImports, summarizeOutput } from './lib.mjs';

/** Prefix for every git call the integrator makes: no hooks and no fsmonitor program from repo config. */
export const GIT_SAFE = Object.freeze(['-c', 'core.hooksPath=/dev/null', '-c', 'core.fsmonitor=false']);
export const NO_HOOKS = GIT_SAFE;

/** The only variable a check inherits besides PATH; `HOME` and `TMPDIR` are replaced with scratch directories. */
const ENV_ALLOWLIST = ['LANG'];
/** Credentials a check must never read, even though it runs as the integrator's user (macOS sandbox only). */
const SECRET_DIRS = ['.config/gh', '.ssh', '.gnupg', '.aws', 'Library/Keychains'];
const SANDBOX_EXEC = '/usr/bin/sandbox-exec';

/** @param {string} workDir @param {readonly string[]} args @returns {string} */
function git(workDir, args) {
  return execFileSync('git', [...GIT_SAFE, '-C', workDir, ...args], { encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'], maxBuffer: 64 * 1024 * 1024 }).trim();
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

/** Whether `sandbox-exec` exists and can be applied here (it cannot inside another sandbox). @returns {boolean} */
export function detectSandbox() {
  if (process.platform !== 'darwin' || !existsSync(SANDBOX_EXEC)) return false;
  return spawnSync(SANDBOX_EXEC, ['-p', '(version 1)(allow default)', '/usr/bin/true'], { stdio: 'ignore' }).status === 0;
}

/**
 * macOS sandbox profile: no network; no reads anywhere in the home directory except the scratch root and the running node's install;
 * never the credential directories; writes only below `root` (and /dev/null). Later rules win in SBPL, so the allows come after the home deny.
 * @param {string} root @returns {string}
 */
export function sandboxProfile(root) {
  const home = realpathSync(homedir());
  const nodePrefix = path.dirname(path.dirname(realpathSync(process.execPath)));
  const secrets = SECRET_DIRS.map(dir => `(subpath ${sbString(path.join(home, dir))})`).join(' ');
  return '(version 1)(allow default)(deny network*)' +
    `(deny file-read* (subpath ${sbString(home)}))` +
    `(allow file-read* (subpath ${sbString(root)}) (subpath ${sbString(nodePrefix)}))` +
    `(deny file-read* ${secrets})` +
    `(deny file-write*)(allow file-write* (subpath ${sbString(root)}) (literal "/dev/null") (literal "/dev/tty"))`;
}

/** SBPL string literal. @param {string} value @returns {string} */
function sbString(value) {
  return `"${value.replace(/\\/g, '\\\\').replace(/"/g, '\\"')}"`;
}

/**
 * Remove every symlink in the exported tree whose target is outside it (or does not exist), so a PR cannot point a file a check reads
 * at the integrator's home (`registered.ts -> ~/.ssh/id_ed25519`) and get it echoed into a comment. Returns the removed paths, relative.
 * @param {string} treeDir @returns {string[]}
 */
export function removeEscapingSymlinks(treeDir) {
  const root = realpathSync(treeDir);
  /** @type {string[]} */
  const removed = [];
  /** @param {string} dir */
  const walk = dir => {
    for (const entry of readdirSync(dir)) {
      const full = path.join(dir, entry);
      const stat = lstatSync(full);
      if (stat.isSymbolicLink()) {
        let target = '';
        try { target = realpathSync(full); } catch { target = ''; }
        if (target !== root && !target.startsWith(root + path.sep)) {
          unlinkSync(full);
          removed.push(path.relative(root, full));
        }
      } else if (stat.isDirectory()) {
        walk(full);
      }
    }
  };
  walk(root);
  return removed;
}

/**
 * Run the check commands in order, stopping at the first failure. Each command must be `node <relative .mjs> [args]` (see `parseCheckCommand`).
 * - The script is read with `git show <scriptRef>:<path>` (the base branch), scanned (`scanScriptImports`) and copied to a scratch directory, so a PR that edits it changes nothing.
 * - The data under test is `git archive <treeRef>` extracted into a scratch directory without `.git`; that is the cwd and `MERGE_TRAIN_TREE`. The integrator's work tree and git dir are not reachable by path.
 * - `spawn`, `shell: false`, a timeout, and an environment of only PATH (node's directory, /usr/bin, /bin), LANG, a scratch HOME and TMPDIR, `MERGE_TRAIN_TREE` and `MERGE_TRAIN_BASE`.
 * - Symlinks in the export that point outside it (or nowhere) are removed before any check runs (see `removeEscapingSymlinks`).
 * - With `sandbox` (see `detectSandbox`) the process also has no network, cannot read anything in the home directory except the scratch root and node's own install (never ~/.config/gh, ~/.ssh, ~/.gnupg, ~/.aws or ~/Library/Keychains), and can write only inside the scratch directory.
 * Returned `output` is a short, sanitized excerpt for a PR comment; `fullOutput` is for the local log only.
 * @param {{repoDir: string, treeRef: string, scriptRef: string, commands: readonly string[], timeoutMs: number, sandbox?: boolean, env?: Record<string, string>}} opts
 * @returns {{ok: true} | {ok: false, command: string, output: string, fullOutput: string, timedOut: boolean}}
 */
export function runChecks({ repoDir, treeRef, scriptRef, commands, timeoutMs, sandbox = false, env = {} }) {
  if (commands.length === 0) return { ok: true };
  const root = realpathSync(mkdtempSync(path.join(tmpdir(), 'merge-train-check-')));
  const fail = (command, text, timedOut = false) => ({ ok: false, command, output: summarizeOutput(text), fullOutput: String(text).slice(0, 200000), timedOut });
  try {
    const treeDir = path.join(root, 'tree');
    const scriptsDir = path.join(root, 'scripts');
    const homeDir = path.join(root, 'home');
    const tmpDir = path.join(root, 'tmp');
    for (const dir of [treeDir, scriptsDir, homeDir, tmpDir]) mkdirSync(dir);
    const tarFile = path.join(root, 'tree.tar');
    git(repoDir, ['archive', '--format=tar', '-o', tarFile, treeRef]);
    execFileSync('tar', ['-x', '-f', tarFile, '-C', treeDir], { stdio: 'ignore' });
    rmSync(tarFile);
    const escaping = removeEscapingSymlinks(treeDir);
    // PATH is the directory of the running node plus the system dirs: no Homebrew, so no gh, and no git credential helper beyond Apple's own.
    const baseEnv = {
      PATH: `${path.dirname(process.execPath)}:/usr/bin:/bin`,
      ...Object.fromEntries(ENV_ALLOWLIST.filter(k => process.env[k] !== undefined).map(k => [k, /** @type {string} */ (process.env[k])])),
    };
    for (const command of commands) {
      let parsed;
      try {
        parsed = parseCheckCommand(command);
      } catch (error) {
        return fail(command, error instanceof Error ? error.message : String(error));
      }
      let source;
      try {
        source = execFileSync('git', [...GIT_SAFE, '-C', repoDir, 'show', `${scriptRef}:${parsed.script}`], { encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'], maxBuffer: 8 * 1024 * 1024 });
      } catch {
        return fail(command, `check script ${parsed.script} does not exist on the base branch (checks are read from the base, never from a PR)`);
      }
      const scan = scanScriptImports(source);
      if (!scan.ok) return fail(command, `check script ${parsed.script} refused: it ${scan.reason}; checks must be self-contained and import only Node built-ins`);
      const scriptPath = path.join(scriptsDir, parsed.script);
      mkdirSync(path.dirname(scriptPath), { recursive: true });
      writeFileSync(scriptPath, source);
      const childEnv = { ...baseEnv, ...env, HOME: homeDir, TMPDIR: tmpDir, MERGE_TRAIN_TREE: treeDir };
      const [file, args] = sandbox
        ? [SANDBOX_EXEC, ['-p', sandboxProfile(root), process.execPath, scriptPath, ...parsed.args]]
        : [process.execPath, [scriptPath, ...parsed.args]];
      const result = spawnSync(file, args, {
        cwd: treeDir,
        shell: false,
        encoding: 'utf8',
        timeout: timeoutMs,
        killSignal: 'SIGKILL',
        maxBuffer: 8 * 1024 * 1024,
        stdio: ['ignore', 'pipe', 'pipe'],
        env: childEnv,
      });
      if (result.error === undefined && result.status === 0) continue;
      const timedOut = result.error !== undefined && /** @type {NodeJS.ErrnoException} */ (result.error).code === 'ETIMEDOUT';
      const reason = timedOut
        ? `timed out after ${Math.round(timeoutMs / 1000)}s`
        : result.error
          ? `could not run: ${result.error.message}`
          : `exited with ${result.status ?? `signal ${result.signal}`}`;
      return fail(command, `${reason}\n${result.stdout ?? ''}${result.stderr ?? ''}`, timedOut);
    }
    return escaping.length > 0 ? { ok: true, removedSymlinks: escaping } : { ok: true };
  } finally {
    rmSync(root, { recursive: true, force: true });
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
 * Checks run on an export of the train tip, with scripts from `base` (see `runChecks`); `fullLog` receives the complete output of every failed check.
 * @param {{workDir: string, base: string, riders: readonly Rider[], commands?: readonly string[], timeoutMs?: number, log?: (msg: string) => void, fullLog?: (text: string) => void, sandbox?: boolean}} opts
 * @returns {{boarded: {number: number, sha: string}[], conflicted: {number: number, files: string[]}[], broken: (Rider & CheckFailure)[], deferred: (Rider & CheckFailure & {blockedBy: number[]})[], baseBroken: CheckFailure | null}}
 */
export function assembleMembers({ workDir, base, riders, commands = [], timeoutMs = 60 * 1000, log = () => {}, fullLog = () => {}, sandbox = detectSandbox() }) {
  const boarded = [];
  const conflicted = [];
  const broken = [];
  const deferred = [];
  let baseBroken = null;
  let active = commands.length > 0;
  /** @type {boolean | undefined} */
  let baseHealthy;
  if (active) log(sandbox ? 'Assemble checks run inside sandbox-exec (no network, writes only to a scratch directory)' : 'sandbox-exec is not available; assemble checks run without an OS sandbox (scrubbed environment and a scratch copy of the tree only)');
  const check = () => {
    const result = runChecks({ repoDir: workDir, treeRef: 'HEAD', scriptRef: base, commands, timeoutMs, sandbox, env: { MERGE_TRAIN_BASE: base } });
    if (!result.ok) fullLog(`check \`${result.command}\` failed:\n${result.fullOutput}\n`);
    if (result.ok && result.removedSymlinks) log(`Removed ${result.removedSymlinks.length} symlink(s) pointing outside the exported tree before the checks: ${result.removedSymlinks.slice(0, 5).map(p => sanitizeText(p, 120)).join(', ')}`);
    return result;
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
