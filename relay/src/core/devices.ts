import { ENVELOPE_TYPE, MAX_EVENT_ENV, PROTOCOLS } from './constants';
import type { Ctx } from './ctx';
import {
  activeDevices,
  getDevice,
  getLease,
  getMeta,
  isInitialized,
  ownerIds,
  setMeta,
  vaultEpoch,
} from './ctx';
import { electionTick, freeLease } from './election';
import { setupSecretProblem } from './secret';
import { b32Encode, constantTimeEqual, randomBytes, sha256, utf8, concat, b64urlDecode } from './encoding';
import { checkEnvelope, decodeEnv } from './envelope';
import { RelayError, fail } from './errors';
import type { DeviceKind, DeviceRole, DeviceRow, StatusBody } from './types';
import type { schemas } from './types';
import type { z } from 'zod';

export const roleOf = (kind: DeviceKind): DeviceRole =>
  kind === 'mac' || kind === 'ios' ? 'owner' : 'agent';

/** deviceId = first 16 bytes of SHA-256(signPub || kxPub), base32 (2.1). */
export async function deriveDeviceId(signPub: string, kxPub: string): Promise<string | null> {
  const s = b64urlDecode(signPub);
  const k = b64urlDecode(kxPub);
  if (!s || !k || s.length !== 32 || k.length !== 32) return null;
  return b32Encode((await sha256(concat(s, k))).subarray(0, 16));
}

