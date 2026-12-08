// Device identity (Sources/WaitBoardRelay/Identity.swift, DESIGN relay 2.1): an Ed25519 signing key and an X25519 key agreement key,
// an id derived from both public keys, and the KeyStore that keeps them.
import { base32Decode, base32Encode, concat } from './encoding';
import { ed25519PublicKey, randomBytes, sha256, x25519PublicKey } from './primitives';

export type DeviceKind = 'mac' | 'ios' | 'agent-vm' | 'agent-cf';
export type DeviceRole = 'owner' | 'agent';
export type DeviceTier = 'human' | 'agent';

export const DEVICE_KINDS: readonly DeviceKind[] = ['mac', 'ios', 'agent-vm', 'agent-cf'];
export const isAgentKind = (k: DeviceKind): boolean => k === 'agent-vm' || k === 'agent-cf';
export const tierOf = (k: DeviceKind): DeviceTier => (isAgentKind(k) ? 'agent' : 'human');

export interface DeviceIdentity {
  /** 32 byte Ed25519 seed (Swift `rawRepresentation`). */
  readonly signKey: Uint8Array;
  /** 32 byte X25519 private key. */
  readonly kxKey: Uint8Array;
  readonly signPub: Uint8Array;
  readonly kxPub: Uint8Array;
  readonly deviceId: string;
  readonly deviceIdBytes: Uint8Array;
  readonly fingerprint: string;
}

const idHash = (signPub: Uint8Array, kxPub: Uint8Array): Uint8Array => sha256(concat(signPub, kxPub));

/** Requirement 3: `deviceId = base32(SHA-256(signPub ‖ kxPub)[0..16])`. */
export const deviceIdOf = (signPub: Uint8Array, kxPub: Uint8Array): string =>
  base32Encode(idHash(signPub, kxPub).subarray(0, 16));

/** Requirement 3: fingerprint = first 10 bytes of the same hash, 16 base32 characters in four groups of four. */
export function fingerprintOf(signPub: Uint8Array, kxPub: Uint8Array): string {
  const s = base32Encode(idHash(signPub, kxPub).subarray(0, 10));
  return (s.match(/.{1,4}/g) ?? []).join('-');
}

export function identityFrom(signKey: Uint8Array, kxKey: Uint8Array): DeviceIdentity {
  if (signKey.length !== 32 || kxKey.length !== 32) throw new Error('identity keys must be 32 bytes');
  const signPub = ed25519PublicKey(signKey);
  const kxPub = x25519PublicKey(kxKey);
  const hash = idHash(signPub, kxPub);
  return {
    signKey,
    kxKey,
    signPub,
    kxPub,
    deviceId: base32Encode(hash.subarray(0, 16)),
    deviceIdBytes: hash.slice(0, 16),
    fingerprint: fingerprintOf(signPub, kxPub),
  };
}

export const generateIdentity = (): DeviceIdentity => identityFrom(randomBytes(32), randomBytes(32));

/**
 * Requirement 2 (`idBytes(of:)`): a device id is valid only if it decodes to 16 bytes and re-encodes to itself. Every id taken from the
 * relay, an approval, a chain or a wrap passes this check.
 */
export function idBytesOf(deviceId: string): Uint8Array | null {
  const d = base32Decode(deviceId);
  if (d === null || d.length !== 16 || base32Encode(d) !== deviceId) return null;
  return d;
}

export const isCanonicalId = (deviceId: string): boolean => idBytesOf(deviceId) !== null;

/** Where a device keeps its private keys, vault keys and trusted-device list. Synchronous; every error propagates (requirement 22). */
export interface KeyStore {
  read(name: string): Uint8Array | null;
  write(name: string, data: Uint8Array): void;
  remove(name: string): void;
  names(): readonly string[];
}

export class MemoryKeyStore implements KeyStore {
  private readonly items = new Map<string, Uint8Array>();
  read(name: string): Uint8Array | null {
    const v = this.items.get(name);
    return v === undefined ? null : v.slice();
  }
  write(name: string, data: Uint8Array): void {
    this.items.set(name, data.slice());
  }
  remove(name: string): void {
    this.items.delete(name);
  }
  names(): readonly string[] {
    return [...this.items.keys()];
  }
}

export function loadIdentity(store: KeyStore): DeviceIdentity | null {
  const s = store.read('signKey');
  const k = store.read('kxKey');
  if (s === null || k === null) return null;
  return identityFrom(s, k);
}

export function saveIdentity(store: KeyStore, id: DeviceIdentity): void {
  store.write('signKey', id.signKey);
  store.write('kxKey', id.kxKey);
}

/** The stored identity, or a fresh one that is stored first. */
export function identityOf(store: KeyStore): DeviceIdentity {
  const existing = loadIdentity(store);
  if (existing !== null) return existing;
  const id = generateIdentity();
  saveIdentity(store, id);
  return id;
}

export function wipe(store: KeyStore): void {
  for (const n of store.names()) store.remove(n);
}
