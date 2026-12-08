// The cryptographic primitives behind one small surface (DESIGN engine 5.4, option A: all noble). Everything else in this package calls
// these functions only, so a platform backend can replace them.
import { chacha20poly1305 } from '@noble/ciphers/chacha.js';
import { ed25519, x25519 } from '@noble/curves/ed25519.js';
import { hkdf } from '@noble/hashes/hkdf.js';
import { hmac } from '@noble/hashes/hmac.js';
import { sha256 as nobleSha256 } from '@noble/hashes/sha2.js';
import { randomBytes as nobleRandom } from '@noble/hashes/utils.js';

export const sha256 = (data: Uint8Array): Uint8Array => nobleSha256(data);
export const hmacSha256 = (key: Uint8Array, data: Uint8Array): Uint8Array => hmac(nobleSha256, key, data);
export const hkdfSha256 = (ikm: Uint8Array, salt: Uint8Array, info: Uint8Array, length: number): Uint8Array =>
  hkdf(nobleSha256, ikm, salt, info, length);

export const ed25519PublicKey = (seed: Uint8Array): Uint8Array => ed25519.getPublicKey(seed);
export const ed25519Sign = (seed: Uint8Array, message: Uint8Array): Uint8Array => ed25519.sign(message, seed);
/** RFC 8032 strict verification (no ZIP-215 leniency); a malformed key or signature is a failed verification, never an exception. */
export function ed25519Verify(publicKey: Uint8Array, message: Uint8Array, signature: Uint8Array): boolean {
  if (publicKey.length !== 32 || signature.length !== 64) return false;
  try {
    return ed25519.verify(signature, message, publicKey, { zip215: false });
  } catch {
    return false;
  }
}

export const x25519PublicKey = (seed: Uint8Array): Uint8Array => x25519.getPublicKey(seed);
export const x25519Shared = (seed: Uint8Array, peerPublic: Uint8Array): Uint8Array =>
  x25519.getSharedSecret(seed, peerPublic);

/** ChaCha20-Poly1305 (IETF, 12 byte nonce). `open` returns null when the tag does not verify. */
export function chachaSeal(
  key: Uint8Array,
  nonce: Uint8Array,
  aad: Uint8Array,
  plaintext: Uint8Array,
): { readonly ciphertext: Uint8Array; readonly tag: Uint8Array } {
  const sealed = chacha20poly1305(key, nonce, aad).encrypt(plaintext);
  return { ciphertext: sealed.subarray(0, sealed.length - 16), tag: sealed.subarray(sealed.length - 16) };
}

export function chachaOpen(
  key: Uint8Array,
  nonce: Uint8Array,
  aad: Uint8Array,
  ciphertext: Uint8Array,
  tag: Uint8Array,
): Uint8Array | null {
  const joined = new Uint8Array(ciphertext.length + tag.length);
  joined.set(ciphertext, 0);
  joined.set(tag, ciphertext.length);
  try {
    return chacha20poly1305(key, nonce, aad).decrypt(joined);
  } catch {
    return null;
  }
}

/** The secure random source. Hosts without `crypto.getRandomValues` replace it with `setRandomSource`. */
let randomSource: (n: number) => Uint8Array = nobleRandom;
export const randomBytes = (n: number): Uint8Array => randomSource(n);
export function setRandomSource(f: (n: number) => Uint8Array): void {
  randomSource = f;
}
