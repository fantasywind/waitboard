// User preferences (Prefs.swift) split the way the relay does (relay 8.5): shared across devices and local to one device.
// `Prefs.decodeTolerant` (UserDefaults) stays in the host.
import type { ZonePort } from './ports';
import { normalizeArch, normalizeArchKeys } from './runner';
import { isValidTrainConfig } from './train';

export type CIScope = 'all' | 'marked';
export type NotifyOn = 'activeDevice' | 'allDevices';

/** Structural copy of Swift `TrainConfig`; the train module's own type is assignable to it. */
export interface TrainConfigPref {
  readonly repo: string;
  readonly memberLabel: string;
  readonly failedLabel: string;
  readonly trainTitlePrefix: string;
  readonly base: string;
  readonly trainBranchPrefix: string;
  readonly deployBranch?: string;
}

/** Shared by every device (relay type 6 `sharedPrefs`). */
export interface SharedPrefs {
  readonly extraRepos: readonly string[];
  readonly removedRepos: readonly string[];
  /** Repos added by hand to the merge train list; repos with `.github/merge-train.json` are found on their own. */
  readonly trainRepos: readonly TrainConfigPref[];
  readonly runnerQueueMinutes: number;
  /** A merge train with people waiting and no activity for this long raises the stall notification. */
  readonly trainStallMinutes: number;
  readonly activePollSeconds: number;
  readonly idlePollSeconds: number;
  readonly historyDays: number;
  readonly markedTargets: readonly string[];
  /** Organizations whose runners are neither fetched nor shown. */
  readonly hiddenRunnerOrgs: readonly string[];
  /** "org|arch" runner groups that are fetched but not shown. */
  readonly hiddenRunnerArchs: readonly string[];
  readonly notifyOn: NotifyOn;
  readonly ownerLogin?: string;
}

/** Stays on one device (Swift `DevicePrefs`). `mutedUntil` is epoch ms. */
export interface DevicePrefs {
  readonly notifyCIFailed: boolean;
  readonly notifyCIDone: boolean;
  readonly notifyRunnerQueue: boolean;
  readonly notifyTrainStall: boolean;
  /** Scope of the "CI passed" notifications (failures are governed by `notifyCIFailed` only). */
  readonly ciScope: CIScope;
  /** Minutes after midnight; only failures get through. */
  readonly quietStartMinute?: number;
  readonly quietEndMinute?: number;
  readonly mutedUntil?: number;
  /** IANA identifier of the device's zone. */
  readonly timeZone: string;
}

/** Swift `Prefs`: the single-device preferences struct, i.e. shared and device fields without the relay-only ones. */
export type Prefs = Omit<SharedPrefs, 'notifyOn' | 'ownerLogin'> & Omit<DevicePrefs, 'timeZone'>;

export function defaultPrefs(): Prefs {
  return {
    extraRepos: [],
    removedRepos: [],
    trainRepos: [],
    runnerQueueMinutes: 30,
    ciScope: 'all',
    notifyCIFailed: true,
    notifyCIDone: true,
    notifyRunnerQueue: true,
    notifyTrainStall: true,
    trainStallMinutes: 20,
    activePollSeconds: 15,
    idlePollSeconds: 60,
    historyDays: 30,
    markedTargets: [],
    hiddenRunnerOrgs: [],
    hiddenRunnerArchs: [],
  };
}

export function defaultSharedPrefs(): SharedPrefs {
  const {
    notifyCIFailed: _a,
    notifyCIDone: _b,
    notifyRunnerQueue: _c,
    notifyTrainStall: _d,
    ciScope: _e,
    ...shared
  } = defaultPrefs();
  return { ...shared, notifyOn: 'activeDevice' };
}

export function defaultDevicePrefs(timeZone: string = 'UTC'): DevicePrefs {
  return {
    notifyCIFailed: true,
    notifyCIDone: true,
    notifyRunnerQueue: true,
    notifyTrainStall: true,
    ciScope: 'all',
    timeZone,
  };
}

// MARK: runner architecture keys

/** Whether the "org|arch" group is hidden; stored names are compared by architecture, so "Linux x64" and "x64" are the same group. */
export function isRunnerArchHidden(
  prefs: Pick<SharedPrefs, 'hiddenRunnerArchs'>,
  org: string,
  arch: string,
): boolean {
  return normalizeArchKeys(prefs.hiddenRunnerArchs).includes(`${org}|${normalizeArch(arch)}`);
}

/** Show or hide an architecture group, replacing any stored spelling of it (Swift `setRunnerArch`, without mutation). */
export function withRunnerArch<P extends Pick<SharedPrefs, 'hiddenRunnerArchs'>>(
  prefs: P,
  org: string,
  arch: string,
  shown: boolean,
): P {
  const key = `${org}|${normalizeArch(arch)}`;
  const kept = normalizeArchKeys(prefs.hiddenRunnerArchs).filter((k) => k !== key);
  return { ...prefs, hiddenRunnerArchs: shown ? kept : [...kept, key] };
}

