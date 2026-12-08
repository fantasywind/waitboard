// merge-train/lib.mjs — pure logic for train.mjs (no I/O except loadConfig). Unit-tested in lib.test.mjs.
import { builtinModules } from 'node:module';
import { existsSync, readFileSync } from 'node:fs';
import path from 'node:path';

export const META_START = '<!-- merge-train-meta';
export const META_END = '-->';
export const CONFIG_RELATIVE_PATH = '.github/merge-train.json';

export const DEFAULT_DEPLOY = Object.freeze({
  branch: 'staging',
  workflow: null,
  healthcheckUrl: null,
  timeoutMinutes: 45,
  pipeline: false,
});

export const DEFAULT_CONFIG = Object.freeze({
  base: 'main',
  memberLabel: 'merge-train',
  failedLabel: 'train-failed',
  trainTitlePrefix: 'train:',
  trainBranchPrefix: 'train/',
  maxMembers: 8,
  deploy: DEFAULT_DEPLOY,
  assembleChecks: Object.freeze([]),
  assembleCheckTimeoutSeconds: 60,
  maxDeferrals: 3,
  preBoardChecks: Object.freeze([]),
  watchdog: true,
  greenIdleMinutes: 20,
  redIdleMinutes: 30,
  autoResolve: Object.freeze([]),
  integratorIdentity: null,
});

export const MAX_COMMAND_LENGTH = 500;
export const MAX_COMMANDS = 20;
export const MAX_CHECK_TIMEOUT_SECONDS = 600;
export const MAX_DEFERRALS_LIMIT = 20;

export const AUTO_RESOLVE_STRATEGIES = Object.freeze(['union', 'union-sorted', 'lockfile-pnpm']);
export const MAX_AUTO_RESOLVE_RULES = 20;

const STRING_KEYS = ['base', 'memberLabel', 'failedLabel', 'trainTitlePrefix', 'trainBranchPrefix'];

/** @param {unknown} value @returns {value is Record<string, unknown>} */
function isPlainObject(value) {
  return typeof value === 'object' && value !== null && !Array.isArray(value);
}

/**
 * Validate a raw config object and fill defaults.
 * `deploy` omitted => default deploy block; `deploy: null` => no deploy; partial object => merged over defaults.
 * @param {unknown} raw
 * `assembleChecks` / `preBoardChecks` omitted => empty (the feature is off and behaviour equals v0.2.x).
 * `autoResolve` omitted => empty (conflicts drop the member as before); `deploy.pipeline` omitted => false; `greenIdleMinutes` / `redIdleMinutes` omitted => 20 / 30.
 * @returns {{base: string, memberLabel: string, failedLabel: string, trainTitlePrefix: string, trainBranchPrefix: string,
 *   maxMembers: number, deploy: null | {branch: string, workflow: string | null, healthcheckUrl: string | null, timeoutMinutes: number, pipeline: boolean},
 *   assembleChecks: readonly string[], assembleCheckTimeoutSeconds: number, maxDeferrals: number, preBoardChecks: readonly string[],
 *   autoResolve: readonly {path?: string, glob?: string, strategy: string}[], greenIdleMinutes: number, redIdleMinutes: number,
 *   integratorIdentity: null | {name: string, email: string}}}
 */
export function parseConfig(raw) {
  if (!isPlainObject(raw)) throw new Error('merge-train.json must be a JSON object');
  const out = { ...DEFAULT_CONFIG };
  for (const key of STRING_KEYS) {
    if (raw[key] === undefined) continue;
    if (typeof raw[key] !== 'string' || raw[key].trim() === '') throw new Error(`merge-train.json: ${key} must be a non-empty string`);
    out[key] = raw[key];
  }
  for (const key of ['base', 'trainBranchPrefix']) {
    if (!isSafeRefName(key === 'trainBranchPrefix' ? `${out[key]}x` : out[key])) throw new Error(`merge-train.json: ${key} contains disallowed characters`);
  }
  if (raw.maxMembers !== undefined) {
    if (!Number.isInteger(raw.maxMembers) || raw.maxMembers < 1) throw new Error('merge-train.json: maxMembers must be an integer >= 1');
    out.maxMembers = raw.maxMembers;
  }
  if (raw.assembleChecks !== undefined) {
    out.assembleChecks = validateCommandList(raw.assembleChecks, 'assembleChecks');
    out.assembleChecks.forEach((command, i) => parseCheckCommand(command, `assembleChecks[${i}]`));
  }
  if (raw.preBoardChecks !== undefined) out.preBoardChecks = validateCommandList(raw.preBoardChecks, 'preBoardChecks');
  if (raw.autoResolve !== undefined) out.autoResolve = validateAutoResolve(raw.autoResolve);
  if (raw.integratorIdentity !== undefined && raw.integratorIdentity !== null) out.integratorIdentity = validateIdentity(raw.integratorIdentity, 'merge-train.json: integratorIdentity');
  if (raw.assembleCheckTimeoutSeconds !== undefined) {
    const t = raw.assembleCheckTimeoutSeconds;
    if (!Number.isInteger(t) || t < 1 || t > MAX_CHECK_TIMEOUT_SECONDS)
      throw new Error(`merge-train.json: assembleCheckTimeoutSeconds must be an integer between 1 and ${MAX_CHECK_TIMEOUT_SECONDS}`);
    out.assembleCheckTimeoutSeconds = t;
  }
  if (raw.maxDeferrals !== undefined) {
    const n = raw.maxDeferrals;
    if (!Number.isInteger(n) || n < 1 || n > MAX_DEFERRALS_LIMIT) throw new Error(`merge-train.json: maxDeferrals must be an integer between 1 and ${MAX_DEFERRALS_LIMIT}`);
    out.maxDeferrals = n;
  }
  if (raw.watchdog !== undefined) {
    if (typeof raw.watchdog !== 'boolean') throw new Error('merge-train.json: watchdog must be true or false');
    out.watchdog = raw.watchdog;
  }
  for (const key of ['greenIdleMinutes', 'redIdleMinutes']) {
    if (raw[key] === undefined) continue;
    if (!Number.isInteger(raw[key]) || raw[key] < 1 || raw[key] > 24 * 60) throw new Error(`merge-train.json: ${key} must be an integer between 1 and 1440`);
    out[key] = raw[key];
  }
  if (out.memberLabel === out.failedLabel) throw new Error('merge-train.json: memberLabel and failedLabel must differ');
  if (raw.deploy === null) {
    out.deploy = null;
  } else if (raw.deploy !== undefined) {
    if (!isPlainObject(raw.deploy)) throw new Error('merge-train.json: deploy must be an object or null');
    const deploy = { ...DEFAULT_DEPLOY };
    const d = raw.deploy;
    if (d.branch !== undefined) {
      if (typeof d.branch !== 'string' || d.branch.trim() === '') throw new Error('merge-train.json: deploy.branch must be a non-empty string');
      if (!isSafeRefName(d.branch)) throw new Error('merge-train.json: deploy.branch contains disallowed characters');
      deploy.branch = d.branch;
    }
    for (const key of ['workflow', 'healthcheckUrl']) {
      if (d[key] === undefined) continue;
      if (d[key] !== null && (typeof d[key] !== 'string' || d[key].trim() === ''))
        throw new Error(`merge-train.json: deploy.${key} must be a non-empty string or null`);
      if (key === 'workflow' && d[key] !== null && !/^[A-Za-z0-9._-]+$/.test(d[key]))
        throw new Error('merge-train.json: deploy.workflow must be a workflow file name');
      if (key === 'healthcheckUrl' && d[key] !== null && !/^https?:\/\/\S+$/.test(d[key]))
        throw new Error('merge-train.json: deploy.healthcheckUrl must be an http(s) URL');
      deploy[key] = d[key];
    }
    if (d.timeoutMinutes !== undefined) {
      if (typeof d.timeoutMinutes !== 'number' || !(d.timeoutMinutes > 0)) throw new Error('merge-train.json: deploy.timeoutMinutes must be a positive number');
      deploy.timeoutMinutes = d.timeoutMinutes;
    }
    if (d.pipeline !== undefined) {
      if (typeof d.pipeline !== 'boolean') throw new Error('merge-train.json: deploy.pipeline must be true or false');
      deploy.pipeline = d.pipeline;
    }
    if (deploy.pipeline && !deploy.workflow) throw new Error('merge-train.json: deploy.pipeline requires deploy.workflow (the deploy run must be identified by workflow)');
    if (deploy.branch === out.base) throw new Error('merge-train.json: deploy.branch must not equal base');
    out.deploy = deploy;
  } else {
    out.deploy = { ...DEFAULT_DEPLOY };
  }
  return out;
}

