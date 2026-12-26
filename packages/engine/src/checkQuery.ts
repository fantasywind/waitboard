// GraphQL: PR and branch-head check state in one request, parsed into CheckSnapshot values (CheckQuery.swift).
import { asBool, asObject, asString, objectsOf } from './json';
import type { JsonObject } from './json';
import { repoSlug } from './repo';
import type { RepoRef } from './repo';
import { isoOf } from './util';

export type CheckStatus = 'pass' | 'fail' | 'run' | 'queue' | 'cancelled';

export const isCheckComplete = (s: CheckStatus): boolean => s === 'pass' || s === 'fail' || s === 'cancelled';

export interface CheckItem {
  readonly name: string;
  readonly status: CheckStatus;
  /** Epoch ms. */
  readonly startedAt?: number;
  readonly completedAt?: number;
  readonly url?: string;
  readonly workflow?: string;
  readonly runURL?: string;
}

/** Seconds, or undefined when either end is unknown. */
export const checkDuration = (c: CheckItem): number | undefined =>
  c.startedAt === undefined || c.completedAt === undefined
    ? undefined
    : Math.max(0, (c.completedAt - c.startedAt) / 1000);

export type CheckTarget =
  | { readonly kind: 'pr'; readonly repo: RepoRef; readonly number: number }
  | { readonly kind: 'branch'; readonly repo: RepoRef; readonly branch: string };

export const prTarget = (repo: RepoRef, number: number): CheckTarget => ({ kind: 'pr', repo, number });
export const branchTarget = (repo: RepoRef, branch: string): CheckTarget => ({
  kind: 'branch',
  repo,
  branch,
});

export const targetKey = (t: CheckTarget): string =>
  t.kind === 'pr' ? `${repoSlug(t.repo)}#${t.number}` : `${repoSlug(t.repo)}@${t.branch}`;

export interface TrainComment {
  readonly body: string;
  readonly at?: number;
  /** Who wrote it; a bot reads `name[bot]`, as the REST API names it. Absent in older data, and such a comment is not believed. */
  readonly author?: string;
}

export interface CheckSnapshot {
  readonly target: CheckTarget;
  readonly prTitle?: string;
  readonly prURL?: string;
  readonly prOpen: boolean;
  readonly isDraft: boolean;
  readonly headRef?: string;
  readonly labels: readonly string[];
  readonly comments: readonly TrainComment[];
  readonly sha: string;
  readonly headline: string;
  readonly committedAt?: number;
  readonly checks: readonly CheckItem[];
  readonly fetchedAt: number;
}

export const failedChecks = (s: CheckSnapshot): readonly CheckItem[] =>
  s.checks.filter((c) => c.status === 'fail');
export const unfinishedChecks = (s: CheckSnapshot): readonly CheckItem[] =>
  s.checks.filter((c) => !isCheckComplete(c.status));
const times = (xs: readonly (number | undefined)[]): readonly number[] =>
  xs.flatMap((x) => (x === undefined ? [] : [x]));
export const snapshotFinishedAt = (s: CheckSnapshot): number | undefined => {
  const t = times(s.checks.map((c) => c.completedAt));
  return t.length === 0 ? undefined : Math.max(...t);
};
export const snapshotStartedAt = (s: CheckSnapshot): number | undefined => {
  const t = times(s.checks.map((c) => c.startedAt));
  return t.length === 0 ? undefined : Math.min(...t);
};

/** A string as a GraphQL literal: JSON escaping, `/` kept as it is. */
const lit = (s: string): string => JSON.stringify(s);

const ROLLUP = `statusCheckRollup { state contexts(first: 60) { nodes {
  __typename
  ... on CheckRun { name status conclusion startedAt completedAt detailsUrl checkSuite { workflowRun { url workflow { name } } } }
  ... on StatusContext { context state targetUrl createdAt }
} } }`;

const COMMIT = `oid messageHeadline committedDate ${ROLLUP}`;

export function buildCheckQuery(targets: readonly CheckTarget[]): string {
  const parts = targets.map((t, i) =>
    t.kind === 'pr'
      ? `t${i}: repository(owner: ${lit(t.repo.owner)}, name: ${lit(t.repo.name)}) { pullRequest(number: ${t.number}) {
  title url state isDraft headRefName labels(first: 10) { nodes { name } }
  comments(last: 5) { nodes { author { __typename login } body createdAt } }
  commits(last: 1) { nodes { commit { ${COMMIT} } } } } }`
      : `t${i}: repository(owner: ${lit(t.repo.owner)}, name: ${lit(t.repo.name)}) { ref(qualifiedName: ${lit(`refs/heads/${t.branch}`)}) { target { ... on Commit { ${COMMIT} } } } }`,
  );
  return `query { ${parts.join('\n')} rateLimit { cost remaining limit resetAt } }`;
}

