// Merge train status per repo, locale-neutral (TrainStatus.swift): who drives, which stage the train is in, how many PRs wait,
// when it last released, and whether the integrator stalled. The one status line is a list of descriptors (`TrainText` renders in the host).
import { desc, fmt } from './descriptor';
import type { Descriptor } from './descriptor';
import type { Prefs } from './prefs';
import type { Tone } from './tone';
import { isStalled, lastActivity, trainDataId, trainPhase } from './trainData';
import type { TrainData, TrainPassenger, TrainPhase } from './trainData';
import type { WaitTrain } from './wait';

export interface TrainLine {
  readonly number: number;
  readonly title: string;
  readonly url: string;
  /** Members only: already merged. */
  readonly merged: boolean;
  /** The PR author's login, when the data says. */
  readonly author?: string;
}

/** What a stall notification says, as data (`NoticeEvent.stall`). */
export interface StallInfo {
  readonly activityAgeSec: number;
  readonly driver?: string;
}

/** One merge train repo on the panel. */
export interface TrainStatusRow {
  readonly id: string;
  readonly repo: string;
  readonly name: string;
  readonly phase: TrainPhase;
  readonly driver?: string;
  readonly trainNumber?: number;
  readonly trainTitle: string;
  readonly trainURL?: string;
  readonly waiting: readonly TrainLine[];
  readonly removed: readonly TrainLine[];
  readonly members: readonly TrainLine[];
  readonly lastRelease?: number;
  readonly releaseIsDeploy: boolean;
  readonly lastActivity?: number;
  readonly stalled: boolean;
  readonly unreadable: boolean;
  /** The one status line of the row, parts to join with " · ". */
  readonly status: readonly Descriptor[];
  readonly tone: Tone;
  /** Present when `stalled`. */
  readonly stall?: StallInfo;
}

export const trainRowURL = (r: TrainStatusRow): string => r.trainURL ?? `https://github.com/${r.repo}/pulls`;

/** "32 min ago", "3 hr ago": minutes below an hour, then hours. */
export function trainAgo(seconds: number): Descriptor {
  const minutes = Math.max(0, Math.trunc(seconds / 60));
  return minutes < 60 ? desc('%d min ago', minutes) : desc('%d hr ago', Math.trunc(minutes / 60));
}

export function phaseText(phase: TrainPhase, trainNumber: number | undefined): Descriptor {
  const n = trainNumber === undefined ? '' : String(trainNumber);
  switch (phase.kind) {
    case 'idle':
      return desc('Idle');
    case 'waiting':
      return desc('Waiting to assemble');
    case 'ci':
      return phase.total === 0
        ? desc('Train #%@ · starting CI', n)
        : desc('Train #%1$@ · CI %2$d/%3$d', n, phase.done, phase.total);
    case 'failed':
      return desc('Train #%@ · CI failed', n);
    case 'merging':
      return phase.total === 0
        ? desc('Train #%@ · merging', n)
        : desc('Train #%1$@ · merging %2$d/%3$d', n, phase.landed, phase.total);
    case 'deploying':
      return desc('Train #%@ · deploying', n);
    case 'released':
      return desc('Just released');
  }
}

export function stalledParts(activityAgeSec: number, driver: string | undefined): readonly Descriptor[] {
  return [
    desc('Integrator may have stopped'),
    desc('Last activity %@', trainAgo(activityAgeSec)),
    ...(driver === undefined ? [] : [desc('Driver %@', driver)]),
  ];
}

const lines = (list: readonly TrainPassenger[]): readonly TrainLine[] =>
  [...list]
    .sort((a, b) => a.number - b.number)
    .map((p) => ({
      number: p.number,
      title: p.title,
      url: p.url,
      merged: false,
      ...optional('author', p.author),
    }));

const optional = <K extends string, V>(key: K, v: V | undefined): { readonly [P in K]?: V } =>
  (v === undefined ? {} : { [key]: v }) as { readonly [P in K]?: V };

