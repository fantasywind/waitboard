// The Live Activity widget seal (relay DESIGN 7.5, "Live Activity push"). The widget cannot read the keychain, so the holder seals the card for ONE iPhone
// under that phone's own `liveKey` (32 random bytes, published inside the phone's sealed device metadata, never to the relay):
// `w = base64url(nonce12 || ChaCha20-Poly1305(liveKey, nonce12, aad, plaintext) || tag16)`.
// The authenticated data binds the card to its phone, its activity and its stage, so a relay cannot hand A's card to B or use a `start` as an `end`.
import { base64urlDecode, base64urlEncode, concat, utf8 } from './encoding';
import { fail } from './errors';
import { chachaOpen, chachaSeal, randomBytes } from './primitives';

export const LIVE_AAD_LABEL = 'wb-live-v2';
export const LIVE_KEY_BYTES = 32;
export const LIVE_NONCE_BYTES = 12;
const TAG_BYTES = 16;
/** The longest `w` (base64url characters) the relay accepts and a holder sends: 4 rows of any text stay well below it, and the whole APNs payload stays below 4 KB. */
export const LIVE_WIDGET_MAX_CHARS = 3072;

export type LiveStageName = 'start' | 'update' | 'end';

export interface LiveContext {
  /** The device id of the iPhone that draws the card. */
  readonly target: string;
  /** The collapse id of the activity (the same for every stage of one activity). */
  readonly collapseId: string;
  readonly stage: LiveStageName;
}

/** `"wb-live-v2" || (u16be length || utf8)` for target, collapse id and stage: no field can run into the next. */
export function liveAad(c: LiveContext): Uint8Array {
  const field = (s: string): Uint8Array => {
    const b = utf8(s);
    if (b.length > 0xffff) return fail('invalid', 'live field too long');
    return concat(Uint8Array.of(b.length >>> 8, b.length & 0xff), b);
  };
  return concat(utf8(LIVE_AAD_LABEL), field(c.target), field(c.collapseId), field(c.stage));
}

/** A fresh key for this device's widget. */
export const newLiveKey = (): Uint8Array => randomBytes(LIVE_KEY_BYTES);

/** The `liveKey` of a device's metadata, or null when it has none (an older build) or it is not 32 bytes of strict base64url. */
export function liveKeyOf(meta: { readonly liveKey?: unknown } | null): Uint8Array | null {
  const k = meta?.liveKey;
  if (typeof k !== 'string' || k.length !== 43) return null;
  const d = base64urlDecode(k);
  return d !== null && d.length === LIVE_KEY_BYTES ? d : null;
}

/** Seals `plaintext` for one phone. The nonce is fresh random bytes unless a test pins it. */
export function sealLiveWidget(
  key: Uint8Array,
  plaintext: Uint8Array,
  ctx: LiveContext,
  nonce: Uint8Array = randomBytes(LIVE_NONCE_BYTES),
): string {
  if (key.length !== LIVE_KEY_BYTES || nonce.length !== LIVE_NONCE_BYTES)
    return fail('invalid', 'live key or nonce size');
  const box = chachaSeal(key, nonce, liveAad(ctx), plaintext);
  const w = base64urlEncode(concat(nonce, box.ciphertext, box.tag));
  return w.length > LIVE_WIDGET_MAX_CHARS ? fail('payload', 'live widget too large') : w;
}

/** The plaintext, or null for anything that does not verify (wrong key, other phone, other activity or stage, tampered, truncated, oversized). */
export function openLiveWidget(key: Uint8Array, w: string, ctx: LiveContext): Uint8Array | null {
  if (key.length !== LIVE_KEY_BYTES || w.length > LIVE_WIDGET_MAX_CHARS) return null;
  const d = base64urlDecode(w);
  if (d === null || d.length < LIVE_NONCE_BYTES + TAG_BYTES) return null;
  return chachaOpen(
    key,
    d.subarray(0, LIVE_NONCE_BYTES),
    liveAad(ctx),
    d.subarray(LIVE_NONCE_BYTES, d.length - TAG_BYTES),
    d.subarray(d.length - TAG_BYTES),
  );
}
