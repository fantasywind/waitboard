import { z } from 'zod';
import { LIVE_WIDGET_MAX_CHARS } from './constants';

export type DeviceKind = 'mac' | 'ios' | 'agent-vm' | 'agent-cf';
export type DeviceRole = 'owner' | 'agent';
export type Tier = 'human' | 'agent';

export interface DeviceRow {
  device_id: string;
  kind: DeviceKind;
  role: DeviceRole;
  sign_pub: string;
  kx_pub: string;
  approval: string | null;
  approval_sig: string | null;
  approved_by: string | null;
  meta_env: string | null;
  status_env: string | null;
  eligible: number;
  score: number;
  tier: Tier;
  viewing: number;
  ineligible_reason: string | null;
  protocol: number | null;
  schema_v: number | null;
  status_at: number | null;
  eligible_since: number | null;
  debounce: number;
  skip_until: number | null;
  push_token: string | null;
  push_env: string | null;
  /** Live Activity push-to-start token and the update token of the running activity (hex), both optional. */
  la_start_token: string | null;
  la_token: string | null;
  created_at: number;
  last_seen: number | null;
  revoked_at: number | null;
  /** The device's own signed declaration that it leaves (JSON), stored verbatim when it signs itself out. */
  leave: string | null;
}

export interface LeaseRow {
  state: 'FREE' | 'HELD' | 'HANDOFF';
  holder: string | null;
  epoch: number;
  granted_at: number | null;
  expires_at: number | null;
  successor: string | null;
  handoff_deadline: number | null;
  offered_to: string | null;
  offer_expires_at: number | null;
  last_release_reason: string | null;
  freed_at: number | null;
  yield_blocked_epoch: number;
}

const hexToken = z.string().regex(/^[0-9a-fA-F]{32,256}$/);
const b64url = z.string().regex(/^[A-Za-z0-9_-]+$/);
const key32 = b64url.length(43);
const deviceId = z.string().regex(/^[a-z2-7]{26}$/);
const wrap = b64url.length(124); // 93 bytes
const reason = z.string().regex(/^[a-z_]{1,32}$/);
/** The vault chain link of a rotation (3.2 note): the previous epoch's digest and the revoked set the signer knew of. Opaque to the relay. */
const wrapChain = z.object({
  prev: b64url.length(43),
  revokedSet: z.array(deviceId).max(256),
});
/** Vault wrap. signer, sig, revoked and chain are opaque to the relay: stored per (device, epoch), returned verbatim, never verified (3.2 note). */
const wrapEntry = z.object({
  deviceId,
  epoch: z.int().min(1).optional(),
  wrap,
  signer: deviceId.optional(),
  sig: b64url.max(1024).optional(),
  revoked: deviceId.optional(),
  chain: wrapChain.optional(),
});
const vaultRotation = z.object({
  epoch: z.int().min(1),
  wraps: z.array(wrapEntry).max(64),
});

const statusFields = {
  eligible: z.boolean(),
  score: z.int().min(-1000).max(1000),
  tier: z.enum(['human', 'agent']),
  viewing: z.boolean(),
  ineligibleReason: reason.optional(),
  protocol: z.int(),
  schema: z.int(),
  statusEnv: b64url.optional(),
};
export const statusBody = z.object(statusFields);
export type StatusBody = z.infer<typeof statusBody>;

