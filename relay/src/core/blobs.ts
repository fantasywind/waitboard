import { CHUNK_SIZE, ENVELOPE_TYPE, HANDOFFS_KEPT, MAX_BLOB, MAX_VIEW, WS_INLINE_VIEW } from './constants';
import type { Ctx } from './ctx';
import { b32Encode, b64urlEncode, concat, hex, randomBytes, sha256 } from './encoding';
import { checkEnvelope, decodeEnv } from './envelope';
import { RelayError, fail } from './errors';
import { assertFence } from './leaseOps';
import type { schemas } from './types';
import type { z } from 'zod';

interface ViewRow {
  lease_epoch: number;
  seq: number;
  env_seq: number;
  received_at: number;
  polled_at: number;
  env: Uint8Array;
}

export function postView(ctx: Ctx, caller: string, body: z.infer<typeof schemas.viewPost>): null {
  assertFence(ctx, caller, body.leaseEpoch);
  const prev = ctx.sql.all<ViewRow>('SELECT * FROM view WHERE id = 1')[0];
  if (prev && prev.lease_epoch === body.leaseEpoch && body.seq <= prev.seq) {
    return fail('stale_seq', `seq ${body.seq} is not greater than ${prev.seq}`, { seq: prev.seq });
  }
  const followers = (id: string): boolean => id !== caller;
  if (body.unchanged) {
    if (body.viewEnv) return fail('bad_request', 'unchanged views carry no envelope');
    if (!prev || prev.lease_epoch !== body.leaseEpoch) {
      return fail('bad_request', 'no view published under this lease epoch yet');
    }
    ctx.sql.run(
      'UPDATE view SET seq = ?, received_at = ?, polled_at = ? WHERE id = 1',
      body.seq,
      ctx.now,
      body.polledAt,
    );
    ctx.out.broadcast({ t: 'viewAlive', seq: body.seq, receivedAt: ctx.now }, followers);
    return null;
  }
  if (!body.viewEnv) return fail('bad_request', 'viewEnv is required unless unchanged');
  const env = decodeEnv(body.viewEnv, MAX_VIEW);
  checkEnvelope(env, {
    type: ENVELOPE_TYPE.view,
    sender: caller,
    leaseEpoch: body.leaseEpoch,
    seq: body.seq,
  });
  ctx.sql.run(
    `INSERT INTO view (id, lease_epoch, seq, env_seq, received_at, polled_at, env) VALUES (1, ?, ?, ?, ?, ?, ?)
     ON CONFLICT(id) DO UPDATE SET lease_epoch = excluded.lease_epoch, seq = excluded.seq, env_seq = excluded.env_seq,
       received_at = excluded.received_at, polled_at = excluded.polled_at, env = excluded.env`,
    body.leaseEpoch,
    body.seq,
    body.seq,
    ctx.now,
    body.polledAt,
    env,
  );
  ctx.out.broadcast(
    env.length <= WS_INLINE_VIEW
      ? { t: 'view', leaseEpoch: body.leaseEpoch, seq: body.seq, receivedAt: ctx.now, viewEnv: body.viewEnv }
      : { t: 'view', leaseEpoch: body.leaseEpoch, seq: body.seq, receivedAt: ctx.now, size: env.length },
    followers,
  );
  return null;
}

export function latestView(ctx: Ctx): Record<string, unknown> | RelayError {
  const v = ctx.sql.all<ViewRow>('SELECT * FROM view WHERE id = 1')[0];
  if (!v) return new RelayError('not_found', 'no view published yet');
  return {
    leaseEpoch: v.lease_epoch,
    seq: v.seq,
    envSeq: v.env_seq,
    receivedAt: v.received_at,
    viewEnv: b64urlEncode(v.env),
  };
}

export function createHandoff(
  ctx: Ctx,
  caller: string,
  body: z.infer<typeof schemas.handoffCreate>,
): { blobId: string } {
  assertFence(ctx, caller, body.leaseEpoch);
  if (body.size > MAX_BLOB) return fail('payload_too_large', `handoff exceeds ${MAX_BLOB} bytes`);
  if (body.chunks !== Math.ceil(body.size / CHUNK_SIZE))
    return fail('bad_request', 'chunks does not match size');
  const stale = ctx.sql.all<{ blob_id: string }>(
    "SELECT blob_id FROM handoffs WHERE creator = ? AND state = 'pending'",
    caller,
  );
  for (const s of stale) dropHandoff(ctx, s.blob_id);
  const blobId = b32Encode(randomBytes(16));
  ctx.sql.run(
    "INSERT INTO handoffs (blob_id, lease_epoch, creator, size, chunks, state, created_at) VALUES (?, ?, ?, ?, ?, 'pending', ?)",
    blobId,
    body.leaseEpoch,
    caller,
    body.size,
    body.chunks,
    ctx.now,
  );
  return { blobId };
}