export function isMuted(prefs: Pick<DevicePrefs, 'mutedUntil'>, nowMs: number): boolean {
  return prefs.mutedUntil !== undefined && prefs.mutedUntil > nowMs;
}

/**
 * `timeZone`: the zone of the device the hours belong to (the relay holder judges for each device, and an agent itself runs in UTC).
 * Without a zone, or with one `zones` does not know, the hours are judged in UTC.
 */
export function inQuietHours(
  prefs: Pick<DevicePrefs, 'quietStartMinute' | 'quietEndMinute'>,
  nowMs: number,
  zones: ZonePort,
  timeZone?: string,
): boolean {
  const s = prefs.quietStartMinute;
  const e = prefs.quietEndMinute;
  if (s === undefined || e === undefined || s === e) return false;
  const offset = timeZone === undefined ? 0 : (zones.offsetMinutes(timeZone, nowMs) ?? 0);
  const m = (((Math.floor(nowMs / 60_000) + offset) % 1440) + 1440) % 1440;
  return s < e ? m >= s && m < e : m >= s || m < e;
}

// MARK: shared preferences on the relay (relay 8.5, type 6)

/** The fields of `SharedPrefs`, in the order they are written. A device that changes one of them sends that field only (see `overlaySharedPrefs`). */
export const SHARED_PREF_KEYS = [
  'extraRepos',
  'removedRepos',
  'trainRepos',
  'runnerQueueMinutes',
  'trainStallMinutes',
  'activePollSeconds',
  'idlePollSeconds',
  'historyDays',
  'markedTargets',
  'hiddenRunnerOrgs',
  'hiddenRunnerArchs',
  'notifyOn',
  'ownerLogin',
] as const satisfies readonly (keyof SharedPrefs)[];
export type SharedPrefKey = (typeof SHARED_PREF_KEYS)[number];

/** What a value read from the relay may look like. A field outside these limits is dropped and the device keeps what it has (a poll interval of one second would burn the GitHub quota). Swift `SharedPrefs.limits` carries the same numbers. */
export const SHARED_PREFS_LIMITS = {
  repos: 500,
  trainRepos: 50,
  markedTargets: 500,
  runnerOrgs: 100,
  runnerArchs: 200,
  text: 200,
  targetText: 300,
  minutes: { min: 1, max: 1440 },
  activePollSeconds: { min: 10, max: 3600 },
  idlePollSeconds: { min: 30, max: 3600 },
  historyDays: { min: 1, max: 365 },
} as const;

const REPO_SLUG = /^[A-Za-z0-9_.-]{1,100}\/[A-Za-z0-9_.-]{1,100}$/;
/** `owner/name`; a dot segment is not a name (it would walk out of the path the request is built from). */
const isRepoSlug = (s: string): boolean =>
  REPO_SLUG.test(s) && s.split('/').every((p) => p !== '.' && p !== '..');
