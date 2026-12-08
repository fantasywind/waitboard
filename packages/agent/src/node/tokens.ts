// A fine-grained personal access token pasted by the user (Swift `PATTokenProvider`): `GH_TOKEN_FILE` (read on every call, so a rotated file is
// picked up), then `GH_TOKEN`.
import { readFileSync } from 'node:fs';
import type { TokenPort } from '@waitboard/engine';
import { AGENT_CONDITIONS, type DeviceConditions } from '@waitboard/relay-crypto';

export type Env = Readonly<Record<string, string | undefined>>;

export function readToken(env: Env): string | null {
  const file = env['GH_TOKEN_FILE'];
  if (file !== undefined && file !== '') {
    try {
      const t = readFileSync(file, 'utf8').trim();
      if (t !== '') return t;
    } catch {
      // an unreadable file falls through to GH_TOKEN (Swift `try?`)
    }
  }
  const t = env['GH_TOKEN'];
  return t !== undefined && t !== '' ? t : null;
}

export function patTokens(env: Env): { readonly port: TokenPort; readonly current: () => string | null } {
  return {
    port: {
      available: () => Promise.resolve(readToken(env) !== null),
      refresh: () => Promise.resolve(readToken(env) !== null),
    },
    current: () => readToken(env),
  };
}

/** What this agent reports to the election: without a token it cannot poll, so it is ineligible (`github_auth`) and never sends `acquire`; a holder that loses the token yields. Local state only. */
export function tokenConditions(current: () => string | null): DeviceConditions {
  return current() === null ? { ...AGENT_CONDITIONS, github: 'authFailed' } : AGENT_CONDITIONS;
}
