// Wire v1: exactly what Swift `JSONEncoder` (`WaitJSON.encoder`) writes today (DESIGN 3.2, 3.3), as codecs over the engine's types.
// `encodePayload` writes the canonical JSON of a `{schema, body}` object; `decodePayload` validates and rejects unknown schema numbers.
import type { ActionJob, ActionRunner, QueueSnapshot } from '../actions';
import type { CheckItem, CheckSnapshot, CheckTarget, TrainComment } from '../checkQuery';
import type { EngineState, EngineView, RunTrackerState } from '../engineState';
import type { LiveActivityState, LiveHandoff, LiveRow, LiveTrack } from '../live';
import type { EtagEntry, GitHubFailure, QuotaInfo, RateInfo } from '../github';
import type { EstimatedCapacity, GanttJob, RunnerCountSample, RunnerHistory } from '../history';
import type { NoticeEntry, NoticeEvent } from '../notice';
import type { NotifyState } from '../notify';
import type { DevicePrefs, SharedPrefs } from '../prefs';
import { defaultSharedPrefs, sanitizeSharedPrefs } from '../prefs';
import type { GitContext, RepoRef } from '../repo';
import type { Session, SessionChild } from '../session';
import type { TrainConfig } from '../train';
import { normalizeTrainConfig } from '../train';
import type { TrainCI, TrainData, TrainPassenger, TrainPRInfo } from '../trainData';
import type { StallInfo } from '../trainStatus';
import type {
  WaitAck,
  WaitCounts,
  WaitPR,
  WaitQuota,
  WaitRate,
  WaitRequest,
  WaitRun,
  WaitSource,
  WaitState,
  WaitTrain,
} from '../wait';
import type { DeviceManifest, SessionManifest } from '../watch';
import {
  arr,
  asObject,
  bool,
  canonicalJSON,
  custom,
  date,
  DecodeFailure,
  int,
  nullable,
  num,
  obj,
  oneOf,
  opt,
  record,
  req,
  sortedStrings,
  str,
  withDefault,
} from './codec';
import type { Codec } from './codec';

export const WIRE_SCHEMAS = { view: 1, handoff: 1, event: 1, wait: 1, manifest: 1, sharedPrefs: 1 } as const;

export class EngineSchemaError extends Error {
  constructor(
    readonly payloadType: string,
    readonly path: string,
    message: string,
  ) {
    super(`${payloadType}: ${message}`);
    this.name = 'EngineSchemaError';
  }
}

// MARK: building blocks

const repoRef: Codec<RepoRef> = obj<RepoRef>({ owner: req(str), name: req(str) });
const gitContext: Codec<GitContext> = obj<GitContext>({
  repo: req(repoRef),
  branch: opt(str),
  isWorktree: req(bool),
});
const rateInfo: Codec<RateInfo> = obj<RateInfo>({ limit: req(int), remaining: req(int), resetAt: opt(date) });
const quotaInfo: Codec<QuotaInfo> = obj<QuotaInfo>({
  limit: req(int),
  remaining: req(int),
  resetAt: opt(date),
  usedThisHour: req(int),
});

/** Synthesized `Codable` of an enum with associated values: `{"<case>": {"_0": …, "_1": …}}` (labelled values keep their label). */
const caseObject = (
  j: unknown,
  p: string,
): { readonly name: string; readonly body: Readonly<Record<string, unknown>> } => {
  const o = asObject(j, p);
  const names = Object.keys(o);
  const name = names[0];
  if (names.length !== 1 || name === undefined) throw new DecodeFailure(p, 'a single-case object');
  return { name, body: asObject(o[name], `${p}.${name}`) };
};