export function mapRunStatus(status: string | undefined, conclusion: string | undefined): CheckStatus {
  switch (status) {
    case 'COMPLETED':
      switch (conclusion) {
        case 'SUCCESS':
        case 'NEUTRAL':
        case 'SKIPPED':
          return 'pass';
        case 'FAILURE':
        case 'TIMED_OUT':
        case 'STARTUP_FAILURE':
          return 'fail';
        default:
          return 'cancelled';
      }
    case 'IN_PROGRESS':
      return 'run';
    default:
      return 'queue'; // QUEUED, WAITING, PENDING, REQUESTED
  }
}

const opt = <K extends string, V>(key: K, v: V | undefined): { readonly [P in K]?: V } =>
  (v === undefined ? {} : { [key]: v }) as { readonly [P in K]?: V };

export function parseCheckContext(n: JsonObject): CheckItem | null {
  switch (asString(n['__typename'])) {
    case 'CheckRun': {
      const name = asString(n['name']);
      if (name === undefined) return null;
      const run = asObject(asObject(n['checkSuite'])?.['workflowRun']);
      return {
        name,
        status: mapRunStatus(asString(n['status']), asString(n['conclusion'])),
        ...opt('startedAt', isoOf(n['startedAt'])),
        ...opt('completedAt', isoOf(n['completedAt'])),
        ...opt('url', asString(n['detailsUrl'])),
        ...opt('workflow', asString(asObject(run?.['workflow'])?.['name'])),
        ...opt('runURL', asString(run?.['url'])),
      };
    }
    case 'StatusContext': {
      const name = asString(n['context']);
      if (name === undefined) return null;
      const state = asString(n['state']);
      const status: CheckStatus =
        state === 'SUCCESS' ? 'pass' : state === 'FAILURE' || state === 'ERROR' ? 'fail' : 'run';
      return {
        name,
        status,
        ...opt('startedAt', isoOf(n['createdAt'])),
        ...opt('url', asString(n['targetUrl'])),
      };
    }
    default:
      return null;
  }
}

interface SnapshotParts {
  readonly title?: string;
  readonly url?: string;
  readonly open: boolean;
  readonly draft: boolean;
  readonly head?: string;
  readonly labels: readonly string[];
  readonly comments: readonly TrainComment[];
}

function makeSnapshot(
  t: CheckTarget,
  node: JsonObject | undefined,
  now: number,
  p: SnapshotParts,
): CheckSnapshot {
  const rollup = asObject(node?.['statusCheckRollup']);
  const nodes = objectsOf(asObject(rollup?.['contexts'])?.['nodes']);
  return {
    target: t,
    ...opt('prTitle', p.title),
    ...opt('prURL', p.url),
    prOpen: p.open,
    isDraft: p.draft,
    ...opt('headRef', p.head),
    labels: p.labels,
    comments: p.comments,
    sha: asString(node?.['oid']) ?? '',
    headline: asString(node?.['messageHeadline']) ?? '',
    ...opt('committedAt', isoOf(node?.['committedDate'])),
    checks: nodes.flatMap((n) => {
      const c = parseCheckContext(n);
      return c === null ? [] : [c];
    }),
    fetchedAt: now,
  };
}

/** Snapshots keyed by `targetKey`; a target the answer does not hold is left out. */
export function parseCheckData(
  data: JsonObject,
  targets: readonly CheckTarget[],
  now: number,
): ReadonlyMap<string, CheckSnapshot> {
  const out = new Map<string, CheckSnapshot>();
  targets.forEach((t, i) => {
    const repo = asObject(data[`t${i}`]);
    if (repo === undefined) return;
    if (t.kind === 'pr') {
      const pr = asObject(repo['pullRequest']);
      if (pr === undefined) return;
      const node = asObject(objectsOf(asObject(pr['commits'])?.['nodes'])[0]?.['commit']);
      const labels = objectsOf(asObject(pr['labels'])?.['nodes']).flatMap((l) => {
        const n = asString(l['name']);
        return n === undefined ? [] : [n];
      });
      const comments = objectsOf(asObject(pr['comments'])?.['nodes']).flatMap(
        (c): readonly TrainComment[] => {
          const body = asString(c['body']);
          const at = isoOf(c['createdAt']);
          const by = asObject(c['author']);
          const login = asString(by?.['login']);
          const author =
            login !== undefined && asString(by?.['__typename']) === 'Bot' ? `${login}[bot]` : login;
          return body === undefined ? [] : [{ body, ...opt('at', at), ...opt('author', author) }];
        },
      );
      out.set(
        targetKey(t),
        makeSnapshot(t, node, now, {
          ...opt('title', asString(pr['title'])),
          ...opt('url', asString(pr['url'])),
          open: asString(pr['state']) === 'OPEN',
          draft: asBool(pr['isDraft']) ?? false,
          ...opt('head', asString(pr['headRefName'])),
          labels,
          comments,
        }),
      );
    } else {
      const node = asObject(asObject(repo['ref'])?.['target']);
      if (node === undefined) return;
      out.set(
        targetKey(t),
        makeSnapshot(t, node, now, { open: true, draft: false, labels: [], comments: [] }),
      );
    }
  });
  return out;
}
