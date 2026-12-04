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
});

export const MAX_COMMAND_LENGTH = 500;
export const MAX_COMMANDS = 20;
export const MAX_CHECK_TIMEOUT_SECONDS = 600;
export const MAX_DEFERRALS_LIMIT = 20;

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
 * @returns {{base: string, memberLabel: string, failedLabel: string, trainTitlePrefix: string, trainBranchPrefix: string,
 *   maxMembers: number, deploy: null | {branch: string, workflow: string | null, healthcheckUrl: string | null, timeoutMinutes: number},
 *   assembleChecks: readonly string[], assembleCheckTimeoutSeconds: number, maxDeferrals: number, preBoardChecks: readonly string[]}}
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
    if (deploy.branch === out.base) throw new Error('merge-train.json: deploy.branch must not equal base');
    out.deploy = deploy;
  } else {
    out.deploy = { ...DEFAULT_DEPLOY };
  }
  return out;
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

/** @param {string} body @returns {{base: string, members: {number: number, sha: string}[], covered?: Record<string, number>} | null} */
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

/**
 * Subset ancestry: if A's head is a strict ancestor of B's head, A is covered by B (first match wins).
 * @param {readonly {number: number}[]} fresh
 * @param {ReadonlyMap<number, string>} heads
 * @param {(ancestor: string, descendant: string) => boolean} isAncestor
 * @returns {Map<number, number>} covered PR -> covering PR
 */
export function computeCovered(fresh, heads, isAncestor) {
  const covered = new Map();
  for (const a of fresh) {
    for (const b of fresh) {
      if (a.number === b.number || covered.has(a.number)) continue;
      const headA = heads.get(a.number);
      const headB = heads.get(b.number);
      if (headA !== headB && isAncestor(headA, headB)) covered.set(a.number, b.number);
    }
  }
  return covered;
}

/** @template {{number: number}} T @param {readonly T[]} fresh @param {ReadonlyMap<number, number>} covered @param {number} max @returns {{riders: T[], deferred: T[]}} */
export function splitRiders(fresh, covered, max) {
  const eligible = fresh.filter(pr => !covered.has(pr.number));
  return { riders: eligible.slice(0, max), deferred: eligible.slice(max) };
}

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
 * Validate a covered map (subset PR -> superset PR). Every key and value must be a decimal PR number,
 * every value must be a boarded member, and no key may itself be boarded.
 * @param {unknown} covered
 * @param {readonly number[]} memberNumbers
 * @returns {Record<string, number>} normalized map; throws on any violation
 */
export function validateCovered(covered, memberNumbers) {
  if (covered === undefined || covered === null) return {};
  if (!isPlainObject(covered)) throw new Error('covered must be an object');
  const out = {};
  for (const [key, value] of Object.entries(covered)) {
    if (!/^[0-9]+$/.test(key) || !/^[0-9]+$/.test(String(value))) throw new Error(`covered contains an invalid PR number: ${key} -> ${String(value)}`);
    const superset = Number(value);
    if (!memberNumbers.includes(superset)) throw new Error(`covered: #${superset} is not a member of this train`);
    if (memberNumbers.includes(Number(key))) throw new Error(`covered: #${key} must not also be a member of this train`);
    out[key] = superset;
  }
  return out;
}

/**
 * Compare the locally stored meta (authoritative) with the one parsed from the PR body (display only).
 * @param {{base: string, members: {number: number, sha: string}[], covered?: Record<string, number>} | null | undefined} local
 * @param {{base: string, members: {number: number, sha: string}[], covered?: Record<string, number>} | null | undefined} remote
 * @returns {string | null} reason when they cannot be trusted, else null
 */
export function metaMismatch(local, remote) {
  if (!local) return 'No local state record for this train (not assembled by this integrator, or the state file is missing)';
  if (!remote) return 'Cannot read meta from the PR body';
  const canon = m =>
    JSON.stringify({
      base: m.base,
      members: m.members.map(x => [x.number, x.sha]),
      covered: Object.entries(m.covered ?? {}).sort(([a], [b]) => a.localeCompare(b)),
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
export function changedMembers(metaMembers, current, skip = new Set(), base = null) {
  return metaMembers.filter(m => {
    if (skip.has(m.number)) return false;
    const found = current.find(pr => pr.number === m.number);
    return !found || found.headRefOid !== m.sha || (base !== null && found.baseRefName !== base);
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
 * @returns {boolean}
 */
export function memberStillValid(pr, member, base) {
  return Boolean(pr) && pr.isCrossRepository === false && pr.headRefOid === member.sha && pr.baseRefName === base;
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
