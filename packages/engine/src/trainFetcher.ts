// Reads one merge train repo from GitHub (TrainFetcher.swift): the open PR list (train PR, waiting and removed PRs), the train PR's checks,
// the newest train comment and the last release. Every request is a plain REST GET with an ETag (an unchanged answer is a free 304) and counts as `train`.
import { GitHubError, URLSafety } from './github';
import { trustedTrainAuthors } from './trainAuthors';
import type { GitHubClient, GitHubFailure } from './github';
import { asArray, asInt, asObject, asString, objectsOf, tryParseJSON } from './json';
import type { JsonObject } from './json';
import { isValidTrainConfig } from './train';
import type { TrainConfig } from './train';
import { newTrainData } from './trainData';
import type { TrainCI, TrainData, TrainPassenger, TrainPRInfo } from './trainData';
import { isoOf } from './util';

/** With people waiting or a train on the road the repo is looked at every minute, otherwise every 5 minutes (seconds). */
export const TRAIN_ACTIVE_EVERY = 60;
export const TRAIN_IDLE_EVERY = 300;
/** The list of closed train PRs (for the last merge time when there is no deploy branch) is refreshed at most this often (seconds). */
const CLOSED_EVERY = 300;

export const isTrainActive = (d: TrainData | undefined): boolean =>
  d === undefined || d.train !== undefined || d.passengers.length > 0;

export const isTrainDue = (d: TrainData | undefined, asked: number | undefined, now: number): boolean =>
  asked === undefined ||
  (now - asked) / 1000 >= (isTrainActive(d) ? TRAIN_ACTIVE_EVERY : TRAIN_IDLE_EVERY) - 2;

export type TrainFetchResult =
  { readonly ok: true; readonly data: TrainData } | { readonly ok: false; readonly failure: GitHubFailure };

/** The integrator's own PR: from this repo (not a fork), its branch and title start with the configured prefixes. */
export function isTrainPR(p: JsonObject, config: TrainConfig): boolean {
  const head = asObject(p['head']);
  const ref = asString(head?.['ref']) ?? '';
  const from = asString(asObject(head?.['repo'])?.['full_name']) ?? '';
  return (
    ref.startsWith(config.trainBranchPrefix) &&
    (asString(p['title']) ?? '').startsWith(config.trainTitlePrefix) &&
    from.toLowerCase() === config.repo.toLowerCase()
  );
}

/** The members the integrator wrote into the PR body: `<!-- merge-train-meta {"members":[{"number":12,...}]} -->`, else the `- #12` lines. */
export function trainMembers(body: string): readonly number[] {
  const start = body.indexOf('<!-- merge-train-meta');
  const end = start < 0 ? -1 : body.indexOf('-->', start + '<!-- merge-train-meta'.length);
  if (start >= 0 && end >= 0) {
    const parsed = tryParseJSON(body.slice(start + '<!-- merge-train-meta'.length, end).trim());
    const list = parsed === null ? undefined : asArray(asObject(parsed.value)?.['members']);
    if (list !== undefined) {
      return list.flatMap((m) => {
        const n = asInt(asObject(m)?.['number']);
        return n === undefined ? [] : [n];
      });
    }
  }
  return body.split(/[\n\v\f\r\u0085\u2028\u2029]/).flatMap((line) => {
    const t = line.replace(/^[ \t]+|[ \t]+$/g, '');
    if (!t.startsWith('- #')) return [];
    const digits = /^\p{N}*/u.exec(t.slice(3))?.[0] ?? '';
    return /^\d+$/.test(digits) ? [Number(digits)] : [];
  });
}

function prInfo(p: JsonObject): TrainPRInfo | null {
  const number = asInt(p['number']);
  const sha = asString(asObject(p['head'])?.['sha']);
  if (number === undefined || sha === undefined) return null;
  const author = asString(asObject(p['user'])?.['login']);
  const updatedAt = isoOf(p['updated_at']);
  return {
    number,
    title: asString(p['title']) ?? '',
    url: asString(p['html_url']) ?? '',
    ...(author === undefined ? {} : { author }),
    headSha: sha,
    ...(updatedAt === undefined ? {} : { updatedAt }),
    members: trainMembers(asString(p['body']) ?? ''),
  };
}

