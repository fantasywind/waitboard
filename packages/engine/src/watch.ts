// What the engine watches: the sessions this device found itself, and the sessions other devices published (WatchSource.swift; relay DESIGN 8.5).
// The host reads the jobs directory and the git repos (`LocalWatchSource`) and hands the result over; the merge rules live here.
import type { DevicePrefs } from './prefs';
import type { GitContext } from './repo';
import type { Session, SessionLoadResult } from './session';

export type EngineMode = 'standalone' | 'holder' | 'follower' | 'degraded';

/** What a Mac publishes about its sessions (device manifest, type 4). `cwd` never leaves the Mac. */
export interface SessionManifest {
  readonly sessions: readonly Session[];
  readonly contexts: Readonly<Record<string, GitContext>>;
  readonly formatUnreadable: boolean;
  readonly total: number;
  readonly timeZone: string;
  /** Epoch ms. */
  readonly updatedAt: number;
}

export const SESSION_MANIFEST_SCHEMA = 1;

export function makeSessionManifest(args: {
  readonly sessions: readonly Session[];
  readonly contexts: Readonly<Record<string, GitContext>>;
  readonly formatUnreadable: boolean;
  readonly total: number;
  readonly timeZone?: string;
  readonly updatedAt: number;
}): SessionManifest {
  return {
    sessions: args.sessions.map((s) => ({ ...s, cwd: '' })),
    contexts: args.contexts,
    formatUnreadable: args.formatUnreadable,
    total: args.total,
    timeZone: args.timeZone ?? 'UTC',
    updatedAt: args.updatedAt,
  };
}

/** This device's own view: sessions it loaded and the git context of each (by session id). */
export interface LocalSessions {
  readonly load: SessionLoadResult;
  readonly contexts: Readonly<Record<string, GitContext>>;
}

/** `Engine.setSources` input: this device's sessions (a Mac) and the manifests of the other devices. */
export interface WatchInput {
  readonly local?: LocalSessions;
  readonly manifests: readonly SessionManifest[];
}

export interface WatchResult {
  readonly load: SessionLoadResult;
  readonly contexts: Readonly<Record<string, GitContext>>;
}

/** Manifests older than this are ignored (seconds). */
export const MANIFEST_MAX_AGE = 7 * 86400;

const cmp = (a: string, b: string): number => (a < b ? -1 : a > b ? 1 : 0);

/** The union of the manifests that are not older than 7 days. A session id seen twice keeps the entry that was updated last. */
export function loadManifests(manifests: readonly SessionManifest[], now: number): WatchResult {
  const fresh = manifests.filter((m) => (now - m.updatedAt) / 1000 <= MANIFEST_MAX_AGE);
  const byId = new Map<string, Session>();
  for (const m of fresh) {
    for (const s of m.sessions) {
      const have = byId.get(s.id);
      if ((have?.updatedAt ?? -Infinity) <= (s.updatedAt ?? -Infinity)) byId.set(s.id, s);
    }
  }
  const contexts = new Map<string, GitContext>();
  for (const m of fresh)
    for (const [id, c] of Object.entries(m.contexts)) if (!contexts.has(id)) contexts.set(id, c);
  return {
    load: {
      sessions: [...byId.values()].sort((a, b) => cmp(a.id, b.id)),
      total: fresh.reduce((n, m) => n + m.total, 0),
      failures: 0,
    },
    contexts: Object.fromEntries([...contexts].filter(([id]) => byId.has(id))),
  };
}

/** A Mac holder: its own sessions plus the other Macs' (by session id, the local one wins). Without local sessions: the manifests alone. */
export function mergeSources(input: WatchInput, now: number): WatchResult {
  const other = loadManifests(input.manifests, now);
  if (input.local === undefined) return other;
  const { load: a, contexts: ac } = input.local;
  const have = new Set(a.sessions.map((s) => s.id));
  const sessions = [...a.sessions, ...other.load.sessions.filter((s) => !have.has(s.id))];
  const wanted = new Set(sessions.map((s) => s.id));
  const contexts = Object.fromEntries(
    Object.entries({ ...other.contexts, ...ac }).filter(([id]) => wanted.has(id)),
  );
  return {
    load: { sessions, total: a.total + other.load.total, failures: a.failures + other.load.failures },
    contexts,
  };
}

/** What a device publishes (relay type 4): its sessions (a Mac), its own preferences and zone. */
export interface DeviceManifest {
  readonly sessions?: SessionManifest;
  readonly prefs: DevicePrefs;
  readonly timeZone: string;
  /** Epoch ms. */
  readonly publishedAt: number;
}
