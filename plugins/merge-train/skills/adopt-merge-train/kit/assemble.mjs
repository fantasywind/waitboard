// merge-train/assemble.mjs: build the train workspace (merge the members one by one and run the assemble checks after each).
// Needs git and Node only (no gh), so assemble.test.mjs can exercise it in a scratch repo. Called by train.mjs.
//
// Checks never run in the integrator's work tree. For each run the train tip is exported with `git archive` into a scratch directory without `.git`,
// the check scripts are copied from the base branch (never from the train), and they run there with a minimal environment and, where available, an OS sandbox.
import { execFileSync, spawnSync } from 'node:child_process';
import { existsSync, lstatSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, realpathSync, rmSync, unlinkSync, writeFileSync } from 'node:fs';
import { homedir, tmpdir } from 'node:os';
import path from 'node:path';
import { autoResolveSubject, checkRecomputedLock, classifyConflictFiles, parseCheckCommand, resolveConflictMarkers, sanitizeText, scanScriptImports, summarizeOutput, validateIdentity } from './lib.mjs';

/** Prefix for every git call the integrator makes: no hooks and no fsmonitor program from repo config. */
export const GIT_SAFE = Object.freeze(['-c', 'core.hooksPath=/dev/null', '-c', 'core.fsmonitor=false', '-c', 'commit.gpgsign=false', '-c', 'tag.gpgsign=false']);
export const NO_HOOKS = GIT_SAFE;

/** The only variable a check inherits besides PATH; `HOME` and `TMPDIR` are replaced with scratch directories. */
const ENV_ALLOWLIST = ['LANG'];
/** Credentials a check must never read, even though it runs as the integrator's user (macOS sandbox only). */
const SECRET_DIRS = ['.config/gh', '.ssh', '.gnupg', '.aws', 'Library/Keychains'];
const SANDBOX_EXEC = '/usr/bin/sandbox-exec';

/**
 * Environment that pins author and committer of every commit git makes to the integrator, whatever the repo or global git config says.
 * Throws when there is no identity: the integrator never falls back to the git config of the machine it runs on.
 * @param {{name: string, email: string} | null | undefined} identity @returns {Record<string, string>}
 */
export function identityEnv(identity) {
  if (!identity) throw new Error('No integrator git identity: set integratorIdentity in .github/merge-train.json or make `gh api user` available; refusing to commit with the git config of this machine');
  const { name, email } = validateIdentity(identity, 'integrator identity');
  return { GIT_AUTHOR_NAME: name, GIT_AUTHOR_EMAIL: email, GIT_COMMITTER_NAME: name, GIT_COMMITTER_EMAIL: email };
}

