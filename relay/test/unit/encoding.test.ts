import { describe, expect, it } from 'vitest';
import {
  b32Encode,
  b64urlDecode,
  b64urlEncode,
  canonicalJson,
  constantTimeEqual,
  hex,
  sha256Hex,
  u32be,
  utf8,
} from '../../src/core/encoding';
import { b32Decode } from '../support/sim';

describe('encoding', () => {
  it('base32 matches RFC 4648 vectors (lowercase, unpadded) and round trips 16 bytes', () => {
    expect(b32Encode(utf8('f'))).toBe('my');
    expect(b32Encode(utf8('fo'))).toBe('mzxq');
    expect(b32Encode(utf8('foobar'))).toBe('mzxw6ytboi');
    const id = crypto.getRandomValues(new Uint8Array(16));
    const text = b32Encode(id);
    expect(text).toMatch(/^[a-z2-7]{26}$/);
    expect(b32Decode(text)).toEqual(id);
  });

  it('base64url round trips, rejects bad alphabets and impossible lengths', () => {
    const bytes = Uint8Array.from([0xfb, 0xff, 0xfe, 1, 2, 3, 4]);
    const text = b64urlEncode(bytes);
    expect(text).toBe('-__-AQIDBA');
    expect(b64urlDecode(text)).toEqual(bytes);
    expect(b64urlDecode('ab+/')).toBeNull();
    expect(b64urlDecode('a')).toBeNull();
    expect(b64urlDecode('')).toEqual(new Uint8Array());
  });

  it('canonicalJson sorts keys recursively without whitespace and drops undefined', () => {
    expect(canonicalJson({ b: 1, a: { d: [3, { z: 1, y: 2 }], c: 'x/y' }, u: undefined })).toBe(
      '{"a":{"c":"x/y","d":[3,{"y":2,"z":1}]},"b":1}',
    );
    expect(canonicalJson(null)).toBe('null');
  });

  it('constantTimeEqual compares content and length', () => {
    expect(constantTimeEqual(utf8('abc'), utf8('abc'))).toBe(true);
    expect(constantTimeEqual(utf8('abc'), utf8('abd'))).toBe(false);
    expect(constantTimeEqual(utf8('abc'), utf8('abcd'))).toBe(false);
    expect(constantTimeEqual(new Uint8Array(), new Uint8Array())).toBe(true);
  });

  it('sha256 and u32be', async () => {
    expect(await sha256Hex(new Uint8Array())).toBe(
      'e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855',
    );
    expect(hex(u32be(0x01020304))).toBe('01020304');
  });
});
