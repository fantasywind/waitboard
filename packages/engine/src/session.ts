// Claude Code background session state (Session.swift). Sessions only tell WaitBoard which repos, branches and PRs to watch.
// The format is Claude Code internal, so every field is read leniently; only `state` is required.
// `SessionLoader` (directory reading) stays in the host.
import { asArray, asObject, asString, isObject, tryParseJSON } from './json';
import { repoSlug } from './repo';
import type { RepoRef } from './repo';
import { isoOf } from './util';

export type SessionPhase = 'working' | 'blocked' | 'done' | 'other';

export interface PRRef {
  readonly repo: RepoRef;
  readonly number: number;
}

export const prRefKey = (p: PRRef): string => `${repoSlug(p.repo)}#${p.number}`;

/** https://github.com/<owner>/<repo>/pull/<n> */
export function parsePRRef(href: string): PRRef | null {
  const m = /^[A-Za-z][A-Za-z0-9+.-]*:\/\/(?:[^/@?#]*@)?github\.com(?::\d+)?(\/[^?#]*)?(?:[?#].*)?$/.exec(
    href,
  );
  if (m === null) return null;
  const parts = (m[1] ?? '')
    .split('/')
    .filter((p) => p !== '')
    .map(decode);
  const [owner, name, pull, n] = parts;
  if (parts.length < 4 || owner === undefined || name === undefined || pull !== 'pull' || n === undefined)
    return null;
  return /^[+-]?\d+$/.test(n) ? { repo: { owner, name }, number: Number(n) } : null;
}

const decode = (s: string): string => {
  try {
    return decodeURIComponent(s);
  } catch {
    return s;
  }
};

export interface SessionChild {
  readonly id: string;
  readonly href: string;
  readonly kind: string;
  readonly title?: string;
}

export interface Session {
  readonly id: string;
  readonly name: string;
  readonly phase: SessionPhase;
  readonly cwd: string;
  readonly children: readonly SessionChild[];
  /** Epoch ms. */
  readonly updatedAt?: number;
  readonly lastTerminalAt?: number;
  readonly cliVersion?: string;
}

/** PRs this session opened, newest last, de-duplicated. */
export function sessionPRRefs(s: Session): readonly PRRef[] {
  const seen = new Set<string>();
  return s.children
    .filter((c) => c.kind === 'pr')
    .flatMap((c) => {
      const p = parsePRRef(c.href);
      return p === null ? [] : [p];
    })
    .filter((p) => {
      const k = prRefKey(p);
      if (seen.has(k)) return false;
      seen.add(k);
      return true;
    });
}

export type SessionParseFailure = 'notJSON' | 'notObject' | 'missingState';
export type SessionParseResult =
  | { readonly ok: true; readonly session: Session }
  | { readonly ok: false; readonly failure: SessionParseFailure };

const PHASES: readonly SessionPhase[] = ['working', 'blocked', 'done', 'other'];

export function parseSession(text: string, id: string): SessionParseResult {
  const parsed = tryParseJSON(text);
  if (parsed === null) return { ok: false, failure: 'notJSON' };
  const o = asObject(parsed.value);
  if (o === undefined) return { ok: false, failure: 'notObject' };
  const stateText = asString(o['state']);
  if (stateText === undefined) return { ok: false, failure: 'missingState' };
  const phase = PHASES.find((p) => p === stateText) ?? 'other';
  const children = (asArray(o['children']) ?? []).filter(isObject).flatMap((c): readonly SessionChild[] => {
    const href = asString(c['href']);
    const kind = asString(c['kind']);
    if (href === undefined || kind === undefined) return [];
    const title = asString(c['title']);
    return [{ id: asString(c['id']) ?? href, href, kind, ...(title === undefined ? {} : { title }) }];
  });
  const rawName = asString(o['name']);
  const intent = asString(o['intent']);
  const name =
    rawName !== undefined && rawName !== ''
      ? rawName
      : intent !== undefined
        ? Array.from(intent).slice(0, 24).join('')
        : id;
  const updatedAt = isoOf(o['updatedAt']);
  const lastTerminalAt = isoOf(o['lastTerminalAt']);
  const cliVersion = asString(o['cliVersion']);
  return {
    ok: true,
    session: {
      id,
      name,
      phase,
      cwd: asString(o['cwd']) ?? '',
      children,
      ...(updatedAt === undefined ? {} : { updatedAt }),
      ...(lastTerminalAt === undefined ? {} : { lastTerminalAt }),
      ...(cliVersion === undefined ? {} : { cliVersion }),
    },
  };
}

export interface SessionLoadResult {
  readonly sessions: readonly Session[];
  readonly total: number;
  readonly failures: number;
}

/** Directories exist but none could be understood: the format probably changed. */
export const formatUnreadable = (l: SessionLoadResult): boolean => l.total > 0 && l.sessions.length === 0;

export const cliVersions = (l: SessionLoadResult): readonly string[] =>
  [...new Set(l.sessions.flatMap((s) => (s.cliVersion === undefined ? [] : [s.cliVersion])))].sort();
