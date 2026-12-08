import type { Ctx } from './ctx';
import { getDevice, getMeta, relayId, vaultEpoch } from './ctx';
import { applyRevocation, checkRotation, insertDevice, pendingRotation } from './devices';
import { b64urlDecode, b64urlEncode, canonicalJson, concat, randomBytes, toBuffer } from './encoding';
import { RelayError } from './errors';
import { electionTick } from './election';
import type { DeviceRow } from './types';
import { schemas } from './types';
import type { z } from 'zod';

/** Cloud agent control plane (8.3): registration and sealing of the bundle. The agent itself is the CloudAgent Durable Object (src/cloudflare). */

type Key = Awaited<ReturnType<typeof crypto.subtle.importKey>>;

async function sealKey(cfgKey: string): Promise<Key> {
  const raw = Uint8Array.from(atob(cfgKey), (c) => c.charCodeAt(0));
  return crypto.subtle.importKey('raw', toBuffer(raw), 'AES-GCM', false, ['encrypt', 'decrypt']);
}

/** AES-256-GCM under the Worker secret AGENT_SEAL_KEY; result is base64url(iv || ciphertext). */
export async function sealBundle(cfgKey: string, plaintext: string): Promise<string> {
  const iv = randomBytes(12);
  const ct = new Uint8Array(
    await crypto.subtle.encrypt(
      { name: 'AES-GCM', iv: toBuffer(iv) },
      await sealKey(cfgKey),
      toBuffer(new TextEncoder().encode(plaintext)),
    ),
  );
  return b64urlEncode(concat(iv, ct));
}

export async function unsealBundle(cfgKey: string, sealed: string): Promise<string | null> {
  const bytes = b64urlDecode(sealed);
  if (!bytes || bytes.length < 29) return null;
  try {
    const pt = await crypto.subtle.decrypt(
      { name: 'AES-GCM', iv: toBuffer(bytes.subarray(0, 12)) },
      await sealKey(cfgKey),
      toBuffer(bytes.subarray(12)),
    );
    return new TextDecoder().decode(pt);
  } catch {
    return null;
  }
}

export function enableCloud(
  ctx: Ctx,
  caller: DeviceRow,
  body: z.infer<typeof schemas.cloudEnable>,
  checks: { sigValid: boolean; deviceIdOk: boolean; sealed: string },
): null | RelayError {
  if (!ctx.cfg.cloudAgent) return new RelayError('unavailable', 'cloud agent is not enabled on this relay');
  if (ctx.sql.all<{ n: number }>('SELECT COUNT(*) AS n FROM agent_bundle')[0]?.n) {
    return new RelayError('bad_request', 'cloud agent is already enabled');
  }
  // the agent would get a wrap of the epoch the device that left still holds (the same rule as `approvePairing`)
  if (pendingRotation(ctx)) {
    return new RelayError(
      'vault_conflict',
      'a vault rotation is pending; enable the cloud agent after it completes',
      {
        vaultEpoch: vaultEpoch(ctx.sql),
      },
    );
  }
  const { device, bundle } = body;
  if (!checks.deviceIdOk || bundle.deviceId !== device.deviceId) {
    return new RelayError('bad_request', 'device id does not match the supplied keys');
  }
  if (!checks.sigValid) return new RelayError('bad_signature', 'approvalSig does not verify');
  const parsed = schemas.approval.safeParse(device.approval);
  if (!parsed.success) return new RelayError('bad_request', 'malformed approval');
  const a = parsed.data;
  const bad =
    a.relayId !== relayId(ctx.sql) ||
    a.approverDeviceId !== caller.device_id ||
    a.device.deviceId !== device.deviceId ||
    a.device.signPub !== device.signPub ||
    a.device.kxPub !== device.kxPub ||
    a.device.kind !== 'agent-cf' ||
    a.role !== 'agent' ||
    a.vaultEpoch !== vaultEpoch(ctx.sql) ||
    a.wraps[0]?.deviceId !== device.deviceId ||
    a.wraps[0]?.wrap !== body.vaultWrap;
  if (bad) return new RelayError('bad_request', 'approval does not match the request');
  if (getDevice(ctx.sql, device.deviceId)) return new RelayError('bad_request', 'device already enrolled');
  insertDevice(ctx, {
    deviceId: device.deviceId,
    kind: 'agent-cf',
    signPub: device.signPub,
    kxPub: device.kxPub,
    approval: canonicalJson(device.approval),
    approvalSig: device.approvalSig,
    approvedBy: caller.device_id,
    metaEnv: device.encMeta ?? null,
  });
  ctx.sql.run(
    'INSERT INTO vault_wraps (device_id, epoch, wrap) VALUES (?, ?, ?)',
    device.deviceId,
    a.vaultEpoch,
    body.vaultWrap,
  );
  ctx.sql.run(
    'INSERT INTO agent_bundle (id, device_id, sealed, created_at) VALUES (1, ?, ?, ?)',
    device.deviceId,
    checks.sealed,
    ctx.now,
  );
  ctx.out.broadcast({ t: 'devices' });
  electionTick(ctx);
  return null;
}

export function disableCloud(ctx: Ctx, body: z.infer<typeof schemas.cloudDisable>): null | RelayError {
  const row = ctx.sql.all<{ device_id: string }>('SELECT device_id FROM agent_bundle WHERE id = 1')[0];
  if (!row) return new RelayError('not_found', 'cloud agent is not enabled');
  const conflict = checkRotation(ctx, row.device_id, body.vault);
  if (conflict) return conflict;
  ctx.sql.run('DELETE FROM agent_bundle WHERE id = 1');
  applyRevocation(ctx, row.device_id, body.vault);
  ctx.out.add({ k: 'agentStop' });
  return null;
}

export function cloudStatus(ctx: Ctx): Record<string, unknown> {
  const enabled = (ctx.sql.all<{ n: number }>('SELECT COUNT(*) AS n FROM agent_bundle')[0]?.n ?? 0) > 0;
  const last = getMeta(ctx.sql, 'cloud_last_start');
  return {
    enabled,
    // `state` is filled in by RelayCore.cloudStatus from the AgentControl port
    state: 'off',
    lastStartMs: last === null ? null : Number(last),
    lastError: getMeta(ctx.sql, 'cloud_last_error'),
  };
}
