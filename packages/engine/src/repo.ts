// RepoRef, GitContext and remote parsing (RepoResolver.swift; the `.git` file reading stays in the host).
export interface RepoRef {
  readonly owner: string;
  readonly name: string;
}

export interface GitContext {
  readonly repo: RepoRef;
  readonly branch?: string;
  readonly isWorktree: boolean;
}

export const repoSlug = (r: RepoRef): string => `${r.owner}/${r.name}`;

const splitParts = (s: string, sep: string): readonly string[] => s.split(sep).filter((p) => p !== '');

/** `owner/name`: exactly two non-empty parts. */
export function repoFromSlug(slug: string): RepoRef | null {
  const p = splitParts(slug, '/');
  const owner = p[0];
  const name = p[1];
  return p.length === 2 && owner !== undefined && name !== undefined ? { owner, name } : null;
}

/** Case-insensitive slug order (Swift `RepoRef.<`). */
export function compareRepos(a: RepoRef, b: RepoRef): number {
  const x = repoSlug(a).toLowerCase();
  const y = repoSlug(b).toLowerCase();
  return x < y ? -1 : x > y ? 1 : 0;
}

export const sameRepo = (a: RepoRef, b: RepoRef): boolean => a.owner === b.owner && a.name === b.name;

/** git@github.com:owner/repo, ssh://git@github.com/owner/repo, https://github.com/owner/repo (with or without `.git` and a trailing `/`). */
export function parseRemote(url: string): RepoRef | null {
  let s = url.replace(/^[ \t]+|[ \t]+$/g, '');
  if (!s.includes('github.com')) return null;
  if (s.endsWith('/')) s = s.slice(0, -1);
  if (s.endsWith('.git')) s = s.slice(0, -4);
  const at = s.indexOf('github.com');
  let rest = s.slice(at + 'github.com'.length);
  if (rest.startsWith(':') || rest.startsWith('/')) rest = rest.slice(1);
  const parts = splitParts(rest, '/');
  const owner = parts[0];
  const name = parts[1];
  return parts.length >= 2 && owner !== undefined && name !== undefined ? { owner, name } : null;
}