const checkTarget: Codec<CheckTarget> = custom<CheckTarget>(
  (t) =>
    t.kind === 'pr'
      ? { pr: { _0: repoRef.encode(t.repo), _1: t.number } }
      : { branch: { _0: repoRef.encode(t.repo), _1: t.branch } },
  (j, p) => {
    const { name, body } = caseObject(j, p);
    const repo = repoRef.decode(body['_0'], `${p}.${name}._0`);
    if (name === 'pr') return { kind: 'pr', repo, number: int.decode(body['_1'], `${p}.pr._1`) };
    if (name === 'branch') return { kind: 'branch', repo, branch: str.decode(body['_1'], `${p}.branch._1`) };
    throw new DecodeFailure(p, 'pr | branch');
  },
);

const gitHubFailure: Codec<GitHubFailure> = custom<GitHubFailure>(
  (f) => {
    switch (f.kind) {
      case 'rateLimited':
        return { rateLimited: f.resetAt === undefined ? {} : { resetAt: date.encode(f.resetAt) } };
      case 'http':
        return { http: { _0: f.status } };
      default:
        return { [f.kind]: {} };
    }
  },
  (j, p) => {
    const { name, body } = caseObject(j, p);
    switch (name) {
      case 'notLoggedIn':
      case 'offline':
      case 'forbidden':
      case 'notFound':
      case 'malformed':
        return { kind: name };
      case 'rateLimited':
        return body['resetAt'] === undefined
          ? { kind: 'rateLimited' }
          : { kind: 'rateLimited', resetAt: date.decode(body['resetAt'], `${p}.rateLimited.resetAt`) };
      case 'http':
        return { kind: 'http', status: int.decode(body['_0'], `${p}.http._0`) };
      default:
        throw new DecodeFailure(p, 'a GitHubFailure case');
    }
  },
);

// MARK: sessions and manifests

const sessionChild: Codec<SessionChild> = obj<SessionChild>({
  id: req(str),
  href: req(str),
  kind: req(str),
  title: opt(str),
});
const session: Codec<Session> = obj<Session>({
  id: req(str),
  name: req(str),
  phase: req(oneOf('working', 'blocked', 'done', 'other')),
  cwd: req(str),
  children: req(arr(sessionChild)),
  updatedAt: opt(date),
  lastTerminalAt: opt(date),
  cliVersion: opt(str),
});
const sessionManifest: Codec<SessionManifest> = obj<SessionManifest>({
  sessions: req(arr(session)),
  contexts: req(record(gitContext)),
  formatUnreadable: req(bool),
  total: req(int),
  timeZone: req(str),
  updatedAt: req(date),
});
const devicePrefs: Codec<DevicePrefs> = obj<DevicePrefs>({
  notifyCIFailed: req(bool),
  notifyCIDone: req(bool),
  notifyRunnerQueue: req(bool),
  notifyTrainStall: req(bool),
  ciScope: req(oneOf('all', 'marked')),
  quietStartMinute: opt(int),
  quietEndMinute: opt(int),
  mutedUntil: opt(date),
  timeZone: req(str),
});
const deviceManifest: Codec<DeviceManifest> = obj<DeviceManifest>({
  sessions: opt(sessionManifest),
  prefs: req(devicePrefs),
  timeZone: req(str),
  publishedAt: req(date),
});

// MARK: checks, queue, trains

const checkItem: Codec<CheckItem> = obj<CheckItem>({
  name: req(str),
  status: req(oneOf('pass', 'fail', 'run', 'queue', 'cancelled')),
  startedAt: opt(date),
  completedAt: opt(date),
  url: opt(str),
  workflow: opt(str),
  runURL: opt(str),
});
const trainComment: Codec<TrainComment> = obj<TrainComment>({
  body: req(str),
  at: opt(date),
  author: opt(str),
});
const checkSnapshot: Codec<CheckSnapshot> = obj<CheckSnapshot>({
  target: req(checkTarget),
  prTitle: opt(str),
  prURL: opt(str),
  prOpen: req(bool),
  isDraft: req(bool),
  headRef: opt(str),
  labels: req(arr(str)),
  comments: req(arr(trainComment)),
  sha: req(str),
  headline: req(str),
  committedAt: opt(date),
  checks: req(arr(checkItem)),
  fetchedAt: req(date),
});