/**
 * Validate an integrator identity: `{name, email}` of single-line, bounded, header-safe strings.
 * @param {unknown} value @param {string} label @returns {{name: string, email: string}}
 */
export function validateIdentity(value, label = 'identity') {
  if (!isPlainObject(value)) throw new Error(`${label} must be an object {name, email}`);
  const { name, email } = value;
  if (typeof name !== 'string' || !/^[^\x00-\x1f\x7f<>]{1,100}$/.test(name) || name.trim() !== name || name === '')
    throw new Error(`${label}.name must be a single-line string (max 100 chars, no < or >)`);
  if (typeof email !== 'string' || !/^[^\s<>@\x00-\x1f\x7f]{1,100}@[^\s<>@\x00-\x1f\x7f]{1,100}$/.test(email))
    throw new Error(`${label}.email must be a plain email address`);
  return { name, email };
}

/**
 * Derive the integrator identity from the authenticated GitHub account (the GitHub noreply form).
 * @param {string} login @param {string | number} id @returns {{name: string, email: string}}
 */
export function identityFromGithub(login, id) {
  if (typeof login !== 'string' || !/^[A-Za-z0-9](?:[A-Za-z0-9-]{0,38})$|^[A-Za-z0-9][A-Za-z0-9-]*\[bot\]$/.test(login)) throw new Error(`Cannot derive integrator identity: unexpected GitHub login ${JSON.stringify(login)}`);
  if (!/^[0-9]{1,15}$/.test(String(id))) throw new Error(`Cannot derive integrator identity: unexpected GitHub user id ${JSON.stringify(id)}`);
  return validateIdentity({ name: login, email: `${id}+${login}@users.noreply.github.com` }, 'derived identity');
}

/** @param {readonly number[]} numbers @returns {string} comment explaining why a member was sent back for carrying other PRs' commits */
export function renderCarriesComment(numbers) {
  const list = numbers.map(n => `#${n}`).join(', ');
  return `This PR's branch contains all the unmerged commits of other open PR(s): ${list} (the branch was built on top of them or merged them). It cannot board the merge train, because landing it would land those commits without their own review and CI.\n\nPlease remove those commits from this branch, or wait until ${list} land and then rebase this branch onto the base branch. Nothing was closed or changed on the other PR(s).`;
}

/**
 * Validate a list of check commands from the config: an array of non-empty single-line strings of bounded length.
 * @param {unknown} value @param {string} key @returns {string[]}
 */
export function validateCommandList(value, key) {
  if (!Array.isArray(value)) throw new Error(`merge-train.json: ${key} must be an array of command strings`);
  if (value.length > MAX_COMMANDS) throw new Error(`merge-train.json: ${key} may list at most ${MAX_COMMANDS} commands`);
  return value.map((command, i) => {
    if (typeof command !== 'string' || command.trim() === '') throw new Error(`merge-train.json: ${key}[${i}] must be a non-empty string`);
    if (command.length > MAX_COMMAND_LENGTH) throw new Error(`merge-train.json: ${key}[${i}] is longer than ${MAX_COMMAND_LENGTH} characters`);
    // eslint-disable-next-line no-control-regex
    if (/[\u0000-\u001f\u007f-\u009f\u2028\u2029]/.test(command)) throw new Error(`merge-train.json: ${key}[${i}] must not contain newlines or control characters`);
    return command.trim();
  });
}

/**
 * Split a check command into argv (no shell is involved): spaces and tabs separate words, single or double quotes group words, a backslash escapes
 * the next character outside single quotes. There is no expansion of any kind ($VAR, globs, pipes, && and redirects are plain characters),
 * so a command that needs those belongs in a script file.
 * @param {string} command @returns {string[]}
 */
export function splitCommand(command) {
  const argv = [];
  let current = '';
  let started = false;
  let quote = null;
  for (let i = 0; i < command.length; i++) {
    const ch = command[i];
    if (quote === "'") {
      if (ch === "'") quote = null;
      else current += ch;
    } else if (ch === '\\' && i + 1 < command.length) {
      current += command[++i];
      started = true;
    } else if (quote === '"') {
      if (ch === '"') quote = null;
      else current += ch;
    } else if (ch === "'" || ch === '"') {
      quote = ch;
      started = true;
    } else if (ch === ' ' || ch === '\t') {
      if (started) argv.push(current);
      current = '';
      started = false;
    } else {
      current += ch;
      started = true;
    }
  }
  if (quote) throw new Error(`merge-train.json: unbalanced quote in command: ${sanitizeText(command, 80)}`);
  if (started) argv.push(current);
  if (argv.length === 0) throw new Error('merge-train.json: command is empty');
  return argv;
}

/**
 * An assemble check is `node <path/to/script.mjs> [args]`: a relative path inside the repo and nothing else (no pnpm, npx, shell, absolute or `..` paths).
 * The script is read from the base branch, never from the train tree (see assemble.mjs).
 * @param {string} command @param {string} [label] @returns {{script: string, args: string[]}}
 */
export function parseCheckCommand(command, label = 'check') {
  const [exe, script, ...args] = splitCommand(command);
  const bad = !(exe === 'node') || !script || !/^[A-Za-z0-9._/-]+\.mjs$/.test(script) || script.startsWith('/') || script.startsWith('-') || script.split('/').includes('..');
  if (bad) throw new Error(`merge-train.json: ${label} must be \`node <relative path>.mjs [args]\` (got: ${sanitizeText(command, 80)})`);
  return { script, args };
}

/** Node built-ins a self-contained check may not use: they allow running programs or reaching the network. */
const FORBIDDEN_BUILTINS = new Set(['child_process', 'worker_threads', 'cluster', 'vm', 'module', 'inspector', 'net', 'tls', 'http', 'https', 'http2', 'dgram', 'dns', 'repl', 'wasi', 'trace_events']);

/**
 * Best-effort static scan of a check script: it must be self-contained, importing only allowed `node:` built-ins with literal specifiers.
 * Rejects relative and package imports, non-literal import()/require(), createRequire, eval and Function. The text is scanned as is, so a comment that
 * mentions an import is flagged too. This limits accidents and obvious abuse; the OS sandbox and the base-branch source are the real boundary.
 * @param {string} source @returns {{ok: true} | {ok: false, reason: string}}
 */
