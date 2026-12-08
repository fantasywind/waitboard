// Byte and text encodings of the relay protocol (Sources/WaitBoardRelay/Encoding.swift): strict base32, base64url, hex, big-endian
// integers and canonical JSON. Requirement 1 (strict Base32; Base64URL accepts [A-Za-z0-9_-] only).

const B32 = 'abcdefghijklmnopqrstuvwxyz234567';
const B32_INDEX: Readonly<Record<string, number>> = Object.fromEntries([...B32].map((c, i) => [c, i]));

const textEncoder = new TextEncoder();
export const utf8 = (s: string): Uint8Array => textEncoder.encode(s);
export const utf8Decode = (b: Uint8Array): string => new TextDecoder('utf-8').decode(b);

/** Lowercase RFC 4648 without padding (Base32.encode). */
export function base32Encode(bytes: Uint8Array): string {
  let out = '';
  let acc = 0;
  let bits = 0;
  for (const b of bytes) {
    acc = (acc << 8) | b;
    bits += 8;
    while (bits >= 5) {
      out += B32.charAt((acc >>> (bits - 5)) & 31);
      bits -= 5;
    }
    acc &= (1 << bits) - 1;
  }
  if (bits > 0) out += B32.charAt((acc << (5 - bits)) & 31);
  return out;
}

/**
 * Strict (Base32.decode): lowercase alphabet only, a length that can come from whole bytes, and zero padding bits. One byte string has
 * exactly one spelling. Returns null for anything else.
 */
export function base32Decode(s: string): Uint8Array | null {
  const out: number[] = [];
  let acc = 0;
  let bits = 0;
  for (let i = 0; i < s.length; i++) {
    const v = B32_INDEX[s.charAt(i)];
    if (v === undefined) return null;
    acc = (acc << 5) | v;
    bits += 5;
    if (bits >= 8) {
      out.push((acc >>> (bits - 8)) & 0xff);
      bits -= 8;
    }
    acc &= (1 << bits) - 1;
  }
  if (!(bits < 5 && acc === 0)) return null;
  return Uint8Array.from(out);
}

const B64 = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_';

export function base64urlEncode(data: Uint8Array): string {
  let out = '';
  for (let i = 0; i < data.length; i += 3) {
    const a = data[i] ?? 0;
    const b = data[i + 1] ?? 0;
    const c = data[i + 2] ?? 0;
    const n = (a << 16) | (b << 8) | c;
    out += B64.charAt((n >>> 18) & 63) + B64.charAt((n >>> 12) & 63);
    if (i + 1 < data.length) out += B64.charAt((n >>> 6) & 63);
    if (i + 2 < data.length) out += B64.charAt(n & 63);
  }
  return out;
}

/**
 * Base64URL.decode: `[A-Za-z0-9_-]` only and a length that is not 1 mod 4. Like Foundation's decoder it ignores nonzero trailing bits
 * of the last character (the relay's decoder does the same), so this is not a one-spelling decoder; ids use base32 for that.
 */
export function base64urlDecode(s: string): Uint8Array | null {
  if (!/^[A-Za-z0-9_-]*$/.test(s) || s.length % 4 === 1) return null;
  const out: number[] = [];
  let acc = 0;
  let bits = 0;
  for (let i = 0; i < s.length; i++) {
    acc = (acc << 6) | B64.indexOf(s.charAt(i));
    bits += 6;
    if (bits >= 8) {
      out.push((acc >>> (bits - 8)) & 0xff);
      bits -= 8;
    }
    acc &= (1 << bits) - 1;
  }
  return Uint8Array.from(out);
}

export const hexEncode = (bytes: Uint8Array): string =>
  Array.from(bytes, (b) => b.toString(16).padStart(2, '0')).join('');

export function hexDecode(s: string): Uint8Array | null {
  if (!/^(?:[0-9a-f]{2})*$/.test(s)) return null;
  const out = new Uint8Array(s.length / 2);
  for (let i = 0; i < out.length; i++) out[i] = parseInt(s.slice(i * 2, i * 2 + 2), 16);
  return out;
}

export function concat(...parts: readonly Uint8Array[]): Uint8Array {
  const out = new Uint8Array(parts.reduce((n, p) => n + p.length, 0));
  let at = 0;
  for (const p of parts) {
    out.set(p, at);
    at += p.length;
  }
  return out;
}

export function u32be(v: number): Uint8Array {
  if (!Number.isInteger(v) || v < 0 || v > 0xffff_ffff) throw new RangeError('u32 out of range');
  const out = new Uint8Array(4);
  new DataView(out.buffer).setUint32(0, v, false);
  return out;
}

/** `v` must be in 0 ..< 2^64. */
export function u64be(v: bigint): Uint8Array {
  if (typeof v !== 'bigint' || v < 0n || v >= 1n << 64n) throw new RangeError('u64 out of range');
  const out = new Uint8Array(8);
  new DataView(out.buffer).setBigUint64(0, v, false);
  return out;
}

export const readU32 = (d: Uint8Array, at: number): number =>
  new DataView(d.buffer, d.byteOffset, d.length).getUint32(at, false);
export const readU64 = (d: Uint8Array, at: number): bigint =>
  new DataView(d.buffer, d.byteOffset, d.length).getBigUint64(at, false);

export function equalBytes(a: Uint8Array, b: Uint8Array): boolean {
  if (a.length !== b.length) return false;
  let diff = 0;
  for (let i = 0; i < a.length; i++) diff |= (a[i] ?? 0) ^ (b[i] ?? 0);
  return diff === 0;
}

export type JsonValue =
  null | boolean | number | bigint | string | readonly JsonValue[] | { readonly [key: string]: JsonValue };

/**
 * JSON with recursively sorted keys (UTF-16 code units, which is the default string order here) and no whitespace: the byte form that
 * signatures over structured data cover (CanonicalJSON). Integers only: a fraction or a number beyond 2^53 throws.
 */
export function canonicalJson(v: JsonValue): string {
  if (v === null) return 'null';
  switch (typeof v) {
    case 'boolean':
      return v ? 'true' : 'false';
    case 'bigint':
      return v.toString();
    case 'number':
      if (!Number.isSafeInteger(v)) throw new Error('canonicalJson: not a safe integer');
      return String(v);
    case 'string':
      return JSON.stringify(v);
    default:
      if (Array.isArray(v)) return '[' + (v as readonly JsonValue[]).map(canonicalJson).join(',') + ']';
      return (
        '{' +
        Object.keys(v)
          .sort()
          .map(
            (k) =>
              JSON.stringify(k) +
              ':' +
              canonicalJson((v as { readonly [key: string]: JsonValue })[k] as JsonValue),
          )
          .join(',') +
        '}'
      );
  }
}