const actionJob: Codec<ActionJob> = obj<ActionJob>({
  id: req(int),
  runID: req(int),
  repo: req(repoRef),
  name: req(str),
  labels: req(arr(str)),
  status: req(str),
  createdAt: req(date),
  startedAt: opt(date),
  runnerName: opt(str),
  workflow: req(str),
  runNumber: req(int),
  runURL: req(str),
  headSHA: req(str),
  headBranch: req(str),
  completedAt: opt(date),
  runnerID: opt(int),
  conclusion: opt(str),
});
const actionRunner: Codec<ActionRunner> = obj<ActionRunner>({
  id: req(int),
  org: req(str),
  name: req(str),
  online: req(bool),
  busy: req(bool),
  labels: req(arr(str)),
});
const queueSnapshot: Codec<QueueSnapshot> = obj<QueueSnapshot>({
  jobs: req(arr(actionJob)),
  runners: req(arr(actionRunner)),
  runnerOrgsDenied: req(arr(str)),
  fetchedAt: req(date),
});

/** Hand-added entries saved before the newer fields existed decode with the kit's defaults (Swift `init(from:)`). */
const trainConfig: Codec<TrainConfig> = custom<TrainConfig>(
  (c) =>
    obj<TrainConfig>({
      repo: req(str),
      memberLabel: req(str),
      failedLabel: req(str),
      trainTitlePrefix: req(str),
      base: req(str),
      trainBranchPrefix: req(str),
      deployBranch: opt(str),
    }).encode(c),
  (j, p) => {
    const c = normalizeTrainConfig(asObject(j, p));
    if (c === null) throw new DecodeFailure(p, 'a train config with a repo');
    return c;
  },
);
const trainPRInfo: Codec<TrainPRInfo> = obj<TrainPRInfo>({
  number: req(int),
  title: req(str),
  url: req(str),
  author: opt(str),
  headSha: req(str),
  updatedAt: opt(date),
  members: req(arr(int)),
});
const trainPassenger: Codec<TrainPassenger> = obj<TrainPassenger>({
  number: req(int),
  title: req(str),
  url: req(str),
  updatedAt: opt(date),
  author: opt(str),
});
const trainCI: Codec<TrainCI> = obj<TrainCI>({
  done: req(int),
  total: req(int),
  failed: req(int),
  finishedAt: opt(date),
});
const trainData: Codec<TrainData> = obj<TrainData>({
  repo: req(str),
  readable: req(bool),
  configInvalid: req(bool),
  driver: opt(str),
  train: opt(trainPRInfo),
  ci: opt(trainCI),
  passengers: req(arr(trainPassenger)),
  removed: req(arr(trainPassenger)),
  lastRelease: opt(date),
  releaseIsDeploy: req(bool),
  lastComment: opt(date),
  commentAuthor: opt(str),
  closedTrainAuthor: opt(str),
  closedFetchedAt: opt(date),
  fetchedAt: req(date),
});

// MARK: runner history

const ganttJob: Codec<GanttJob> = obj<GanttJob>({
  id: req(int),
  repo: req(str),
  labels: req(arr(str)),
  workflow: req(str),
  jobName: req(str),
  branch: req(str),
  runner: req(str),
  conclusion: opt(str),
  queuedAt: req(date),
  startedAt: opt(date),
  completedAt: opt(date),
});
const runnerCount: Codec<RunnerCountSample> = obj<RunnerCountSample>({
  ts: req(date),
  arch: req(str),
  online: req(int),
  busy: req(int),
});
const estimatedCapacity: Codec<EstimatedCapacity> = obj<EstimatedCapacity>({
  arch: req(str),
  total: req(int),
  busy: req(int),
});
const runnerHistory: Codec<RunnerHistory> = obj<RunnerHistory>({
  org: req(str),
  jobs: req(arr(ganttJob)),
  counts: req(arr(runnerCount)),
  hiddenArchs: req(sortedStrings),
  now: req(date),
  util: req(arr(nullable(num))),
  capacityEstimated: req(bool),
  estimatedNow: req(arr(estimatedCapacity)),
});