export const schemas = {
  setup: z.object({
    setupSecret: z.string().min(1).max(512),
    device: z.object({
      deviceId,
      signPub: key32,
      kxPub: key32,
      kind: z.literal('mac'),
      role: z.literal('owner'),
      encMeta: b64url,
    }),
    vault: z.object({ epoch: z.literal(1), wraps: z.array(wrapEntry).length(1) }),
  }),
  reset: z.object({ setupSecret: z.string().min(1).max(512), confirm: z.string() }),
  pairingCreate: z.object({
    pairingId: z.string().regex(/^[a-z2-7]{26}$/),
    expiresInSec: z.int().min(1).max(300),
  }),
  claim: z.object({
    signPub: key32,
    kxPub: key32,
    kind: z.enum(['mac', 'ios', 'agent-vm']),
    encMetaForApprover: b64url.max(8192),
    mac: b64url.length(43),
    selfSig: b64url.length(86),
  }),
  approve: z.object({ approval: z.looseObject({}), approvalSig: b64url.length(86) }),
  approval: z.looseObject({
    v: z.literal(1),
    pairingId: z.string(),
    relayId: z.string(),
    approverDeviceId: deviceId,
    device: z.looseObject({
      deviceId,
      signPub: key32,
      kxPub: key32,
      kind: z.enum(['mac', 'ios', 'agent-vm', 'agent-cf']),
    }),
    role: z.enum(['owner', 'agent']),
    vaultEpoch: z.int().min(1),
    wraps: z.array(wrapEntry).length(1),
  }),
  status: statusBody,
  renew: z.object({ epoch: z.int(), status: statusBody }),
  release: z.object({
    epoch: z.int(),
    reason,
    handoffBlobId: z
      .string()
      .regex(/^[a-z2-7]{26}$/)
      .optional(),
  }),
  viewPost: z.object({
    leaseEpoch: z.int(),
    seq: z.int().min(1),
    polledAt: z.int(),
    unchanged: z.boolean().optional(),
    viewEnv: b64url.optional(),
  }),
  handoffCreate: z.object({ leaseEpoch: z.int(), size: z.int().min(1), chunks: z.int().min(1).max(16) }),
  commit: z.object({ sha256: z.string().regex(/^[0-9a-f]{64}$/) }),
  eventsPost: z.object({
    leaseEpoch: z.int(),
    events: z
      .array(
        z.object({
          id: z.string().regex(/^[A-Za-z0-9_-]{1,64}$/),
          collapseId: z.string().min(1).max(64),
          targets: z.array(deviceId).max(64),
          eventEnv: b64url,
          /** Live Activity stage: the relay pushes it as `liveactivity` (to the activity tokens) instead of an alert. */
          live: z.enum(['start', 'update', 'end']).optional(),
          /**
           * The card sealed for the one target phone (DESIGN 7.5): `nonce12 || ciphertext || tag16`, base64url, at least one nonce and tag, at most 3 KB. The relay
           * cannot open it and forwards it as the `w` of the push's content state.
           */
          liveWidget: b64url.min(38).max(LIVE_WIDGET_MAX_CHARS).optional(),
        }),
      )
      .min(1)
      .max(50),
  }),
  waitPost: z.object({
    id: z.string().regex(/^[A-Za-z0-9_-]{1,64}$/),
    expiresAt: z.int(),
    waitEnv: b64url,
  }),
  meta: z.object({ metaEnv: b64url }),
  push: z.object({
    token: hexToken,
    environment: z.enum(['sandbox', 'production']),
    /** Live Activity tokens; omitted or null clears them (the PUT replaces the whole registration). */
    liveActivityStartToken: hexToken.nullish(),
    liveActivityToken: hexToken.nullish(),
  }),
  /**
   * vault is ignored when a device revokes itself; the relay then waits for an owner rotation. `leave` is the leaving device's
   * signature over `"WBLEAVE1" || relayId || deviceId || u32be(vaultEpoch) || u64be(timestamp)`: opaque to the relay, stored with the
   * device and listed verbatim, never verified (3.2 note). Only a self-revocation keeps it.
   */
  revoke: z.object({
    vault: vaultRotation.optional(),
    leave: z
      .object({ vaultEpoch: z.int().min(1), timestamp: z.int().min(0), sig: b64url.length(86) })
      .optional(),
  }),
  rotate: z.object({ vault: vaultRotation }),
  cloudEnable: z.object({
    device: z.object({
      deviceId,
      signPub: key32,
      kxPub: key32,
      approval: z.looseObject({}),
      approvalSig: b64url.length(86),
      encMeta: b64url.optional(),
    }),
    vaultWrap: wrap,
    bundle: z.object({ deviceId, signPriv: b64url, kxPriv: b64url, githubToken: z.string().min(1).max(512) }),
  }),
  cloudDisable: z.object({ vault: vaultRotation }),
};

export const idParam = {
  device: /^[a-z2-7]{26}$/,
  pairing: /^[a-z2-7]{26}$/,
  blob: /^[a-z2-7]{26}$/,
  wait: /^[A-Za-z0-9_-]{1,64}$/,
};
