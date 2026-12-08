// Requirements 1, 2, 3, 4: encodings, canonical ids, derived ids, relay id.
import { describe, expect, it } from 'vitest';
import { ed25519PublicKey, ed25519Sign, ed25519Verify } from '../src/primitives';
import {
  base32Decode,
  base32Encode,
  base64urlDecode,
  base64urlEncode,
  canonicalJson,
  u32be,
  u64be,
} from '../src/encoding';
import { deviceIdOf, fingerprintOf, idBytesOf, isCanonicalId } from '../src/identity';
import { parseRelayId } from '../src/pairing';
import { seedIdentity } from './support';

describe('req 1: strict Base32 and Base64URL', () => {
  it('round-trips every length and gives one spelling per byte string', () => {
    for (let n = 0; n < 40; n++) {
      const bytes = Uint8Array.from({ length: n }, (_, i) => (i * 37 + n) & 0xff);
      expect(base32Decode(base32Encode(bytes))).toEqual(bytes);
    }
  });
  it.each([
    ['uppercase', 'AAISEM2EKVTHPCEZVK54ZXPO74'],
    ['padding', 'aaisem2ekvthpcezvk54zxpo74======'],
    ['non-zero padding bits', 'aaisem2ekvthpcezvk54zxpo75'],
    ['length not from whole bytes', 'aaisem2ekvthpcezvk54zxpo7'],
    ['outside the alphabet (1)', 'aaisem2ekvthpcezvk54zxpo71'],
    ['whitespace', 'aaisem2ekvthpcezvk54zxpo7 4'],
    ['one character', 'a'],
  ])('refuses %s', (_name, text) => {
    expect(base32Decode(text)).toBeNull();
  });
  it('Base64URL accepts [A-Za-z0-9_-] only and refuses length 1 mod 4', () => {
    expect(base64urlDecode('AQID')).toEqual(Uint8Array.of(1, 2, 3));
    for (const bad of ['AQI=', 'AQ+/', 'A', 'AQIDB', 'AQ ID', 'AQ\nID'])
      expect(base64urlDecode(bad)).toBeNull();
    expect(base64urlEncode(Uint8Array.of(251, 255))).toBe('-_8');
  });
  it('canonical JSON sorts keys, has no whitespace and refuses fractions', () => {
    expect(canonicalJson({ b: [1, { z: 1, a: 2 }], a: 'x' })).toBe('{"a":"x","b":[1,{"a":2,"z":1}]}');
    expect(() => canonicalJson(1.5)).toThrow();
  });
});

describe('req 2: canonical ids', () => {
  const id = seedIdentity(1).deviceId;
  it('accepts a 16 byte id that re-encodes to itself', () => {
    expect(isCanonicalId(id)).toBe(true);
    expect(idBytesOf(id)?.length).toBe(16);
  });
  it.each([
    ['uppercase', id.toUpperCase()],
    ['too short', id.slice(0, 20)],
    ['too long', id + 'aa'],
    ['empty', ''],
    ['non-zero spare bits', id.slice(0, 25) + 'b'],
  ])('refuses %s', (_n, text) => {
    expect(isCanonicalId(text)).toBe(false);
  });
});

describe('req 3: derived ids', () => {
  it('deviceId is the first 16 bytes of SHA-256(signPub || kxPub) and the fingerprint the first 10 in four groups', () => {
    const a = seedIdentity(1);
    expect(deviceIdOf(a.signPub, a.kxPub)).toBe(a.deviceId);
    expect(a.deviceId).toHaveLength(26);
    expect(fingerprintOf(a.signPub, a.kxPub)).toMatch(/^[a-z2-7]{4}(-[a-z2-7]{4}){3}$/);
    expect(a.fingerprint.replace(/-/g, '')).toBe(a.deviceId.slice(0, 16));
    expect(deviceIdOf(a.kxPub, a.signPub)).not.toBe(a.deviceId);
  });
});

describe('req 4: relay id', () => {
  const bytes = new Uint8Array(16).fill(9);
  it('accepts base32 or base64url of exactly 16 bytes and keeps the raw bytes', () => {
    expect(parseRelayId(base32Encode(bytes))?.bytes).toEqual(bytes);
    expect(parseRelayId(base64urlEncode(bytes))?.bytes).toEqual(bytes);
  });
  it('refuses any other length', () => {
    expect(parseRelayId(base32Encode(new Uint8Array(15)))).toBeNull();
    expect(parseRelayId(base64urlEncode(new Uint8Array(17)))).toBeNull();
    expect(parseRelayId('')).toBeNull();
  });
});

describe('fixed-width integers and strict signatures', () => {
  it('u32be and u64be refuse a value outside their range instead of truncating', () => {
    expect([...u32be(0xffff_ffff)]).toEqual([255, 255, 255, 255]);
    for (const v of [-1, 2 ** 32, 3 + 2 ** 32, 1.5, Number.NaN]) expect(() => u32be(v)).toThrow(RangeError);
    expect(u64be((1n << 64n) - 1n)).toHaveLength(8);
    for (const v of [-1n, 1n << 64n]) expect(() => u64be(v)).toThrow(RangeError);
  });

  it('ed25519Verify is strict RFC 8032: a signature with S + L is refused', () => {
    const seed = new Uint8Array(32).fill(7);
    const msg = new TextEncoder().encode('m');
    const sig = ed25519Sign(seed, msg);
    expect(ed25519Verify(ed25519PublicKey(seed), msg, sig)).toBe(true);
    const l = (1n << 252n) + 27742317777372353535851937790883648493n;
    const s = [...sig.subarray(32)].reduceRight((n, x) => (n << 8n) | BigInt(x), 0n) + l;
    const bad = Uint8Array.from(sig);
    for (let i = 0; i < 32; i += 1) bad[32 + i] = Number((s >> BigInt(8 * i)) & 0xffn);
    expect(ed25519Verify(ed25519PublicKey(seed), msg, bad)).toBe(false);
  });
});