// MARK: wait state

const waitCounts: Codec<WaitCounts> = obj<WaitCounts>({
  pass: req(int),
  fail: req(int),
  run: req(int),
  queue: req(int),
  cancelled: req(int),
});
const waitRun: Codec<WaitRun> = obj<WaitRun>({
  repo: req(str),
  id: req(int),
  workflow: req(str),
  headSha: req(str),
  branch: req(str),
  event: req(str),
  pr: opt(int),
  status: req(str),
  conclusion: opt(str),
  failedJobs: req(arr(str)),
  url: req(str),
  createdAt: opt(date),
  updatedAt: req(date),
});
const waitPR: Codec<WaitPR> = obj<WaitPR>({
  repo: req(str),
  number: req(int),
  headSha: req(str),
  open: req(bool),
  url: req(str),
  checks: req(waitCounts),
  failedChecks: req(arr(str)),
  updatedAt: req(date),
});
const waitQuota: Codec<WaitQuota> = obj<WaitQuota>({
  limit: req(int),
  remaining: req(int),
  resetAt: opt(date),
});
const waitRate: Codec<WaitRate> = obj<WaitRate>({ rest: opt(waitQuota), graphql: opt(waitQuota) });
const waitAck: Codec<WaitAck> = obj<WaitAck>({ id: req(str), status: req(str) });
const waitTrain: Codec<WaitTrain> = obj<WaitTrain>({
  repo: req(str),
  phase: req(str),
  readable: req(bool),
  driver: opt(str),
  trainPR: opt(int),
  trainURL: opt(str),
  ciDone: opt(int),
  ciTotal: opt(int),
  membersTotal: opt(int),
  membersMerged: opt(int),
  waiting: req(int),
  removed: req(int),
  stalled: req(bool),
  lastActivityAt: opt(date),
  lastReleaseAt: opt(date),
  releaseIsDeploy: req(bool),
});
const waitSource: Codec<WaitSource> = obj<WaitSource>({
  mode: req(str),
  holder: opt(str),
  holderKind: opt(str),
  degraded: req(bool),
});
const waitState: Codec<WaitState> = obj<WaitState>({
  version: req(int),
  updatedAt: req(date),
  pollInterval: req(num),
  pid: opt(int),
  runs: req(arr(waitRun)),
  prs: req(arr(waitPR)),
  rate: req(waitRate),
  waits: req(arr(waitAck)),
  trains: withDefault(arr(waitTrain), []),
  source: opt(waitSource),
});
const waitRequest: Codec<WaitRequest> = obj<WaitRequest>({
  id: req(str),
  kind: req(oneOf('run', 'pr', 'sha')),
  repo: req(str),
  run: opt(int),
  pr: opt(int),
  sha: opt(str),
  workflow: opt(str),
  createdAt: req(date),
  expiresAt: req(date),
});

// MARK: notice events

const noticeEntry: Codec<NoticeEntry> = obj<NoticeEntry>({
  key: req(str),
  label: req(str),
  short: req(str),
  failed: req(bool),
  failedNames: req(arr(str)),
  checkCount: req(int),
  duration: opt(num),
  session: req(str),
  prURL: opt(str),
  runURL: opt(str),
  dedupeKey: req(str),
});
const stallInfo: Codec<StallInfo> = obj<StallInfo>({ activityAgeSec: req(num), driver: opt(str) });
const noticeEvent: Codec<NoticeEvent> = obj<NoticeEvent>({
  id: req(str),
  kind: req(oneOf('ciFailed', 'ciPassed', 'ciMixed', 'runnerQueue', 'trainStalled', 'summary')),
  rowKey: opt(str),
  passCount: req(int),
  failCount: req(int),
  entries: req(arr(noticeEntry)),
  sessionKey: req(str),
  groupName: req(str),
  queued: req(int),
  oldestWait: req(num),
  thresholdMinutes: req(int),
  trainName: req(str),
  stallText: req(str),
  stall: opt(stallInfo),
  dedupeKeys: req(arr(str)),
});