/** Done = finished checks; failed = failure, cancelled and the like (the kit treats a cancelled check as red too). */
export function trainChecks(json: unknown): TrainCI {
  const runs = objectsOf(asObject(json)?.['check_runs']);
  const red = new Set(['failure', 'cancelled', 'timed_out', 'action_required', 'startup_failure', 'stale']);
  const finished = runs.filter((r) => asString(r['status']) === 'completed');
  const failed = finished.filter((r) => red.has(asString(r['conclusion']) ?? '')).length;
  const times = finished.flatMap((r) => {
    const t = isoOf(r['completed_at']);
    return t === undefined ? [] : [t];
  });
  const at = times.length === 0 ? undefined : Math.max(...times);
  return {
    done: finished.length,
    total: runs.length,
    failed,
    ...(finished.length === runs.length && at !== undefined ? { finishedAt: at } : {}),
  };
}

const labelsOf = (p: JsonObject): ReadonlySet<string> =>
  new Set(
    objectsOf(p['labels']).flatMap((l) =>
      asString(l['name']) === undefined ? [] : [asString(l['name']) as string],
    ),
  );

const failureOf = (e: unknown): GitHubFailure => (e instanceof GitHubError ? e.failure : { kind: 'offline' });
const ignorable = (f: GitHubFailure): boolean => f.kind === 'notFound' || f.kind === 'forbidden';