const ORG_NAME = /^[A-Za-z0-9_.-]{1,100}$/;
const LOGIN = /^[A-Za-z0-9-]{1,39}$/;
const TARGET_KEY = /^[A-Za-z0-9_.-]{1,100}\/[A-Za-z0-9_.-]{1,100}[#@].+$/s;
const noControl = (s: string): boolean =>
  [...s].every((c) => c.charCodeAt(0) > 0x1f && c.charCodeAt(0) !== 0x7f);

const isRecord = (v: unknown): v is Readonly<Record<string, unknown>> =>
  typeof v === 'object' && v !== null && !Array.isArray(v);

const stringList = (v: unknown, max: number, ok: (s: string) => boolean): readonly string[] | undefined => {
  if (!Array.isArray(v) || v.length > max) return undefined;
  const out: string[] = [];
  for (const x of v as readonly unknown[]) {
    if (typeof x !== 'string' || !ok(x)) return undefined;
    out.push(x);
  }
  return out;
};

const intIn = (v: unknown, r: { readonly min: number; readonly max: number }): number | undefined =>
  typeof v === 'number' && Number.isInteger(v) && v >= r.min && v <= r.max ? v : undefined;

const text = (v: unknown): string | undefined =>
  typeof v === 'string' && v.length <= SHARED_PREFS_LIMITS.text && noControl(v) ? v : undefined;

function trainList(v: unknown): readonly TrainConfigPref[] | undefined {
  if (!Array.isArray(v) || v.length > SHARED_PREFS_LIMITS.trainRepos) return undefined;
  const out: TrainConfigPref[] = [];
  for (const x of v as readonly unknown[]) {
    if (!isRecord(x) || typeof x['repo'] !== 'string' || !isRepoSlug(x['repo'])) return undefined;
    const memberLabel = text(x['memberLabel']);
    const failedLabel = text(x['failedLabel']);
    const trainTitlePrefix = text(x['trainTitlePrefix']);
    const base = text(x['base']);
    const trainBranchPrefix = text(x['trainBranchPrefix']);
    if (
      memberLabel === undefined ||
      failedLabel === undefined ||
      trainTitlePrefix === undefined ||
      base === undefined ||
      trainBranchPrefix === undefined
    )
      return undefined;
    const deploy = x['deployBranch'] === undefined ? undefined : text(x['deployBranch']);
    if (x['deployBranch'] !== undefined && deploy === undefined) return undefined;
    const config: TrainConfigPref = {
      repo: x['repo'],
      memberLabel,
      failedLabel,
      trainTitlePrefix,
      base,
      trainBranchPrefix,
      ...(deploy === undefined ? {} : { deployBranch: deploy }),
    };
    // the branch names reach request paths: the same check as for a config file of a repo
    if (!isValidTrainConfig(config)) return undefined;
    out.push(config);
  }
  return out;
}

const L = SHARED_PREFS_LIMITS;

/**
 * Apply what another device sealed on top of `base`, one field at a time. A field that is missing or fails its check keeps the value in `base`; a body that is not an object
 * changes nothing. Never throws.
 */
export function sanitizeSharedPrefs(raw: unknown, base: SharedPrefs): SharedPrefs {
  if (!isRecord(raw)) return base;
  const pick = <V>(v: V | undefined, fallback: V): V => (v === undefined ? fallback : v);
  const owner =
    typeof raw['ownerLogin'] === 'string' && LOGIN.test(raw['ownerLogin'])
      ? raw['ownerLogin']
      : base.ownerLogin;
  return {
    extraRepos: pick(stringList(raw['extraRepos'], L.repos, isRepoSlug), base.extraRepos),
    removedRepos: pick(stringList(raw['removedRepos'], L.repos, isRepoSlug), base.removedRepos),
    trainRepos: pick(trainList(raw['trainRepos']), base.trainRepos),
    runnerQueueMinutes: pick(intIn(raw['runnerQueueMinutes'], L.minutes), base.runnerQueueMinutes),
    trainStallMinutes: pick(intIn(raw['trainStallMinutes'], L.minutes), base.trainStallMinutes),
    activePollSeconds: pick(intIn(raw['activePollSeconds'], L.activePollSeconds), base.activePollSeconds),
    idlePollSeconds: pick(intIn(raw['idlePollSeconds'], L.idlePollSeconds), base.idlePollSeconds),
    historyDays: pick(intIn(raw['historyDays'], L.historyDays), base.historyDays),
    markedTargets: pick(
      stringList(
        raw['markedTargets'],
        L.markedTargets,
        (s) =>
          s.length <= L.targetText &&
          TARGET_KEY.test(s) &&
          noControl(s) &&
          isRepoSlug(s.split(/[#@]/, 1)[0] ?? ''),
      ),
      base.markedTargets,
    ),
    hiddenRunnerOrgs: pick(
      stringList(raw['hiddenRunnerOrgs'], L.runnerOrgs, (s) => ORG_NAME.test(s) && s !== '.' && s !== '..'),
      base.hiddenRunnerOrgs,
    ),
    hiddenRunnerArchs: pick(
      stringList(
        raw['hiddenRunnerArchs'],
        L.runnerArchs,
        (s) => s.length <= L.text && noControl(s) && s.includes('|'),
      ),
      base.hiddenRunnerArchs,
    ),
    notifyOn:
      raw['notifyOn'] === 'activeDevice' || raw['notifyOn'] === 'allDevices'
        ? raw['notifyOn']
        : base.notifyOn,
    ...(owner === undefined ? {} : { ownerLogin: owner }),
  };
}

const SET_LIKE: ReadonlySet<SharedPrefKey> = new Set([
  'removedRepos',
  'markedTargets',
  'hiddenRunnerOrgs',
  'hiddenRunnerArchs',
]);

const sameValue = (k: SharedPrefKey, a: unknown, b: unknown): boolean => {
  if (SET_LIKE.has(k) && Array.isArray(a) && Array.isArray(b))
    return JSON.stringify([...(a as string[])].sort()) === JSON.stringify([...(b as string[])].sort());
  return JSON.stringify(a) === JSON.stringify(b);
};

/** The fields in which `next` differs from `prev`. The lists that are sets by meaning are compared without their order. */
export function changedSharedPrefs(prev: SharedPrefs, next: SharedPrefs): readonly SharedPrefKey[] {
  return SHARED_PREF_KEYS.filter((k) => !sameValue(k, prev[k], next[k]));
}

/** `base` with the given fields taken from `from`: two devices that changed different fields do not overwrite each other. */
export function overlaySharedPrefs(
  base: SharedPrefs,
  from: SharedPrefs,
  keys: readonly SharedPrefKey[],
): SharedPrefs {
  const named: readonly string[] = keys;
  const kept = Object.entries(base).filter(([k]) => !named.includes(k));
  const laid = keys.flatMap((k) => (from[k] === undefined ? [] : [[k, from[k]] as const]));
  return Object.fromEntries([...kept, ...laid]) as unknown as SharedPrefs;
}
