import { PAIRING_MAX_ATTEMPTS, PAIRING_OPEN_PER_HOUR } from './constants';
import type { Ctx } from './ctx';
import { getDevice, ownerIds, relayId, vaultEpoch } from './ctx';
import { insertDevice, pendingRotation, roleOf } from './devices';
import { canonicalJson, utf8, concat, b64urlDecode } from './encoding';
import { RelayError } from './errors';
import { electionTick } from './election';
import type { DeviceKind, DeviceRow } from './types';
import { schemas } from './types';
import type { z } from 'zod';

interface PairingRow {
  pairing_id: string;
  created_by: string;
  state: string;
  created_at: number;
  expires_at: number;
  attempts: number;
  device_id: string | null;
  sign_pub: string | null;
  kx_pub: string | null;
  kind: DeviceKind | null;
  enc_meta: string | null;
  mac: string | null;
  self_sig: string | null;
  claimed_at: number | null;
  approval: string | null;
  approval_sig: string | null;
  approver_id: string | null;
}

const getRow = (ctx: Ctx, id: string): PairingRow | null =>
  ctx.sql.all<PairingRow>('SELECT * FROM pairings WHERE pairing_id = ?', id)[0] ?? null;

const effectiveState = (ctx: Ctx, row: PairingRow): string =>
  (row.state === 'open' || row.state === 'claimed') && ctx.now >= row.expires_at ? 'expired' : row.state;

/** Bytes that mac and selfSig cover (2.5): "WBPAIR1" || pairingId || signPub || kxPub || kind. */
export function pairingTranscript(
  pairingId: string,
  signPub: string,
  kxPub: string,
  kind: string,
): Uint8Array {
  return concat(
    utf8('WBPAIR1'),
    utf8(pairingId),
    b64urlDecode(signPub) ?? new Uint8Array(),
    b64urlDecode(kxPub) ?? new Uint8Array(),
    utf8(kind),
  );
}

export function createPairing(
  ctx: Ctx,
  caller: DeviceRow,
  body: z.infer<typeof schemas.pairingCreate>,
): { expiresInSec: number } | RelayError {
  const recent =
    ctx.sql.all<{ n: number }>(
      'SELECT COUNT(*) AS n FROM pairings WHERE created_at >= ?',
      ctx.now - 3600_000,
    )[0]?.n ?? 0;
  if (recent >= PAIRING_OPEN_PER_HOUR) {
    return new RelayError('rate_limited', 'too many pairings opened this hour', { retryAfterMs: 60_000 });
  }
  if (getRow(ctx, body.pairingId)) return new RelayError('pairing_state', 'pairing id already used');
  ctx.sql.run(
    "INSERT INTO pairings (pairing_id, created_by, state, created_at, expires_at) VALUES (?, ?, 'open', ?, ?)",
    body.pairingId,
    caller.device_id,
    ctx.now,
    ctx.now + body.expiresInSec * 1000,
  );
  return { expiresInSec: body.expiresInSec };
}

export interface ClaimChecks {
  /** deviceId derived from the claimed keys */
  deviceId: string | null;
  selfSigValid: boolean;
}

/** The read-only part of a claim that needs neither hashing nor signatures: the pairing must exist and be open. */
export function claimPrecheck(ctx: Ctx, pairingId: string): RelayError | null {
  const row = getRow(ctx, pairingId);
  if (!row) return new RelayError('not_found', 'pairing not found');
  const state = effectiveState(ctx, row);
  if (state === 'expired') return new RelayError('pairing_expired', 'pairing expired');
  if (state !== 'open') return new RelayError('pairing_state', `pairing is ${state}`);
  if (row.attempts >= PAIRING_MAX_ATTEMPTS) return new RelayError('pairing_state', 'too many claim attempts');
  return null;
}

export function claimPairing(
  ctx: Ctx,
  pairingId: string,
  body: z.infer<typeof schemas.claim>,
  checks: ClaimChecks,
): { pollAfterMs: number } | RelayError {
  const row = getRow(ctx, pairingId);
  if (!row) return new RelayError('not_found', 'pairing not found');
  const state = effectiveState(ctx, row);
  if (state === 'expired') return new RelayError('pairing_expired', 'pairing expired');
  if (state !== 'open') return new RelayError('pairing_state', `pairing is ${state}`);
  if (row.attempts >= PAIRING_MAX_ATTEMPTS) return new RelayError('pairing_state', 'too many claim attempts');
  ctx.sql.run('UPDATE pairings SET attempts = attempts + 1 WHERE pairing_id = ?', pairingId);
  if (!checks.selfSigValid || !checks.deviceId)
    return new RelayError('bad_signature', 'selfSig does not verify');
  if (getDevice(ctx.sql, checks.deviceId)) return new RelayError('bad_request', 'device already enrolled');
  ctx.sql.run(
    `UPDATE pairings SET state = 'claimed', device_id = ?, sign_pub = ?, kx_pub = ?, kind = ?, enc_meta = ?, mac = ?,
       self_sig = ?, claimed_at = ? WHERE pairing_id = ?`,
    checks.deviceId,
    body.signPub,
    body.kxPub,
    body.kind,
    body.encMetaForApprover,
    body.mac,
    body.selfSig,
    ctx.now,
    pairingId,
  );
  const owners = ownerIds(ctx.sql);
  ctx.out.broadcast({ t: 'pairing', id: pairingId, state: 'claimed' }, (d) => owners.has(d));
  return { pollAfterMs: 2000 };
}

