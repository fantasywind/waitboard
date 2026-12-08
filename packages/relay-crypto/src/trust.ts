// Which devices this device trusts (Sources/WaitBoardRelay/Pairing.swift `TrustChain`, TrustRecord.swift, DESIGN relay 2.5).
// Requirements 20-22.
import { base64urlDecode, utf8 } from './encoding';
import { fail } from './errors';
import { deviceIdOf, isCanonicalId, type DeviceRole, type KeyStore } from './identity';
import { verifyApprovalSignature } from './pairing';
import type { DeviceRecord } from './relayApi';

/**
 * Requirement 20: trust propagates forward from approver to child only; roles come only from signed approvals or stored seeds (the relay's
 * `role` is ignored); a device id listed twice is ignored entirely; a missing approval leaves the device untrusted; approvals must name this
 * relay and agree with the record's kind.
 *
 * Requirement 21: `chainRevoked` is persisted and only grows from the chain or own revocations; `relayFlagged` is recomputed from every list,
 * never stored, and makes a device and its subtree untrusted only while the relay says so.
 */
export class TrustChain {
  private _trusted: Set<string>;
  private _verifiedRoles: Map<string, DeviceRole>;
  private readonly seeds: Map<string, DeviceRole>;
  private readonly relayId: string | null;
  private _chainRevoked: Set<string>;
  private _relayFlagged = new Set<string>();

  /** `seeds`: id to role. A seed whose role is unknown must be given `agent`: only a known owner can vouch for others. */
  constructor(
    seeds: ReadonlyMap<string, DeviceRole>,
    relayId: string | null = null,
    revoked: Iterable<string> = [],
  ) {
    const gone = new Set(revoked);
    this.seeds = new Map([...seeds].filter(([id]) => isCanonicalId(id) && !gone.has(id)));
    this.relayId = relayId;
    this._trusted = new Set(this.seeds.keys());
    this._verifiedRoles = new Map(this.seeds);
    this._chainRevoked = new Set([...gone].filter(isCanonicalId));
  }

  get trusted(): ReadonlySet<string> {
    return this._trusted;
  }
  get verifiedRoles(): ReadonlyMap<string, DeviceRole> {
    return this._verifiedRoles;
  }
  get chainRevoked(): ReadonlySet<string> {
    return this._chainRevoked;
  }
  get relayFlagged(): ReadonlySet<string> {
    return this._relayFlagged;
  }

  /** The enrollment roots that may be stored: never derived trust, never a revoked id. */
  get persistableSeeds(): ReadonlyMap<string, DeviceRole> {
    return new Map([...this.seeds].filter(([id]) => !this._chainRevoked.has(id)));
  }

  /** An independent copy (the Swift struct is a value type; `devicesLosingTrust` works on one). */
  clone(): TrustChain {
    const c = new TrustChain(this.seeds, this.relayId, this._chainRevoked);
    c._trusted = new Set(this._trusted);
    c._verifiedRoles = new Map(this._verifiedRoles);
    c._relayFlagged = new Set(this._relayFlagged);
    return c;
  }

  markRevoked(ids: Iterable<string>): void {
    for (const id of ids) if (isCanonicalId(id)) this._chainRevoked.add(id);
    for (const id of this._chainRevoked) this._relayFlagged.delete(id);
  }

  isOwner = (deviceId: string): boolean =>
    this._trusted.has(deviceId) && this._verifiedRoles.get(deviceId) === 'owner';
  isTrusted = (deviceId: string): boolean => this._trusted.has(deviceId);