export function insertDevice(
  ctx: Ctx,
  d: {
    deviceId: string;
    kind: DeviceKind;
    signPub: string;
    kxPub: string;
    approval: string | null;
    approvalSig: string | null;
    approvedBy: string | null;
    metaEnv: string | null;
  },
): void {
  const role = roleOf(d.kind);
  ctx.sql.run(
    `INSERT INTO devices (device_id, kind, role, sign_pub, kx_pub, approval, approval_sig, approved_by, meta_env, tier, created_at, last_seen)
     VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
    d.deviceId,
    d.kind,
    role,
    d.signPub,
    d.kxPub,
    d.approval,
    d.approvalSig,
    d.approvedBy,
    d.metaEnv,
    role === 'owner' ? 'human' : 'agent',
    ctx.now,
    ctx.now,
  );
}

export function setup(
  ctx: Ctx,
  body: z.infer<typeof schemas.setup>,
): { relayId: string; deviceId: string } | RelayError {
  const expected = ctx.cfg.setupSecret;
  if (!expected) return new RelayError('unavailable', 'setup secret is not configured on this relay');
  const weak = setupSecretProblem(expected);
  if (weak) return new RelayError('unavailable', weak);
  if (!constantTimeEqual(utf8(body.setupSecret), utf8(expected))) {
    return new RelayError('bad_setup_secret', 'setup secret does not match');
  }
  if (isInitialized(ctx.sql)) return new RelayError('already_initialized', 'relay is already initialized');
  const { device, vault } = body;
  const wrap = vault.wraps[0];
  if (!wrap || wrap.deviceId !== device.deviceId)
    return fail('bad_request', 'vault wrap must be for the setup device');
  if (wrap.epoch !== undefined && wrap.epoch !== 1) return fail('bad_request', 'setup wrap epoch must be 1');
  checkEnvelope(decodeEnv(device.encMeta, MAX_EVENT_ENV), {
    type: ENVELOPE_TYPE.deviceMeta,
    sender: device.deviceId,
  });
  const relayId = b32Encode(randomBytes(16));
  insertDevice(ctx, {
    deviceId: device.deviceId,
    kind: 'mac',
    signPub: device.signPub,
    kxPub: device.kxPub,
    approval: null,
    approvalSig: null,
    approvedBy: null,
    metaEnv: device.encMeta,
  });
  ctx.sql.run(
    'INSERT INTO vault_wraps (device_id, epoch, wrap) VALUES (?, 1, ?)',
    device.deviceId,
    wrap.wrap,
  );
  setMeta(ctx.sql, 'relay_id', relayId);
  setMeta(ctx.sql, 'vault_epoch', '1');
  ctx.sql.run('UPDATE lease SET freed_at = ? WHERE id = 1', ctx.now);
  return { relayId, deviceId: device.deviceId };
}

/** Applies a status report (also carried by lease renewals). */
export function applyStatus(ctx: Ctx, device: DeviceRow, s: StatusBody): void {
  if (s.tier !== device.tier) return fail('bad_request', `tier ${s.tier} does not match role ${device.role}`);
  if (s.statusEnv) {
    checkEnvelope(decodeEnv(s.statusEnv, MAX_EVENT_ENV), {
      type: ENVELOPE_TYPE.deviceStatus,
      sender: device.device_id,
    });
  }
  const protocolOk = PROTOCOLS.includes(s.protocol);
  const eligible = s.eligible && protocolOk;
  const reason = !protocolOk ? 'protocol' : s.eligible ? null : (s.ineligibleReason ?? 'unspecified');
  const since = eligible
    ? device.eligible === 1 && device.eligible_since !== null
      ? device.eligible_since
      : ctx.now
    : null;
  ctx.sql.run(
    `UPDATE devices SET eligible = ?, score = ?, viewing = ?, ineligible_reason = ?, protocol = ?, schema_v = ?,
       status_at = ?, last_seen = ?, eligible_since = ?, status_env = COALESCE(?, status_env) WHERE device_id = ?`,
    eligible ? 1 : 0,
    s.score,
    s.viewing ? 1 : 0,
    reason,
    s.protocol,
    s.schema,
    ctx.now,
    ctx.now,
    since,
    s.statusEnv ?? null,
    device.device_id,
  );
}

export function listDevices(ctx: Ctx): { vaultEpoch: number; devices: Record<string, unknown>[] } {
  const rows = ctx.sql.all<DeviceRow>('SELECT * FROM devices ORDER BY created_at, device_id');
  return {
    vaultEpoch: vaultEpoch(ctx.sql),
    devices: rows.map((d) => ({
      deviceId: d.device_id,
      kind: d.kind,
      role: d.role,
      signPub: d.sign_pub,
      kxPub: d.kx_pub,
      approval: d.approval ? (JSON.parse(d.approval) as unknown) : null,
      approvalSig: d.approval_sig,
      approvedBy: d.approved_by,
      metaEnv: d.meta_env,
      statusEnv: d.status_env,
      eligible: d.eligible === 1,
      score: d.score,
      tier: d.tier,
      viewing: d.viewing === 1,
      lastSeenMs: d.last_seen,
      createdAtMs: d.created_at,
      revoked: d.revoked_at !== null,
      ...(d.revoked_at !== null && d.leave ? { leave: JSON.parse(d.leave) as unknown } : {}),
    })),
  };
}

export function setMetaEnv(ctx: Ctx, device: DeviceRow, metaEnv: string): void {
  checkEnvelope(decodeEnv(metaEnv, MAX_EVENT_ENV), {
    type: ENVELOPE_TYPE.deviceMeta,
    sender: device.device_id,
  });
  ctx.sql.run('UPDATE devices SET meta_env = ? WHERE device_id = ?', metaEnv, device.device_id);
  ctx.out.broadcast({ t: 'devices' });
}

export function setPush(ctx: Ctx, device: DeviceRow, body: z.infer<typeof schemas.push>): void {
  if (device.kind !== 'ios') return fail('bad_request', 'only iOS devices register push tokens');
  ctx.sql.run(
    'UPDATE devices SET push_token = ?, push_env = ?, la_start_token = ?, la_token = ? WHERE device_id = ?',
    body.token,
    body.environment,
    body.liveActivityStartToken ?? null,
    body.liveActivityToken ?? null,
    device.device_id,
  );
}

export interface WrapReply {
  epoch: number;
  wrap: string;
  signer?: string;
  sig?: string;
  revoked?: string;
  chain?: unknown;
}

interface WrapRow {
  epoch: number;
  wrap: string;
  signer: string | null;
  sig: string | null;
  revoked_id: string | null;
  chain: string | null;
}

const WRAP_COLUMNS = 'epoch, wrap, signer, sig, revoked_id, chain';

/** The caller's wrap at `epoch`, or the latest one. Every epoch is kept (at most 64 wraps per rotation). */
export function getWrap(ctx: Ctx, deviceId: string, epoch?: number): WrapReply | RelayError {
  const row =
    epoch === undefined
      ? ctx.sql.all<WrapRow>(
          `SELECT ${WRAP_COLUMNS} FROM vault_wraps WHERE device_id = ? ORDER BY epoch DESC LIMIT 1`,
          deviceId,
        )[0]
      : ctx.sql.all<WrapRow>(
          `SELECT ${WRAP_COLUMNS} FROM vault_wraps WHERE device_id = ? AND epoch = ?`,
          deviceId,
          epoch,
        )[0];
  if (!row) return new RelayError('not_found', 'no vault wrap for this device');
  return {
    epoch: row.epoch,
    wrap: row.wrap,
    ...(row.signer ? { signer: row.signer } : {}),
    ...(row.sig ? { sig: row.sig } : {}),
    ...(row.revoked_id ? { revoked: row.revoked_id } : {}),
    ...(row.chain ? { chain: JSON.parse(row.chain) as unknown } : {}),
  };
}

export interface VaultRotation {
  epoch: number;
  wraps: {
    deviceId: string;
    epoch?: number | undefined;
    wrap: string;
    signer?: string | undefined;
    sig?: string | undefined;
    revoked?: string | undefined;
    chain?: { prev: string; revokedSet: string[] } | undefined;
  }[];
}

export const pendingRotation = (ctx: Ctx): boolean => getMeta(ctx.sql, 'pending_rotation') === '1';

/** Validates a rotation against the devices that remain after `removeId`; returns a vault_conflict error or null. */
export function checkRotation(ctx: Ctx, removeId: string, v: VaultRotation): RelayError | null {
  const current = vaultEpoch(ctx.sql);
  if (v.epoch !== current + 1) {
    return new RelayError('vault_conflict', `vault epoch must be ${current + 1}`, { vaultEpoch: current });
  }
  const stray = v.wraps.find((w) => w.epoch !== undefined && w.epoch !== v.epoch);
  if (stray)
    return new RelayError(
      'bad_request',
      `wrap for ${stray.deviceId} has epoch ${stray.epoch}, expected ${v.epoch}`,
    );
  const remaining = activeDevices(ctx.sql)
    .map((d) => d.device_id)
    .filter((id) => id !== removeId)
    .sort();
  const given = v.wraps.map((w) => w.deviceId).sort();
  if (remaining.length !== given.length || remaining.some((id, i) => id !== given[i])) {
    return new RelayError('vault_conflict', 'wraps must cover exactly the remaining devices', {
      vaultEpoch: current,
    });
  }
  return null;
}

/**
 * Everything a revoked device left on the relay: nonces, manifest, wait requests, handoff blobs it uploaded (and their
 * chunks), its event queue, and the cloud agent bundle (sealed private keys and GitHub token) when it was the agent.
 */
function purgeDeviceData(ctx: Ctx, deviceId: string): void {
  ctx.sql.run('DELETE FROM nonces WHERE device_id = ?', deviceId);
  ctx.sql.run('DELETE FROM manifests WHERE device_id = ?', deviceId);
  ctx.sql.run('DELETE FROM waits WHERE creator = ?', deviceId);
  ctx.sql.run(
    'DELETE FROM blob_chunks WHERE blob_id IN (SELECT blob_id FROM handoffs WHERE creator = ?)',
    deviceId,
  );
  ctx.sql.run('DELETE FROM handoffs WHERE creator = ?', deviceId);
  ctx.sql.run('DELETE FROM event_targets WHERE device_id = ?', deviceId);
  if (ctx.sql.run('DELETE FROM agent_bundle WHERE device_id = ?', deviceId).changes > 0) {
    ctx.out.add({ k: 'agentStop' });
  }
}

/**
 * 2.7 steps 3 and 4. With `v` the rotation is installed in the same transaction. Without it (a device signing itself
 * out) the device is only marked revoked and a rotation by another owner is requested through pending_rotation.
 */
export function applyRevocation(
  ctx: Ctx,
  targetId: string,
  v: VaultRotation | null,
  leave: z.infer<typeof schemas.revoke>['leave'] = undefined,
): void {
  const lease = getLease(ctx.sql);
  ctx.sql.run(
    `UPDATE devices SET revoked_at = ?, push_token = NULL, push_env = NULL, la_start_token = NULL, la_token = NULL, eligible = 0, viewing = 0, leave = ?
     WHERE device_id = ?`,
    ctx.now,
    leave ? JSON.stringify(leave) : null,
    targetId,
  );
  purgeDeviceData(ctx, targetId);
  if (v) installRotation(ctx, v);
  else {
    setMeta(ctx.sql, 'pending_rotation', '1');
    const owners = ownerIds(ctx.sql);
    ctx.out.broadcast({ t: 'rotationPending' }, (d) => owners.has(d));
  }
  if (lease.state !== 'FREE' && lease.holder === targetId) freeLease(ctx, 'revoked', { bumpEpoch: true });
  ctx.out.add({ k: 'close', id: targetId, code: 4401 });
  ctx.out.broadcast({ t: 'devices' });
  electionTick(ctx);
}

function installRotation(ctx: Ctx, v: VaultRotation): void {
  for (const w of v.wraps) {
    ctx.sql.run(
      'INSERT INTO vault_wraps (device_id, epoch, wrap, signer, sig, revoked_id, chain) VALUES (?, ?, ?, ?, ?, ?, ?)',
      w.deviceId,
      v.epoch,
      w.wrap,
      w.signer ?? null,
      w.sig ?? null,
      w.revoked ?? null,
      w.chain ? JSON.stringify(w.chain) : null,
    );
  }
  setMeta(ctx.sql, 'vault_epoch', String(v.epoch));
  ctx.sql.run("DELETE FROM meta WHERE key = 'pending_rotation'");
  ctx.out.broadcast({ t: 'vault', epoch: v.epoch });
}

/** Completes a rotation requested by a self-revocation. Only an owner device (never the revoked one) may do this. */
export function rotate(ctx: Ctx, caller: DeviceRow, body: z.infer<typeof schemas.rotate>): null | RelayError {
  if (caller.role !== 'owner') return new RelayError('not_owner', 'only owner devices can rotate the vault');
  if (!pendingRotation(ctx)) return new RelayError('vault_conflict', 'no vault rotation is pending');
  const conflict = checkRotation(ctx, '', body.vault);
  if (conflict) return conflict;
  installRotation(ctx, body.vault);
  ctx.out.broadcast({ t: 'devices' });
  return null;
}

export function revoke(
  ctx: Ctx,
  caller: DeviceRow,
  targetId: string,
  body: z.infer<typeof schemas.revoke>,
): null | RelayError {
  const target = getDevice(ctx.sql, targetId);
  if (!target) return new RelayError('not_found', 'device not found');
  if (target.revoked_at !== null) {
    // a device that signed itself out leaves a pending rotation; an owner may finish it through this endpoint as well
    if (caller.role === 'owner' && caller.device_id !== targetId && pendingRotation(ctx) && body.vault)
      return rotate(ctx, caller, { vault: body.vault });
    return new RelayError('not_found', 'device not found or already revoked');
  }
  if (caller.role !== 'owner' && caller.device_id !== targetId) {
    return new RelayError('not_owner', 'only owner devices can revoke other devices');
  }
  if (caller.device_id === targetId) {
    const otherOwners = activeDevices(ctx.sql).filter((d) => d.role === 'owner' && d.device_id !== targetId);
    if (target.role === 'owner' && otherOwners.length === 0)
      return new RelayError('bad_request', 'the last owner device cannot revoke itself');
    // never accept wraps from the device being revoked: it could choose who receives the new vault key
    applyRevocation(ctx, targetId, null, body.leave);
    return null;
  }
  if (!body.vault) return new RelayError('bad_request', 'vault rotation is required');
  const conflict = checkRotation(ctx, targetId, body.vault);
  if (conflict) return conflict;
  applyRevocation(ctx, targetId, body.vault);
  return null;
}

export const relayInfo = (ctx: Ctx): Record<string, unknown> => {
  const initialized = isInitialized(ctx.sql);
  return {
    protocols: PROTOCOLS,
    relayVersion: ctx.cfg.relayVersion,
    initialized,
    ...(initialized ? { relayId: getMeta(ctx.sql, 'relay_id') } : {}),
    features: { apns: ctx.cfg.apns !== null, cloudAgent: ctx.cfg.cloudAgent },
  };
};
