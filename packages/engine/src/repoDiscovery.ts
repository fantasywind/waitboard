// Settings logic for adding repos: candidates the user can read, the checks run on a chosen repo, and how watched repos and train repos
// are listed (RepoDiscovery.swift). `pushedText` and `failureText` are words, so they stay in the host (`pushedAgo` gives the data).
import { GitHubError } from './github';
import type { GitHubClient, GitHubFailure } from './github';
import { asBool, asObject, asString, objectsOf } from './json';
import type { SharedPrefs, TrainConfigPref } from './prefs';
import { repoFromSlug } from './repo';
import { makeTrainConfig, trainConfigFromContents } from './train';
import type { TrainConfig } from './train';
import { parseISO } from './util';

export interface RepoCandidate {
  readonly slug: string;
  /** Epoch ms. */
  readonly pushedAt?: number;
}

/** What the checks on a chosen repo found. */
export interface RepoProbeInfo {
  readonly slug: string;
  readonly defaultBranch: string;
  readonly canPush: boolean;
  /** The repo's `.github/merge-train.json`; undefined when it has none. */
  readonly trainConfig?: TrainConfig;
}

export type RepoProbeOutcome =
  | { readonly kind: 'ok'; readonly info: RepoProbeInfo }
  | { readonly kind: 'notFound' }
  | { readonly kind: 'failed'; readonly failure: GitHubFailure };

const failureOf = (e: unknown): GitHubFailure =>
  e instanceof GitHubError ? e.failure : { kind: 'malformed' };

/** `GET user/repos?sort=pushed`: archived repos left out, most recently pushed first. */
export function parseCandidates(json: unknown): readonly RepoCandidate[] {
  return objectsOf(json)
    .flatMap((o): readonly RepoCandidate[] => {
      const name = asString(o['full_name']);
      if (name === undefined || asBool(o['archived']) === true) return [];
      const pushed = parseISO(asString(o['pushed_at']));
      return [{ slug: name, ...(pushed === null ? {} : { pushedAt: pushed }) }];
    })
    .sort((a, b) => (b.pushedAt ?? -Infinity) - (a.pushedAt ?? -Infinity));
}

/** Candidates matching what was typed (case-insensitive, all words), without repos already listed. */
export function filterCandidates(
  all: readonly RepoCandidate[],
  query: string,
  excluding: readonly string[],
): readonly RepoCandidate[] {
  const skip = new Set(excluding.map((s) => s.toLowerCase()));
  const words = query
    .toLowerCase()
    .split(/[ /]/)
    .filter((w) => w !== '');
  return all.filter((c) => {
    const s = c.slug.toLowerCase();
    return !skip.has(s) && words.every((w) => s.includes(w));
  });
}

/** Seconds since the last push, for "5 min ago" / "2 hr ago" / "yesterday" / "3 d ago" in the host. */
export const pushedAgo = (pushedAt: number | undefined, now: number): number | undefined =>
  pushedAt === undefined ? undefined : Math.max(0, (now - pushedAt) / 1000);

/** Combine the repo reply and the config file lookup into the result shown in the sheet. */
export function makeProbeInfo(
  slug: string,
  repo: unknown,
  trainConfig: TrainConfig | undefined,
): RepoProbeOutcome {
  const o = asObject(repo);
  if (o === undefined) return { kind: 'failed', failure: { kind: 'malformed' } };
  const perms = asObject(o['permissions']);
  return {
    kind: 'ok',
    info: {
      slug: asString(o['full_name']) ?? slug,
      defaultBranch: asString(o['default_branch']) ?? 'main',
      canPush: asBool(perms?.['push']) ?? false,
      ...(trainConfig === undefined ? {} : { trainConfig }),
    },
  };
}

export async function fetchCandidates(
  client: GitHubClient,
): Promise<
  | { readonly ok: true; readonly candidates: readonly RepoCandidate[] }
  | { readonly ok: false; readonly failure: GitHubFailure }
> {
  try {
    const r = await client.rest(
      'user/repos?sort=pushed&direction=desc&per_page=100&affiliation=owner,collaborator,organization_member',
      'discovery',
    );
    return { ok: true, candidates: parseCandidates(r.json) };
  } catch (e) {
    return { ok: false, failure: failureOf(e) };
  }
}