  /**
   * Recompute from the relay's list. The relay can only remove devices from the result, never add one: every addition needs a valid
   * signature by an owner that is already trusted.
   */
  update(devices: readonly DeviceRecord[]): void {
    this._relayFlagged = new Set(
      devices
        .filter((d) => d.revoked === true)
        .map((d) => d.deviceId)
        .filter(isCanonicalId)
        .filter((id) => !this._chainRevoked.has(id)),
    );
    const revoked = new Set([...this._chainRevoked, ...this._relayFlagged]);
    const counts = new Map<string, number>();
    for (const d of devices)
      if (isCanonicalId(d.deviceId)) counts.set(d.deviceId, (counts.get(d.deviceId) ?? 0) + 1);
    const duplicated = new Set([...counts].filter(([, n]) => n > 1).map(([id]) => id));
    const usable = devices.filter((d) => isCanonicalId(d.deviceId) && !duplicated.has(d.deviceId));
    const byId = new Map(usable.map((d) => [d.deviceId, d] as const));
    // candidate edges: valid signature by the approver's key (which hashes to its id), consistent with the child's record
    const edges: { approver: string; child: string; role: DeviceRole }[] = [];
    for (const d of usable) {
      if (revoked.has(d.deviceId)) continue;
      const a = d.approval;
      const sig = d.approvalSig;
      if (a == null || sig == null || a.device.deviceId !== d.deviceId) continue;
      const approver = byId.get(a.approverDeviceId);
      if (approver === undefined || revoked.has(approver.deviceId)) continue;
      if (a.device.kind !== d.kind || (this.relayId !== null && this.relayId !== a.relayId)) continue;
      const signPub = base64urlDecode(approver.signPub);
      const kxPub = base64urlDecode(approver.kxPub);
      if (signPub === null || kxPub === null || deviceIdOf(signPub, kxPub) !== approver.deviceId) continue;
      const cs = base64urlDecode(d.signPub);
      const ck = base64urlDecode(d.kxPub);
      if (cs === null || ck === null || deviceIdOf(cs, ck) !== d.deviceId) continue;
      if (
        a.device.signPub !== d.signPub ||
        a.device.kxPub !== d.kxPub ||
        !verifyApprovalSignature(a, sig, signPub)
      )
        continue;
      edges.push({ approver: approver.deviceId, child: d.deviceId, role: a.role });
    }
    const roles = new Map([...this.seeds].filter(([id]) => !revoked.has(id)));
    let changed = true;
    while (changed) {
      changed = false;
      for (const e of edges) {
        if (roles.get(e.approver) === 'owner' && !roles.has(e.child)) {
          roles.set(e.child, e.role);
          changed = true;
        }
      }
    }
    this._verifiedRoles = roles;
    this._trusted = new Set(roles.keys());
  }
}

/** Requirement 22: the one persisted trust record, bound to a relay and a device; only the roots and the revoked set. */
export interface TrustRecord {
  version: number;
  relayId: string;
  deviceId: string;
  seeds: Record<string, DeviceRole>;
  revoked: string[];
}

export const TRUST_RECORD_NAME = 'trust';
export const TRUST_RECORD_VERSION = 2;

/**
 * Null when nothing was stored yet. Throws for a record that cannot be read, is of an older format, or belongs to another relay or device:
 * the session must not start with a smaller revoked set or someone else's roots. Every `KeyStore` error propagates.
 */
export function loadTrustRecord(store: KeyStore, relayId: string, deviceId: string): TrustRecord | null {
  // the first format (a `localRevoked` list and a plain id-to-role table) is refused rather than guessed at: pair again
  if (store.read('localRevoked') !== null) return fail('legacyTrustRecord');
  const data = store.read(TRUST_RECORD_NAME);
  if (data === null) return null;
  let parsed: unknown;
  try {
    parsed = JSON.parse(new TextDecoder().decode(data));
  } catch {
    return fail('corruptTrustRecord');
  }
  const r = parsed as Partial<TrustRecord> | null;
  const isRoleMap = (v: unknown): v is Record<string, DeviceRole> =>
    typeof v === 'object' && v !== null && Object.values(v).every((x) => x === 'owner' || x === 'agent');
  if (
    typeof r !== 'object' ||
    r === null ||
    typeof r.version !== 'number' ||
    typeof r.relayId !== 'string' ||
    typeof r.deviceId !== 'string' ||
    !isRoleMap(r.seeds) ||
    !Array.isArray(r.revoked) ||
    !r.revoked.every((x) => typeof x === 'string')
  ) {
    // the older plain id-to-string table is a known legacy shape; anything else is corrupt
    if (
      typeof parsed === 'object' &&
      parsed !== null &&
      !Array.isArray(parsed) &&
      Object.values(parsed).every((x) => typeof x === 'string')
    )
      return fail('legacyTrustRecord');
    return fail('corruptTrustRecord');
  }
  if (r.version !== TRUST_RECORD_VERSION) return fail('legacyTrustRecord');
  if (r.relayId !== relayId || r.deviceId !== deviceId) return fail('trustRecordMismatch');
  return { version: r.version, relayId: r.relayId, deviceId: r.deviceId, seeds: r.seeds, revoked: r.revoked };
}

export function saveTrustRecord(store: KeyStore, record: TrustRecord): void {
  store.write(TRUST_RECORD_NAME, utf8(JSON.stringify(record)));
}