interface HandoffRow {
  blob_id: string;
  lease_epoch: number;
  creator: string;
  size: number;
  chunks: number;
  state: string;
}

const getHandoff = (ctx: Ctx, id: string): HandoffRow | null =>
  ctx.sql.all<HandoffRow>('SELECT * FROM handoffs WHERE blob_id = ?', id)[0] ?? null;

export function dropHandoff(ctx: Ctx, blobId: string): void {
  ctx.sql.run('DELETE FROM blob_chunks WHERE blob_id = ?', blobId);
  ctx.sql.run('DELETE FROM handoffs WHERE blob_id = ?', blobId);
}

function pendingOwned(ctx: Ctx, caller: string, blobId: string): HandoffRow {
  const h = getHandoff(ctx, blobId);
  if (!h || h.state !== 'pending') return fail('not_found', 'pending handoff not found');
  if (h.creator !== caller) return fail('not_holder', 'handoff belongs to another device');
  assertFence(ctx, caller, h.lease_epoch);
  return h;
}

export function putChunk(ctx: Ctx, caller: string, blobId: string, n: number, data: Uint8Array): null {
  const h = pendingOwned(ctx, caller, blobId);
  if (!Number.isInteger(n) || n < 0 || n >= h.chunks) return fail('bad_request', 'chunk index out of range');
  const expected = Math.min(CHUNK_SIZE, h.size - n * CHUNK_SIZE);
  if (data.length > CHUNK_SIZE) return fail('payload_too_large', 'chunk exceeds 1 MiB');
  if (data.length !== expected) return fail('bad_request', `chunk ${n} must be ${expected} bytes`);
  ctx.sql.run(
    'INSERT INTO blob_chunks (blob_id, n, data) VALUES (?, ?, ?) ON CONFLICT(blob_id, n) DO UPDATE SET data = excluded.data',
    blobId,
    n,
    data,
  );
  return null;
}

export function loadChunks(ctx: Ctx, blobId: string): Uint8Array[] {
  return ctx.sql
    .all<{ data: Uint8Array }>('SELECT data FROM blob_chunks WHERE blob_id = ? ORDER BY n', blobId)
    .map((r) => r.data);
}

/** Step 1 of commit: read and hash outside the transaction (digest is async). */
export async function prepareCommit(
  ctx: Ctx,
  caller: string,
  blobId: string,
): Promise<{ whole: Uint8Array; sha: string; chunks: number; size: number }> {
  const h = pendingOwned(ctx, caller, blobId);
  const parts = loadChunks(ctx, blobId);
  if (parts.length !== h.chunks)
    return fail('bad_request', `expected ${h.chunks} chunks, have ${parts.length}`);
  const whole = concat(...parts);
  return { whole, sha: hex(await sha256(whole)), chunks: h.chunks, size: h.size };
}

/** Step 2: revalidate the fence inside the transaction and publish. */
export function finishCommit(
  ctx: Ctx,
  caller: string,
  blobId: string,
  claimedSha: string,
  prepared: { whole: Uint8Array; sha: string; chunks: number },
): null | RelayError {
  const h = pendingOwned(ctx, caller, blobId);
  if (prepared.sha !== claimedSha)
    return new RelayError('bad_request', 'sha256 does not match the uploaded chunks');
  if (loadChunks(ctx, blobId).length !== h.chunks)
    return new RelayError('bad_request', 'chunks changed during commit');
  checkEnvelope(prepared.whole, { type: ENVELOPE_TYPE.handoff, sender: caller, leaseEpoch: h.lease_epoch });
  ctx.sql.run(
    "UPDATE handoffs SET state = 'committed', sha256 = ?, committed_at = ? WHERE blob_id = ?",
    claimedSha,
    ctx.now,
    blobId,
  );
  const old = ctx.sql.all<{ blob_id: string }>(
    "SELECT blob_id FROM handoffs WHERE state = 'committed' ORDER BY committed_at DESC, rowid DESC LIMIT -1 OFFSET ?",
    HANDOFFS_KEPT,
  );
  for (const o of old) dropHandoff(ctx, o.blob_id);
  return null;
}

export function readHandoff(ctx: Ctx, blobId: string): Uint8Array | RelayError {
  const h = getHandoff(ctx, blobId);
  if (!h || h.state !== 'committed') return new RelayError('not_found', 'handoff not found');
  return concat(...loadChunks(ctx, blobId));
}