export function scanScriptImports(source) {
  const allowed = specifier => {
    const name = specifier.startsWith('node:') ? specifier.slice(5) : specifier;
    const root = name.split('/')[0];
    return builtinModules.includes(name) && !root.startsWith('_') && !FORBIDDEN_BUILTINS.has(root);
  };
  for (const word of ['createRequire', 'eval(', 'Function(', 'process.binding', 'process.dlopen']) {
    if (source.includes(word)) return { ok: false, reason: `uses ${word}` };
  }
  const specs = [];
  for (const m of source.matchAll(/\b(?:import|export)\b[^;'"`]*?\bfrom\s*(['"`])(.*?)\1/gs)) specs.push(m[2]);
  for (const m of source.matchAll(/\bimport\s*(['"`])(.*?)\1/g)) specs.push(m[2]);
  for (const m of source.matchAll(/\b(?:import|require)\s*\(\s*([^)]*)\)/g)) {
    const literal = /^(['"`])([^'"`$]*)\1$/.exec(m[1].trim());
    if (!literal) return { ok: false, reason: 'has a non-literal import() or require()' };
    specs.push(literal[2]);
  }
  const bad = specs.find(spec => !allowed(spec));
  return bad === undefined ? { ok: true } : { ok: false, reason: `imports \`${sanitizeText(bad, 60)}\`, which is not an allowed Node built-in` };
}

/** @param {string} repoRoot @returns {ReturnType<typeof parseConfig>} */
export function loadConfig(repoRoot) {
  const file = path.join(repoRoot, CONFIG_RELATIVE_PATH);
  if (!existsSync(file)) throw new Error(`Config file not found: ${file}. Create ${CONFIG_RELATIVE_PATH} first (format: see merge-train/README.md).`);
  let raw;
  try {
    raw = JSON.parse(readFileSync(file, 'utf8'));
  } catch (error) {
    throw new Error(`Config file ${file} is not valid JSON: ${error instanceof Error ? error.message : String(error)}`);
  }
  return parseConfig(raw);
}

/** @param {{labels: {name: string}[]}} pr @param {string} name @returns {boolean} */
export function hasLabel(pr, name) {
  return pr.labels.some(label => label.name === name);
}

/** @param {string} body @returns {{base: string, members: {number: number, sha: string}[], } | null} */
export function parseMeta(body) {
  const start = body.indexOf(META_START);
  if (start < 0) return null;
  const end = body.indexOf(META_END, start);
  if (end < 0) return null;
  try {
    const parsed = JSON.parse(body.slice(start + META_START.length, end).trim());
    return isPlainObject(parsed) && Array.isArray(parsed.members) ? parsed : null;
  } catch {
    return null;
  }
}

/**
 * @param {{base: string, members: {number: number, sha: string}[]}} meta
 * @param {readonly string[]} lines
 * @param {{base: string, deploy: null | {branch: string}}} config
 * @returns {string}
 */
export function renderBody(meta, lines, config) {
  const tail = config.deploy ? `; ${config.deploy.branch} is pushed once` : '';
  return [
    `Merge train: the member PRs below are stacked so CI runs once; when it is green the integrator squash-merges them one by one${tail}.`,
    '',
    ...meta.members.map(member => `- #${member.number} \`${member.sha.slice(0, 9)}\``),
    '',
    ...lines,
    '',
    'Do not merge this PR by hand; the integrator closes it after every member is merged. See `.claude/skills/merge-train/SKILL.md`.',
    '',
    `${META_START}\n${JSON.stringify(meta)}\n${META_END}`,
  ].join('\n');
}

/**
 * bucket: pass / fail / pending / skipping / cancel.
 * @param {{name: string, bucket: string}[]} checks
 * @returns {'pending' | 'success' | 'failure'}
 */
export function summarizeChecks(checks) {
  if (checks.length === 0) return 'pending';
  if (checks.some(check => check.bucket === 'fail' || check.bucket === 'cancel')) return 'failure';
  if (checks.some(check => check.bucket === 'pending')) return 'pending';
  return 'success';
}

/** `Session: <name>` line in a member PR body. @param {string} body @returns {string | null} */
export function parseSession(body) {
  return /^Session:[ \t]*(.+?)[ \t]*$/m.exec(body)?.[1] ?? null;
}

/** @param {number} number @param {string | null} session @param {string} reason @returns {string} */
export function formatNotifyLine(number, session, reason) {
  const who = session ? sanitizeText(session, 80) || '(unspecified)' : '(unspecified)';
  return `MERGE_TRAIN_NOTIFY\t#${number}\t${who}\t${sanitizeText(reason.replace(/\s+/g, ' '), 300)}\n`;
}

/** @template {{number: number}} T @param {readonly T[]} prs @returns {T[]} */
export function sortByNumber(prs) {
  return [...prs].sort((a, b) => a.number - b.number);
}

/**
 * Pick candidates: drop failed-labelled, optionally restrict to `only`, sort by PR number.
 * @template {{number: number, labels: {name: string}[]}} T
 * @param {readonly T[]} pool @param {string} failedLabel @param {readonly number[] | null} only
 * @returns {T[]}
 */
export function selectCandidates(pool, failedLabel, only) {
  return sortByNumber(pool.filter(pr => !hasLabel(pr, failedLabel) && (only === null || only.includes(pr.number))));
}

/** How many riders may be tried per train, as a multiple of the seats: bounds the number of assemblies when many members conflict. */
export const ATTEMPT_FACTOR = 3;


/** @param {string} prefix @param {Date} date @returns {string} e.g. train/20261203-101500 */
export function trainBranchName(prefix, date) {
  return `${prefix}${date.toISOString().replace(/[-:]/g, '').replace(/\..*/, '').replace('T', '-')}`;
}

/** @param {string} prefix @param {readonly {number: number}[]} members @returns {string} */
export function trainTitle(prefix, members) {
  return `${prefix} ${members.map(m => `#${m.number}`).join(' ')}`;
}

/**
 * Only PRs opened by the integrator's own gh identity, from this repo (not a fork), with the train branch prefix
 * count as trains. Anyone can open a PR titled `train:`; trusting it would let them choose what gets merged.
 * @param {{title: string, headRefName: string, isCrossRepository?: boolean, author?: {login?: string} | null}} pr
 * @param {{trainTitlePrefix: string, trainBranchPrefix: string}} config
 * @param {string} selfLogin login of the gh identity running the integrator
 * @returns {boolean}
 */
export function isTrainPr(pr, config, selfLogin) {
  return (
    Boolean(selfLogin) &&
    pr.author?.login === selfLogin &&
    pr.isCrossRepository === false &&
    pr.title.startsWith(config.trainTitlePrefix) &&
    pr.headRefName.startsWith(config.trainBranchPrefix)
  );
}

/** Conservative git ref name check for names that flow into git/gh arguments. @param {unknown} name @returns {boolean} */
export function isSafeRefName(name) {
  return (
    typeof name === 'string' &&
    /^[A-Za-z0-9._/-]+$/.test(name) &&
    !name.startsWith('-') &&
    !name.startsWith('/') &&
    !name.endsWith('/') &&
    !name.endsWith('.lock') &&
    !name.includes('..') &&
    !name.includes('//')
  );
}

/** Strip control characters and cap length for text taken from PR bodies/titles. @param {string} text @param {number} max @returns {string} */
export function sanitizeText(text, max) {
  // eslint-disable-next-line no-control-regex
  return String(text).replace(/[\u0000-\u001f\u007f-\u009f]+/g, ' ').trim().slice(0, max);
}

/** @param {unknown} value @returns {value is number} positive integer PR number */
export function isPrNumber(value) {
  return typeof value === 'number' && Number.isSafeInteger(value) && value > 0;
}

/**
 * Compare the locally stored meta (authoritative) with the one parsed from the PR body (display only).
 * @param {{base: string, members: {number: number, sha: string}[]} | null | undefined} local
 * @param {{base: string, members: {number: number, sha: string}[]} | null | undefined} remote
 * @returns {string | null} reason when they cannot be trusted, else null
 */
export function metaMismatch(local, remote) {
  if (!local) return 'No local state record for this train (not assembled by this integrator, or the state file is missing)';
  if (!remote) return 'Cannot read meta from the PR body';
  const canon = m =>
    JSON.stringify({
      base: m.base,
      members: m.members.map(x => [x.number, x.sha]),
    });
  return canon(local) === canon(remote) ? null : 'Meta in the PR body does not match the local state record (the body may have been edited)';
}

/** First ceil(n/2) members, for --bisect. @template T @param {readonly T[]} members @returns {T[]} */
export function firstHalf(members) {
  return members.slice(0, Math.ceil(members.length / 2));
}

/**
 * Members of the train whose head changed, whose base is no longer `base`, or which left the pool, excluding already-merged ones.
 * @param {readonly {number: number, sha: string}[]} metaMembers
 * @param {readonly {number: number, headRefOid: string, baseRefName?: string}[]} current
 * @param {ReadonlySet<number>} [skip]
 * @param {string | null} [base] the configured base branch; null skips the base check
 * @returns {{number: number, sha: string}[]}
 */
export function changedMembers(metaMembers, current, skip = new Set(), base = null, failedLabel = null) {
  return metaMembers.filter(m => {
    if (skip.has(m.number)) return false;
    const found = current.find(pr => pr.number === m.number);
    return !found || found.headRefOid !== m.sha || (base !== null && found.baseRefName !== base) || (failedLabel !== null && Array.isArray(found.labels) && hasLabel(found, failedLabel));
  });
}

/**
 * Only PRs from branches of this repo may board: a fork's head is attacker-controlled content. A missing field counts as a fork.
 * @template {{isCrossRepository?: boolean}} T
 * @param {readonly T[]} pool
 * @returns {{allowed: T[], forks: T[]}}
 */
export function splitForks(pool) {
  return { allowed: pool.filter(pr => pr.isCrossRepository === false), forks: pool.filter(pr => pr.isCrossRepository !== false) };
}

/**
 * Whether a freshly fetched member PR still matches what the train was assembled from.
 * @param {{headRefOid: string, baseRefName?: string, isCrossRepository?: boolean} | null | undefined} pr
 * @param {{sha: string}} member
 * @param {string} base
 * @param {{memberLabel: string, failedLabel: string} | null} [labels] when given, the PR must still carry the member label and not the failed label
 * @returns {boolean}
 */
export function memberStillValid(pr, member, base, labels = null) {
  const labelOk = labels === null || !Array.isArray(pr?.labels) || (hasLabel(pr, labels.memberLabel) && !hasLabel(pr, labels.failedLabel));
  return Boolean(pr) && pr.isCrossRepository === false && pr.headRefOid === member.sha && pr.baseRefName === base && labelOk;
}

/**
 * A PR whose head branch is the base, the deploy branch or a train branch must never board (the integrator pushes to, deletes or force-handles those).
 * @param {string} name @param {{base: string, trainBranchPrefix: string, deploy: null | {branch: string}}} config @returns {boolean}
 */
export function isReservedBranch(name, config) {
  return name === config.base || name === config.deploy?.branch || name.startsWith(config.trainBranchPrefix);
}

/**
 * Partial-landing resume check: main advanced since meta.base only by this train's already-merged prefix.
 * @param {readonly string[]} advanced commits in base..main, oldest first
 * @param {readonly {mergeCommit: string}[]} resumed
 * @returns {boolean}
 */
export function isOwnAdvance(advanced, resumed) {
  return resumed.length > 0 && advanced.length === resumed.length && advanced.every((sha, i) => sha === resumed[i].mergeCommit);
}

/**
 * Longest leading run of members already merged (with a merge commit).
 * @param {readonly {number: number, state: string, mergeCommit: string | null}[]} states
 * @returns {{number: number, mergeCommit: string}[]}
 */
export function mergedPrefixOf(states) {
  const firstUnmerged = states.findIndex(s => s.state !== 'MERGED' || !s.mergeCommit);
  const prefix = firstUnmerged === -1 ? states : states.slice(0, firstUnmerged);
  return prefix.map(s => ({ number: s.number, mergeCommit: /** @type {string} */ (s.mergeCommit) }));
}

/**
 * @param {readonly string[]} argv args after the script name
 * @returns {{command: string | undefined, dryRun: boolean, deploy: boolean, bisect: boolean, simulate: number[], dropNumber: number, reason: string, files: string[]}}
 */
export function parseArgs(argv) {
  const [command, ...rest] = argv;
  const flag = name => rest.includes(name);
  const simIndex = rest.indexOf('--simulate');
  const simulate = simIndex >= 0 ? (rest[simIndex + 1] ?? '').split(',').map(Number).filter(isPrNumber) : [];
  const reasonIndex = rest.indexOf('--reason');
  const filesIndex = rest.indexOf('--files');
  return {
    command,
    dryRun: flag('--dry-run'),
    deploy: !flag('--no-deploy'),
    bisect: flag('--bisect'),
    simulate,
    dropNumber: Number(rest[0]),
    reason: reasonIndex >= 0 ? (rest[reasonIndex + 1] ?? '') : '',
    files: filesIndex >= 0 ? normalizeFiles((rest[filesIndex + 1] ?? '').split(',')) : [],
  };
}

// ---------- assemble checks: output, deferral ----------

/** Make text safe to embed in a PR comment next to a machine-readable marker: no HTML comment delimiters. @param {string} text @returns {string} */
export function neutralizeMarkup(text) {
  return String(text).replace(/<!--/g, '<!- -').replace(/-->/g, '-- >');
}

/**
 * First lines of a check's output for a PR comment: each line cut to 200 characters with control characters removed, HTML comment delimiters and code
 * fences neutralized. The caller labels it as data, not instructions. The full output goes to the local log only.
 * @param {string} text @param {number} [maxLines] @param {number} [maxLineChars] @returns {string}
 */
export function summarizeOutput(text, maxLines = 5, maxLineChars = 200) {
  const lines = String(text).replace(/\r/g, '').split('\n').map(line => sanitizeText(line, maxLineChars)).filter(line => line !== '').slice(0, maxLines);
  return neutralizeMarkup(lines.join('\n')).replace(/```/g, "'''");
}

/**
 * Consecutive-deferral bookkeeping. A PR's count restarts at 1 when its head changed since the last deferral.
 * @param {Record<string, {count: number, sha: string}>} counts @param {number} number @param {string} sha
 * @returns {number} the count including this deferral
 */
export function nextDeferCount(counts, number, sha) {
  const prev = counts[String(number)];
  return prev && prev.sha === sha && Number.isInteger(prev.count) && prev.count > 0 ? prev.count + 1 : 1;
}

/** @param {number} count count including the current deferral @param {number} max @returns {boolean} true when the PR must be dropped instead of deferred */
export function mustDropDeferred(count, max) {
  return count >= max;
}

/**
 * Keep counts only for PRs that are still waiting (deferred this round or still members that did not board); boarded, dropped and gone PRs restart from zero.
 * @param {Record<string, {count: number, sha: string}>} counts @param {readonly number[]} stillWaiting @returns {Record<string, {count: number, sha: string}>}
 */
export function pruneDeferCounts(counts, stillWaiting) {
  return Object.fromEntries(Object.entries(counts).filter(([n]) => stillWaiting.includes(Number(n))));
}

/** Tolerant parse of the persisted defer-count file. @param {string} text @returns {Record<string, {count: number, sha: string}>} */
export function parseDeferCounts(text) {
  try {
    const parsed = JSON.parse(text);
    if (!isPlainObject(parsed)) return {};
    return Object.fromEntries(
      Object.entries(parsed).filter(
        ([n, v]) => /^[0-9]+$/.test(n) && isPlainObject(v) && Number.isInteger(v.count) && v.count > 0 && typeof v.sha === 'string' && /^[0-9a-f]{40,64}$/.test(v.sha),
      ),
    );
  } catch {
    return {};
  }
}

/** @param {readonly {number: number}[]} deferred @returns {string} line for the train PR body */
export function renderDeferredLine(deferred) {
  return `Deferred to the next train (each passes the assemble checks alone but not together with the members above): ${deferred.map(d => `#${d.number}`).join(' ')}`;
}

// ---------- drop marker (re-board guard) ----------

export const DROP_MARKER_PREFIX = '<!-- merge-train-drop ';
export const MAX_MARKER_FILES = 50;
export const MAX_MARKER_FILE_LENGTH = 200;

/** Clean a culprit-file list: strings only, control characters removed, capped length and count, de-duplicated. @param {unknown} list @returns {string[]} */
export function normalizeFiles(list) {
  if (!Array.isArray(list)) return [];
  const cleaned = list
    .filter(item => typeof item === 'string')
    .map(item => sanitizeText(item, MAX_MARKER_FILE_LENGTH))
    .filter(item => item !== '');
  return [...new Set(cleaned)].slice(0, MAX_MARKER_FILES);
}

/**
 * The machine-readable line the integrator appends (as the last line) to its drop comment: the head SHA at drop time and the optional culprit files.
 * `<`, `>` and `&` are written as unicode escapes so file names can never close the HTML comment.
 * @param {string} sha @param {readonly string[]} [files] @returns {string}
 */
export function renderDropMarker(sha, files = []) {
  if (!/^[0-9a-f]{40,64}$/.test(sha)) throw new Error('drop marker needs a full commit SHA');
  const json = JSON.stringify({ v: 1, sha, files: normalizeFiles(files) }).replace(/[<>&]/g, c => `\\u${c.charCodeAt(0).toString(16).padStart(4, '0')}`);
  return `${DROP_MARKER_PREFIX}${json} -->`;
}

/**
 * Read the drop marker of one comment body: the last line that starts as a marker wins; anything malformed is null.
 * @param {string} body @returns {{sha: string, files: string[]} | null}
 */
export function parseDropMarker(body) {
  const lines = String(body).split('\n');
  for (let i = lines.length - 1; i >= 0; i--) {
    const line = lines[i].replace(/\r$/, '');
    if (!line.startsWith(DROP_MARKER_PREFIX)) continue;
    if (!line.endsWith(' -->')) return null;
    try {
      const parsed = JSON.parse(line.slice(DROP_MARKER_PREFIX.length, -' -->'.length));
      if (!isPlainObject(parsed) || parsed.v !== 1 || typeof parsed.sha !== 'string' || !/^[0-9a-f]{40,64}$/.test(parsed.sha)) return null;
      return { sha: parsed.sha, files: normalizeFiles(parsed.files) };
    } catch {
      return null;
    }
  }
  return null;
}

/**
 * The newest drop marker among comments written by the integrator's own account; comments by anyone else are ignored.
 * @param {readonly {author?: {login?: string} | null, body?: string}[]} comments oldest first @param {string} selfLogin
 * @returns {{sha: string, files: string[]} | null}
 */
export function latestDropMarker(comments, selfLogin) {
  if (!selfLogin) return null;
  for (let i = comments.length - 1; i >= 0; i--) {
    const c = comments[i];
    if (c?.author?.login !== selfLogin || typeof c.body !== 'string') continue;
    const marker = parseDropMarker(c.body);
    if (marker) return marker;
  }
  return null;
}

/**
 * Decide what to do with a PR that carries the member label again.
 * @param {{sha: string, files: string[]} | null} marker the integrator's last drop marker on this PR
 * @param {string} headSha current head
 * @param {readonly string[] | null} changedFiles files changed between the dropped head and the current head; null when unknown
 * @returns {{action: 'board'} | {action: 'refuse'} | {action: 'board-with-note', note: string}}
 */
export function reboardVerdict(marker, headSha, changedFiles) {
  if (!marker) return { action: 'board' };
  if (marker.sha === headSha) return { action: 'refuse' };
  if (marker.files.length > 0 && changedFiles && !marker.files.some(f => changedFiles.includes(f))) {
    const named = marker.files.slice(0, 10).map(f => `\`${neutralizeMarkup(f)}\``).join(', ');
    return {
      action: 'board-with-note',
      note: `Note: this PR was removed earlier because of ${named}, and none of those files changed in the new commits. Boarding anyway; if the same error comes back it is removed again.`,
    };
  }
  return { action: 'board' };
}

// ---------- auto-resolve: whitelisted conflicts ----------

const RULE_PATH = /^[A-Za-z0-9._@+/-]+$/;
const RULE_GLOB = /^[A-Za-z0-9._@+/*?-]+$/;

/**
 * Validate `autoResolve`: a list of `{path | glob, strategy}` (exactly one of path or glob). Paths are repo-relative with no `..`.
 * @param {unknown} value @returns {{path?: string, glob?: string, strategy: string}[]}
 */
export function validateAutoResolve(value) {
  if (!Array.isArray(value)) throw new Error('merge-train.json: autoResolve must be an array of {path | glob, strategy}');
  if (value.length > MAX_AUTO_RESOLVE_RULES) throw new Error(`merge-train.json: autoResolve may list at most ${MAX_AUTO_RESOLVE_RULES} rules`);
  return Object.freeze(
    value.map((rule, i) => {
      const label = `autoResolve[${i}]`;
      if (!isPlainObject(rule)) throw new Error(`merge-train.json: ${label} must be an object`);
      if (!AUTO_RESOLVE_STRATEGIES.includes(rule.strategy)) throw new Error(`merge-train.json: ${label}.strategy must be one of ${AUTO_RESOLVE_STRATEGIES.join(', ')}`);
      if ((rule.path === undefined) === (rule.glob === undefined)) throw new Error(`merge-train.json: ${label} needs exactly one of path or glob`);
      const key = rule.path !== undefined ? 'path' : 'glob';
      const pattern = rule[key];
      const allowed = key === 'path' ? RULE_PATH : RULE_GLOB;
      if (typeof pattern !== 'string' || !allowed.test(pattern) || pattern.startsWith('/') || pattern.split('/').includes('..'))
        throw new Error(`merge-train.json: ${label}.${key} must be a relative path${key === 'glob' ? ' pattern (* ** ?)' : ''} without ".."`);
      if (rule.strategy === 'lockfile-pnpm' && (key !== 'path' || path.posix.basename(pattern) !== 'pnpm-lock.yaml'))
        throw new Error(`merge-train.json: ${label}: lockfile-pnpm applies to a pnpm-lock.yaml path`);
      let sortKey;
      if (rule.sortKey !== undefined) {
        if (rule.strategy !== 'union-sorted') throw new Error(`merge-train.json: ${label}.sortKey applies to union-sorted only`);
        if (typeof rule.sortKey !== 'string' || rule.sortKey.length === 0 || rule.sortKey.length > 80 || /\)[*+{]/.test(rule.sortKey))
          throw new Error(`merge-train.json: ${label}.sortKey must be a short regular expression without quantified groups`);
        let re;
        try {
          re = new RegExp(rule.sortKey);
        } catch {
          throw new Error(`merge-train.json: ${label}.sortKey is not a valid regular expression`);
        }
        if (new RegExp(`${re.source}|`).exec('')?.length < 2) throw new Error(`merge-train.json: ${label}.sortKey needs a capture group (the key)`);
        sortKey = rule.sortKey;
      }
      if (rule.dedupe !== undefined) {
        if (rule.strategy !== 'union') throw new Error(`merge-train.json: ${label}.dedupe applies to union only`);
        if (typeof rule.dedupe !== 'boolean') throw new Error(`merge-train.json: ${label}.dedupe must be true or false`);
      }
      return Object.freeze({ [key]: pattern, strategy: rule.strategy, ...(sortKey ? { sortKey } : {}), ...(rule.dedupe === false ? { dedupe: false } : {}) });
    }),
  );
}

/** Glob to RegExp: `**` crosses directories (`a/**\/b` also matches `a/b`), `*` and `?` stay inside one path segment. @param {string} glob @returns {RegExp} */
export function globToRegExp(glob) {
  let out = '';
  for (let i = 0; i < glob.length; i++) {
    const ch = glob[i];
    if (ch === '*' && glob[i + 1] === '*') {
      if (glob[i + 2] === '/') {
        out += '(?:.*/)?';
        i += 2;
      } else {
        out += '.*';
        i += 1;
      }
    } else if (ch === '*') out += '[^/]*';
    else if (ch === '?') out += '[^/]';
    else out += ch.replace(/[.+^${}()|[\]\\]/g, '\\$&');
  }
  return new RegExp(`^${out}$`);
}

/**
 * The rule that covers a conflicted file, or null. `package.json` is never auto-resolved (a lockfile is only recomputed when the manifests merged cleanly).
 * @param {readonly {path?: string, glob?: string, strategy: string}[]} rules @param {string} file @returns {{strategy: string} | null}
 */
export function matchAutoResolve(rules, file) {
  if (path.posix.basename(file) === 'package.json') return null;
  return rules.find(rule => (rule.path !== undefined ? rule.path === file : globToRegExp(/** @type {string} */ (rule.glob)).test(file))) ?? null;
}

/**
 * Auto-resolve only when EVERY conflicted file is covered by a rule; one outside the whitelist sends the member back to the old drop path.
 * @param {readonly string[]} files @param {readonly {path?: string, glob?: string, strategy: string}[]} rules
 * @returns {{ok: boolean, plan: {file: string, strategy: string}[], unmatched: string[]}}
 */
export function classifyConflictFiles(files, rules) {
  const plan = [];
  const unmatched = [];
  for (const file of files) {
    const rule = matchAutoResolve(rules, file);
    if (rule) plan.push({ file, strategy: rule.strategy, ...(rule.sortKey ? { sortKey: rule.sortKey } : {}), ...(rule.dedupe === false ? { dedupe: false } : {}) });
    else unmatched.push(file);
  }
  return { ok: files.length > 0 && unmatched.length === 0, plan, unmatched };
}

/**
 * Resolve the conflict blocks of one file written by `git merge` with `merge.conflictstyle=diff3`.
 * Both sides must have only added lines (an empty base section); a block where either side changed existing lines, or text without a base section, is refused.
 * - `union`: our lines, then the lines of theirs that ours does not already have (blank lines are never deduplicated). Order is kept.
 * - `union-sorted`: the same set of lines, sorted (code-unit order) inside each block; everything outside the blocks is untouched.
 * `union-sorted` with `sortKey` (a regular expression whose first capture is a number, for example `(\\d{13})` for a migration timestamp) sorts the entries numerically and stably instead of by text;
 * a line without a key (a comment, a blank line) stays attached to the keyed line above it; theirs starting with such lines cannot be placed and is refused.
 * @param {string} text @param {'union' | 'union-sorted'} strategy @param {string} [sortKey] @returns {{ok: true, text: string, blocks: number} | {ok: false, reason: string}}
 */
export function resolveConflictMarkers(text, strategy, sortKey = undefined, dedupe = true) {
  const lines = text.split('\n');
  const out = [];
  let blocks = 0;
  let i = 0;
  const isMarker = (line, ch) => line.startsWith(ch.repeat(7)) && (line.length === 7 || line[7] === ' ' || line[7] === '\r');
  while (i < lines.length) {
    if (!isMarker(lines[i], '<')) {
      out.push(lines[i++]);
      continue;
    }
    const ours = [];
    const base = [];
    const theirs = [];
    let section = ours;
    let sawBase = false;
    let closed = false;
    for (i += 1; i < lines.length; i++) {
      const line = lines[i];
      if (isMarker(line, '|') && section === ours) {
        section = base;
        sawBase = true;
      } else if (isMarker(line, '=') && (section === ours || section === base)) section = theirs;
      else if (isMarker(line, '>') && section === theirs) {
        closed = true;
        i += 1;
        break;
      } else if (isMarker(line, '<')) return { ok: false, reason: 'nested conflict markers' };
      else section.push(line);
    }
    if (!closed) return { ok: false, reason: 'unterminated conflict block' };
    if (!sawBase) return { ok: false, reason: 'conflict block has no base section (merge.conflictstyle=diff3 is required)' };
    if (base.length > 0) return { ok: false, reason: 'both sides changed existing lines (not a pure addition)' };
    if (strategy === 'union-sorted' && sortKey) {
      const keyed = sortByKey(ours, theirs, sortKey);
      if (!keyed.ok) return keyed;
      out.push(...keyed.lines);
      blocks++;
      continue;
    }
    const seen = new Set(ours.filter(line => line.trim() !== ''));
    // `dedupe: false` (union only) is git's own union driver: both sides' added lines in order, nothing dropped (blank lines and table rules of markdown stay).
    const added = !dedupe ? theirs : theirs.filter(line => {
      if (line.trim() === '') return true;
      if (seen.has(line)) return false;
      seen.add(line);
      return true;
    });
    const merged = [...ours, ...added];
    out.push(...(strategy === 'union-sorted' ? [...merged].sort((a, b) => (a < b ? -1 : a > b ? 1 : 0)) : merged));
    blocks++;
  }
  if (blocks === 0) return { ok: false, reason: 'no conflict markers (a delete or mode conflict cannot be auto-resolved)' };
  return { ok: true, text: out.join('\n'), blocks };
}

const LOCK_KEYED_SECTIONS = ['importers', 'packages', 'snapshots'];

/** @param {string} line @returns {boolean} whether the line has a YAML comment (a `#` at the start or after whitespace, outside quotes) */
function hasYamlComment(line) {
  let quote = '';
  for (let i = 0; i < line.length; i++) {
    const ch = line[i];
    if (quote) {
      if (ch === quote) quote = '';
      else if (ch === '\\' && quote === '"') i++;
    } else if (ch === "'" || ch === '"') {
      if (i === 0 || /[\s:[{,]/.test(line[i - 1])) quote = ch;
    } else if (ch === '#' && (i === 0 || /\s/.test(line[i - 1]))) return true;
  }
  return false;
}

/** @param {string} value @returns {string} a scalar without the quotes that pnpm may or may not write around it */
function unquoteScalar(value) {
  const v = value.trim();
  const m = /^'((?:[^']|'')*)'$/.exec(v);
  return m ? m[1].replace(/''/g, "'") : v;
}

/** @param {string} raw @returns {boolean} a scalar spelling pnpm never writes and that could hide a missing value (double quotes, null, ~, tags, anchors, aliases) */
function oddScalar(raw) {
  const v = raw.trim();
  return /^["!&*|>]/.test(v) || /^(?:null|Null|NULL|~)$/.test(v);
}

/** A flat flow map `{a: 1, b: 'x'}` (no nesting) as an object, or null when it is anything else. @param {string} text @returns {Record<string, string> | null} */
function parseFlowMap(text) {
  const t = text.trim();
  if (!/^\{.*\}$/.test(t)) return null;
  const inner = t.slice(1, -1).trim();
  if (inner === '') return {};
  if (/[{}[\]]/.test(inner.replace(/'(?:[^']|'')*'|"(?:[^"\\]|\\.)*"/g, ''))) return null;
  const out = /** @type {Record<string, string>} */ ({});
  let rest = inner;
  while (rest !== '') {
    const m = /^([A-Za-z_$][\w$-]*):\s*('(?:[^']|'')*'|"(?:[^"\\]|\\.)*"|[^,]*?)\s*(?:,\s*|$)/.exec(rest);
    if (!m || m[1] in out) return null;
    if (oddScalar(m[2])) return null;
    out[m[1]] = unquoteScalar(m[2]);
    rest = rest.slice(m[0].length);
  }
  return out;
}

/** @param {Record<string, string>} map @returns {string} the one canonical way to write a resolution */
function renderResolution(map) {
  return `    resolution: {${Object.keys(map).sort().map(k => `${k}: ${map[k]}`).join(', ')}}`;
}

/**
 * One lockfile entry in normal form: no comments or blank lines, no trailing whitespace, and `resolution` (flow or block form) written as one sorted flow line.
 * `problems` lists what pnpm itself would never write (comments, tabs, odd indentation, flow structures that are not flat maps or lists).
 * @param {readonly string[]} lines @param {string[]} problems @param {string} label @returns {{text: string, resolution: Record<string, string> | null}}
 */
function normalizeEntry(lines, problems, label) {
  const out = [];
  /** @type {Record<string, string> | null} */
  let resolution = null;
  for (let i = 0; i < lines.length; i++) {
    const raw = lines[i].replace(/\s+$/, '');
    if (raw.trim() === '') continue;
    if (/^\s*#/.test(raw)) {
      problems.push(`${label}: comment line`);
      continue;
    }
    if (/\t/.test(raw.match(/^\s*/)?.[0] ?? '')) problems.push(`${label}: tab indentation`);
    const indent = raw.length - raw.trimStart().length;
    if (indent % 2 !== 0) problems.push(`${label}: odd indentation`);
    if (hasYamlComment(raw)) problems.push(`${label}: comment`);
    const res = /^ {4}resolution:\s*(.*)$/.exec(raw);
    if (res) {
      let map;
      if (res[1] === '') {
        // block form: the following lines indented by six spaces
        map = {};
        while (i + 1 < lines.length && /^ {6}\S/.test(lines[i + 1])) {
          const kv = /^ {6}([A-Za-z_$][\w$-]*):\s*(.*?)\s*$/.exec(lines[++i]);
          if (!kv || kv[1] in map || /^[{[]/.test(kv[2]) || kv[2] === '' || oddScalar(kv[2])) map = null;
          if (!map) break;
          map[kv[1]] = unquoteScalar(kv[2]);
        }
        if (map && Object.keys(map).length === 0) map = null;
      } else map = parseFlowMap(res[1]);
      if (!map) {
        problems.push(`${label}: unrecognised resolution`);
        out.push(raw);
      } else {
        resolution = map;
        out.push(renderResolution(map));
      }
      continue;
    }
    const flow = /:\s+([{[].*)$/.exec(raw);
    if (flow && !(parseFlowMap(flow[1]) || /^\[[^{}[\]]*\]$/.test(flow[1].trim()))) problems.push(`${label}: unrecognised flow structure`);
    out.push(raw);
  }
  return { text: out.join('\n'), resolution };
}

/**
 * Split a pnpm-lock.yaml (v9) into comparable pieces without a YAML parser: `importers`, `packages` and `snapshots` are keyed by their two-space-indented
 * entries (`section/key` -> the entry in normal form, see `normalizeEntry`), every other top-level section is one piece (`section`).
 * `resolutions` holds the parsed `resolution` of every `packages` entry; `problems` lists constructs pnpm does not write. Returns null when it is not a v9 lockfile.
 * @param {string} text @returns {{entries: Map<string, string>, resolutions: Map<string, Record<string, string> | null>, problems: string[]} | null}
 */
export function parsePnpmLock(text) {
  const lines = text.replace(/\r\n/g, '\n').split('\n');
  if (!lines.some(line => /^lockfileVersion:\s*['"]?9\./.test(line))) return null;
  const entries = new Map();
  const resolutions = new Map();
  const problems = /** @type {string[]} */ ([]);
  const seen = new Set();
  let section = null;
  let key = null;
  let buf = [];
  const flush = () => {
    if (section === null) return;
    if (LOCK_KEYED_SECTIONS.includes(section)) {
      if (key === null) return;
      const label = `${section}/${key}`;
      if (entries.has(label)) problems.push(`${sanitizeText(label, 80)}: duplicate entry key`);
      const entry = normalizeEntry(buf, problems, sanitizeText(label, 80));
      entries.set(label, entry.text);
      if (section === 'packages') resolutions.set(label, entry.resolution);
    } else entries.set(section, normalizeEntry(buf, problems, section).text);
  };
  for (const line of lines) {
    if (/^["']/.test(line) && /^(?:'[^']*'|"[^"]*"):/.test(line)) problems.push('quoted top-level key');
    const top = /^([A-Za-z][\w-]*):/.exec(line);
    if (top) {
      flush();
      if (seen.has(top[1])) problems.push(`${top[1]}: duplicate section`);
      seen.add(top[1]);
      section = top[1];
      key = null;
      buf = LOCK_KEYED_SECTIONS.includes(section) ? [] : [line];
      continue;
    }
    if (section === null) continue;
    if (!LOCK_KEYED_SECTIONS.includes(section)) {
      buf.push(line);
      continue;
    }
    const entry = /^ {2}(?:'((?:[^']|'')+)'|"((?:[^"\\]|\\.)+)"|([^\s'"][^\n]*?)):(?:\s|$)/.exec(line);
    if (entry) {
      flush();
      key = entry[1] ?? entry[2] ?? entry[3];
      buf = [line];
    } else if (key !== null) buf.push(line);
    else if (line.trim() !== '') problems.push(`${section}: unexpected line`);
  }
  flush();
  return { entries, resolutions, problems };
}

/** @param {Map<string, string>} a @param {Map<string, string>} b @returns {Set<string>} keys whose entry differs, was added or was removed */
function changedLockKeys(a, b) {
  const out = new Set();
  for (const k of new Set([...a.keys(), ...b.keys()])) if (a.get(k) !== b.get(k)) out.add(k);
  return out;
}

/**
 * Self-check of a recomputed pnpm lockfile before it is accepted. Entries are compared in normal form, so comments, whitespace or flow/block spelling cannot make a key look
 * like the PR's own change; a PR lockfile that contains anything pnpm does not write (comments, odd indentation, unknown flow structures) is refused outright.
 * (a) Against the lock of the side that is not the PR (`other`: the base, or the train so far), the result may differ only in the keys (importers / packages /
 *     snapshots entries, or a whole other section) that the PR's own lock (`member`) changed relative to the merge-base lock (`mergeBase`).

 * (a2) The PR's own entries that the other side did not touch must equal the PR's lock in the result (entries both sides changed are merged and may differ).
 * (b) Read from the parsed `resolution`: refused when (1) a tarball package of an input had an integrity and the result lost it, (2) the result has a package without integrity (tarball, git, directory ...) that is not, entry for entry, the one already on the base branch itself, or (3) a resolution cannot be parsed.
 * `base` is the lock of the base branch itself (default: `other`); `other` may also contain earlier members of the same train.
 * @param {{other: string, member: string, mergeBase: string, result: string, base?: string}} locks @returns {string | null} reason to refuse, or null
 */
export function checkRecomputedLock({ other, member, mergeBase, result, base = other }) {
  const parsed = { other: parsePnpmLock(other), member: parsePnpmLock(member), mergeBase: parsePnpmLock(mergeBase), result: parsePnpmLock(result), base: parsePnpmLock(base) };
  for (const [name, value] of Object.entries(parsed)) if (!value) return `the ${name} lockfile is not a pnpm lockfile v9, so the recomputed one cannot be checked`;
  const { other: o, member: m, mergeBase: b, result: r, base: baseLock } = /** @type {Record<string, NonNullable<ReturnType<typeof parsePnpmLock>>>} */ (parsed);
  if (m.problems.length > 0) return `the PR's lockfile contains what pnpm does not write (${[...new Set(m.problems)].slice(0, 3).join('; ')}); it cannot be compared safely`;
  if (r.problems.length > 0) return `the recomputed lockfile contains what pnpm does not write (${[...new Set(r.problems)].slice(0, 3).join('; ')})`;
  const own = changedLockKeys(b.entries, m.entries);
  const stray = [...changedLockKeys(o.entries, r.entries)].filter(k => !own.has(k));
  if (stray.length > 0) return `the recomputed lockfile changes entries this PR did not change: ${stray.slice(0, 5).map(k => sanitizeText(k, 80)).join(', ')}${stray.length > 5 ? ` (+${stray.length - 5} more)` : ''}`;
  // The PR's own entries that the other side did not touch must come out exactly as the PR wrote them; an entry both sides changed (a shared importer) is merged and may differ from both.
  const otherChanged = changedLockKeys(b.entries, o.entries);
  const rewritten = [...own].filter(k => !otherChanged.has(k) && r.entries.get(k) !== m.entries.get(k));
  if (rewritten.length > 0) return `the recomputed lockfile rewrote entries only this PR changed: ${rewritten.slice(0, 5).map(k => sanitizeText(k, 80)).join(', ')}${rewritten.length > 5 ? ` (+${rewritten.length - 5} more)` : ''}`;
  const hasIntegrity = resolution => typeof resolution?.integrity === 'string' && /^sha(?:1|256|384|512)-[A-Za-z0-9+/=]+$/.test(resolution.integrity);
  const bad = [];
  for (const [k, resolution] of r.resolutions) {
    if (!resolution) {
      bad.push(`${k}: unrecognised resolution`);
      continue;
    }
    // 1. integrity stripped: an input tarball package had one and the result lost it
    if (!hasIntegrity(resolution) && [o, m].some(input => input.resolutions.get(k)?.tarball !== undefined && hasIntegrity(input.resolutions.get(k)))) bad.push(`${k}: integrity removed`);
    // 2. a tarball package without integrity may only be carried over unchanged from the other side (it already was in the base); one the PR adds or changes is for a human
    // 2. any package without an integrity (tarball, git, directory ...) may only be carried over unchanged from the base branch itself, not from the train so far; one the PR adds or changes is for a human
    else if (!hasIntegrity(resolution) && r.entries.get(k) !== baseLock.entries.get(k)) bad.push(`${k}: package without integrity that is not unchanged from the base`);
  }
  if (bad.length > 0) return `the recomputed lockfile has unsafe tarball package(s): ${bad.slice(0, 5).map(x => sanitizeText(x.replace(/^packages\//, ''), 120)).join('; ')}`;
  return null;
}

/** Merge commit subject, e.g. `chore(merge-train): auto-resolve a.md, b.md against main`. @param {readonly string[]} files @param {string} against @returns {string} */
export function autoResolveSubject(files, against) {
  const shown = files.slice(0, 5).map(f => sanitizeText(f, 120));
  return `chore(merge-train): auto-resolve ${shown.join(', ')}${files.length > 5 ? ` (+${files.length - 5} more)` : ''} against ${sanitizeText(against, 60)}`;
}

/**
 * PR comment that tells a member the integrator pushed a merge commit to its branch.
 * @param {{files: readonly string[], against: string, sha: string}} info @returns {string}
 */
export function renderAutoResolveComment({ files, against, sha, baseSha = null }) {
  return [
    `🚂 Merge train auto-resolved conflicts in this PR against ${sanitizeText(against, 60)}${baseSha ? ` (merged ${sanitizeText(against, 60)} at \`${baseSha.slice(0, 12)}\`)` : ''} and pushed merge commit \`${sha.slice(0, 9)}\` to your branch (a plain merge, no rebase, no force push). Conflicting files resolved:`,
    '',
    ...files.slice(0, 20).map(f => `- \`${sanitizeText(f, 120).replace(/`/g, "'")}\``),
    '',
    'Run `git pull` before you change anything on this branch; a push from a stale checkout is rejected, and any push voids the train.',
  ].join('\n');
}

/**
 * Replace the head SHA of members whose branch got an integrator merge commit.
 * @template {{number: number, sha: string}} T @param {readonly T[]} members @param {Readonly<Record<string, string>>} overrides PR number -> new head
 * @returns {T[]}
 */
export function withHeadOverrides(members, overrides) {
  return members.map(m => (typeof overrides[String(m.number)] === 'string' ? { ...m, sha: overrides[String(m.number)] } : m));
}

/** Only a GitHub verdict of CONFLICTING (never UNKNOWN) with a non-empty whitelist triggers a resolve at landing time. @param {string | null | undefined} mergeable @param {readonly unknown[]} rules @returns {boolean} */
export function needsLandingResolve(mergeable, rules) {
  return mergeable === 'CONFLICTING' && rules.length > 0;
}

// ---------- watchdog: a train that sits green or red ----------

/** @param {unknown} value @returns {number | null} epoch ms of a usable timestamp; GitHub's zero time for "not completed" yields null */
function usableTime(value) {
  if (typeof value !== 'string') return null;
  const ms = Date.parse(value);
  return Number.isFinite(ms) && ms > Date.parse('2000-01-01T00:00:00Z') ? ms : null;
}

/**
 * How long the train has been sitting in its current CI state without the integrator acting on it.
 * - green (`success`): minutes since the last check finished (the moment the train could have landed).
 * - red (`failure`): minutes since the first failed check finished (the moment the integrator could have dropped or bisected).
 * Anything else, or no usable timestamps, is `ok`.
 * @param {{state: 'pending' | 'success' | 'failure', checks: readonly {bucket: string, completedAt?: string}[], now: number, greenIdleMinutes: number, redIdleMinutes: number}} input
 * @returns {{kind: 'ok'} | {kind: 'green-idle' | 'red-idle', minutes: number}}
 */
export function watchdogVerdict({ state, checks, now, greenIdleMinutes, redIdleMinutes }) {
  if (state === 'success') {
    const times = checks.map(c => usableTime(c.completedAt)).filter(t => t !== null);
    if (times.length === 0) return { kind: 'ok' };
    const minutes = Math.floor((now - Math.max(...times)) / 60000);
    return minutes >= greenIdleMinutes ? { kind: 'green-idle', minutes } : { kind: 'ok' };
  }
  if (state === 'failure') {
    const times = checks.filter(c => c.bucket === 'fail' || c.bucket === 'cancel').map(c => usableTime(c.completedAt)).filter(t => t !== null);
    if (times.length === 0) return { kind: 'ok' };
    const minutes = Math.floor((now - Math.min(...times)) / 60000);
    return minutes >= redIdleMinutes ? { kind: 'red-idle', minutes } : { kind: 'ok' };
  }
  return { kind: 'ok' };
}

export const WATCHDOG_MARKER_PREFIX = '<!-- merge-train-watchdog ';

/** Hidden marker so a watchdog comment is posted once per train and kind. @param {'green' | 'red' | 'deploy'} kind @returns {string} */
export function watchdogMarker(kind) {
  return `${WATCHDOG_MARKER_PREFIX}${kind} -->`;
}

/** Whether a comment by the integrator already carries the watchdog marker. @param {readonly {author?: {login?: string} | null, body?: string}[]} comments @param {string} selfLogin @param {'green' | 'red' | 'deploy'} kind @returns {boolean} */
export function hasWatchdogComment(comments, selfLogin, kind) {
  return comments.some(c => c.author?.login === selfLogin && typeof c.body === 'string' && c.body.includes(watchdogMarker(kind)));
}

/** One-line warning for `status` and the log. @param {{kind: 'green-idle' | 'red-idle', minutes: number}} verdict @param {number} limit @returns {string} */
/** Comment for a green train that sits, worded by what actually holds it. @param {number} minutes @param {'open' | 'wait' | 'blocked'} gate @returns {string} */
export function renderGreenWatchdogComment(minutes, gate) {
  if (gate === 'blocked') return `🚂 Watchdog: this train has been green for ${minutes} minutes but cannot land: the previous deploy failed. See the ⚠️ deploy comment; fix or re-run the deploy, or run \`deploy-ack\` after handling it.`;
  if (gate === 'wait') return `🚂 Watchdog: this train has been green for ${minutes} minutes and is waiting for the previous deploy to finish before it lands.`;
  return `🚂 Watchdog: this train has been green for ${minutes} minutes without landing. The integrator is landing it now.`;
}

export function renderWatchdogWarning(verdict, limit) {
  return verdict.kind === 'green-idle'
    ? `⚠️ the train has been green for ${verdict.minutes} min (limit ${limit}) and has not landed; \`run\` lands it`
    : `⚠️ the train CI has been red for ${verdict.minutes} min (limit ${limit}) with no drop or bisect; read the failed jobs and \`drop\` the culprit or use \`run --bisect\``;
}

// ---------- pipelined deploy: the deploy runs in the background while the next train builds ----------

/** How long the healthcheck may stay not-OK after the deploy run succeeded before the deploy counts as failed. */
export const HEALTHCHECK_GRACE_MS = 3 * 60 * 1000;

/**
 * @typedef {{branch: string, sha: string, pushedAt: number, status: 'pending' | 'success' | 'failed', detail: string, train: number, members: number[], runId?: string, successSeenAt?: number}} DeployRecord
 */

/**
 * Judge one observation of a background deploy. Pure: the caller fetches the workflow run and the healthcheck answer.
 * - run not seen yet / still running: pending, until `timeoutMinutes` after the push, then failed.
 * - run finished unsuccessfully: failed.
 * - run succeeded: success when no healthcheck is configured or it answered `OK`; otherwise pending for `HEALTHCHECK_GRACE_MS` after the success was first seen, then failed.
 * A record that is no longer pending is returned unchanged.
 * @param {{record: DeployRecord, run: {id: string, status: string, conclusion: string | null} | null, health: string | null, now: number, timeoutMinutes: number, hasHealthcheck: boolean}} input
 * @returns {{status: DeployRecord['status'], detail: string, patch: Partial<DeployRecord>}}
 */
export function decideDeploy({ record, run, health, now, timeoutMinutes, hasHealthcheck }) {
  if (record.status !== 'pending') return { status: record.status, detail: record.detail, patch: {} };
  const overdue = now - record.pushedAt > timeoutMinutes * 60 * 1000;
  if (!run || run.status !== 'completed') {
    if (overdue) return { status: 'failed', detail: `${record.branch} deploy did not finish within ${timeoutMinutes} minutes (run ${run?.id ?? 'not seen'})`, patch: run ? { runId: run.id } : {} };
    return { status: 'pending', detail: run ? `run ${run.id} ${run.status}` : 'waiting for the deploy run to start', patch: run ? { runId: run.id } : {} };
  }
  if (run.conclusion !== 'success') return { status: 'failed', detail: `${record.branch} deploy ${run.conclusion} (run ${run.id})`, patch: { runId: run.id } };
  if (!hasHealthcheck || health === 'OK') {
    return { status: 'success', detail: `${record.branch} deployed ${record.sha.slice(0, 9)} (run ${run.id} success${hasHealthcheck ? ', healthcheck OK' : ''})`, patch: { runId: run.id } };
  }
  const seen = record.successSeenAt ?? now;
  if (now - seen >= HEALTHCHECK_GRACE_MS)
    return { status: 'failed', detail: `${record.branch} deploy run ${run.id} succeeded, but the healthcheck did not return OK within 3 minutes (last: ${sanitizeText(health ?? 'no response', 80) || 'no response'})`, patch: { runId: run.id, successSeenAt: seen } };
  return { status: 'pending', detail: `run ${run.id} succeeded; waiting for the healthcheck (last: ${sanitizeText(health ?? 'no response', 80) || 'no response'})`, patch: { runId: run.id, successSeenAt: seen } };
}

/**
 * May the next train squash-merge into the base? Only after the previous deploy succeeded (or there never was one).
 * `wait`: the previous deploy is still running; `blocked`: it failed and a human has to look (or re-run it, or `deploy-ack`).
 * @param {DeployRecord | null | undefined} record @returns {'open' | 'wait' | 'blocked'}
 */
export function deployGateVerdict(record) {
  if (!record || record.status === 'success') return 'open';
  return record.status === 'pending' ? 'wait' : 'blocked';
}

/** Parse the persisted deploy record; anything malformed is treated as no record. @param {string} text @returns {DeployRecord | null} */
export function parseDeployRecord(text) {
  try {
    const r = JSON.parse(text);
    const ok =
      isPlainObject(r) &&
      ['pending', 'success', 'failed'].includes(r.status) &&
      typeof r.branch === 'string' &&
      /^[0-9a-f]{40,64}$/.test(r.sha) &&
      Number.isFinite(r.pushedAt) &&
      Array.isArray(r.members) &&
      r.members.every(isPrNumber);
    return ok ? { ...r, detail: typeof r.detail === 'string' ? r.detail : '', train: isPrNumber(r.train) ? r.train : 0 } : null;
  } catch {
    return null;
  }
}

/** One line for `status` and the log. @param {DeployRecord | null} record @param {number} now @returns {string} */
export function renderDeployState(record, now) {
  if (!record) return 'no background deploy';
  const minutes = Math.max(0, Math.floor((now - record.pushedAt) / 60000));
  const head = `${record.branch} ${record.sha.slice(0, 9)} pushed ${minutes} min ago by train #${record.train}`;
  if (record.status === 'failed') return `⚠️ ${head}: ${record.detail}. Landing is blocked until it is fixed, re-run to success, or acknowledged with \`deploy-ack\``;
  return `${head}: ${record.status}${record.detail ? ` (${record.detail})` : ''}`;
}

/**
 * Entries of a conflict block sorted by the number in the first capture of `sortKey`. Each keyed line leads a group with the unkeyed lines after it; ours' leading
 * unkeyed lines stay first. A group of theirs whose keyed line (whole text) is already in ours is dropped with its trailing lines.
 * @param {readonly string[]} ours @param {readonly string[]} theirs @param {string} sortKey @returns {{ok: true, lines: string[]} | {ok: false, reason: string}}
 */
export function sortByKey(ours, theirs, sortKey) {
  const re = new RegExp(sortKey);
  /** @param {readonly string[]} lines @returns {{prefix: string[], groups: {key: bigint, lines: string[]}[]} | null} */
  const group = lines => {
    const prefix = [];
    const groups = [];
    for (const line of lines) {
      const m = re.exec(line);
      if (m && m[1] !== undefined) {
        if (!/^\d{1,30}$/.test(m[1])) return null;
        groups.push({ key: BigInt(m[1]), lines: [line] });
      } else if (groups.length > 0) groups[groups.length - 1].lines.push(line);
      else prefix.push(line);
    }
    return { prefix, groups };
  };
  const a = group(ours);
  const b = group(theirs);
  if (!a || !b) return { ok: false, reason: `sortKey captured a value that is not a number` };
  if (a.prefix.some(line => line.trim() !== '') || b.prefix.some(line => line.trim() !== '') || (b.prefix.length > 0 && b.groups.length === 0)) return { ok: false, reason: 'lines without a sort key at the start of a side cannot be placed' };
  const have = new Set(a.groups.map(g => g.lines[0]));
  const added = b.groups.filter(g => !have.has(g.lines[0]));
  const sorted = [...a.groups, ...added].sort((x, y) => (x.key < y.key ? -1 : x.key > y.key ? 1 : 0));
  return { ok: true, lines: [...a.prefix, ...sorted.flatMap(g => g.lines)] };
}
