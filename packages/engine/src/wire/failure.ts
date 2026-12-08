// GitHubFailure <-> wire v1 (DESIGN 3.2): Swift synthesized Codable for an enum with associated values.
//   notLoggedIn -> {"notLoggedIn":{}}   rateLimited -> {"rateLimited":{"resetAt":"2026-12-05T03:04:05Z"}} (resetAt omitted when nil)
//   offline / forbidden / notFound / malformed -> {"<case>":{}}   http(502) -> {"http":{"_0":502}}
import type { GitHubFailure } from '../github';
import { formatISO, parseISO } from '../util';

export type FailureWire = Readonly<Record<string, Readonly<Record<string, unknown>>>>;

export function failureToWire(f: GitHubFailure): FailureWire {
  switch (f.kind) {
    case 'rateLimited':
      return { rateLimited: f.resetAt === undefined ? {} : { resetAt: formatISO(f.resetAt) } };
    case 'http':
      return { http: { _0: f.status } };
    default:
      return { [f.kind]: {} };
  }
}

/** Null when the value is not a known failure shape. */
export function failureFromWire(w: unknown): GitHubFailure | null {
  if (typeof w !== 'object' || w === null || Array.isArray(w)) return null;
  const entries = Object.entries(w);
  const entry = entries[0];
  if (entries.length !== 1 || entry === undefined) return null;
  const [key, payload] = entry;
  if (typeof payload !== 'object' || payload === null || Array.isArray(payload)) return null;
  const fields = payload as Readonly<Record<string, unknown>>;
  switch (key) {
    case 'notLoggedIn':
    case 'offline':
    case 'forbidden':
    case 'notFound':
    case 'malformed':
      return { kind: key };
    case 'rateLimited': {
      const resetAt = fields['resetAt'];
      if (resetAt === undefined) return { kind: 'rateLimited' };
      const ms = typeof resetAt === 'string' ? parseISO(resetAt) : null;
      return ms === null ? null : { kind: 'rateLimited', resetAt: ms };
    }
    case 'http': {
      const status = fields['_0'];
      return typeof status === 'number' && Number.isInteger(status) ? { kind: 'http', status } : null;
    }
    default:
      return null;
  }
}
