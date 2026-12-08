import {
  ENVELOPE_TYPE,
  MAX_SMALL_ENV,
  MAX_WAITS_PER_DEVICE,
  MAX_WAIT_BYTES_PER_DEVICE,
  MAX_WAIT_TTL,
} from './constants';
import type { Ctx } from './ctx';
import { getLease, waitsCursor } from './ctx';
import { b64urlEncode } from './encoding';
import { checkEnvelope, decodeEnv } from './envelope';
import { RelayError, fail } from './errors';
import type { schemas } from './types';
import type { z } from 'zod';

export function postWait(
  ctx: Ctx,
  caller: string,
  body: z.infer<typeof schemas.waitPost>,
): { cursor: number } {
  if (body.expiresAt <= ctx.now) return fail('bad_request', 'expiresAt is in the past');
  if (body.expiresAt > ctx.now + MAX_WAIT_TTL)
    return fail('bad_request', 'expiresAt is more than 24 h ahead');
  const env = decodeEnv(body.waitEnv, MAX_SMALL_ENV);
  checkEnvelope(env, { type: ENVELOPE_TYPE.waitRequest, sender: caller });
  const existing = ctx.sql.all<{ cursor: number; creator: string }>(
    'SELECT cursor, creator FROM waits WHERE id = ?',
    body.id,
  )[0];
  if (existing) {
    if (existing.creator !== caller) return fail('bad_request', 'wait id already used by another device');
    ctx.sql.run('UPDATE waits SET expires_at = ? WHERE id = ?', body.expiresAt, body.id);
    return { cursor: existing.cursor };
  }
  const held = ctx.sql.all<{ n: number; bytes: number; next: number | null }>(
    'SELECT COUNT(*) AS n, COALESCE(SUM(LENGTH(env)), 0) AS bytes, MIN(expires_at) AS next FROM waits WHERE creator = ? AND expires_at > ?',
    caller,
    ctx.now,
  )[0];
  if (held && held.n >= MAX_WAITS_PER_DEVICE) {
    // the oldest live wait frees a slot when it expires
    const retryAfterMs = Math.max(1000, (held.next ?? ctx.now) - ctx.now);
    return fail('rate_limited', `a device may hold at most ${MAX_WAITS_PER_DEVICE} wait requests`, {
      retryAfterMs,
    });
  }
  if (held && held.bytes + env.length > MAX_WAIT_BYTES_PER_DEVICE)
    return fail(
      'payload_too_large',
      `a device may store at most ${MAX_WAIT_BYTES_PER_DEVICE} bytes of wait requests`,
    );
  const cursor = ctx.sql.all<{ cursor: number }>(
    'INSERT INTO waits (id, creator, expires_at, env, created_at) VALUES (?, ?, ?, ?, ?) RETURNING cursor',
    body.id,
    caller,
    body.expiresAt,
    env,
    ctx.now,
  )[0]?.cursor as number;
  const lease = getLease(ctx.sql);
  if (lease.state !== 'FREE' && lease.holder) ctx.out.send(lease.holder, { t: 'wait', id: body.id, cursor });
  return { cursor };
}

export function deleteWait(ctx: Ctx, caller: string, id: string): null | RelayError {
  const w = ctx.sql.all<{ creator: string }>('SELECT creator FROM waits WHERE id = ?', id)[0];
  if (!w) return new RelayError('not_found', 'wait not found');
  const lease = getLease(ctx.sql);
  if (w.creator !== caller && !(lease.state !== 'FREE' && lease.holder === caller)) {
    return new RelayError('not_holder', 'only the creator or the holder can delete a wait');
  }
  ctx.sql.run('DELETE FROM waits WHERE id = ?', id);
  return null;
}

export function listWaits(ctx: Ctx, after: number): { waits: Record<string, unknown>[]; cursor: number } {
  const rows = ctx.sql.all<{
    cursor: number;
    id: string;
    creator: string;
    expires_at: number;
    env: Uint8Array;
  }>(
    'SELECT cursor, id, creator, expires_at, env FROM waits WHERE cursor > ? AND expires_at > ? ORDER BY cursor LIMIT 200',
    after,
    ctx.now,
  );
  return {
    waits: rows.map((r) => ({
      cursor: r.cursor,
      id: r.id,
      expiresAt: r.expires_at,
      creator: r.creator,
      waitEnv: b64urlEncode(r.env),
    })),
    cursor: waitsCursor(ctx.sql),
  };
}
