// The vault key: ECIES style wraps (Sources/WaitBoardRelay/Vault.swift, DESIGN relay 2.6), the keyring a device keeps, the chain of
// epochs and the owner attestation of a wrap. Requirements 18 and 19. Rotation itself (owner only, requirement 26) is not ported.
import { base32Encode, base64urlDecode, base64urlEncode, concat, readU32, u32be, utf8 } from './encoding';
import { fail } from './errors';
import { idBytesOf, type DeviceIdentity, type KeyStore } from './identity';
import {
  chachaOpen,
  chachaSeal,
  ed25519Sign,
  ed25519Verify,
  hkdfSha256,
  randomBytes,
  sha256,
  x25519PublicKey,
  x25519Shared,
} from './primitives';

/** Requirement 19: a wrap is exactly 93 bytes (`0x01 ‖ eph.pub (32) ‖ nonce (12) ‖ ciphertext (32) ‖ tag (16)`). */
export const WRAP_SIZE = 93;

const wrapInfo = (relayId: Uint8Array, recipientId: Uint8Array, epoch: number): Uint8Array =>
  concat(utf8('wb/v1/wrap'), relayId, recipientId, u32be(epoch));

/** ECIES seal. `ephemeral` (32 byte X25519 private key) and `nonce` are injectable for test vectors only. */
export function sealWrap(
  plaintext: Uint8Array,
  recipientKx: Uint8Array,
  recipientId: Uint8Array,
  epoch: number,
  relayId: Uint8Array,
  ephemeral: Uint8Array = randomBytes(32),
  nonce: Uint8Array = randomBytes(12),
): Uint8Array {
  const shared = x25519Shared(ephemeral, recipientKx);
  const ephPub = x25519PublicKey(ephemeral);
  const info = wrapInfo(relayId, recipientId, epoch);
  const key = hkdfSha256(shared, concat(ephPub, recipientKx), info, 32);
  const box = chachaSeal(key, nonce, info, plaintext);
  return concat(Uint8Array.of(1), ephPub, nonce, box.ciphertext, box.tag);
}

/** Opens a wrap addressed to `identity`; `badWrap` for the wrong shape, `wrongRecipient` for anything that does not authenticate. */
export function openWrap(
  sealed: Uint8Array,
  identity: DeviceIdentity,
  relayId: Uint8Array,
  epoch: number,
): Uint8Array {
  if (sealed.length < 1 + 32 + 12 + 16 || sealed[0] !== 1) return fail('badWrap');
  const ephPub = sealed.subarray(1, 33);
  const nonce = sealed.subarray(33, 45);
  const ct = sealed.subarray(45, sealed.length - 16);
  const tag = sealed.subarray(sealed.length - 16);
  try {
    const shared = x25519Shared(identity.kxKey, ephPub);
    const info = wrapInfo(relayId, identity.deviceIdBytes, epoch);
    const key = hkdfSha256(shared, concat(ephPub, identity.kxPub), info, 32);
    const plain = chachaOpen(key, nonce, info, ct, tag);
    if (plain !== null) return plain;
  } catch {
    // fall through: an invalid ephemeral point is the same failure
  }
  return fail('wrongRecipient');
}

export function unwrap(
  wrap: Uint8Array,
  identity: DeviceIdentity,
  relayId: Uint8Array,
  epoch: number,
): Uint8Array {
  if (wrap.length !== WRAP_SIZE) return fail('badWrap');
  return openWrap(wrap, identity, relayId, epoch);
}

export const newVaultKey = (): Uint8Array => randomBytes(32);

const KEY_PREFIX = 'vault.key.';

/**
 * Requirement 18: the vault key a device holds, the current epoch's and nothing older. `install` forgets the previous one at once, writes
 * the store first and the epoch pointer last, and a failed write leaves the keyring as it was.
 */
export class VaultKeyring {
  private key: Uint8Array | null = null;
  private current = 0;
  private currentDigest: Uint8Array | null = null;
  private currentIssuer: string | null = null;

  /** Loads what the store holds and drops every other epoch's key. A store that cannot be read gives an empty keyring ("not enrolled"). */
  constructor(private readonly store: KeyStore | null = null) {
    if (store === null) return;
    try {
      const meta = store.read('vault.current');
      if (meta === null || meta.length !== 4) return;
      this.current = readU32(meta, 0);
      const c = store.read('vault.chain');
      if (c !== null && c.length === 48) {
        this.currentDigest = c.slice(0, 32);
        this.currentIssuer = base32Encode(c.subarray(32));
      }
      this.key = store.read(`${KEY_PREFIX}${this.current}`);
      for (const n of store.names()) {
        if (n.startsWith(KEY_PREFIX) && n !== `${KEY_PREFIX}${this.current}`) {
          try {
            store.remove(n);
          } catch {
            // best effort: `keyFor` refuses it either way
          }
        }
      }
      try {
        store.remove('vault.retired');
      } catch {
        // best effort
      }
    } catch {
      this.key = null;
      this.current = 0;
      this.currentDigest = null;
      this.currentIssuer = null;
    }
  }

