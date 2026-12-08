// Joining a relay by pairing and catching up with vault rotations (Sources/WaitBoardRelay/Enrollment.swift). Requirements 19, 23, 26.
// Setting a relay up, approving pairings, revoking and rotating are owner-only (requirement 26) and are not here; `testing.ts` has an owner
// half for tests and the conformance suite.
import { base64urlDecode, equalBytes } from './encoding';
import { fail } from './errors';
import {
  deviceIdOf,
  identityOf,
  isCanonicalId,
  loadIdentity,
  wipe,
  type DeviceIdentity,
  type DeviceKind,
  type DeviceRole,
  type KeyStore,
} from './identity';
import {
  finishPairing,
  isRelayUrlAllowed,
  makeClaim,
  parseRelayId,
  type DeviceMeta,
  type PairingClaim,
  type PairingLink,
} from './pairing';
import { RelayApiError, type Approval, type RelayApi } from './relayApi';
import type { PairingResultReply, RelayInfo } from './http';
import {
  PUBLISHED_EPOCH_NAME,
  OWN_META_NAME,
  RelaySession,
  type RelayConfig,
  type SessionOptions,
} from './session';
import { chainDigest, VaultKeyring, verifyAttestation, unwrap } from './vault';
import { loadTrustRecord, TRUST_RECORD_NAME } from './trust';
import { RECEIVER_STORE_NAME } from './envelope';

const UINT32_MAX = 0xffffffff;

/**
 * After `{t:"vault"}` or a newer `vaultEpoch` in a status reply: catch up one epoch at a time (requirement 19). Each wrap is installed only
 * when it is for exactly the next epoch, a trusted owner signed it (`WBVAULT2` over relay, epoch, recipient, wrap and chain digest), and its
 * chain links to the epoch this device holds (`chain.prev` equals the stored digest, so the relay cannot skip an epoch or show another
 * history). The signer qualifies from local data only: a trusted owner by signed role that is not in `chainRevoked`, not in the chain's
 * `revokedSet` and not the device the rotation revokes. The chain's `revokedSet` (with subtrees) is merged into `chainRevoked` and
 * persisted before the key is installed. Throws `unattested` for anything else; a relay that has no wrap for this device marks the session
 * `missedRotation` and rethrows its `not_found`.
 */
export async function refreshVaultKey(s: RelaySession): Promise<void> {
  for (;;) {
    const target = (await s.api.devices()).vaultEpoch;
    if (!Number.isInteger(target) || target < 0 || target > UINT32_MAX)
      throw new RelayApiError('unreachable'); // Swift decodes a UInt32
    if (!(target > s.keyring.epoch)) {
      s.setMissedRotation(false);
      return;
    }
    const next = s.keyring.epoch + 1;
    let w;
    try {
      w = await s.api.vaultWrap(next);
    } catch (e) {
      // the relay is at a newer epoch and has no wrap for this device: it was left out of a rotation and has to be paired again
      if (e instanceof RelayApiError && e.relayCode === 'not_found') s.setMissedRotation(true);
      throw e;
    }
    if (w.epoch !== next) throw fail('unattested');
    const list = await s.api.devices();
    s.updateTrust(list.devices);
    const previous = s.vaultDigest;
    const chain = w.chain;
    const prev = chain === undefined ? null : base64urlDecode(chain.prev);
    if (previous === null || chain === undefined || prev === null || !equalBytes(prev, previous))
      throw fail('unattested');
    if (!chain.revokedSet.every(isCanonicalId)) throw fail('unattested');
    if (w.revoked !== undefined && w.revoked !== null && !chain.revokedSet.includes(w.revoked))
      throw fail('unattested');
    let digest: Uint8Array;
    try {
      digest = chainDigest(s.relayId.bytes, w.epoch, previous, w.revoked ?? null, chain.revokedSet);
    } catch {
      throw fail('unattested');
    }
    const signerId = w.signer;
    const sig = w.sig;
    if (signerId === undefined || sig === undefined || signerId === null || sig === null)
      throw fail('unattested');
    if (
      !s.isTrustedOwner(signerId) ||
      signerId === w.revoked ||
      s.chainRevoked.has(signerId) ||
      chain.revokedSet.includes(signerId)
    )
      throw fail('unattested');
    const signer = list.devices.find((d) => d.deviceId === signerId);
    const signPub = signer === undefined ? null : base64urlDecode(signer.signPub);
    const kx = signer === undefined ? null : base64urlDecode(signer.kxPub);
    const wrap = base64urlDecode(w.wrap);
    if (signPub === null || kx === null || wrap === null || deviceIdOf(signPub, kx) !== signerId)
      throw fail('unattested');
    if (!verifyAttestation(sig, signPub, s.relayId.bytes, w.epoch, s.identity.deviceIdBytes, digest, wrap))
      throw fail('unattested');
    const key = unwrap(wrap, s.identity, s.relayId.bytes, w.epoch);
    const fresh = new Set(chain.revokedSet.filter((id) => !s.chainRevoked.has(id)));
    s.markRevokedAll([...s.withSubtrees(fresh, list.devices), ...chain.revokedSet]);
    s.keyring.install(key, w.epoch, digest, signerId);
    s.setMissedRotation(false);
  }
}

/**
 * The enrollment roots of a device that joined: itself, the approver whose fingerprint it checked (an owner: it showed the QR code) and the
 * roots the approver signed (its own direct roots, never what it only derived through an approval chain, so that revoking an approver takes
 * the devices that depend on it away again).
 */
export function joinSeeds(approval: Approval, identity: DeviceIdentity): Map<string, DeviceRole> {
  const seeds = new Map<string, DeviceRole>([
    [identity.deviceId, approval.role],
    [approval.approverDeviceId, 'owner'],
  ]);
  for (const id of approval.trustedDeviceIds ?? []) if (!seeds.has(id)) seeds.set(id, 'agent');
  for (const id of approval.trustedOwnerIds ?? []) seeds.set(id, 'owner');
  return seeds;
}