// MARK: view and handoff

const engineView: Codec<EngineView> = obj<EngineView>({
  snapshots: req(arr(checkSnapshot)),
  closedPRs: req(arr(checkTarget)),
  trainSnapshots: req(arr(checkSnapshot)),
  trainData: req(arr(trainData)),
  discoveredTrains: req(arr(trainConfig)),
  queue: req(queueSnapshot),
  knownArchs: req(record(sortedStrings)),
  runnerHistories: req(arr(runnerHistory)),
  failure: opt(gitHubFailure),
  lastOK: opt(date),
  polledAt: opt(date),
  nextInterval: req(num),
  waitState: req(waitState),
  restRate: opt(rateInfo),
  graphqlRate: opt(rateInfo),
  quotaLow: req(bool),
  quota: opt(quotaInfo),
});

/** One row of the summary card (Swift `LiveRow`). */
const liveRow: Codec<LiveRow> = obj<LiveRow>({
  rowId: req(str),
  repo: req(str),
  ref: req(str),
  phase: req(oneOf('queued', 'running', 'passed', 'failed')),
  done: req(int),
  total: req(int),
  etaAt: opt(date),
  failedName: opt(str),
  failedCount: req(int),
  runner: opt(str),
  queuedSince: opt(date),
  train: req(bool),
  url: opt(str),
  finishedAt: opt(date),
});

/** Body version 2: the one summary card. A body of version 1 (a single CI, no `rows`) does not decode. */
const liveVersion: Codec<2> = {
  encode: (v) => v,
  decode: (j, p) => {
    if (j !== 2) throw new DecodeFailure(p, 'live body version 2');
    return 2;
  },
};

/** The sealed body of a Live Activity event (Swift `LiveActivityState`); dates are whole seconds on the wire. */
const liveActivityState: Codec<LiveActivityState> = obj<LiveActivityState>({
  type: req(oneOf('live')),
  v: req(liveVersion),
  rows: req(arr(liveRow)),
  waiting: req(int),
  fastestEtaAt: opt(date),
  startedAt: req(date),
  updatedAt: req(date),
});

const liveTrack: Codec<LiveTrack> = obj<LiveTrack>({
  liveId: req(str),
  state: req(liveActivityState),
  tracked: req(arr(liveRow)),
  pushedAt: req(date),
  started: opt(arr(str)),
});
const liveHandoff: Codec<LiveHandoff> = obj<LiveHandoff>({ track: opt(liveTrack) });

export const encodeLiveState = (s: LiveActivityState): string => canonicalJSON(liveActivityState.encode(s));

/**
 * What a holder seals for a phone's widget (relay DESIGN 7.5): `{sealedAt, state}`, the card and the time (ms) it was sealed at, which the widget checks against
 * its 8 hour horizon. The widget reads the card itself from `state`; `sealedAt` is not part of the card.
 */
export const encodeLiveSealed = (s: LiveActivityState, sealedAtMs: number): string =>
  canonicalJSON({ sealedAt: sealedAtMs, state: liveActivityState.encode(s) });

export function decodeLiveSealed(text: string): {
  readonly sealedAt: number;
  readonly state: LiveActivityState;
} {
  try {
    const j = asObject(JSON.parse(text), '$');
    const sealedAt = j['sealedAt'];
    if (typeof sealedAt !== 'number' || !Number.isInteger(sealedAt))
      throw new DecodeFailure('$.sealedAt', 'integer');
    return { sealedAt, state: liveActivityState.decode(j['state'], '$.state') };
  } catch (e) {
    throw new EngineSchemaError('event', '$', e instanceof Error ? e.message : 'not a sealed live card');
  }
}

