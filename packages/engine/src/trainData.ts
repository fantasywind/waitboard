// What GitHub said about one repo's merge train, before any interpretation, and the stage logic on top of it (TrainStatus.swift).
// The stages follow plugins/merge-train/skills/adopt-merge-train/kit/train.mjs (`tick`): one open train PR at a time, opened by the
// integrator's own account; CI pending -> wait; CI red -> the integrator drops a member or bisects; CI green -> squash-merge the members
// one by one, push the deploy branch, close the train PR.

export interface TrainPRInfo {
  readonly number: number;
  readonly title: string;
  readonly url: string;
  readonly author?: string;
  readonly headSha: string;
  /** Epoch ms. */
  readonly updatedAt?: number;
  /** The members the integrator recorded in the PR body, in train order. */
  readonly members: readonly number[];
}

export interface TrainPassenger {
  readonly number: number;
  readonly title: string;
  readonly url: string;
  readonly updatedAt?: number;
  /** The PR author's login; absent in data from before it was recorded. */
  readonly author?: string;
}

/** Check runs of the train PR's head. */
export interface TrainCI {
  readonly done: number;
  readonly total: number;
  readonly failed: number;
  /** When the last check finished (only meaningful once every check has). */
  readonly finishedAt?: number;
}

export const ciFailed = (c: TrainCI): boolean => c.failed > 0;
export const ciGreen = (c: TrainCI): boolean => c.total > 0 && c.done === c.total && c.failed === 0;

export interface TrainData {
  readonly repo: string;
  /** False when GitHub refused or does not know the repo: the row then says so instead of showing an error. */
  readonly readable: boolean;
  /** `.github/merge-train.json` names branches that are not usable (see `isValidTrainConfig`). */
  readonly configInvalid: boolean;
  readonly driver?: string;
  readonly train?: TrainPRInfo;
  readonly ci?: TrainCI;
  /** Open PRs carrying the member label (without the train PR itself). */
  readonly passengers: readonly TrainPassenger[];
  /** Open PRs carrying the failed label and no member label. */
  readonly removed: readonly TrainPassenger[];
  /** The deploy branch's newest commit, or (no deploy branch) when the latest train PR closed. */
  readonly lastRelease?: number;
  readonly releaseIsDeploy: boolean;
  /** The newest comment starting with the train emoji, repo wide. */
  readonly lastComment?: number;
  /** Authors seen on trains, kept to name the driver when no train PR is open. */
  readonly commentAuthor?: string;
  readonly closedTrainAuthor?: string;
  readonly closedFetchedAt?: number;
  readonly fetchedAt: number;
}

export const trainDataId = (d: TrainData): string => d.repo.toLowerCase();

export function newTrainData(repo: string, fetchedAt: number): TrainData {
  return {
    repo,
    readable: true,
    configInvalid: false,
    passengers: [],
    removed: [],
    releaseIsDeploy: false,
    fetchedAt,
  };
}

export type TrainPhase =
  | { readonly kind: 'idle' }
  | { readonly kind: 'waiting' }
  | { readonly kind: 'ci'; readonly done: number; readonly total: number }
  | { readonly kind: 'failed' }
  | { readonly kind: 'merging'; readonly landed: number; readonly total: number }
  | { readonly kind: 'deploying' }
  | { readonly kind: 'released' };

/** How long after a release (with nobody waiting) the train still reads "just released" (seconds). */
export const RELEASED_WINDOW = 15 * 60;

/** Members already gone from the open list (merged), by the numbers recorded in the train PR. */
export function landedCount(d: TrainData): number {
  if (d.train === undefined) return 0;
  const open = new Set([...d.passengers, ...d.removed].map((p) => p.number));
  return d.train.members.filter((n) => !open.has(n)).length;
}

export function trainPhase(d: TrainData, now: number): TrainPhase {
  if (d.train === undefined) {
    if (d.passengers.length > 0) return { kind: 'waiting' };
    if (d.lastRelease !== undefined && (now - d.lastRelease) / 1000 < RELEASED_WINDOW && now >= d.lastRelease)
      return { kind: 'released' };
    return { kind: 'idle' };
  }
  const ci = d.ci;
  if (ci === undefined || ci.total <= 0) return { kind: 'ci', done: 0, total: 0 };
  if (ciFailed(ci)) return { kind: 'failed' };
  if (!ciGreen(ci)) return { kind: 'ci', done: ci.done, total: ci.total };
  const landed = landedCount(d);
  const total = d.train.members.length;
  return landed >= total && total > 0 ? { kind: 'deploying' } : { kind: 'merging', landed, total };
}

/** The latest sign of life: the train PR, the newest train comment, the last release, the last check finishing and the newest waiting PR. */
export function lastActivity(d: TrainData): number | undefined {
  const passengerTimes = d.passengers.flatMap((p) => (p.updatedAt === undefined ? [] : [p.updatedAt]));
  const all = [
    d.train?.updatedAt,
    d.lastComment,
    d.lastRelease,
    d.ci?.finishedAt,
    passengerTimes.length === 0 ? undefined : Math.max(...passengerTimes),
  ].flatMap((t) => (t === undefined ? [] : [t]));
  return all.length === 0 ? undefined : Math.max(...all);
}

/**
 * People wait and nothing has moved for `minutes`. A train PR whose CI is still running is never a stall: the integrator has nothing to do until it ends.
 * A green train that does not merge, a red one nobody judges and PRs nobody boards all count.
 */
export function isStalled(d: TrainData, now: number, minutes: number): boolean {
  const last = lastActivity(d);
  if (!d.readable || d.passengers.length === 0 || last === undefined) return false;
  if (trainPhase(d, now).kind === 'ci') return false;
  return (now - last) / 1000 > minutes * 60;
}