export function getPairing(ctx: Ctx, id: string): Record<string, unknown> | RelayError {
  const row = getRow(ctx, id);
  if (!row) return new RelayError('not_found', 'pairing not found');
  const state = effectiveState(ctx, row);
  return {
    state,
    ...(row.device_id
      ? {
          claim: {
            deviceId: row.device_id,
            signPub: row.sign_pub,
            kxPub: row.kx_pub,
            kind: row.kind,
            encMetaForApprover: row.enc_meta,
            mac: row.mac,
            selfSig: row.self_sig,
          },
        }
      : {}),
  };
}

export function approvePairing(
  ctx: Ctx,
  caller: DeviceRow,
  id: string,
  body: z.infer<typeof schemas.approve>,
  sigValid: boolean,
): null | RelayError {
  const row = getRow(ctx, id);
  if (!row) return new RelayError('not_found', 'pairing not found');
  const state = effectiveState(ctx, row);
  if (state === 'expired') return new RelayError('pairing_expired', 'pairing expired');
  if (state !== 'claimed') return new RelayError('pairing_state', `pairing is ${state}, expected claimed`);
  if (!sigValid) return new RelayError('bad_signature', 'approvalSig does not verify');
  // a device approved now would get a wrap of the old epoch, which the revoked device knows
  if (pendingRotation(ctx))
    return new RelayError('vault_conflict', 'a vault rotation is pending; approve after it completes', {
      vaultEpoch: vaultEpoch(ctx.sql),
    });
  const parsed = schemas.approval.safeParse(body.approval);
  if (!parsed.success) return new RelayError('bad_request', 'malformed approval');
  const a = parsed.data;
  const mismatch =
    a.pairingId !== id ||
    a.relayId !== relayId(ctx.sql) ||
    a.approverDeviceId !== caller.device_id ||
    a.device.deviceId !== row.device_id ||
    a.device.signPub !== row.sign_pub ||
    a.device.kxPub !== row.kx_pub ||
    a.device.kind !== row.kind ||
    a.role !== roleOf(a.device.kind) ||
    a.vaultEpoch !== vaultEpoch(ctx.sql) ||
    a.wraps[0]?.deviceId !== a.device.deviceId ||
    // an entry that names an epoch must name the current one, or the stored wrap would be filed under the wrong generation
    (a.wraps[0]?.epoch !== undefined && a.wraps[0].epoch !== vaultEpoch(ctx.sql));
  if (mismatch)
    return new RelayError('bad_request', 'approval does not match the claim, relay or vault epoch');
  // the same keys can be claimed on two pairings; the second approval must not hit the primary key
  if (getDevice(ctx.sql, a.device.deviceId))
    return new RelayError('pairing_state', 'device is already enrolled');
  const canonical = canonicalJson(body.approval);
  insertDevice(ctx, {
    deviceId: a.device.deviceId,
    kind: a.device.kind,
    signPub: a.device.signPub,
    kxPub: a.device.kxPub,
    approval: canonical,
    approvalSig: body.approvalSig,
    approvedBy: caller.device_id,
    metaEnv: null,
  });
  ctx.sql.run(
    'INSERT INTO vault_wraps (device_id, epoch, wrap) VALUES (?, ?, ?)',
    a.device.deviceId,
    a.vaultEpoch,
    a.wraps[0]?.wrap ?? '',
  );
  ctx.sql.run(
    "UPDATE pairings SET state = 'approved', approval = ?, approval_sig = ?, approver_id = ? WHERE pairing_id = ?",
    canonical,
    body.approvalSig,
    caller.device_id,
    id,
  );
  ctx.out.broadcast({ t: 'devices' });
  const owners = ownerIds(ctx.sql);
  ctx.out.broadcast({ t: 'pairing', id, state: 'approved' }, (d) => owners.has(d));
  electionTick(ctx);
  return null;
}

export function cancelPairing(ctx: Ctx, id: string): null | RelayError {
  const row = getRow(ctx, id);
  if (!row) return new RelayError('not_found', 'pairing not found');
  const state = effectiveState(ctx, row);
  if (state !== 'open' && state !== 'claimed') return new RelayError('pairing_state', `pairing is ${state}`);
  ctx.sql.run("UPDATE pairings SET state = 'cancelled' WHERE pairing_id = ?", id);
  const owners = ownerIds(ctx.sql);
  ctx.out.broadcast({ t: 'pairing', id, state: 'cancelled' }, (d) => owners.has(d));
  return null;
}

export function pairingClaimKey(ctx: Ctx, id: string): { deviceId: string; signPub: string } | null {
  const row = getRow(ctx, id);
  return row?.device_id && row.sign_pub ? { deviceId: row.device_id, signPub: row.sign_pub } : null;
}

export function pairingResult(
  ctx: Ctx,
  id: string,
):
  | { status: 200; body: Record<string, unknown> }
  | { status: 202; body: { pollAfterMs: number } }
  | RelayError {
  const row = getRow(ctx, id);
  if (!row) return new RelayError('not_found', 'pairing not found');
  const state = effectiveState(ctx, row);
  if (state === 'approved' && row.approval && row.approval_sig && row.approver_id) {
    const approver = getDevice(ctx.sql, row.approver_id);
    return {
      status: 200,
      body: {
        approval: JSON.parse(row.approval) as unknown,
        approvalSig: row.approval_sig,
        approverSignPub: approver?.sign_pub ?? null,
        approverKxPub: approver?.kx_pub ?? null,
      },
    };
  }
  if (state === 'claimed') return { status: 202, body: { pollAfterMs: 2000 } };
  if (state === 'expired') return new RelayError('pairing_expired', 'pairing expired');
  return new RelayError('pairing_state', `pairing is ${state}`);
}
