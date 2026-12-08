// What moves between devices: the view a holder publishes (relay DESIGN 6.1, type 1) and the full state a new holder warms up from (type 2)
// (EngineState.swift). Plain data in the shapes the wire codec encodes; times are epoch ms, intervals seconds (as Swift).
import type { QueueSnapshot, ActionJob } from './actions';
import type { CheckSnapshot, CheckTarget } from './checkQuery';
import type { EtagEntry, GitHubFailure, QuotaInfo, RateInfo } from './github';
import type { RunnerHistory } from './history';
import type { LiveHandoff } from './live';
import type { NotifyState } from './notify';
import type { RepoRef } from './repo';
import type { TrackerState } from './runTracker';
import type { TrainConfig } from './train';
import type { TrainData } from './trainData';
import type { WaitRequest, WaitRun, WaitState } from './wait';

export const VIEW_SCHEMA = 1;
export const STATE_SCHEMA = 1;

export interface EngineView {
  readonly snapshots: readonly CheckSnapshot[];
  readonly closedPRs: readonly CheckTarget[];
  readonly trainSnapshots: readonly CheckSnapshot[];
  readonly trainData: readonly TrainData[];
  readonly discoveredTrains: readonly TrainConfig[];
  readonly queue: QueueSnapshot;
  /** Organization to its architectures, sorted. */
  readonly knownArchs: Readonly<Record<string, readonly string[]>>;
  readonly runnerHistories: readonly RunnerHistory[];
  readonly failure?: GitHubFailure;
  readonly lastOK?: number;
  readonly polledAt?: number;
  /** Seconds. */
  readonly nextInterval: number;
  readonly waitState: WaitState;
  readonly restRate?: RateInfo;
  readonly graphqlRate?: RateInfo;
  readonly quotaLow: boolean;
  /** Absent until GitHub has answered once; an older holder never sends it. */
  readonly quota?: QuotaInfo;
}

export interface RunTrackerState {
  readonly runs: readonly WaitRun[];
  readonly failedJobs: Readonly<Record<string, readonly string[]>>;
  readonly prSnapshots: readonly CheckSnapshot[];
  readonly acks: Readonly<Record<string, string>>;
  readonly listedAt: Readonly<Record<string, number>>;
  readonly firstSeen: Readonly<Record<string, number>>;
}

export interface EngineState {
  readonly view: EngineView;
  readonly trainAskedAt: Readonly<Record<string, number>>;
  /** Keyed by repo slug. */
  readonly queueAskedAt: Readonly<Record<string, number>>;
  readonly runnersAskedAt: Readonly<Record<string, number>>;
  readonly listedAt: Readonly<Record<string, number>>;
  readonly waiterPolledAt?: number;
  readonly backfilledAt?: number;
  readonly knownJobs: readonly ActionJob[];
  readonly deadRepos: readonly RepoRef[];
  readonly runnerOrgsGone: readonly string[];
  readonly waiters: readonly WaitRequest[];
  readonly tracker: RunTrackerState;
  // Additions of relay 6.1, first implemented here; a Swift decoder ignores keys it does not know.
  readonly etagCache?: readonly EtagEntry[];
  readonly notify?: NotifyState;
  /** Keys notified in the last 48 hours. */
  readonly notifiedKeys?: readonly string[];
  /**
   * The summary card planner's memory; absent: the previous holder did not say (see `LiveHandoff`). A new key on purpose: the single-CI planner of an older build
   * kept its memory in `live`, which a holder of that build would fail to read (its track has another shape). It reads no `liveSummary`, and sees "not known".
   */
  readonly liveSummary?: LiveHandoff;
}

const fromEntries = <V>(m: ReadonlyMap<string | number, V>): Readonly<Record<string, V>> =>
  Object.fromEntries(
    [...m].map(([k, v]) => [String(k), v] as const).sort(([a], [b]) => (a < b ? -1 : a > b ? 1 : 0)),
  );

const toNumberMap = <V>(r: Readonly<Record<string, V>>): Map<number, V> =>
  new Map(Object.entries(r).map(([k, v]) => [Number(k), v] as const));

export function trackerToWire(t: TrackerState): RunTrackerState {
  return {
    runs: t.runs,
    failedJobs: fromEntries(t.failedJobs),
    prSnapshots: [...t.prSnapshots.values()],
    acks: fromEntries(t.acks),
    listedAt: fromEntries(t.listedAt),
    firstSeen: fromEntries(t.firstSeen),
  };
}

export function trackerFromWire(w: RunTrackerState, keyOf: (s: CheckSnapshot) => string): TrackerState {
  return {
    runs: w.runs,
    failedJobs: toNumberMap(w.failedJobs),
    prSnapshots: new Map(w.prSnapshots.map((s) => [keyOf(s), s] as const)),
    acks: new Map(Object.entries(w.acks)),
    listedAt: new Map(Object.entries(w.listedAt)),
    firstSeen: toNumberMap(w.firstSeen),
  };
}