export function trainStatusRow(d: TrainData, now: number, minutes: number): TrainStatusRow {
  const name =
    d.repo
      .split('/')
      .filter((p) => p !== '')
      .pop() ?? d.repo;
  if (!d.readable) {
    return {
      id: trainDataId(d),
      repo: d.repo,
      name,
      phase: { kind: 'idle' },
      trainTitle: '',
      waiting: [],
      removed: [],
      members: [],
      releaseIsDeploy: false,
      stalled: false,
      unreadable: true,
      status: [
        d.configInvalid
          ? desc('Invalid merge train settings in .github/merge-train.json')
          : desc("Can't read this repo's merge train (no access)"),
      ],
      tone: 'neutral',
    };
  }
  const phase = trainPhase(d, now);
  const stalled = isStalled(d, now, minutes);
  const last = lastActivity(d);
  const open = new Set([...d.passengers, ...d.removed].map((p) => p.number));
  const byNumber = new Map<number, TrainPassenger>();
  for (const p of [...d.passengers, ...d.removed]) if (!byNumber.has(p.number)) byNumber.set(p.number, p);
  const members: readonly TrainLine[] = (d.train?.members ?? []).map((n) => ({
    number: n,
    title: byNumber.get(n)?.title ?? '',
    url: byNumber.get(n)?.url ?? `https://github.com/${d.repo}/pull/${n}`,
    merged: !open.has(n),
    ...optional('author', byNumber.get(n)?.author),
  }));
  let status: readonly Descriptor[];
  let tone: Tone = 'neutral';
  let stall: StallInfo | undefined;
  if (stalled && last !== undefined) {
    const age = (now - last) / 1000;
    status = stalledParts(age, d.driver);
    stall = { activityAgeSec: age, ...optional('driver', d.driver) };
    tone = 'warn';
  } else {
    status = [
      ...(d.train !== undefined && d.driver !== undefined ? [desc('%@ driving', d.driver)] : []),
      phaseText(phase, d.train?.number),
      ...(d.passengers.length > 0 ? [desc('%d waiting', d.passengers.length)] : []),
      ...(d.removed.length > 0 ? [desc('%d removed', d.removed.length)] : []),
      ...(d.lastRelease === undefined
        ? []
        : [
            desc(
              '%@ %@',
              desc(d.releaseIsDeploy ? 'Last release' : 'Last merge'),
              fmt('dayTime', d.lastRelease, now),
            ),
          ]),
    ];
    tone =
      phase.kind === 'failed'
        ? 'fail'
        : phase.kind === 'ci' || phase.kind === 'merging' || phase.kind === 'deploying'
          ? 'run'
          : 'neutral';
  }
  return {
    id: trainDataId(d),
    repo: d.repo,
    name,
    phase,
    ...optional('driver', d.driver),
    ...optional('trainNumber', d.train?.number),
    trainTitle: d.train?.title ?? '',
    ...optional('trainURL', d.train?.url),
    waiting: lines(d.passengers),
    removed: lines(d.removed),
    members,
    ...optional('lastRelease', d.lastRelease),
    releaseIsDeploy: d.releaseIsDeploy,
    ...optional('lastActivity', last),
    stalled,
    unreadable: false,
    status,
    tone,
    ...optional('stall', stall),
  };
}

export function trainStatusRows(
  data: readonly TrainData[],
  now: number,
  prefs: Pick<Prefs, 'trainStallMinutes'>,
): readonly TrainStatusRow[] {
  return [...data]
    .sort((a, b) => (trainDataId(a) < trainDataId(b) ? -1 : trainDataId(a) > trainDataId(b) ? 1 : 0))
    .map((d) => trainStatusRow(d, now, prefs.trainStallMinutes));
}

/** A train row as `waitboard train` prints it (`WaitState.Train.init(_:data:)`). */
export function waitTrainOf(row: TrainStatusRow, data: TrainData | undefined): WaitTrain {
  const base = {
    repo: row.repo,
    phase: row.phase.kind,
    readable: !row.unreadable,
    waiting: row.waiting.length,
    removed: row.removed.length,
    stalled: row.stalled,
    releaseIsDeploy: row.releaseIsDeploy,
    ...optional('driver', row.driver),
    ...optional('trainPR', row.trainNumber),
    ...optional('trainURL', row.trainURL),
    ...optional('lastActivityAt', row.lastActivity),
    ...optional('lastReleaseAt', row.lastRelease),
  };
  const phaseNumbers =
    row.phase.kind === 'ci'
      ? { ciDone: row.phase.done, ciTotal: row.phase.total }
      : row.phase.kind === 'merging'
        ? { membersMerged: row.phase.landed, membersTotal: row.phase.total }
        : {};
  const withMembers =
    row.trainNumber !== undefined && !('membersTotal' in phaseNumbers)
      ? {
          ...phaseNumbers,
          membersTotal: row.members.length,
          membersMerged: row.members.filter((m) => m.merged).length,
        }
      : phaseNumbers;
  const ci = data?.ci;
  const withCI =
    ci !== undefined && !('ciTotal' in withMembers) && row.trainNumber !== undefined
      ? { ...withMembers, ciDone: ci.done, ciTotal: ci.total }
      : withMembers;
  return { ...base, ...withCI };
}

/**
 * The one English line wire v1 still carries as `NoticeEvent.stallText` (a rendered string in Swift's wire; wire v2 drops it).
 * Renderers prefer the structured `stall`.
 */
export function stallTextEnglish(info: StallInfo): string {
  const minutes = Math.max(0, Math.trunc(info.activityAgeSec / 60));
  const ago = minutes < 60 ? `${minutes} min ago` : `${Math.trunc(minutes / 60)} hr ago`;
  return [
    'Integrator may have stopped',
    `Last activity ${ago}`,
    ...(info.driver === undefined ? [] : [`Driver ${info.driver}`]),
  ].join(' · ');
}
