import { ENVELOPE_TYPE, MAX_MANIFEST } from './constants';
import type { Ctx } from './ctx';
import { b64urlEncode } from './encoding';
import { checkEnvelope } from './envelope';
import { fail } from './errors';

export function putManifest(ctx: Ctx, caller: string, body: Uint8Array): null {
  if (body.length > MAX_MANIFEST) return fail('payload_too_large', `manifest exceeds ${MAX_MANIFEST} bytes`);
  checkEnvelope(body, { type: ENVELOPE_TYPE.manifest, sender: caller });
  ctx.sql.run(
    'INSERT INTO manifests (device_id, received_at, env) VALUES (?, ?, ?) ON CONFLICT(device_id) DO UPDATE SET received_at = excluded.received_at, env = excluded.env',
    caller,
    ctx.now,
    body,
  );
  return null;
}

export function listManifests(ctx: Ctx): { manifests: Record<string, unknown>[] } {
  const rows = ctx.sql.all<{ device_id: string; received_at: number; env: Uint8Array }>(
    `SELECT m.device_id, m.received_at, m.env FROM manifests m JOIN devices d ON d.device_id = m.device_id
     WHERE d.revoked_at IS NULL ORDER BY m.device_id`,
  );
  return {
    manifests: rows.map((r) => ({
      deviceId: r.device_id,
      receivedAt: r.received_at,
      manifestEnv: b64urlEncode(r.env),
    })),
  };
}
