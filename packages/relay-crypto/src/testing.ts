// The owner half of the protocol, for tests and the conformance suite only: verify a claim, approve a pairing, rotate the vault key, build
// the relay's device records, and a relay whose every reply is scripted. Production code does not import this file (requirement 26: agents
// never approve, rotate or revoke).
import { base32Decode, base32Encode, base64urlDecode, base64urlEncode, utf8, utf8Decode } from './encoding';
import { fail } from './errors';
import { deviceIdOf, idBytesOf, type DeviceIdentity, type DeviceKind, type DeviceRole } from './identity';
import {
  approvalCanonicalJson,
  pairingTranscript,
  type PairingClaim,
  type PairingLink,
  type RelayIdentifier,
} from './pairing';
import { chachaOpen, ed25519Sign, ed25519Verify, hkdfSha256, hmacSha256, randomBytes } from './primitives';
import { RelayApiError, type Approval, type DeviceRecord, type RelayApi, type WrapRef } from './relayApi';
import {
  chainDigest,
  newVaultKey,
  sealWrap,
  signAttestation,
  type VaultRotation,
  type WrapChain,
  type WrapEntry,
} from './vault';

export const newPairingLink = (
  relayURL: string,
  approver: DeviceIdentity,
  role: DeviceRole = 'owner',
): PairingLink => ({
  relayURL,
  pairingId: base32Encode(randomBytes(16)),
  code: base32Encode(randomBytes(16)),
  approverFingerprint: approver.fingerprint,
  approverRole: role,
});

/** `PairingLink.url`. */
export const pairingUrl = (l: PairingLink): string =>
  `waitboard://pair?v=1&u=${encodeURIComponent(l.relayURL)}&p=${l.pairingId}&c=${l.code}&f=${l.approverFingerprint}&r=${l.approverRole}`;

const codeKeyOf = (l: PairingLink): Uint8Array =>
  hkdfSha256(base32Bytes(l.code), new Uint8Array(0), utf8('wb/v1/pairmeta'), 32);
const base32Bytes = (s: string): Uint8Array => base32Decode(s) ?? new Uint8Array(0);

/** `PairingApprover.verify`: a claim must carry the QR's code (`macMismatch`) and be self-signed by the key it names (`badClaim`). */
export function verifyClaim(
  claim: PairingClaim,
  link: PairingLink,
): { readonly signPub: Uint8Array; readonly kxPub: Uint8Array } {
  const sp = base64urlDecode(claim.signPub);
  const kp = base64urlDecode(claim.kxPub);
  const mac = base64urlDecode(claim.mac);
  const sig = base64urlDecode(claim.selfSig);
  if (sp === null || sp.length !== 32 || kp === null || kp.length !== 32 || mac === null || sig === null)
    return fail('badClaim');
  const t = pairingTranscript(link.pairingId, sp, kp, claim.kind);
  const expected = hmacSha256(base32Bytes(link.code), t);
  if (expected.length !== mac.length || !expected.every((b, i) => b === mac[i])) return fail('macMismatch');
  if (!ed25519Verify(sp, t, sig)) return fail('badClaim');
  return { signPub: sp, kxPub: kp };
}

/** The claimant's name and model, opened with the pairing code. */
export function claimMeta(
  claim: PairingClaim,
  link: PairingLink,
): { readonly name: string; readonly model: string } | null {
  const sp = base64urlDecode(claim.signPub);
  const kp = base64urlDecode(claim.kxPub);
  const raw = base64urlDecode(claim.encMetaForApprover);
  if (sp === null || kp === null || raw === null || raw.length < 12 + 16) return null;
  const plain = chachaOpen(
    codeKeyOf(link),
    raw.subarray(0, 12),
    pairingTranscript(link.pairingId, sp, kp, claim.kind),
    raw.subarray(12, raw.length - 16),
    raw.subarray(raw.length - 16),
  );
  return plain === null ? null : (JSON.parse(utf8Decode(plain)) as { name: string; model: string });
}

export interface ApproveInput {
  readonly link: PairingLink;
  readonly claim: PairingClaim;
  readonly approver: DeviceIdentity;
  readonly relay: RelayIdentifier;
  readonly vaultKey: Uint8Array;
  readonly vaultEpoch: number;
  readonly vaultDigest: Uint8Array | null;
  readonly vaultIssuer?: string;
  readonly role: DeviceRole;
  readonly trusted?: Iterable<string>;
  readonly trustedOwners?: Iterable<string>;
  readonly revoked?: Iterable<string>;
}

/** `PairingApprover.approve`: wrap the vault key for the new device and sign the approval. */
export function approvePairing(i: ApproveInput): { readonly approval: Approval; readonly signature: string } {
  if (i.vaultDigest === null && i.vaultEpoch !== 1) return fail('missingVaultDigest');
  const keys = verifyClaim(i.claim, i.link);
  const id = deviceIdOf(keys.signPub, keys.kxPub);
  const idBytes = idBytesOf(id);
  if (idBytes === null) return fail('badClaim');
  const wrap = sealWrap(i.vaultKey, keys.kxPub, idBytes, i.vaultEpoch, i.relay.bytes);
  const genesis = chainDigest(i.relay.bytes, 1, new Uint8Array(32), null, []);
  const approval: Approval = {
    v: 1,
    pairingId: i.link.pairingId,
    relayId: i.relay.text,
    approverDeviceId: i.approver.deviceId,
    device: {
      deviceId: id,
      signPub: base64urlEncode(keys.signPub),
      kxPub: base64urlEncode(keys.kxPub),
      kind: i.claim.kind,
    },
    role: i.role,
    vaultEpoch: i.vaultEpoch,
    wraps: [{ deviceId: id, wrap: base64urlEncode(wrap) }],
    trustedDeviceIds: [...(i.trusted ?? [])].sort(),
    trustedOwnerIds: [...(i.trustedOwners ?? [])].sort(),
    revokedDeviceIds: [...(i.revoked ?? [])].sort(),
    vaultDigest: base64urlEncode(i.vaultDigest ?? genesis),
    ...(i.vaultIssuer === undefined ? {} : { vaultIssuer: i.vaultIssuer }),
  };
  return { approval, signature: signApproval(approval, i.approver) };
}

