// What the panel shows, locale-neutral (BoardModel.swift): plain values; every text is a descriptor the host renders.
import type { CheckStatus } from './checkQuery';
import type { Descriptor } from './descriptor';
import type { QuotaInfo } from './github';
import type { RunnerHistory } from './history';
import type { Tone } from './tone';
import type { TrainStatusRow } from './trainStatus';

export type { Tone };

export interface CheckRow {
  readonly name: string;
  readonly status: CheckStatus;
  readonly time: Descriptor;
  readonly url?: string;
}

export interface CIRow {
  readonly id: string;
  readonly sha: string;
  readonly title: string;
  readonly subtitle: string;
  /** Seconds since the run started (host: `Fmt.duration`). */
  readonly elapsedSeconds: number;
  /** Full status for the pop-up, parts to join with " · ". */
  readonly status: readonly Descriptor[];
  /** The one short line on the panel row. */
  readonly rowStatus: readonly Descriptor[];
  readonly tone: Tone;
  readonly segments: readonly CheckStatus[];
  /** The related-sessions line, parts to join with " · "; empty hides it. */
  readonly sessions: readonly Descriptor[];
  readonly checks: readonly CheckRow[];
  readonly eta?: Descriptor;
  readonly prURL?: string;
  readonly runURL?: string;
  readonly stale: boolean;
  readonly notifyOn: boolean;
  readonly failureKey?: string;
  readonly elapsedSort: number;
  /** Seconds until a running CI is expected to be done (median of the workflow's recent runs); absent when unknown. Feeds the Live Activity card. */
  readonly etaSeconds?: number;
  /** Architecture of the runner the oldest queued job waits for ("ARM64", "x64"); absent when its labels name none. */
  readonly runnerLabel?: string;
  /** How long the oldest queued job of this CI has waited, in seconds. */
  readonly waitedSeconds?: number;
}

/** The PR link only when the run belongs to a PR; a direct push to a branch has none. */
export const prLinkURL = (r: CIRow): string | undefined =>
  r.prURL?.includes('/pull/') === true ? r.prURL : undefined;

export type TrainPosition = 'removed' | 'boarded';

export interface TrainRow {
  readonly id: string;
  readonly title: string;
  readonly position: TrainPosition;
  /** Parts to join with " · ". */
  readonly text: readonly Descriptor[];
  readonly tone: Tone;
  readonly url?: string;
  /** Seconds since the latest train comment. */
  readonly sinceSeconds?: number;
  readonly repo: string;
  readonly prTitle: string;
  /** The latest train comment, verbatim. */
  readonly note: string;
  readonly sessionNames: readonly string[];
}

export interface RunnerLine {
  readonly left: Descriptor;
  readonly right: Descriptor;
}

export interface RunnerMemberJob {
  /** Repo name without the owner. */
  readonly repo: string;
  readonly name: string;
  readonly startedAt: number;
}

export type RunnerState = 'busy' | 'idle' | 'offline';

export interface RunnerMember {
  readonly name: string;
  readonly arch: string;
  readonly state: RunnerState;
  readonly busy: boolean;
  readonly job?: RunnerMemberJob;
}

export interface RunnerGroupRow {
  readonly id: string;
  /** "Acme · x64": the host writes the separator; `org` and `arch` are given too. */
  readonly name: Descriptor;
  readonly busy: number;
  readonly total: number;
  readonly queued: number;
  readonly oldestWait: number;
  readonly text: readonly Descriptor[];
  readonly tone: Tone;
  readonly running: readonly RunnerLine[];
  readonly queue: readonly RunnerLine[];
  readonly queueMore: number;
  readonly others: readonly RunnerLine[];
  /** Queue order is a guess from creation times. */
  readonly inferred: boolean;
  readonly org: string;
  /** Empty for a queue-only row (runners not readable). */
  readonly arch: string;
  readonly members: readonly RunnerMember[];
  readonly queuedJobIDs: readonly number[];
  readonly accessDenied: boolean;
}

export type BannerKind = 'githubLogin' | 'rateLimited' | 'offline' | 'sessionFormat';

export interface Banner {
  readonly kind: BannerKind;
  readonly title: Descriptor;
  readonly text: Descriptor;
  readonly command?: string;
}

export type MenuCell = 'running' | 'queued' | 'failure' | 'empty';