export function decodeLiveState(text: string): LiveActivityState {
  try {
    return liveActivityState.decode(JSON.parse(text), '$');
  } catch (e) {
    throw new EngineSchemaError('event', '$', e instanceof Error ? e.message : 'not a live state');
  }
}

const runTracker: Codec<RunTrackerState> = obj<RunTrackerState>({
  runs: req(arr(waitRun)),
  failedJobs: req(record(arr(str))),
  prSnapshots: req(arr(checkSnapshot)),
  acks: req(record(str)),
  listedAt: req(record(date)),
  firstSeen: req(record(date)),
});

const etagEntry: Codec<EtagEntry> = obj<EtagEntry>({ path: req(str), etag: req(str), body: req(str) });

const outcome = oneOf('failed', 'passed', 'pending', 'other');
const notifyState: Codec<NotifyState> = obj<NotifyState>({
  lastOutcome: req(
    record(
      obj<{ sha: string; outcome: NotifyState['lastOutcome'][string]['outcome'] }>({
        sha: req(str),
        outcome: req(outcome),
      }),
    ),
  ),
  recent: req(
    record(
      obj<NotifyState['recent'][string]>({ at: req(num), entries: req(arr(noticeEntry)), id: req(str) }),
    ),
  ),
  runnerAlerted: req(sortedStrings),
  trainAlerted: req(sortedStrings),
  suppressed: req(obj<NotifyState['suppressed']>({ pass: req(int), fail: req(int) })),
  wasMuted: req(bool),
});

const engineState: Codec<EngineState> = obj<EngineState>({
  view: req(engineView),
  trainAskedAt: req(record(date)),
  queueAskedAt: req(record(date)),
  runnersAskedAt: req(record(date)),
  listedAt: req(record(date)),
  waiterPolledAt: opt(date),
  backfilledAt: opt(date),
  knownJobs: req(arr(actionJob)),
  deadRepos: req(arr(repoRef)),
  runnerOrgsGone: req(sortedStrings),
  waiters: req(arr(waitRequest)),
  tracker: req(runTracker),
  etagCache: opt(arr(etagEntry)),
  notify: opt(notifyState),
  notifiedKeys: opt(sortedStrings),
  liveSummary: opt(liveHandoff),
});

/**
 * The preferences every owner device shares (type 6). Writing is exact; reading is field by field (`sanitizeSharedPrefs`): a field that is missing or out of range keeps
 * its default, so one bad field never costs the others, and the caller overlays the result on what it already has.
 */
/** The shared preferences with the order stamp every owner device checks (`prefsRev` 1...2^53-1, `writtenAt` in ms); see `PrefsStamp` in relay-crypto. */
export type SharedPrefsBody = SharedPrefs & { readonly prefsRev: number; readonly writtenAt: number };

const sharedPrefsCodec: Codec<SharedPrefsBody> = custom<SharedPrefsBody>(
  (p) =>
    obj<SharedPrefsBody>({
      prefsRev: req(int),
      writtenAt: req(int),
      extraRepos: req(arr(str)),
      removedRepos: req(arr(str)),
      trainRepos: req(arr(trainConfig)),
      runnerQueueMinutes: req(int),
      trainStallMinutes: req(int),
      activePollSeconds: req(int),
      idlePollSeconds: req(int),
      historyDays: req(int),
      markedTargets: req(arr(str)),
      hiddenRunnerOrgs: req(arr(str)),
      hiddenRunnerArchs: req(arr(str)),
      notifyOn: req(oneOf('activeDevice', 'allDevices')),
      ownerLogin: opt(str),
    }).encode(p),
  (j) => {
    const r = typeof j === 'object' && j !== null ? (j as Record<string, unknown>) : {};
    const rev = r['prefsRev'];
    const at = r['writtenAt'];
    return {
      ...sanitizeSharedPrefs(j, defaultSharedPrefs()),
      prefsRev: typeof rev === 'number' && Number.isInteger(rev) ? rev : 0,
      writtenAt: typeof at === 'number' && Number.isInteger(at) ? at : 0,
    };
  },
);