export const signApproval = (a: Approval, approver: DeviceIdentity): string =>
  base64urlEncode(ed25519Sign(approver.signKey, utf8(approvalCanonicalJson(a))));

export interface RecipientKeys {
  readonly deviceId: string;
  readonly kxPub: Uint8Array;
}

/**
 * `VaultRotator.rotate`: a new vault key, one epoch up, wrapped for every remaining device. `previousDigest` is the chain digest of
 * `currentEpoch`; `revokedSet` is every revocation the signer knows of (`revoked` is added to it).
 */
export function rotateVault(
  currentEpoch: number,
  previousDigest: Uint8Array,
  remaining: readonly RecipientKeys[],
  relayId: Uint8Array,
  signer: DeviceIdentity,
  revoked: string | null = null,
  revokedSet: Iterable<string> = [],
): { readonly key: Uint8Array; readonly rotation: VaultRotation; readonly digest: Uint8Array } {
  const key = newVaultKey();
  const epoch = currentEpoch + 1;
  const all = new Set([...revokedSet, ...(revoked === null ? [] : [revoked])]);
  const digest = chainDigest(relayId, epoch, previousDigest, revoked, all);
  const chain: WrapChain = { prev: base64urlEncode(previousDigest), revokedSet: [...all].sort() };
  const wraps = remaining.map((d): WrapEntry => {
    const id = idBytesOf(d.deviceId);
    if (id === null) return fail('badWrap');
    const wrap = sealWrap(key, d.kxPub, id, epoch, relayId);
    return {
      deviceId: d.deviceId,
      wrap: base64urlEncode(wrap),
      signer: signer.deviceId,
      sig: signAttestation(signer, relayId, epoch, id, digest, wrap),
      ...(revoked === null ? {} : { revoked }),
      chain,
    };
  });
  return { key, rotation: { epoch, wraps }, digest };
}

/** A device as `GET /v1/devices` lists it. */
export function deviceRecord(
  identity: DeviceIdentity,
  kind: DeviceKind,
  role: DeviceRole,
  approval?: { readonly approval: Approval; readonly signature: string },
  extra: Partial<DeviceRecord> = {},
): DeviceRecord {
  return {
    deviceId: identity.deviceId,
    kind,
    role,
    signPub: base64urlEncode(identity.signPub),
    kxPub: base64urlEncode(identity.kxPub),
    ...(approval === undefined
      ? {}
      : {
          approval: approval.approval,
          approvalSig: approval.signature,
          approvedBy: approval.approval.approverDeviceId,
        }),
    ...extra,
  };
}

/** The wrap the relay hands out for `epoch` out of a rotation's entry for one device. */
export const wrapReplyOf = (rotation: VaultRotation, deviceId: string): { epoch: number } & WrapEntry => {
  const e = rotation.wraps.find((w) => w.deviceId === deviceId);
  if (e === undefined) throw new RelayApiError('http', 404, 'not_found');
  return { epoch: rotation.epoch, ...e };
};

export type { WrapRef };

/**
 * A relay whose replies are whatever the test or scenario says. Calls that are not scripted fail as `unreachable`; every call is recorded
 * as `name` in `calls`.
 */
export function scriptedRelay(
  script: Partial<RelayApi>,
  clockOffsetMs = 0,
): RelayApi & { readonly calls: string[] } {
  const calls: string[] = [];
  const unscripted = (name: string): never => {
    calls.push(name);
    throw new RelayApiError('unreachable');
  };
  const wrap =
    <K extends keyof RelayApi>(name: K) =>
    (...args: unknown[]): unknown => {
      const f = script[name];
      calls.push(String(name));
      if (typeof f !== 'function') return unscripted(String(name));
      return (f as (...a: unknown[]) => unknown).apply(script, args);
    };
  const api = {
    calls,
    get clockOffsetMs(): number {
      return script.clockOffsetMs ?? clockOffsetMs;
    },
    postStatus: wrap('postStatus'),
    acquire: wrap('acquire'),
    renew: wrap('renew'),
    release: wrap('release'),
    postView: wrap('postView'),
    latestView: wrap('latestView'),
    createHandoff: wrap('createHandoff'),
    putHandoffChunk: wrap('putHandoffChunk'),
    commitHandoff: wrap('commitHandoff'),
    getHandoff: wrap('getHandoff'),
    postEvents: wrap('postEvents'),
    events: wrap('events'),
    putMeta: wrap('putMeta'),
    sharedPrefs: wrap('sharedPrefs'),
    putManifest: wrap('putManifest'),
    manifests: wrap('manifests'),
    postWait: wrap('postWait'),
    deleteWait: wrap('deleteWait'),
    waits: wrap('waits'),
    devices: wrap('devices'),
    vaultWrap: wrap('vaultWrap'),
  };
  return api as unknown as RelayApi & { readonly calls: string[] };
}