export async function fetchTrain(
  client: GitHubClient,
  config: TrainConfig,
  previous: TrainData | undefined,
  now: number,
  integrators: readonly string[] = [],
): Promise<TrainFetchResult> {
  const slug = config.repo;
  const base = newTrainData(slug, now);
  // a config from a repo's own file that names odd branches is not used for any request
  if (!isValidTrainConfig(config))
    return { ok: true, data: { ...base, readable: false, configInvalid: true } };
  let data: TrainData = {
    ...base,
    ...(previous?.closedFetchedAt === undefined ? {} : { closedFetchedAt: previous.closedFetchedAt }),
    ...(previous?.lastRelease === undefined ? {} : { lastRelease: previous.lastRelease }),
    releaseIsDeploy: previous?.releaseIsDeploy ?? false,
  };
  // the author of the train seen last time stays known after that train closes
  const seenAuthor = previous?.train?.author ?? previous?.closedTrainAuthor;
  if (seenAuthor !== undefined) data = { ...data, closedTrainAuthor: seenAuthor };
  const set = (patch: Partial<Record<keyof TrainData, unknown>>): void => {
    data = { ...data, ...(patch as Partial<TrainData>) };
  };
  const drop = (...keys: readonly (keyof TrainData)[]): void => {
    data = Object.fromEntries(
      Object.entries(data).filter(([k]) => !(keys as readonly string[]).includes(k)),
    ) as unknown as TrainData;
  };
  const attemptRest = async (path: string): Promise<{ readonly json: unknown } | GitHubFailure> => {
    try {
      return { json: (await client.rest(path, 'train')).json };
    } catch (e) {
      return failureOf(e);
    }
  };
  const isFailure = (r: { readonly json: unknown } | GitHubFailure): r is GitHubFailure => 'kind' in r;

  // 1. open PRs of the base branch (up to 300): the train PR, the passengers and the removed ones
  const encode = URLSafety.component;
  let pulls: readonly JsonObject[] = [];
  for (let page = 1; page <= 3; page += 1) {
    const r = await attemptRest(
      `repos/${slug}/pulls?state=open&base=${encode(config.base)}&per_page=100&page=${page}`,
    );
    if (isFailure(r)) {
      if (ignorable(r)) return { ok: true, data: { ...data, readable: false } };
      return { ok: false, failure: r };
    }
    const list = objectsOf(r.json);
    pulls = [...pulls, ...list];
    if (list.length < 100) break;
  }
  const trainPR = pulls
    .filter((p) => isTrainPR(p, config))
    .reduce<JsonObject | undefined>(
      (best, p) =>
        best === undefined || (asInt(best['number']) ?? 0) < (asInt(p['number']) ?? 0) ? p : best,
      undefined,
    );
  const train = trainPR === undefined ? undefined : (prInfo(trainPR) ?? undefined);
  if (train === undefined) drop('train');
  else set({ train });
  const trainNumber = train?.number;
  const passenger = (p: JsonObject): readonly TrainPassenger[] => {
    const n = asInt(p['number']);
    if (n === undefined) return [];
    const updatedAt = isoOf(p['updated_at']);
    const author = asString(asObject(p['user'])?.['login']);
    return [
      {
        number: n,
        title: asString(p['title']) ?? '',
        url: asString(p['html_url']) ?? `https://github.com/${slug}/pull/${n}`,
        ...(updatedAt === undefined ? {} : { updatedAt }),
        ...(author === undefined ? {} : { author }),
      },
    ];
  };
  set({
    passengers: pulls
      .filter((p) => asInt(p['number']) !== trainNumber && labelsOf(p).has(config.memberLabel))
      .flatMap(passenger),
    removed: pulls
      .filter(
        (p) =>
          asInt(p['number']) !== trainNumber &&
          labelsOf(p).has(config.failedLabel) &&
          !labelsOf(p).has(config.memberLabel),
      )
      .flatMap(passenger),
  });

  // 2. the train PR's checks
  drop('ci');
  if (data.train !== undefined) {
    const r = await attemptRest(
      `repos/${slug}/commits/${encode(data.train.headSha)}/check-runs?per_page=100`,
    );
    if (isFailure(r)) {
      if (!ignorable(r)) return { ok: false, failure: r };
    } else set({ ci: trainChecks(r.json) });
  }

  // 3. the newest 🚂 comments of the repo (only worth a request while someone waits or a train is out); whose count is settled after step 4
  let trainComments: readonly JsonObject[] = [];
  if (data.train !== undefined || data.passengers.length > 0) {
    const r = await attemptRest(`repos/${slug}/issues/comments?sort=created&direction=desc&per_page=30`);
    if (isFailure(r)) {
      if (!ignorable(r)) return { ok: false, failure: r };
    } else {
      trainComments = objectsOf(r.json).filter((c) =>
        (asString(c['body']) ?? '').replace(/^\s+|\s+$/g, '').startsWith('🚂'),
      );
    }
  }

  // 4. the last release: the deploy branch's newest commit; without one (or when it does not exist) the latest closed train PR
  let released = false;
  if (config.deployBranch !== undefined) {
    const r = await attemptRest(`repos/${slug}/branches/${URLSafety.branchPath(config.deployBranch)}`);
    if (isFailure(r)) {
      if (!ignorable(r)) return { ok: false, failure: r };
    } else {
      const commit = asObject(asObject(asObject(r.json)?.['commit'])?.['commit']);
      const t =
        isoOf(asObject(commit?.['committer'])?.['date']) ?? isoOf(asObject(commit?.['author'])?.['date']);
      if (t !== undefined) {
        set({ lastRelease: t, releaseIsDeploy: true });
        released = true;
      }
    }
  }
  if (!released) {
    set({ releaseIsDeploy: false });
    const vanished = previous?.train !== undefined && data.train === undefined;
    if (
      data.closedFetchedAt === undefined ||
      (now - data.closedFetchedAt) / 1000 >= CLOSED_EVERY ||
      vanished
    ) {
      const r = await attemptRest(
        `repos/${slug}/pulls?state=closed&base=${encode(config.base)}&sort=updated&direction=desc&per_page=30`,
      );
      if (isFailure(r)) {
        if (!ignorable(r)) return { ok: false, failure: r };
      } else {
        const closed = objectsOf(r.json)
          .filter((p) => isTrainPR(p, config))
          .flatMap((p) => {
            const at = isoOf(p['closed_at']);
            return at === undefined ? [] : [{ at, author: asString(asObject(p['user'])?.['login']) }];
          })
          .reduce<{ readonly at: number; readonly author: string | undefined } | undefined>(
            (best, c) => (best === undefined || best.at < c.at ? c : best),
            undefined,
          );
        if (closed === undefined) drop('lastRelease');
        else set({ lastRelease: closed.at });
        const author = closed?.author ?? data.closedTrainAuthor;
        if (author !== undefined) set({ closedTrainAuthor: author });
        set({ closedFetchedAt: now });
      }
    }
  }

  // anyone can write a train comment: only a train PR's author or a known integrator names the driver or counts as activity
  const trusted = trustedTrainAuthors(data, integrators);
  const trustedLogin = (a: string | undefined): string | undefined =>
    a !== undefined && trusted.has(a.toLowerCase()) ? a : undefined;
  const loginOf = (c: JsonObject): string | undefined => asString(asObject(c['user'])?.['login']);
  const hit = trainComments.find((c) => trustedLogin(loginOf(c)) !== undefined);
  const commentedAt = hit === undefined ? undefined : isoOf(hit['created_at']);
  if (commentedAt === undefined) drop('lastComment');
  else set({ lastComment: commentedAt });
  const commenter = hit === undefined ? trustedLogin(previous?.commentAuthor) : loginOf(hit);
  if (commenter !== undefined) set({ commentAuthor: commenter });
  const driver = data.train?.author ?? data.commentAuthor ?? data.closedTrainAuthor;
  if (driver === undefined) drop('driver');
  else set({ driver });
  return { ok: true, data };
}
