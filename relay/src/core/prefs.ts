import { ENVELOPE_TYPE, MAX_SMALL_ENV } from './constants';
import type { Ctx } from './ctx';
import { b64urlEncode } from './encoding';
import { checkEnvelope } from './envelope';
import { RelayError, fail } from './errors';

export function getPrefs(ctx: Ctx): { version: number; prefsEnv: string | null } {
  const row = ctx.sql.all<{ version: number; env: Uint8Array }>(
    'SELECT version, env FROM shared_prefs WHERE id = 1',
  )[0];
  return row ? { version: row.version, prefsEnv: b64urlEncode(row.env) } : { version: 0, prefsEnv: null };
}

export function putPrefs(
  ctx: Ctx,
  caller: string,
  ifMatch: string | null,
  body: Uint8Array,
): { version: number } | RelayError {
  if (ifMatch === null || !/^\d+$/.test(ifMatch))
    return fail('bad_request', 'If-Match with the current version is required');
  if (body.length > MAX_SMALL_ENV)
    return fail('payload_too_large', `shared prefs exceed ${MAX_SMALL_ENV} bytes`);
  checkEnvelope(body, { type: ENVELOPE_TYPE.sharedPrefs, sender: caller });
  const current = getPrefs(ctx).version;
  if (Number(ifMatch) !== current) {
    return new RelayError('version_conflict', `shared prefs are at version ${current}`, { version: current });
  }
  const next = current + 1;
  ctx.sql.run(
    `INSERT INTO shared_prefs (id, version, env, updated_at) VALUES (1, ?, ?, ?)
     ON CONFLICT(id) DO UPDATE SET version = excluded.version, env = excluded.env, updated_at = excluded.updated_at`,
    next,
    body,
    ctx.now,
  );
  // a hint only: every device reads the envelope over HTTP and verifies it
  ctx.out.broadcast({ t: 'prefs', version: next });
  return { version: next };
}
