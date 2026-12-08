import { ENVELOPE_TYPE, EVENT_RETENTION_COUNT, EVENT_RETENTION_MS, MAX_EVENT_ENV } from './constants';
import type { Ctx } from './ctx';
import { eventsCursor, getDevice } from './ctx';
import { b64urlEncode } from './encoding';
import { checkEnvelope, decodeEnv } from './envelope';
import { fail } from './errors';
import { assertFence } from './leaseOps';
import type { LiveStage } from './ports';
import type { DeviceRow } from './types';
import type { schemas } from './types';
import type { z } from 'zod';

export function postEvents(
  ctx: Ctx,
  caller: string,
  body: z.infer<typeof schemas.eventsPost>,
): { cursor: number } {
  assertFence(ctx, caller, body.leaseEpoch);
  const prepared = body.events.map((e) => {
    const env = decodeEnv(e.eventEnv, MAX_EVENT_ENV);
    checkEnvelope(env, { type: ENVELOPE_TYPE.event, sender: caller, leaseEpoch: body.leaseEpoch });
    const targets = [...new Set(e.targets)];
    // the card is sealed for one phone (its target is in the authenticated data), and only a live stage has a card
    if (e.liveWidget !== undefined && (e.live === undefined || targets.length !== 1))
      return fail('bad_request', 'liveWidget needs a live stage and exactly one target');
    for (const t of targets) {
      const d = getDevice(ctx.sql, t);
      if (!d || d.revoked_at !== null) return fail('bad_request', `unknown target ${t}`);
      if (d.role === 'agent') return fail('bad_request', 'agents are never event targets');
    }
    return { ...e, env, targets };
  });
  for (const e of prepared) {
    const exists = ctx.sql.all<{ cursor: number }>('SELECT cursor FROM events WHERE id = ?', e.id)[0];
    if (exists) continue; // idempotent: the same event id is stored and fanned out once
    const cursor = ctx.sql.all<{ cursor: number }>(
      'INSERT INTO events (id, collapse_id, received_at, env) VALUES (?, ?, ?, ?) RETURNING cursor',
      e.id,
      e.collapseId,
      ctx.now,
      e.env,
    )[0]?.cursor as number;
    for (const t of e.targets) {
      ctx.sql.run('INSERT INTO event_targets (cursor, device_id) VALUES (?, ?)', cursor, t);
      ctx.out.add({
        k: 'event',
        to: t,
        msg: { t: 'event', cursor, id: e.id, collapseId: e.collapseId, eventEnv: e.eventEnv },
        ...(e.live ? { live: e.live } : {}),
        ...(e.live && e.liveWidget ? { liveWidget: e.liveWidget } : {}),
      });
    }
  }
  pruneEvents(ctx);
  return { cursor: eventsCursor(ctx.sql) };
}

export function pruneEvents(ctx: Ctx): void {
  ctx.sql.run('DELETE FROM events WHERE received_at < ?', ctx.now - EVENT_RETENTION_MS);
  ctx.sql.run(
    'DELETE FROM events WHERE cursor <= (SELECT cursor FROM events ORDER BY cursor DESC LIMIT 1 OFFSET ?)',
    EVENT_RETENTION_COUNT,
  );
  ctx.sql.run('DELETE FROM event_targets WHERE cursor NOT IN (SELECT cursor FROM events)');
}

export function listEvents(
  ctx: Ctx,
  caller: string,
  after: number,
  limit: number,
): { events: Record<string, unknown>[]; more: boolean } {
  const rows = ctx.sql.all<{
    cursor: number;
    id: string;
    collapse_id: string;
    received_at: number;
    env: Uint8Array;
  }>(
    `SELECT e.cursor, e.id, e.collapse_id, e.received_at, e.env FROM event_targets t JOIN events e ON e.cursor = t.cursor
     WHERE t.device_id = ? AND t.cursor > ? ORDER BY t.cursor LIMIT ?`,
    caller,
    after,
    limit + 1,
  );
  return {
    events: rows.slice(0, limit).map((r) => ({
      cursor: r.cursor,
      id: r.id,
      collapseId: r.collapse_id,
      receivedAt: r.received_at,
      eventEnv: b64urlEncode(r.env),
    })),
    more: rows.length > limit,
  };
}

export interface PushTarget {
  token: string;
  env: 'sandbox' | 'production';
}

/**
 * Where to push an event for a device: its device token for an alert, or for a Live Activity stage the push-to-start
 * token (`start`) or the running activity's token (`update`, `end`). null: nothing to push to.
 */
export function pushTarget(d: DeviceRow | null, live?: LiveStage): PushTarget | null {
  if (!d || d.kind !== 'ios' || !d.push_token || d.revoked_at !== null) return null;
  const token = live === undefined ? d.push_token : live === 'start' ? d.la_start_token : d.la_token;
  return token ? { token, env: d.push_env === 'production' ? 'production' : 'sandbox' } : null;
}