export const MENU_COLUMNS = 4;
export const MENU_ROWS = 3;
/** The item always has exactly this many dot slots, so its width never changes. */
export const MENU_SLOT_COUNT = MENU_COLUMNS * MENU_ROWS;

/** What the menu bar item shows, as structured fields. */
export interface MenuStatus {
  readonly running: number;
  readonly queued: number;
  readonly unseenFailure: boolean;
  readonly offline: boolean;
}

export function makeMenuStatus(o: Partial<MenuStatus> = {}): MenuStatus {
  return {
    running: Math.max(0, o.running ?? 0),
    queued: Math.max(0, o.queued ?? 0),
    unseenFailure: o.unseenFailure ?? false,
    offline: o.offline ?? false,
  };
}

export const IDLE_MENU: MenuStatus = makeMenuStatus();

export const menuIsIdle = (m: MenuStatus): boolean => m.running === 0 && m.queued === 0;

const repeat = <T>(v: T, n: number): readonly T[] => Array.from({ length: Math.max(0, n) }, () => v);

/** Always `MENU_SLOT_COUNT` slots, row by row. An unseen failure takes the first slot; running dots follow, then queued, then empty. */
export function menuCells(m: MenuStatus): readonly MenuCell[] {
  const free = MENU_SLOT_COUNT - (m.unseenFailure ? 1 : 0);
  const total = m.running + m.queued;
  let r = m.running;
  let q = m.queued;
  if (total > free) {
    const scaled = Math.round((free * m.running) / total);
    r = m.running === 0 ? 0 : Math.max(1, Math.trunc(scaled));
    if (m.queued > 0) r = Math.min(r, free - 1);
    r = Math.min(r, free);
    q = m.queued === 0 ? 0 : free - r;
  }
  const used: readonly MenuCell[] = [...repeat<MenuCell>('running', r), ...repeat<MenuCell>('queued', q)];
  return [
    ...(m.unseenFailure ? (['failure'] as const) : []),
    ...used,
    ...repeat<MenuCell>('empty', free - used.length),
  ];
}

export type CIOutcome = 'failed' | 'passed' | 'pending' | 'other';

export interface CIResult {
  readonly key: string;
  readonly sha: string;
  readonly outcome: CIOutcome;
  readonly failedNames: readonly string[];
  readonly checkCount: number;
  readonly finishedAt?: number;
  readonly startedAt?: number;
  readonly sessionKey: string;
  readonly sessionNames: readonly string[];
  /** "widget #25" */
  readonly label: string;
  readonly prURL?: string;
  readonly runURL?: string;
}

export interface BoardState {
  readonly updatedAt: number;
  readonly ci: readonly CIRow[];
  readonly train: readonly TrainRow[];
  /** One row per merge train repo, whether or not one of your PRs rides it. */
  readonly trainStatus: readonly TrainStatusRow[];
  /** Repos of the train rows, sorted (the host joins them with its separator). */
  readonly trainRepos: readonly string[];
  readonly runners: readonly RunnerGroupRow[];
  readonly banners: readonly Banner[];
  readonly results: readonly CIResult[];
  readonly runnerFull: boolean;
  /** Per organization: the last day of jobs and runner counts behind the usage line and the Gantt chart. */
  readonly runnerHistory: Readonly<Record<string, RunnerHistory>>;
  readonly menu: MenuStatus;
  readonly failureKeys: readonly string[];
  /** The account quota behind the "quota left" line; absent until GitHub has answered. A follower shows the holder's. */
  readonly quota?: QuotaInfo;
}

export const emptyBoard = (updatedAt: number): BoardState => ({
  updatedAt,
  ci: [],
  train: [],
  trainStatus: [],
  trainRepos: [],
  runners: [],
  banners: [],
  results: [],
  runnerFull: false,
  runnerHistory: {},
  menu: IDLE_MENU,
  failureKeys: [],
});

export const trainRunning = (b: BoardState): boolean => b.train.some((t) => t.position === 'boarded');
export const failedCount = (b: BoardState): number => b.ci.filter((r) => r.tone === 'fail').length;
export const isCalm = (b: BoardState): boolean =>
  b.ci.length === 0 && b.train.length === 0 && b.runners.every((r) => r.queued === 0 && r.busy === 0);