  get epoch(): number {
    return this.current;
  }
  get hasKey(): boolean {
    return this.key !== null;
  }
  get currentKey(): Uint8Array | null {
    return this.key;
  }
  /** The key of `epoch`: only the current one. */
  keyFor(epoch: number): Uint8Array | null {
    return epoch === this.current ? this.key : null;
  }
  /** The chain digest at the current epoch and the owner that issued it; null when not stored (the chain then starts at genesis). */
  get digest(): Uint8Array | null {
    return this.currentDigest;
  }
  get issuer(): string | null {
    return this.currentIssuer;
  }

  install(
    key: Uint8Array,
    epoch: number,
    digest: Uint8Array | null = null,
    issuer: string | null = null,
  ): void {
    if (epoch < this.current) return;
    const old = this.current;
    const store = this.store;
    if (store !== null) {
      store.write(`${KEY_PREFIX}${epoch}`, key);
      if (epoch > this.current) {
        const issuerBytes = issuer === null ? null : idBytesOf(issuer);
        if (digest !== null && issuerBytes !== null) store.write('vault.chain', concat(digest, issuerBytes));
        else store.remove('vault.chain');
      }
      store.write('vault.current', u32be(epoch));
      if (old !== 0 && old !== epoch) {
        try {
          store.remove(`${KEY_PREFIX}${old}`);
        } catch {
          // best effort
        }
      }
    }
    if (epoch > this.current) {
      this.currentDigest = digest;
      this.currentIssuer = issuer;
    }
    this.key = key;
    this.current = epoch;
  }
}

export interface WrapChain {
  /** base64url, 32 bytes. */
  readonly prev: string;
  /** Canonical device ids. */
  readonly revokedSet: readonly string[];
}

export interface WrapEntry {
  readonly deviceId: string;
  /** base64url. */
  readonly wrap: string;
  readonly signer?: string;
  readonly sig?: string;
  readonly revoked?: string;
  readonly chain?: WrapChain;
}

export interface VaultRotation {
  readonly epoch: number;
  readonly wraps: readonly WrapEntry[];
}

const ZERO16 = new Uint8Array(16);

/**
 * The chain of vault epochs. `digest(e)` = SHA-256(`"WBCHAIN1"` ‖ relayId (16) ‖ u32be(epoch) ‖ prev (32) ‖ revokedId (16, zeros when none) ‖
 * u32be(n) ‖ the n sorted revoked ids (16 each)). Throws `unattested` for a bad prev or a non-canonical id.
 */
export function chainDigest(
  relayId: Uint8Array,
  epoch: number,
  prev: Uint8Array,
  revoked: string | null,
  revokedSet: Iterable<string>,
): Uint8Array {
  if (prev.length !== 32) return fail('unattested');
  let rev: Uint8Array = ZERO16;
  if (revoked !== null) {
    const id = idBytesOf(revoked);
    if (id === null) return fail('unattested');
    rev = id;
  }
  const ids = [...new Set(revokedSet)].sort();
  const parts: Uint8Array[] = [];
  for (const i of ids) {
    const b = idBytesOf(i);
    if (b === null) return fail('unattested');
    parts.push(b);
  }
  return sha256(concat(utf8('WBCHAIN1'), relayId, u32be(epoch), prev, rev, u32be(ids.length), ...parts));
}

/** The digest of epoch 1, the one every device can compute (setup has no signer). */
export const genesisDigest = (relayId: Uint8Array): Uint8Array =>
  chainDigest(relayId, 1, new Uint8Array(32), null, []);

/**
 * Requirement 19: `"WBVAULT2" ‖ relayId ‖ u32be(epoch) ‖ recipientId ‖ SHA-256(wrap) ‖ chainDigest`. A device installs a vault key only
 * when a device it trusts made it.
 */
export function attestationMessage(
  relayId: Uint8Array,
  epoch: number,
  recipientId: Uint8Array,
  digest: Uint8Array,
  wrap: Uint8Array,
): Uint8Array {
  if (digest.length !== 32) return fail('unattested');
  return concat(utf8('WBVAULT2'), relayId, u32be(epoch), recipientId, sha256(wrap), digest);
}

export const signAttestation = (
  signer: DeviceIdentity,
  relayId: Uint8Array,
  epoch: number,
  recipientId: Uint8Array,
  digest: Uint8Array,
  wrap: Uint8Array,
): string =>
  base64urlEncode(ed25519Sign(signer.signKey, attestationMessage(relayId, epoch, recipientId, digest, wrap)));

export function verifyAttestation(
  signature: string,
  signerSignPub: Uint8Array,
  relayId: Uint8Array,
  epoch: number,
  recipientId: Uint8Array,
  digest: Uint8Array,
  wrap: Uint8Array,
): boolean {
  const sig = base64urlDecode(signature);
  if (sig === null) return false;
  let m: Uint8Array;
  try {
    m = attestationMessage(relayId, epoch, recipientId, digest, wrap);
  } catch {
    return false;
  }
  return ed25519Verify(signerSignPub, m, sig);
}
