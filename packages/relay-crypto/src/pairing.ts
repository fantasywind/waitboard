// Pairing, agent side (Sources/WaitBoardRelay/Pairing.swift, DESIGN relay 2.5): the QR link, the claim the new device makes and the
// verification of the approval an owner signs. Requirements 4 and 23. Approving other devices is owner-only (requirement 26) and lives in
// `testing.ts` for the conformance suite only.
import { parseApproval } from './schema';
import {
  base32Decode,
  base32Encode,
  base64urlDecode,
  base64urlEncode,
  canonicalJson,
  concat,
  equalBytes,
  utf8,
  type JsonValue,
} from './encoding';
import { fail } from './errors';
import {
  deviceIdOf,
  fingerprintOf,
  isCanonicalId,
  type DeviceIdentity,
  type DeviceKind,
  type DeviceRole,
} from './identity';
import { chachaSeal, ed25519Sign, ed25519Verify, hkdfSha256, hmacSha256, randomBytes } from './primitives';
import type { Approval } from './relayApi';
import { genesisDigest, openWrap, WRAP_SIZE } from './vault';

const hasControlOrSpace = (text: string): boolean =>
  Array.from(text).some((c) => /\s/.test(c) || c.charCodeAt(0) < 0x20 || c.charCodeAt(0) === 0x7f);

/** Requirement 4: the relay id as the relay renders it (base32 or base64url of exactly 16 bytes); the raw bytes go into AADs and HKDF info. */
export interface RelayIdentifier {
  readonly text: string;
  readonly bytes: Uint8Array;
}

export function parseRelayId(text: string): RelayIdentifier | null {
  for (const decoded of [base32Decode(text), base64urlDecode(text)]) {
    if (decoded !== null && decoded.length === 16) return { text, bytes: decoded };
  }
  return null;
}

/**
 * Requirement 23: the relay address a device will send signed requests, setup secrets and pairing codes to: https, or plain http only for a
 * machine's own loopback (`localhost`, `127.0.0.1`, `[::1]`, `*.localhost`) and the hosts of `WB_ALLOW_HTTP_HOSTS`. No credentials in the URL.
 */
