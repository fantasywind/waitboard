// Merge train configuration (Train.swift): which repos run a train and with which labels.
import { asObject, asText, base64Decode, isObject, tryParseJSON, utf8Decode } from './json';
import { URLSafety } from './github';
import { repoFromSlug } from './repo';

export interface TrainConfig {
  readonly repo: string;
  readonly memberLabel: string;
  readonly failedLabel: string;
  readonly trainTitlePrefix: string;
  /** The branch trains merge into. */
  readonly base: string;
  readonly trainBranchPrefix: string;
  /** The branch the integrator pushes after landing; absent: no deploy. */
  readonly deployBranch?: string;
}

export const TRAIN_DEFAULTS = {
  memberLabel: 'merge-train',
  failedLabel: 'train-failed',
  trainTitlePrefix: 'train:',
  base: 'main',
  trainBranchPrefix: 'train/',
  deployBranch: 'staging',
} as const;

export function makeTrainConfig(repo: string, over: Partial<TrainConfig> = {}): TrainConfig {
  return { repo, ...TRAIN_DEFAULTS, ...over };
}

export const trainId = (c: TrainConfig): string => c.repo.toLowerCase();

export const trainLabels = (c: TrainConfig): ReadonlySet<string> => new Set([c.memberLabel, c.failedLabel]);

/** Names that reach request paths and branch matching come from a file in the repo, so they are checked before use. */
export function isValidTrainConfig(c: TrainConfig): boolean {
  const r = repoFromSlug(c.repo);
  return (
    URLSafety.isSafeRefName(c.base) &&
    URLSafety.isSafeRefName(c.trainBranchPrefix, true) &&
    (c.deployBranch === undefined || URLSafety.isSafeRefName(c.deployBranch)) &&
    r !== null &&
    URLSafety.isSafeRefName(r.owner) &&
    URLSafety.isSafeRefName(r.name) &&
    !r.owner.includes('/') &&
    !r.name.includes('/')
  );
}

/** A repo's `.github/merge-train.json`; keys it leaves out get the defaults. */
export function parseTrainConfig(text: string, repo: string): TrainConfig | null {
  const parsed = tryParseJSON(text);
  const o = parsed === null ? undefined : asObject(parsed.value);
  if (o === undefined) return null;
  const d = TRAIN_DEFAULTS;
  // `deploy` left out: the kit's default deploy branch; `null`: no deploy; an object: its `branch` (default staging)
  const deploy: string | undefined =
    o['deploy'] === null
      ? undefined
      : isObject(o['deploy'])
        ? (asText(o['deploy']['branch']) ?? d.deployBranch)
        : d.deployBranch;
  return {
    repo,
    memberLabel: asText(o['memberLabel']) ?? d.memberLabel,
    failedLabel: asText(o['failedLabel']) ?? d.failedLabel,
    trainTitlePrefix: asText(o['trainTitlePrefix']) ?? d.trainTitlePrefix,
    base: asText(o['base']) ?? d.base,
    trainBranchPrefix: asText(o['trainBranchPrefix']) ?? d.trainBranchPrefix,
    ...(deploy === undefined ? {} : { deployBranch: deploy }),
  };
}

/** The same file as the contents API returns it (base64 in `content`). */
export function trainConfigFromContents(json: unknown, repo: string): TrainConfig | null {
  const o = asObject(json);
  const encoded = o === undefined ? undefined : o['content'];
  if (typeof encoded !== 'string') return null;
  const bytes = base64Decode(encoded.replace(/\n/g, ''));
  const text = bytes === null ? null : utf8Decode(bytes);
  return text === null ? null : parseTrainConfig(text, repo);
}

/** Hand-added entries saved before base, branch prefix and deploy branch existed decode with the kit's defaults (Swift `init(from:)`). */
export function normalizeTrainConfig(raw: unknown): TrainConfig | null {
  const o = asObject(raw);
  const repo = o === undefined ? undefined : o['repo'];
  if (o === undefined || typeof repo !== 'string') return null;
  const str = (k: string, d: string): string => (typeof o[k] === 'string' ? (o[k] as string) : d);
  const hasDeploy = 'deployBranch' in o;
  const deploy = hasDeploy
    ? typeof o['deployBranch'] === 'string'
      ? (o['deployBranch'] as string)
      : undefined
    : TRAIN_DEFAULTS.deployBranch;
  return {
    repo,
    memberLabel: str('memberLabel', TRAIN_DEFAULTS.memberLabel),
    failedLabel: str('failedLabel', TRAIN_DEFAULTS.failedLabel),
    trainTitlePrefix: str('trainTitlePrefix', TRAIN_DEFAULTS.trainTitlePrefix),
    base: str('base', TRAIN_DEFAULTS.base),
    trainBranchPrefix: str('trainBranchPrefix', TRAIN_DEFAULTS.trainBranchPrefix),
    ...(deploy === undefined ? {} : { deployBranch: deploy }),
  };
}

/** Repos found with a config file, then those added by hand; a hand-added entry for the same repo wins. */
export function effectiveTrains(
  discovered: readonly TrainConfig[],
  manual: readonly TrainConfig[],
): ReadonlyMap<string, TrainConfig> {
  return [...discovered, ...manual].reduce(
    (m, c) => new Map(m).set(trainId(c), c),
    new Map<string, TrainConfig>(),
  );
}
