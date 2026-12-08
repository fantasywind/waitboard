import { describe, expect, it } from 'vitest';
import { checkEnvelope, decodeEnv, parseEnvelope } from '../../src/core/envelope';
import { RelayError } from '../../src/core/errors';
import { b32Encode, b64urlEncode } from '../../src/core/encoding';
import { envelope } from '../support/sim';

const sender = b32Encode(new Uint8Array(16).fill(7));

describe('envelope header (3.4)', () => {
  it('parses every header field at the documented offsets', () => {
    const bytes = envelope({ type: 2, sender, vaultEpoch: 7, leaseEpoch: 41, seq: 9, size: 200 });
    const h = parseEnvelope(bytes);
    expect(h).toMatchObject({ version: 1, type: 2, vaultEpoch: 7, leaseEpoch: 41, seq: 9, sender });
  });

  it('rejects wrong magic, version and truncated input', () => {
    const bytes = envelope({ type: 1, sender });
    expect(parseEnvelope(bytes.subarray(0, 100))).toBeNull();
    const badMagic = bytes.slice();
    badMagic[0] = 0x58;
    expect(parseEnvelope(badMagic)).toBeNull();
    const badVersion = bytes.slice();
    badVersion[4] = 2;
    expect(parseEnvelope(badVersion)).toBeNull();
  });

  it('checkEnvelope enforces type, sender, lease epoch and seq with bad_envelope', () => {
    const bytes = envelope({ type: 1, sender, leaseEpoch: 3, seq: 5 });
    expect(checkEnvelope(bytes, { type: 1, sender, leaseEpoch: 3, seq: 5 }).seq).toBe(5);
    for (const expect_ of [
      { type: 2 },
      { type: 1, sender: 'a'.repeat(26) },
      { type: 1, leaseEpoch: 4 },
      { type: 1, seq: 6 },
    ]) {
      expect(() => checkEnvelope(bytes, expect_)).toThrowError(RelayError);
    }
  });

  it('decodeEnv enforces the decoded size limit with payload_too_large', () => {
    const big = b64urlEncode(new Uint8Array(2000));
    expect(() => decodeEnv(big, 1000)).toThrowError(/exceeds/);
    try {
      decodeEnv(big, 1000);
    } catch (e) {
      expect((e as RelayError).code).toBe('payload_too_large');
    }
    expect(decodeEnv(b64urlEncode(new Uint8Array(10)), 1000)).toHaveLength(10);
  });
});