export function isRelayUrlAllowed(text: string, allowHttpHosts: readonly string[] = []): boolean {
  if (hasControlOrSpace(text)) return false;
  const m = /^([A-Za-z][A-Za-z0-9+.-]*):\/\/([^/?#]*)/.exec(text);
  if (m === null) return false;
  const scheme = (m[1] ?? '').toLowerCase();
  const authority = m[2] ?? '';
  if (authority.includes('@')) return false;
  let host: string;
  if (authority.startsWith('[')) {
    const end = authority.indexOf(']');
    if (end < 0) return false;
    host = authority.slice(1, end).toLowerCase();
  } else {
    const colon = authority.lastIndexOf(':');
    host = (colon >= 0 ? authority.slice(0, colon) : authority).toLowerCase();
  }
  if (host === '') return false;
  if (scheme === 'https') return true;
  if (scheme !== 'http') return false;
  const extra = allowHttpHosts.map((h) => h.trim().toLowerCase());
  return (
    host === 'localhost' ||
    host === '127.0.0.1' ||
    host === '::1' ||
    host.endsWith('.localhost') ||
    extra.includes(host)
  );
}

export interface PairingLink {
  readonly relayURL: string;
  /** 26 base32 characters. */
  readonly pairingId: string;
  /** 26 base32 characters, never sent to the relay. */
  readonly code: string;
  readonly approverFingerprint: string;
  readonly approverRole: DeviceRole;
}

const queryOf = (text: string): { host: string; items: readonly (readonly [string, string])[] } | null => {
  if (hasControlOrSpace(text)) return null;
  const m = /^waitboard:\/\/([^/?#]*)[^?#]*(?:\?([^#]*))?/.exec(text);
  if (m === null) return null;
  const decode = (s: string): string => {
    try {
      return decodeURIComponent(s);
    } catch {
      return s;
    }
  };
  const items = (m[2] ?? '')
    .split('&')
    .filter((p) => p !== '')
    .map((p): readonly [string, string] => {
      const eq = p.indexOf('=');
      return eq < 0 ? [decode(p), ''] : [decode(p.slice(0, eq)), decode(p.slice(eq + 1))];
    });
  return { host: m[1] ?? '', items };
};

/** Requirement 23: `v=1`, `r=owner` required, `p` and `c` 26-char base32 (`c` of 16 bytes), relay URL per `isRelayUrlAllowed`. */
export function parsePairingLink(text: string, allowHttpHosts: readonly string[] = []): PairingLink {
  const parsed = queryOf(text.trim());
  if (parsed === null || parsed.host !== 'pair') return fail('badLink');
  const q = (n: string): string | undefined => parsed.items.find(([k]) => k === n)?.[1];
  const u = q('u');
  const p = q('p');
  const code = q('c');
  const f = q('f');
  const r = q('r');
  if (
    q('v') !== '1' ||
    u === undefined ||
    p === undefined ||
    code === undefined ||
    f === undefined ||
    (r !== 'owner' && r !== 'agent') ||
    p.length !== 26 ||
    base32Decode(p) === null ||
    code.length !== 26 ||
    base32Decode(code)?.length !== 16 ||
    !isRelayUrlAllowed(u, allowHttpHosts)
  )
    return fail('insecureRelayURL');
  if (r !== 'owner') return fail('approverNotOwner');
  return { relayURL: u, pairingId: p, code, approverFingerprint: f, approverRole: 'owner' };
}

const codeKey = (link: PairingLink): Uint8Array => base32Decode(link.code) ?? new Uint8Array(0);
const metaKey = (link: PairingLink): Uint8Array =>
  hkdfSha256(codeKey(link), new Uint8Array(0), utf8('wb/v1/pairmeta'), 32);

/** Requirement 23: `"WBPAIR1" ‖ pairingId ‖ signPub ‖ kxPub ‖ kind` (pairing id and kind as their UTF-8 text). */
export const pairingTranscript = (
  pairingId: string,
  signPub: Uint8Array,
  kxPub: Uint8Array,
  kind: DeviceKind,
): Uint8Array => concat(utf8('WBPAIR1'), utf8(pairingId), signPub, kxPub, utf8(kind));

/** What the new device sends to `POST /v1/pairings/{id}/claim`. */
export interface PairingClaim {
  readonly signPub: string;
  readonly kxPub: string;
  readonly kind: DeviceKind;
  readonly encMetaForApprover: string;
  readonly mac: string;
  readonly selfSig: string;
}

export interface DeviceMeta {
  readonly name: string;
  readonly model: string;
  /**
   * An iPhone's widget key (32 bytes, base64url): the holders seal that phone's Live Activity card under it (relay DESIGN 7.5). Only in the sealed metadata
   * (vault key), never in the clear and never in the pairing claim. Absent for every other device and for an older build.
   */
  readonly liveKey?: string;
}

/** Build the claim (what the agent does after reading the link). The metadata travels under a key derived from the pairing code (requirement 23). */
export function makeClaim(
  link: PairingLink,
  identity: DeviceIdentity,
  kind: DeviceKind,
  meta: DeviceMeta,
  nonce: Uint8Array = randomBytes(12),
): PairingClaim {
  const t = pairingTranscript(link.pairingId, identity.signPub, identity.kxPub, kind);
  const mac = hmacSha256(codeKey(link), t);
  const box = chachaSeal(metaKey(link), nonce, t, utf8(JSON.stringify(meta)));
  return {
    signPub: base64urlEncode(identity.signPub),
    kxPub: base64urlEncode(identity.kxPub),
    kind,
    encMetaForApprover: base64urlEncode(concat(nonce, box.ciphertext, box.tag)),
    mac: base64urlEncode(mac),
    selfSig: base64urlEncode(ed25519Sign(identity.signKey, t)),
  };
}

/** The bytes the approval signature covers (`Approval.canonicalJSON`): sorted keys, no whitespace. */
export function approvalCanonicalJson(a: Approval): string {
  const fields: Record<string, JsonValue> = {
    v: a.v,
    pairingId: a.pairingId,
    relayId: a.relayId,
    approverDeviceId: a.approverDeviceId,
    device: {
      deviceId: a.device.deviceId,
      signPub: a.device.signPub,
      kxPub: a.device.kxPub,
      kind: a.device.kind,
    },
    role: a.role,
    vaultEpoch: a.vaultEpoch,
    wraps: a.wraps.map((w) => ({ deviceId: w.deviceId, wrap: w.wrap })),
  };
  if (a.trustedDeviceIds !== undefined) fields['trustedDeviceIds'] = [...a.trustedDeviceIds].sort();
  if (a.trustedOwnerIds !== undefined) fields['trustedOwnerIds'] = [...a.trustedOwnerIds].sort();
  if (a.revokedDeviceIds !== undefined) fields['revokedDeviceIds'] = [...a.revokedDeviceIds].sort();
  if (a.vaultDigest !== undefined) fields['vaultDigest'] = a.vaultDigest;
  if (a.vaultIssuer !== undefined) fields['vaultIssuer'] = a.vaultIssuer;
  return canonicalJson(fields);
}

export function verifyApprovalSignature(
  a: Approval,
  signature: string,
  approverSignPub: Uint8Array,
): boolean {
  const sig = base64urlDecode(signature);
  if (sig === null) return false;
  let canonical: string;
  try {
    canonical = approvalCanonicalJson(a);
  } catch {
    return false;
  }
  return ed25519Verify(approverSignPub, utf8(canonical), sig);
}

export interface PairingResult {
  readonly vaultKey: Uint8Array;
  readonly epoch: number;
  readonly digest: Uint8Array;
  readonly issuer: string;
  readonly revoked: ReadonlySet<string>;
}

/**
 * Requirement 23, result: authenticate the approver from the QR fingerprint, check the signature over the canonical approval JSON, relay id,
 * pairing id and own keys, find the own wrap, require `revokedDeviceIds` (canonical, without approver or self) and `vaultDigest` (equal to
 * genesis for epoch 1), and unwrap the vault key.
 */
export function finishPairing(
  link: PairingLink,
  identity: DeviceIdentity,
  rawApproval: Approval,
  signature: string,
  approverSignPub: Uint8Array,
  approverKxPub: Uint8Array,
  relay: RelayIdentifier,
): PairingResult {
  // what the relay relayed is checked against the shape first (a null reads as absent, as in Swift's Codable); a wrong type is `malformed`
  let approval: Approval;
  try {
    approval = parseApproval(rawApproval);
  } catch {
    return fail('malformed');
  }
  if (
    fingerprintOf(approverSignPub, approverKxPub) !== link.approverFingerprint ||
    deviceIdOf(approverSignPub, approverKxPub) !== approval.approverDeviceId
  )
    return fail('fingerprintMismatch');
  if (!verifyApprovalSignature(approval, signature, approverSignPub)) return fail('badApprovalSignature');
  if (approval.relayId !== relay.text) return fail('wrongRelay');
  if (approval.pairingId !== link.pairingId) return fail('wrongPairing');
  if (
    approval.device.deviceId !== identity.deviceId ||
    approval.device.signPub !== base64urlEncode(identity.signPub) ||
    approval.device.kxPub !== base64urlEncode(identity.kxPub)
  )
    return fail('wrongDevice');
  const w = approval.wraps.find((x) => x.deviceId === identity.deviceId);
  const wrap = w === undefined ? null : base64urlDecode(w.wrap);
  if (w === undefined || wrap === null) return fail('wrongDevice');
  const revoked = approval.revokedDeviceIds;
  const digest = approval.vaultDigest === undefined ? null : base64urlDecode(approval.vaultDigest);
  if (
    revoked === undefined ||
    !revoked.every(isCanonicalId) ||
    revoked.includes(approval.approverDeviceId) ||
    revoked.includes(identity.deviceId) ||
    digest === null ||
    digest.length !== 32 ||
    !(approval.vaultIssuer === undefined || isCanonicalId(approval.vaultIssuer)) ||
    (approval.vaultEpoch === 1 && !equalBytes(digest, genesisDigest(relay.bytes)))
  )
    return fail('missingRevocationState');
  if (wrap.length !== WRAP_SIZE) return fail('badWrap');
  const key = openWrap(wrap, identity, relay.bytes, approval.vaultEpoch);
  return {
    vaultKey: key,
    epoch: approval.vaultEpoch,
    digest,
    issuer: approval.vaultIssuer ?? approval.approverDeviceId,
    revoked: new Set(revoked),
  };
}

export { base32Encode };