/** Can the repo be read, what is its default branch, does it carry a train config. */
export async function probeRepo(slug: string, client: GitHubClient): Promise<RepoProbeOutcome> {
  try {
    const repo = await client.rest(`repos/${slug}`, 'discovery');
    let config: TrainConfig | undefined;
    try {
      const file = await client.rest(`repos/${slug}/contents/.github/merge-train.json`, 'discovery');
      config = trainConfigFromContents(file.json, slug) ?? undefined;
    } catch (e) {
      if (failureOf(e).kind !== 'notFound') throw e;
    }
    return makeProbeInfo(slug, repo.json, config);
  } catch (e) {
    const f = failureOf(e);
    return f.kind === 'notFound' || f.kind === 'forbidden'
      ? { kind: 'notFound' }
      : { kind: 'failed', failure: f };
  }
}

export interface WatchedRepoEntry {
  readonly slug: string;
  readonly origin: 'auto' | 'manual';
}

type RepoLists = Pick<SharedPrefs, 'extraRepos' | 'removedRepos'>;

const sameSlug = (a: string, b: string): boolean => a.toLowerCase() === b.toLowerCase();

export const WatchedRepoList = {
  /** Watched repos in order; the ones the user added by hand are "manual", the rest came from a session. */
  entries(watched: readonly string[], extra: readonly string[]): readonly WatchedRepoEntry[] {
    const manual = new Set(extra.map((s) => s.toLowerCase()));
    return watched.map((slug) => ({ slug, origin: manual.has(slug.toLowerCase()) ? 'manual' : 'auto' }));
  },
  /** Adding a repo by hand: it joins `extra` and stops being "removed". */
  adding<P extends RepoLists>(slug: string, prefs: P): P {
    return {
      ...prefs,
      removedRepos: prefs.removedRepos.filter((r) => !sameSlug(r, slug)),
      extraRepos: prefs.extraRepos.some((r) => sameSlug(r, slug))
        ? prefs.extraRepos
        : [...prefs.extraRepos, slug],
    };
  },
  /** Removing: hand-added repos leave `extra`; every removal is remembered so a session cannot bring it back. */
  removing<P extends RepoLists>(slug: string, prefs: P): P {
    return {
      ...prefs,
      extraRepos: prefs.extraRepos.filter((r) => !sameSlug(r, slug)),
      removedRepos: prefs.removedRepos.some((r) => sameSlug(r, slug))
        ? prefs.removedRepos
        : [...prefs.removedRepos, slug],
    };
  },
} as const;

export interface TrainEntry {
  readonly repo: string;
  readonly origin: 'detected' | 'manual';
  /** Repos found through their config file go away only when the file does. */
  readonly removable: boolean;
}

export const TrainList = {
  /** Detected repos first, then hand-added ones; a repo in both is listed once, as hand-added (its labels win). */
  entries(detected: readonly string[], manual: readonly TrainConfigPref[]): readonly TrainEntry[] {
    const manualIDs = new Set(manual.map((c) => c.repo.toLowerCase()));
    return [
      ...detected
        .filter((r) => !manualIDs.has(r.toLowerCase()))
        .map((repo): TrainEntry => ({ repo, origin: 'detected', removable: false })),
      ...manual.map((c): TrainEntry => ({ repo: c.repo, origin: 'manual', removable: true })),
    ];
  },
  isListed(slug: string, detected: readonly string[], manual: readonly TrainConfigPref[]): boolean {
    const id = slug.toLowerCase();
    return detected.some((r) => r.toLowerCase() === id) || manual.some((c) => c.repo.toLowerCase() === id);
  },
  /** A hand-added config needs all three fields. */
  config(repo: string, member: string, failed: string, prefix: string): TrainConfig | null {
    const [m, f, p] = [member, failed, prefix].map((s) => s.trim());
    return repoFromSlug(repo) === null || !m || !f || !p
      ? null
      : makeTrainConfig(repo, { memberLabel: m, failedLabel: f, trainTitlePrefix: p });
  },
} as const;
