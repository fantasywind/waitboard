import { LEASE_TTL, OFFER_SKIP } from './constants';
import type { Ctx } from './ctx';
import {
  activeDevices,
  broadcastLease,
  demandOf,
  getDevice,
  getLease,
  updateLease,
  waitsCursor,
} from './ctx';
import { electionTick, flagDebounce, freeLease } from './election';
import { RelayError, fail } from './errors';
import { bestCandidate, grantedPatch, toCandidate } from './lease';
import { applyStatus } from './devices';
import type { StatusBody } from './types';

export interface HandoffRef {
  blobId: string;
  size: number;
  leaseEpoch: number;
}

export function latestHandoff(ctx: Ctx): HandoffRef | null {
  const row = ctx.sql.all<{ blob_id: string; size: number; lease_epoch: number }>(
    "SELECT blob_id, size, lease_epoch FROM handoffs WHERE state = 'committed' ORDER BY committed_at DESC, rowid DESC LIMIT 1",
  )[0];
  return row ? { blobId: row.blob_id, size: row.size, leaseEpoch: row.lease_epoch } : null;
}

export function acquire(
  ctx: Ctx,
  caller: string,
): { epoch: number; ttlMs: number; handoff?: HandoffRef } | RelayError {
  const lease = getLease(ctx.sql);
  if (lease.state !== 'FREE') {
    return new RelayError('lease_held', `lease is held (epoch ${lease.epoch})`, { epoch: lease.epoch });
  }
  const cands = activeDevices(ctx.sql).map((d) => toCandidate(d, ctx.now));
  const me = cands.find((c) => c.id === caller);
  const best = bestCandidate(cands);
  const allowed = me?.usable === true && (lease.offered_to === caller || best?.id === caller);
  if (!allowed) {
    return new RelayError('not_best', 'this device is not the best candidate for the lease', {
      best: best?.id ?? null,
    });
  }
  updateLease(ctx.sql, grantedPatch(lease, ctx.now, caller));
  ctx.sql.run('UPDATE devices SET debounce = 0, skip_until = NULL WHERE device_id = ?', caller);
  broadcastLease(ctx);
  const handoff = latestHandoff(ctx);
  return handoff
    ? { epoch: lease.epoch + 1, ttlMs: LEASE_TTL, handoff }
    : { epoch: lease.epoch + 1, ttlMs: LEASE_TTL };
}

export function renew(
  ctx: Ctx,
  caller: string,
  body: { epoch: number; status: StatusBody },
):
  | { ttlMs: number; yield: boolean; demand: { viewers: number; waits: number }; waitsCursor: number }
  | RelayError {
  const lease = getLease(ctx.sql);
  if (lease.state === 'FREE' || lease.holder !== caller || lease.epoch !== body.epoch) {
    return new RelayError('lease_lost', `lease epoch ${body.epoch} is not held by this device`, {
      epoch: lease.epoch,
    });
  }
  const device = getDevice(ctx.sql, caller);
  if (!device) return new RelayError('unknown_device', 'unknown device');
  applyStatus(ctx, device, body.status);
  if (!body.status.eligible) {
    flagDebounce(ctx, caller);
    freeLease(ctx, 'ineligible');
    ctx.sql.run('UPDATE devices SET skip_until = ? WHERE device_id = ?', ctx.now + OFFER_SKIP, caller);
    electionTick(ctx);
    return new RelayError('lease_lost', 'holder reported ineligible', { epoch: getLease(ctx.sql).epoch });
  }
  updateLease(ctx.sql, { expires_at: ctx.now + LEASE_TTL });
  electionTick(ctx);
  const after = getLease(ctx.sql);
  return {
    ttlMs: LEASE_TTL,
    yield: after.state === 'HANDOFF',
    demand: demandOf(ctx.sql, ctx.now),
    waitsCursor: waitsCursor(ctx.sql),
  };
}

const KEEPS_ELIGIBILITY = new Set(['yield', 'idle', 'shutdown']);

export function release(
  ctx: Ctx,
  caller: string,
  body: { epoch: number; reason: string; handoffBlobId?: string | undefined },
): null | RelayError {
  const lease = getLease(ctx.sql);
  if (lease.state === 'FREE' || lease.holder !== caller || lease.epoch !== body.epoch) {
    return new RelayError('lease_lost', `lease epoch ${body.epoch} is not held by this device`, {
      epoch: lease.epoch,
    });
  }
  if (body.handoffBlobId) {
    const h = ctx.sql.all<{ creator: string; state: string }>(
      'SELECT creator, state FROM handoffs WHERE blob_id = ?',
      body.handoffBlobId,
    )[0];
    if (!h || h.state !== 'committed' || h.creator !== caller)
      return fail('not_found', 'handoff blob not found');
  }
  const successor = lease.state === 'HANDOFF' ? lease.successor : null;
  if (!KEEPS_ELIGIBILITY.has(body.reason)) flagDebounce(ctx, caller);
  if (body.reason === 'ineligible') {
    ctx.sql.run(
      "UPDATE devices SET eligible = 0, eligible_since = NULL, ineligible_reason = 'released' WHERE device_id = ?",
      caller,
    );
  }
  freeLease(ctx, body.reason, { offerTo: successor });
  if (body.reason !== 'yield') {
    ctx.sql.run('UPDATE devices SET skip_until = ? WHERE device_id = ?', ctx.now + OFFER_SKIP, caller);
  }
  electionTick(ctx);
  return null;
}

/** Fencing check for uploads (4.7): sender is the holder, epoch current, state HELD or HANDOFF, lease unexpired. */
export function assertFence(ctx: Ctx, caller: string, leaseEpoch: number): void {
  const lease = getLease(ctx.sql);
  const ok =
    lease.state !== 'FREE' &&
    lease.holder === caller &&
    lease.epoch === leaseEpoch &&
    lease.expires_at !== null &&
    ctx.now < lease.expires_at;
  if (!ok) {
    fail(
      'stale_epoch',
      `lease epoch ${leaseEpoch} is not current (${lease.epoch}) or not held by this device`,
      {
        epoch: lease.epoch,
      },
    );
  }
}