// MARK: payload API

export interface PayloadBodies {
  readonly view: EngineView;
  readonly handoff: EngineState;
  readonly event: NoticeEvent;
  readonly manifest: DeviceManifest;
  readonly sharedPrefs: SharedPrefsBody;
  readonly wait: WaitState;
  readonly waitRequest: WaitRequest;
}
export type PayloadType = keyof PayloadBodies;
export interface Payload<T extends PayloadType> {
  readonly schema: number;
  readonly body: PayloadBodies[T];
}

const SCHEMA: Readonly<Record<PayloadType, number>> = {
  view: 1,
  handoff: 1,
  event: 1,
  manifest: 1,
  sharedPrefs: 1,
  wait: 1,
  waitRequest: 1,
};

const codecs: { readonly [T in PayloadType]: Codec<PayloadBodies[T]> } = {
  view: engineView,
  handoff: engineState,
  event: noticeEvent,
  manifest: deviceManifest,
  sharedPrefs: sharedPrefsCodec,
  wait: waitState,
  waitRequest,
};

/** A payload of the current schema. */
export const payload = <T extends PayloadType>(type: T, body: PayloadBodies[T]): Payload<T> => ({
  schema: SCHEMA[type],
  body,
});

/** The canonical JSON string of `{schema, body}`: every host seals exactly these bytes. */
export function encodePayload<T extends PayloadType>(type: T, p: Payload<T>): string {
  return canonicalJSON({ schema: p.schema, body: (codecs[type] as Codec<PayloadBodies[T]>).encode(p.body) });
}

/** Parses and validates; unknown fields are ignored, unknown `schema` numbers and malformed bodies throw `EngineSchemaError`. */
export function decodePayload<T extends PayloadType>(type: T, text: string): Payload<T> {
  let json: unknown;
  try {
    json = JSON.parse(text);
  } catch {
    throw new EngineSchemaError(type, '$', 'not JSON');
  }
  try {
    const o = asObject(json, '$');
    const schema = int.decode(o['schema'], '$.schema');
    if (schema !== SCHEMA[type]) throw new DecodeFailure('$.schema', `schema ${SCHEMA[type]}`);
    return { schema, body: (codecs[type] as Codec<PayloadBodies[T]>).decode(o['body'], '$.body') };
  } catch (e) {
    if (e instanceof DecodeFailure) throw new EngineSchemaError(type, e.path, e.message);
    throw e;
  }
}

/** The body alone, as a Swift `JSONEncoder` writes the type (files such as `state.json` and request files carry no envelope). */
export function encodeBody<T extends PayloadType>(type: T, body: PayloadBodies[T]): string {
  return canonicalJSON((codecs[type] as Codec<PayloadBodies[T]>).encode(body));
}

export function decodeBody<T extends PayloadType>(type: T, text: string): PayloadBodies[T] {
  let json: unknown;
  try {
    json = JSON.parse(text);
  } catch {
    throw new EngineSchemaError(type, '$', 'not JSON');
  }
  try {
    return (codecs[type] as Codec<PayloadBodies[T]>).decode(json, '$');
  } catch (e) {
    if (e instanceof DecodeFailure) throw new EngineSchemaError(type, e.path, e.message);
    throw e;
  }
}

/** A session manifest as Swift's `SessionManifest` encodes it (the shadow host feeds the sessions it loaded). */
export function decodeSessionManifest(text: string): SessionManifest {
  try {
    return sessionManifest.decode(JSON.parse(text), '$');
  } catch (e) {
    if (e instanceof DecodeFailure) throw new EngineSchemaError('manifest', e.path, e.message);
    throw new EngineSchemaError('manifest', '$', 'not JSON');
  }
}
