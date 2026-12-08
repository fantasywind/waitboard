import { HANDOFF_DEADLINE, OFFER_SKIP, OFFER_TIMEOUT_AGENT, OFFER_TIMEOUT_HUMAN } from './constants';
import type { Ctx } from './ctx';
import {
  activeAgentBundle,
  activeDevices,
  broadcastLease,
  demandOf,
  getLease,
  getMeta,
  setMeta,
  updateLease,
} from './ctx';
import { bestCandidate, cloudAgentDecision, findChallenger, freedPatch, toCandidate } from './lease';
import type { DeviceRow } from './types';

const offerTimeout = (row: DeviceRow): number =>
  row.role === 'agent' ? OFFER_TIMEOUT_AGENT : OFFER_TIMEOUT_HUMAN;

/** Marks the device so it must stay eligible for REACQUIRE_DEBOUNCE before it can be elected again (4.6 rule 5). */
export function flagDebounce(ctx: Ctx, deviceId: string): void {
  ctx.sql.run(
    'UPDATE devices SET debounce = 1, eligible_since = CASE WHEN eligible = 1 THEN ? ELSE NULL END WHERE device_id = ?',
    ctx.now,
    deviceId,
  );
}

/** Frees the lease, then runs the FREE-state election. */
export function freeLease(
  ctx: Ctx,
  reason: string,
  opts: { bumpEpoch?: boolean; offerTo?: string | null } = {},
): void {
  const lease = getLease(ctx.sql);
  const offerRow = opts.offerTo
    ? activeDevices(ctx.sql).find((d) => d.device_id === opts.offerTo)
    : undefined;
  const patch = freedPatch(
    ctx.now,
    reason,
    offerRow ? { to: offerRow.device_id, expiresAt: ctx.now + offerTimeout(offerRow) } : undefined,
  );
  if (opts.bumpEpoch) patch.epoch = lease.epoch + 1;
  updateLease(ctx.sql, patch);
  broadcastLease(ctx);
  if (offerRow) {
    ctx.out.send(offerRow.device_id, { t: 'offer', epochAfter: (patch.epoch ?? lease.epoch) + 1 });
  }
}

/** Election tick (4.3): run after every status update, release, expiry, offer timeout, revocation and pairing. */
export function electionTick(ctx: Ctx): void {
  const devices = activeDevices(ctx.sql);
  const candidates = devices.map((d) => toCandidate(d, ctx.now));
  let lease = getLease(ctx.sql);

  if (lease.state !== 'FREE') {
    const holderRow = devices.find((d) => d.device_id === lease.holder);
    if (!holderRow || holderRow.eligible === 0) {
      if (holderRow) flagDebounce(ctx, holderRow.device_id);
      freeLease(ctx, 'ineligible');
      lease = getLease(ctx.sql);
    } else {
      const holder = toCandidate(holderRow, ctx.now);
      const heldMs = ctx.now - (lease.granted_at ?? ctx.now);
      const blocked = lease.yield_blocked_epoch === lease.epoch;
      const challenger = blocked ? null : findChallenger(holder, candidates, heldMs);
      if (lease.state === 'HELD' && challenger) {
        updateLease(ctx.sql, {
          state: 'HANDOFF',
          successor: challenger.id,
          handoff_deadline: ctx.now + HANDOFF_DEADLINE,
        });
        ctx.out.send(holderRow.device_id, { t: 'yield', successor: challenger.id });
        broadcastLease(ctx);
      } else if (lease.state === 'HANDOFF') {
        if (!challenger) {
          updateLease(ctx.sql, { state: 'HELD', successor: null, handoff_deadline: null });
          broadcastLease(ctx);
        } else if (challenger.id !== lease.successor) {
          updateLease(ctx.sql, { successor: challenger.id });
          ctx.out.send(holderRow.device_id, { t: 'yield', successor: challenger.id });
        }
      }
      return;
    }
  }

  // FREE
  if (lease.offered_to) {
    const row = devices.find((d) => d.device_id === lease.offered_to);
    const expired = lease.offer_expires_at !== null && ctx.now >= lease.offer_expires_at;
    const cand = row ? toCandidate(row, ctx.now) : null;
    if (row && cand?.usable && !expired) return;
    if (row && expired) {
      ctx.sql.run(
        'UPDATE devices SET skip_until = ? WHERE device_id = ?',
        ctx.now + OFFER_SKIP,
        row.device_id,
      );
    }
    updateLease(ctx.sql, { offered_to: null, offer_expires_at: null });
  }

  const fresh = activeDevices(ctx.sql).map((d) => toCandidate(d, ctx.now));
  const best = bestCandidate(fresh);
  if (best) {
    const row = devices.find((d) => d.device_id === best.id) as DeviceRow;
    updateLease(ctx.sql, { offered_to: best.id, offer_expires_at: ctx.now + offerTimeout(row) });
    ctx.out.send(best.id, { t: 'offer', epochAfter: lease.epoch + 1 });
    return;
  }
  maybeStartCloudAgent(
    ctx,
    fresh.some((c) => c.usable),
  );
}

function maybeStartCloudAgent(ctx: Ctx, anyUsable: boolean): void {
  const lease = getLease(ctx.sql);
  const demand = demandOf(ctx.sql, ctx.now);
  const hasBundle = activeAgentBundle(ctx.sql) !== null;
  const last = getMeta(ctx.sql, 'cloud_last_start');
  const decision = cloudAgentDecision({
    enabled: ctx.cfg.cloudAgent,
    hasBundle,
    leaseFree: lease.state === 'FREE',
    freeForMs: lease.freed_at === null ? 0 : ctx.now - lease.freed_at,
    anyUsableCandidate: anyUsable,
    viewers: demand.viewers,
    waits: demand.waits,
    lastStartMs: last === null ? null : Number(last),
    now: ctx.now,
  });
  if (decision === 'start') {
    setMeta(ctx.sql, 'cloud_last_start', String(ctx.now));
    ctx.out.add({ k: 'agentStart' });
  }
}