/** @param {string} workDir @param {readonly string[]} args @param {Record<string, string>} [env] extra environment (the identity, for calls that commit) @returns {string} */
function git(workDir, args, env = {}) {
  return execFileSync('git', [...GIT_SAFE, '-C', workDir, ...args], { encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'], maxBuffer: 64 * 1024 * 1024, env: { ...process.env, ...env } }).trim();
}

/** @param {string} workDir @param {readonly string[]} args @param {Record<string, string>} [env] @returns {boolean} */
function gitOk(workDir, args, env = {}) {
  try {
    git(workDir, args, env);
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
 * `network: true` keeps the network (pnpm needs the registry); `extraRead` adds read-only subpaths (the pnpm install).
 * Only the programs in `exec` may be started (default: this node); the integrator's real TMPDIR is unreadable (the scratch root inside it stays readable); the keychain / securityd services cannot be looked up.
 * @param {string} root @param {{network?: boolean, extraRead?: readonly string[]}} [options] @returns {string}
 */
export function sandboxProfile(root, { network = false, extraRead = [], exec = [realpathSync(process.execPath)] } = {}) {
  const home = realpathSync(homedir());
  const nodePrefix = path.dirname(path.dirname(realpathSync(process.execPath)));
  const secrets = SECRET_DIRS.map(dir => `(subpath ${sbString(path.join(home, dir))})`).join(' ');
  return `(version 1)(allow default)${network ? '' : '(deny network*)'}` +
    `(deny file-read* (subpath ${sbString(home)}))` +
    `(deny file-read-data (subpath ${sbString(realpathSync(tmpdir()))}))` +
    `(allow file-read* file-read-data (subpath ${sbString(root)}) (subpath ${sbString(nodePrefix)}) ${extraRead.map(dir => `(subpath ${sbString(dir)})`).join(' ')})` +
    `(deny file-read* ${secrets})` +
    `(deny file-write*)(allow file-write* (subpath ${sbString(root)}) (literal "/dev/null") (literal "/dev/tty"))` +
    '(deny mach-lookup (global-name "com.apple.SecurityServer") (global-name "com.apple.securityd") (global-name "com.apple.secd") (global-name "com.apple.security.agent") (global-name-prefix "com.apple.security.keychain"))' +
    `(deny process-exec*)(allow process-exec* ${exec.map(bin => `(literal ${sbString(bin)})`).join(' ')})`;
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

/** Extra `git merge` option that makes conflict blocks carry the base section, which the union strategies need to prove a block is a pure addition. */
const DIFF3 = Object.freeze(['-c', 'merge.conflictstyle=diff3']);

/** @param {string} workDir @returns {string[]} files with unresolved conflicts */
function unmergedFiles(workDir) {
  try {
    return git(workDir, ['diff', '--name-only', '--diff-filter=U']).split('\n').filter(Boolean);
  } catch {
    return [];
  }
}

/** @returns {string | null} real path of the `pnpm` found on the integrator's PATH (resolved once per call; the child never searches PATH for it) */
export function findPnpm() {
  for (const dir of (process.env.PATH ?? '').split(path.delimiter).filter(Boolean)) {
    const candidate = path.join(dir, 'pnpm');
    try {
      if (existsSync(candidate)) return realpathSync(candidate);
    } catch {
      // try the next entry
    }
  }
  return null;
}

/**
 * Directories the sandboxed pnpm may read: its install prefix (`<bin>/..`), but never HOME itself, an ancestor of it or a direct child of it (so `~/Library/pnpm` gets only
 * its real directory, never `~/Library`); when the prefix is too broad only the directory of the binary is granted, and when even that is too broad, nothing.
 * @param {string} pnpmBin real path of pnpm @param {string} home real path of the home directory @returns {string[]}
 */
export function pnpmReadDirs(pnpmBin, home) {
  const tooBroad = dir => dir === home || home.startsWith(dir + path.sep) || path.dirname(dir) === home || dir === path.sep;
  const prefix = path.dirname(path.dirname(pnpmBin));
  if (!tooBroad(prefix)) return [prefix];
  const own = path.dirname(pnpmBin);
  return tooBroad(own) ? [] : [own];
}

/**
 * Environment of the pnpm child: a scratch HOME/TMPDIR under `root`, PATH of only node, the pnpm install and the system dirs, no user or global npm config, a fixed public registry.
 * Nothing of the integrator's environment (tokens, ssh agent, `~/.npmrc`) passes.
 * @param {string} root @param {string} pnpmBin @returns {Record<string, string>}
 */
export function pnpmEnv(root, pnpmBin) {
  return {
    PATH: [path.dirname(process.execPath), path.dirname(pnpmBin), '/usr/bin', '/bin'].join(':'),
    HOME: path.join(root, 'home'),
    TMPDIR: path.join(root, 'tmp'),
    XDG_CONFIG_HOME: path.join(root, 'home', '.config'),
    LANG: process.env.LANG ?? 'C',
    CI: '1',
    npm_config_userconfig: '/dev/null',
    npm_config_globalconfig: '/dev/null',
    npm_config_registry: 'https://registry.npmjs.org/',
    GIT_CONFIG_NOSYSTEM: '1',
    GIT_CONFIG_GLOBAL: '/dev/null',
    GIT_TERMINAL_PROMPT: '0',
  };
}

/**
 * Runs pnpm for the `lockfile-pnpm` strategy in `treeDir`, a scratch export of the merged tree (never the integrator's work tree), with `pnpmEnv`, the pnpm binary
 * found once on the integrator's PATH, and, where available, the OS sandbox (no reads in the home directory except the scratch root, node and pnpm, never the credential
 * directories; writes only in the scratch root; the network stays because pnpm needs the registry). The scratch root is the parent of `treeDir`.
 * @param {string} treeDir @param {readonly string[]} args @returns {{ok: boolean, output: string}}
 */
export function runPnpm(treeDir, args) {
  const pnpmBin = findPnpm();
  if (!pnpmBin) return { ok: false, output: 'pnpm was not found on PATH' };
  if (!detectSandbox()) return { ok: false, output: 'lockfile-pnpm needs the OS sandbox (macOS sandbox-exec), which is not available here; the member is not auto-resolved' };
  const root = realpathSync(path.dirname(treeDir));
  const file = SANDBOX_EXEC;
  const argv = ['-p', sandboxProfile(root, { network: true, extraRead: pnpmReadDirs(pnpmBin, realpathSync(homedir())), exec: [realpathSync(process.execPath), pnpmBin, '/usr/bin/env'] }), pnpmBin, ...args];
  const result = spawnSync(file, argv, {
    cwd: treeDir,
    shell: false,
    encoding: 'utf8',
    timeout: 10 * 60 * 1000,
    killSignal: 'SIGKILL',
    maxBuffer: 16 * 1024 * 1024,
    stdio: ['ignore', 'pipe', 'pipe'],
    env: pnpmEnv(root, pnpmBin),
  });
  return { ok: result.error === undefined && result.status === 0, output: summarizeOutput(`${result.error ? result.error.message : ''}${result.stdout ?? ''}${result.stderr ?? ''}`) };
}

/** `pnpm install --lockfile-only` flags shared by the recompute and the frozen verification: no scripts, no pnpmfile, no package-manager version switching. */
const PNPM_FLAGS = Object.freeze(['--lockfile-only', '--ignore-scripts', '--ignore-pnpmfile', '--config.manage-package-manager-versions=false']);

/** Files and fields that make pnpm run or fetch something other than "recompute from the manifests"; a member that touches them is never auto-resolved. */
const PNPM_CONFIG_FILE = /(^|\/)(\.npmrc|pnpm-workspace\.yaml|\.pnpmfile[^/]*|package\.(yaml|json5))$|(^|\/)patches\//i;

const SPEC_SECTIONS = Object.freeze(['dependencies', 'devDependencies', 'optionalDependencies', 'peerDependencies', 'overrides', 'resolutions']);

/** A version spec that resolves from the registry (a range, a tag, an `npm:` alias) or inside the workspace; everything else (git, http, file, link, github, `user/repo`, paths) is not. @param {unknown} spec @returns {boolean} */
export function isRegistrySpec(spec) {
  if (typeof spec !== 'string') return false;
  if (spec.startsWith('workspace:')) {
    const rest = spec.slice('workspace:'.length);
    return rest === '*' || rest === '^' || rest === '~' || (rest !== '' && isStrictRange(rest));
  }
  if (spec.startsWith('catalog:')) {
    const rest = spec.slice('catalog:'.length);
    return rest === '' || (/^[A-Za-z0-9._-]+$/.test(rest) && !rest.startsWith('.'));
  }
  if (spec.startsWith('npm:')) {
    const rest = spec.slice('npm:'.length);
    const at = rest.lastIndexOf('@');
    const name = at > 0 ? rest.slice(0, at) : rest;
    const version = at > 0 ? rest.slice(at + 1) : null;
    return /^(?:@[a-z0-9][a-z0-9._-]*\/)?[a-z0-9][a-z0-9._-]*$/.test(name) && (version === null || isStrictRange(version) || isStrictTag(version));
  }
  return isStrictRange(spec) || isStrictTag(spec);
}

const COMPARATOR = /^(?:<=|>=|<|>|=|\^|~)?v?(?:\d+|[xX*])(?:\.(?:\d+|[xX*])){0,2}(?:-[0-9A-Za-z.-]+)?(?:\+[0-9A-Za-z.-]+)?$/;

/** A conservative semver range: `||`-separated sets of whitespace-separated comparators, or `A - B`; the empty string means any. Nothing that could be a path or tarball name starts with `.`, `/` or `~/`. @param {string} text @returns {boolean} */
export function isStrictRange(text) {
  if (typeof text !== 'string' || text.length > 200) return false;
  return text.split('||').every(part => {
    const tokens = part.trim().split(/\s+/).filter(Boolean);
    if (tokens.length === 0) return true;
    if (tokens.length === 3 && tokens[1] === '-') return COMPARATOR.test(tokens[0]) && COMPARATOR.test(tokens[2]);
    return tokens.every(t => COMPARATOR.test(t));
  });
}

/** A dist-tag: starts with a lowercase letter, only lowercase letters, digits, `.`, `_`, `-`, and never looks like an archive. @param {string} text @returns {boolean} */
export function isStrictTag(text) {
  return typeof text === 'string' && /^[a-z][a-z0-9._-]*$/.test(text) && !/\.(tgz|tar|tar\.gz|zip)$/.test(text);
}

/**
 * The first dependency spec in `now` that is new or changed against `before` and does not resolve from the registry, as `name@spec`; null when there is none.
 * Looks at dependency sections, `overrides`, `resolutions` and `pnpm.overrides`, including nested override objects.
 * @param {any} before @param {any} now @returns {string | null}
 */
export function nonRegistrySpec(before, now) {
  /** @param {any} a @param {any} b @param {string} prefix @returns {string | null} */
  const walk = (a, b, prefix) => {
    if (!b || typeof b !== 'object') return null;
    for (const [name, value] of Object.entries(b)) {
      const old = a && typeof a === 'object' ? a[name] : undefined;
      if (value && typeof value === 'object') {
        const nested = walk(old, value, `${prefix}${name}>`);
        if (nested) return nested;
      } else if (value !== old && !isRegistrySpec(value)) return `${prefix}${name}@${String(value)}`;
    }
    return null;
  };
  for (const key of SPEC_SECTIONS) {
    const hit = walk(before?.[key], now?.[key], '');
    if (hit) return hit;
  }
  return walk(before?.pnpm?.overrides, now?.pnpm?.overrides, '');
}

/**
 * After the export, walk the scratch tree: pnpm config files are removed whatever their case (`.npmrc`, `.pnpmfile*`), and a differently-cased `pnpm-workspace.yaml`
 * (which a case-insensitive file system would read as the real one) refuses the resolution. Returns the refusal reason or null.
 * @param {string} treeDir @returns {string | null}
 */
export function sanitizePnpmTree(treeDir) {
  /** @param {string} dir @returns {string | null} */
  const walk = dir => {
    for (const entry of readdirSync(dir, { withFileTypes: true })) {
      const lower = entry.name.normalize('NFKC').toLowerCase();
      const full = path.join(dir, entry.name);
      if (entry.isDirectory()) {
        if (entry.name === 'node_modules') continue;
        const inner = walk(full);
        if (inner) return inner;
      } else if (lower === '.npmrc' || lower.startsWith('.pnpmfile')) rmSync(full, { force: true });
      else if (lower === 'pnpm-workspace.yaml' && entry.name !== 'pnpm-workspace.yaml') return `${sanitizeText(path.relative(treeDir, full), 120)} is a differently-cased pnpm workspace file`;
    }
    return null;
  };
  return walk(treeDir);
}

/**
 * Why the lockfile must not be recomputed automatically, or null. Compares the merged work tree with `baseRef` (default HEAD): any changed `.npmrc`, `pnpm-workspace.yaml`,
 * `.pnpmfile*` or `patches/` path, or a changed `packageManager` / `pnpm` field in the root package.json.
 * @param {string} workDir @param {string} baseRef @returns {string | null}
 */
export function pnpmConfigChange(workDir, baseRef = 'HEAD') {
  let changed = [];
  try {
    // NUL-separated and unquoted, so unusual file names cannot hide from the match; names are compared case-insensitively and Unicode-normalized.
    changed = git(workDir, ['-c', 'core.quotePath=false', 'diff', '-z', '--name-only', baseRef]).split('\0').filter(Boolean);
  } catch {
    return 'cannot compare with the base';
  }
  const hit = changed.find(f => PNPM_CONFIG_FILE.test(f.normalize('NFKC').toLowerCase()));
  if (hit) return `${sanitizeText(hit, 120)} changed (pnpm configuration is never trusted from a PR)`;
  for (const file of changed.filter(f => path.posix.basename(f).toLowerCase() === 'package.json')) {
    let before = {};
    try {
      before = JSON.parse(git(workDir, ['show', `${baseRef}:${file}`]));
    } catch {
      // a new package.json: every spec counts as new
    }
    let now = {};
    try {
      now = JSON.parse(readFileSync(path.join(workDir, file), 'utf8'));
    } catch {
      return `${sanitizeText(file, 120)} cannot be read`;
    }
    const bad = nonRegistrySpec(before, now);
    if (bad) return `${sanitizeText(file, 120)} adds a non-registry dependency (${sanitizeText(bad, 80)})`;
  }
  try {
    const field = text => {
      const j = JSON.parse(text);
      return JSON.stringify([j.packageManager, j.pnpm]);
    };
    const before = git(workDir, ['show', `${baseRef}:package.json`]);
    const now = readFileSync(path.join(workDir, 'package.json'), 'utf8');
    if (field(before) !== field(now)) return 'the packageManager or pnpm field of package.json changed';
  } catch {
    // no root package.json to compare: nothing to refuse on
  }
  return null;
}

/** Whether `rel` is a regular file below `root` with no symlink anywhere on its path. @param {string} root @param {string} rel @returns {boolean} */
export function regularFileInside(root, rel) {
  const real = realpathSync(root);
  let current = real;
  const parts = rel.split('/');
  for (const [i, part] of parts.entries()) {
    current = path.join(current, part);
    let stat;
    try {
      stat = lstatSync(current);
    } catch {
      return false;
    }
    if (stat.isSymbolicLink()) return false;
    if (i < parts.length - 1 ? !stat.isDirectory() : !stat.isFile()) return false;
  }
  return current.startsWith(real + path.sep);
}

/**
 * Recompute the lockfile of the merged tree in a scratch export and copy only `pnpm-lock.yaml` back. Everything else stays untouched.
 * @param {string} workDir @param {string} file @param {(treeDir: string, args: readonly string[]) => {ok: boolean, output: string}} pnpm @param {string} baseRef
 * @returns {{ok: true} | {ok: false, reason: string}}
 */
function resolveLockfile(workDir, file, pnpm, baseRef, memberSide = 'theirs') {
  const root = realpathSync(workDir);
  const refused = pnpmConfigChange(workDir, baseRef);
  if (refused) return { ok: false, reason: `${file}: ${refused}` };
  if (!regularFileInside(root, file)) return { ok: false, reason: `${file} is not a regular file inside the work tree` };
  if (!gitOk(workDir, ['checkout', '--ours', '--', file])) return { ok: false, reason: `${file}: could not take our version` };
  if (!regularFileInside(root, file)) return { ok: false, reason: `${file} is not a regular file inside the work tree` };
  if (!gitOk(workDir, ['add', '--', file])) return { ok: false, reason: `could not stage ${file}` };
  let tree;
  try {
    tree = git(workDir, ['write-tree']);
  } catch {
    return { ok: false, reason: 'other conflicts are still unresolved' };
  }
  const scratch = realpathSync(mkdtempSync(path.join(tmpdir(), 'merge-train-pnpm-')));
  try {
    const treeDir = path.join(scratch, 'tree');
    for (const dir of [treeDir, path.join(scratch, 'home'), path.join(scratch, 'tmp')]) mkdirSync(dir, { recursive: true });
    const tarFile = path.join(scratch, 'tree.tar');
    git(workDir, ['archive', '--format=tar', '-o', tarFile, tree]);
    execFileSync('tar', ['-x', '-f', tarFile, '-C', treeDir], { stdio: 'ignore' });
    rmSync(tarFile);
    removeEscapingSymlinks(treeDir);
    const dirty = sanitizePnpmTree(treeDir);
    if (dirty) return { ok: false, reason: `${file}: ${dirty}` };
    const recompute = pnpm(treeDir, ['install', ...PNPM_FLAGS]);
    if (!recompute.ok) return { ok: false, reason: `${file}: pnpm install --lockfile-only failed: ${recompute.output}` };
    const verify = pnpm(treeDir, ['install', '--frozen-lockfile', ...PNPM_FLAGS]);
    if (!verify.ok) return { ok: false, reason: `${file}: the recomputed lockfile does not pass --frozen-lockfile: ${verify.output}` };
    if (!regularFileInside(treeDir, file)) return { ok: false, reason: `${file}: the recomputed lockfile is not a regular file` };
    // Self-check against the inputs: the PR's side is `theirs` when a member is merged into the train, `ours` when the base is merged into a member branch.
    let inputs;
    try {
      const mergeBase = git(workDir, ['merge-base', 'HEAD', 'MERGE_HEAD']);
      const ours = git(workDir, ['show', `HEAD:${file}`]);
      const theirs = git(workDir, ['show', `MERGE_HEAD:${file}`]);
      const baseLock = git(workDir, ['show', `${baseRef}:${file}`]);
      inputs = { base: baseLock, other: memberSide === 'theirs' ? ours : theirs, member: memberSide === 'theirs' ? theirs : ours, mergeBase: git(workDir, ['show', `${mergeBase}:${file}`]) };
    } catch {
      return { ok: false, reason: `${file}: cannot read the lockfile of both sides and their merge base, so the recomputed one cannot be checked` };
    }
    const unsafe = checkRecomputedLock({ ...inputs, result: readFileSync(path.join(treeDir, file), 'utf8') });
    if (unsafe) return { ok: false, reason: `${file}: ${unsafe}` };
    writeFileSync(path.join(root, file), readFileSync(path.join(treeDir, file)));
  } finally {
    rmSync(scratch, { recursive: true, force: true });
  }
  return gitOk(workDir, ['add', '--', file]) ? { ok: true } : { ok: false, reason: `could not stage ${file}` };
}

/**
 * Resolve the conflicted files of a merge in progress, by the planned strategies, and stage them. Nothing is committed.
 * - union / union-sorted: only pure additions (see `resolveConflictMarkers`); symlinks and paths outside the work tree are refused.
 * - lockfile-pnpm: recomputed in a scratch export under the sandbox with a scratch HOME (see `runPnpm`), only the lockfile is copied back, and it is verified with `--frozen-lockfile`.
 *   Refused when the member (or the merge) changed pnpm configuration (`pnpmConfigChange`) or the lockfile path involves a symlink.
 *   Conflicted `package.json` files never reach here (they are not whitelistable), so the manifests of both sides merged cleanly.
 * @param {string} workDir @param {readonly {file: string, strategy: string, sortKey?: string, dedupe?: boolean}[]} plan @param {(treeDir: string, args: readonly string[]) => {ok: boolean, output: string}} pnpm @param {string} [baseRef]
 * @returns {{ok: true} | {ok: false, reason: string}}
 */
export function applyResolution(workDir, plan, pnpm = runPnpm, baseRef, takeFrom = null, memberSide = 'theirs') {
  if (typeof baseRef !== 'string' || baseRef === '') throw new Error('applyResolution needs baseRef (the base branch commit the lockfile self-check compares with)');
  const root = realpathSync(workDir);
  if (takeFrom) {
    // Landing re-resolve: every whitelisted file takes the content CI verified (the train tip's), nothing is merged or recomputed, no program runs.
    for (const { file } of plan) {
      if (!regularFileInside(root, file)) return { ok: false, reason: `${file} is not a regular file inside the work tree` };
      let content;
      try {
        content = execFileSync('git', [...GIT_SAFE, '-C', workDir, 'show', `${takeFrom}:${file}`], { encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'], maxBuffer: 64 * 1024 * 1024 });
      } catch {
        return { ok: false, reason: `${file} does not exist on the verified train tip` };
      }
      writeFileSync(path.join(root, file), content);
      if (!gitOk(workDir, ['add', '--', file])) return { ok: false, reason: `could not stage ${file}` };
    }
    const left = unmergedFiles(workDir);
    return left.length === 0 ? { ok: true } : { ok: false, reason: `still conflicted: ${left.join(', ')}` };
  }
  for (const { file, strategy, sortKey, dedupe } of plan.filter(p => p.strategy !== 'lockfile-pnpm')) {
    const full = path.join(root, file);
    if (!full.startsWith(root + path.sep) || !existsSync(full) || lstatSync(full).isSymbolicLink()) return { ok: false, reason: `${file} is not a regular file inside the work tree` };
    const resolved = resolveConflictMarkers(readFileSync(full, 'utf8'), /** @type {'union' | 'union-sorted'} */ (strategy), sortKey, dedupe !== false);
    if (!resolved.ok) return { ok: false, reason: `${file}: ${resolved.reason}` };
    writeFileSync(full, resolved.text);
    if (!gitOk(workDir, ['add', '--', file])) return { ok: false, reason: `could not stage ${file}` };
  }
  for (const { file } of plan.filter(p => p.strategy === 'lockfile-pnpm')) {
    const done = resolveLockfile(workDir, file, pnpm, baseRef, memberSide);
    if (!done.ok) return done;
  }
  const left = unmergedFiles(workDir);
  return left.length === 0 ? { ok: true } : { ok: false, reason: `still conflicted: ${left.join(', ')}` };
}

/**
 * How the unmerged work of a member head and another PR's head relate (both commits must be present locally):
 * - `carries`: the other PR's head is an ancestor of the member's (the member contains all of that PR's commits) and that PR has commits that are not in `base`;
 * - `partial`: the heads share unmerged commits but neither contains the other (a PR cut from the member's parent, or stacked on it and then merged with the base): not the member's doing, never grounds to remove it;
 * - `none`: nothing unmerged is shared (including a member wholly inside the other PR: the other PR is the carrier, and unrelated histories).
 * Throws on any git failure other than "no common ancestor", so the caller can defer the member instead of letting it board unchecked.
 * @param {string} repoDir @param {string} base ref or sha of the base branch @param {string} memberSha @param {string} otherSha @returns {'carries' | 'partial' | 'none'}
 */
export function overlapOf(repoDir, base, memberSha, otherSha) {
  let mergeBase;
  try {
    mergeBase = execFileSync('git', [...GIT_SAFE, '-C', repoDir, 'merge-base', memberSha, otherSha], { encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'] }).trim();
  } catch (error) {
    if (error && typeof error === 'object' && /** @type {{status?: number}} */ (error).status === 1) return 'none'; // exit 1: no common ancestor
    throw error;
  }
  if (mergeBase === memberSha && memberSha !== otherSha) return 'none';
  const shared = git(repoDir, ['rev-list', '--max-count=1', `${base}..${mergeBase}`]) !== '';
  if (!shared) return 'none';
  return mergeBase === otherSha ? 'carries' : 'partial';
}

/** @param {string} repoDir @param {string} base @param {string} memberSha @param {string} otherSha @returns {boolean} whether the member contains every unmerged commit of the other PR */
export function carriesUnmergedCommitsOf(repoDir, base, memberSha, otherSha) {
  return overlapOf(repoDir, base, memberSha, otherSha) === 'carries';
}

/**
 * Push a merge commit to a member branch. Always `--force-with-lease=<branch>:<expected>` where `expected` is the head recorded when the train was assembled:
 * if the author or another agent pushed since, the push is refused and NOT retried; the caller treats the member as changed.
 * @param {string} workDir @param {{branch: string, sha: string, expected: string}} push @returns {{ok: true} | {ok: false, reason: string}}
 */
export function pushMemberMerge(workDir, { branch, sha, expected }) {
  try {
    git(workDir, ['push', '--quiet', `--force-with-lease=refs/heads/${branch}:${expected}`, 'origin', `${sha}:refs/heads/${branch}`]);
    return { ok: true };
  } catch (error) {
    return { ok: false, reason: sanitizeText(error instanceof Error ? error.message : String(error), 300) };
  }
}

/**
 * @typedef {{identity?: {name: string, email: string} | null, autoResolve?: readonly {path?: string, glob?: string, strategy: string}[], pnpm?: (treeDir: string, args: readonly string[]) => {ok: boolean, output: string}, baseRef?: string, takeFrom?: string}} ResolveOptions
 */

/**
 * Merge one member into the work tree (a merge commit, no hooks). On conflict: when every conflicted file is covered by `autoResolve` and resolves cleanly,
 * the resolution is committed (`resolved` lists the files); otherwise the merge is aborted and the conflicted files are returned.
 * @param {string} workDir @param {{number: number, sha: string, title?: string}} member @param {ResolveOptions} [opts]
 * @returns {{ok: true, resolved?: string[]} | {ok: false, files: string[], reason?: string}}
 */
export function mergeMember(workDir, member, opts = {}) {
  const rules = opts.autoResolve ?? [];
  const env = identityEnv(opts.identity);
  const message = `train: merge #${member.number} ${sanitizeText(member.title ?? '', 120)}`.trim();
  if (gitOk(workDir, [...(rules.length > 0 ? DIFF3 : []), 'merge', '--no-ff', '--no-edit', '-m', message, member.sha], env)) return { ok: true };
  const files = unmergedFiles(workDir);
  const plan = classifyConflictFiles(files, rules);
  let reason;
  if (plan.ok) {
    const applied = applyResolution(workDir, plan.plan, opts.pnpm, opts.baseRef);
    if (applied.ok && gitOk(workDir, ['commit', '--no-edit', '-m', `${message}\n\nauto-resolved: ${files.join(', ')}`], env)) return { ok: true, resolved: files };
    reason = applied.ok ? 'could not commit the resolution' : applied.reason;
  }
  gitOk(workDir, ['merge', '--abort']);
  return { ok: false, files, ...(reason ? { reason } : {}) };
}

/**
 * Build, in the work tree, the merge commit an author would make by merging `target` into the member's own branch
 * (parents: the member head, then `target`), resolving whitelisted conflicts. The work tree is put back to where it was.
 * `sha: null` means the merge is clean (nothing needs pushing). Nothing is pushed here; the commit stays in the object database.
 * @param {string} workDir @param {{number: number, sha: string}} member @param {{sha: string, name: string}} target @param {ResolveOptions} [opts]
 * @returns {{ok: true, sha: string | null, files: string[]} | {ok: false, files: string[], reason?: string}}
 */
export function buildMemberMerge(workDir, member, target, opts = {}) {
  const rules = opts.autoResolve ?? [];
  const env = identityEnv(opts.identity);
  const keep = git(workDir, ['rev-parse', 'HEAD']);
  try {
    resetTo(workDir, member.sha);
    if (gitOk(workDir, [...DIFF3, 'merge', '--no-ff', '--no-edit', '-m', `Merge ${sanitizeText(target.name, 60)} into #${member.number}`, target.sha], env)) return { ok: true, sha: null, files: [] };
    const files = unmergedFiles(workDir);
    const plan = classifyConflictFiles(files, rules);
    if (plan.ok) {
      const applied = applyResolution(workDir, plan.plan, opts.pnpm, target.sha, opts.takeFrom ?? null, 'ours');
      if (applied.ok && gitOk(workDir, ['commit', '--no-edit', '-m', autoResolveSubject(files, target.name)], env)) return { ok: true, sha: git(workDir, ['rev-parse', 'HEAD']), files };
      gitOk(workDir, ['merge', '--abort']);
      return { ok: false, files, reason: applied.ok ? 'could not commit the resolution' : applied.reason };
    }
    gitOk(workDir, ['merge', '--abort']);
    return { ok: false, files };
  } finally {
    resetTo(workDir, keep);
  }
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
 * Seats are counted after assembly: riders are tried in order until `maxBoard` of them have boarded or `maxAttempts` riders have been tried
 * (a conflicting, broken or deferred rider does not use up a seat); the riders never tried are returned as `untried` and ride the next train.
 * If the checks already fail on `base` itself they cannot judge anyone: checks are switched off for the rest of the round and `baseBroken` says why.
 * Checks run on an export of the train tip, with scripts from `base` (see `runChecks`); `fullLog` receives the complete output of every failed check.
 * With `autoResolve` rules, a member whose conflicts all fall on whitelisted files is merged with the resolution instead of being reported as conflicted.
 * When such a member also conflicts with `base` alone, the train takes the merge commit that merges `base` into the member's own branch (`resolved[].sha`; the member's
 * recorded SHA becomes that commit, and the caller must push it to the member branch before it opens the train); a conflict that exists only with earlier members of
 * this train is resolved on the train branch only (`againstBase: false`; landing resolves it again once the earlier members are in `base`).
 * @param {{workDir: string, base: string, baseName?: string, riders: readonly Rider[], identity: {name: string, email: string}, maxBoard?: number, maxAttempts?: number, autoResolve?: ResolveOptions['autoResolve'], pnpm?: ResolveOptions['pnpm'], commands?: readonly string[], timeoutMs?: number, log?: (msg: string) => void, fullLog?: (text: string) => void, sandbox?: boolean}} opts
 * @returns {{resolved: {number: number, files: string[], againstBase: boolean, originalSha: string, sha: string}[], boarded: {number: number, sha: string}[], conflicted: {number: number, files: string[]}[], broken: (Rider & CheckFailure)[], deferred: (Rider & CheckFailure & {blockedBy: number[]})[], untried: Rider[], baseBroken: CheckFailure | null}}
 */
export function assembleMembers({ workDir, base, baseName = 'base', riders, identity, maxBoard = Infinity, maxAttempts = Infinity, autoResolve = [], pnpm = runPnpm, commands = [], timeoutMs = 60 * 1000, log = () => {}, fullLog = () => {}, sandbox = detectSandbox() }) {
  const boarded = [];
  const conflicted = [];
  const broken = [];
  const deferred = [];
  /** @type {Map<number, {number: number, files: string[], againstBase: boolean, originalSha: string, sha: string}>} */
  const resolvedInfo = new Map();
  identityEnv(identity);
  const mopts = { identity, autoResolve, pnpm, baseRef: base };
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

  let attempts = 0;
  const untried = [];
  for (const rider of riders) {
    if (boarded.length >= maxBoard || attempts >= maxAttempts) {
      untried.push(rider);
      continue;
    }
    attempts++;
    const before = git(workDir, ['rev-parse', 'HEAD']);
    let merged = mergeMember(workDir, rider, mopts);
    if (!merged.ok) {
      if (merged.reason) log(`#${rider.number} conflicts in ${merged.files.join(', ')}; auto-resolve refused: ${sanitizeText(merged.reason, 200)}`);
      conflicted.push({ number: rider.number, files: merged.files });
      continue;
    }
    // `eff` is what the train merges: the member's own head, or the merge commit that brings `base` into its branch.
    let eff = rider;
    if (merged.resolved) {
      const resolvedTip = git(workDir, ['rev-parse', 'HEAD']);
      const viaBase = buildMemberMerge(workDir, rider, { sha: base, name: baseName }, mopts);
      if (!viaBase.ok) {
        // It resolves on the train but not against base alone: do not guess, leave it to the author.
        resetTo(workDir, before);
        conflicted.push({ number: rider.number, files: viaBase.files.length > 0 ? viaBase.files : merged.resolved });
        continue;
      }
      if (viaBase.sha) {
        resetTo(workDir, before);
        eff = { ...rider, sha: viaBase.sha };
        merged = mergeMember(workDir, eff, mopts);
        if (!merged.ok) {
          conflicted.push({ number: rider.number, files: merged.files });
          continue;
        }
        resolvedInfo.set(rider.number, { number: rider.number, files: viaBase.files, againstBase: true, originalSha: rider.sha, sha: viaBase.sha });
        log(`#${rider.number} conflicts with ${baseName} in ${viaBase.files.join(', ')}; auto-resolved in a merge commit for its own branch`);
      } else {
        resetTo(workDir, resolvedTip);
        resolvedInfo.set(rider.number, { number: rider.number, files: merged.resolved, againstBase: false, originalSha: rider.sha, sha: rider.sha });
        log(`#${rider.number} conflicts with earlier members in ${merged.resolved.join(', ')}; auto-resolved on the train branch`);
      }
    }
    const entry = { number: rider.number, sha: eff.sha };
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
      const aloneMerge = mergeMember(workDir, eff, mopts);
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
      mergeMember(workDir, eff, mopts);
      boarded.push(entry);
      continue;
    }
    broken.push({ ...rider, command: alone.command, output: alone.output, timedOut: alone.timedOut });
  }
  return { resolved: boarded.map(b => resolvedInfo.get(b.number)).filter(Boolean), boarded, conflicted, broken, deferred, untried, baseBroken };
}