/** What `join` needs of the HTTP client beyond `RelayApi`. */
export interface JoinApi extends RelayApi {
  info(): Promise<RelayInfo>;
  claimPairing(id: string, claim: PairingClaim): Promise<void>;
  pairingResult(id: string): Promise<PairingResultReply | null>;
}

export interface JoinOptions {
  readonly link: PairingLink;
  readonly kind: DeviceKind;
  readonly meta: DeviceMeta;
  readonly store: KeyStore;
  /** Builds the client for the link's relay URL with the device's identity. */
  readonly connect: (relayUrl: string, identity: DeviceIdentity) => JoinApi;
  readonly sessionOptions?: Pick<SessionOptions, 'codec' | 'now'>;
  readonly allowHttpHosts?: readonly string[];
  readonly pollEveryMs?: number;
  readonly timeoutMs?: number;
  readonly sleep: (ms: number) => Promise<void>;
  /** Unix ms. */
  readonly now?: () => number;
}

export interface EnrolledDevice {
  readonly config: RelayConfig;
  readonly identity: DeviceIdentity;
  readonly keyring: VaultKeyring;
  readonly session: RelaySession;
}

/** The claimant side of pairing (requirement 23): claim with the QR's code, wait for the approver, verify it, unwrap the vault key. */
export async function join(o: JoinOptions): Promise<EnrolledDevice> {
  const now = o.now ?? Date.now;
  if (o.link.approverRole !== 'owner') throw fail('approverNotOwner');
  if (!isRelayUrlAllowed(o.link.relayURL, o.allowHttpHosts ?? [])) throw fail('insecureRelayURL');
  for (const n of [
    TRUST_RECORD_NAME,
    'localRevoked',
    RECEIVER_STORE_NAME,
    OWN_META_NAME,
    PUBLISHED_EPOCH_NAME,
  ])
    o.store.remove(n);
  const identity = identityOf(o.store);
  const api = o.connect(o.link.relayURL, identity);
  const info = await api.info();
  if (!info.protocols.includes(1)) throw fail('protocolUnsupported');
  const rid = info.initialized && typeof info.relayId === 'string' ? parseRelayId(info.relayId) : null;
  if (rid === null) throw fail('notInitialized');
  await api.claimPairing(o.link.pairingId, makeClaim(o.link, identity, o.kind, o.meta));
  const deadline = now() + (o.timeoutMs ?? 300_000);
  while (now() < deadline) {
    await o.sleep(o.pollEveryMs ?? 2_000);
    const r = await api.pairingResult(o.link.pairingId);
    if (r === null) continue;
    const joined = finishPairing(
      o.link,
      identity,
      r.approval,
      r.approvalSig,
      base64urlDecode(r.approverSignPub) ?? new Uint8Array(0),
      base64urlDecode(r.approverKxPub) ?? new Uint8Array(0),
      rid,
    );
    const keyring = new VaultKeyring(o.store);
    keyring.install(joined.vaultKey, joined.epoch, joined.digest, joined.issuer);
    const config: RelayConfig = {
      relayURL: o.link.relayURL,
      relayId: rid.text,
      deviceId: identity.deviceId,
      kind: o.kind,
      role: r.approval.role,
    };
    const session = new RelaySession({
      ...o.sessionOptions,
      config,
      identity,
      keyring,
      api,
      trustedSeeds: joinSeeds(r.approval, identity),
      revoked: joined.revoked,
      store: o.store,
    });
    session.rememberMeta(o.meta);
    try {
      await api.putMeta(session.sealMeta(o.meta));
      session.markPublished();
    } catch {
      // `try?`: the meta is published again by `resealAfterRotation` on the first tick
    }
    o.store.write('config', new TextEncoder().encode(JSON.stringify(config)));
    return { config, identity, keyring, session };
  }
  throw fail('timedOut');
}

export interface Restored {
  readonly config: RelayConfig;
  readonly identity: DeviceIdentity;
  readonly keyring: VaultKeyring;
  readonly seeds: ReadonlyMap<string, DeviceRole>;
  /** The session over the stored enrollment, the same one `join` returns. */
  readonly session: RelaySession;
}

export interface RestoreOptions {
  /** Builds the client for the stored relay URL with the stored identity. */
  readonly connect: (relayUrl: string, identity: DeviceIdentity) => RelayApi;
  readonly sessionOptions?: Pick<SessionOptions, 'codec' | 'now'>;
}

/** Reopen a stored enrollment (agent restart). Null when this device never joined a relay; a stored trust record that cannot be used throws. */
export function restore(store: KeyStore, o: RestoreOptions): Restored | null {
  const d = store.read('config');
  if (d === null) return null;
  const config = JSON.parse(new TextDecoder().decode(d)) as RelayConfig;
  const identity = loadIdentity(store);
  if (identity === null) return null;
  const keyring = new VaultKeyring(store);
  if (!keyring.hasKey) return null;
  const seeds = new Map(
    Object.entries(loadTrustRecord(store, config.relayId, config.deviceId)?.seeds ?? {}),
  ) as Map<string, DeviceRole>;
  seeds.set(identity.deviceId, config.role);
  const session = new RelaySession({
    ...o.sessionOptions,
    config,
    identity,
    keyring,
    api: o.connect(config.relayURL, identity),
    trustedSeeds: seeds,
    store,
  });
  return { config, identity, keyring, seeds, session };
}

/** Forget the relay on this device (leave): keys, vault keys, trust list. */
export const forget = (store: KeyStore): void => wipe(store);
