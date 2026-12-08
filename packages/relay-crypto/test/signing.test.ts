// Requirements 5, 6, 7: request signing, clock offset, time budgets.
import { describe, expect, it } from 'vitest';
import { utf8 } from '../src/encoding';
import {
  clampOffset,
  clampOffsetForSealing,
  EARLIEST_MS,
  isFuture,
  plausible,
  updatedAt,
  eventAge,
} from '../src/freshness';
import { ClockOffset, canonicalPath, signedHeaders, signedString, verifySignature } from '../src/signing';
import { seedIdentity } from './support';

describe('req 5: request signing', () => {
  const id = seedIdentity(1);
  it('signs WB1 METHOD path timestamp nonce sha256hex(body) with no trailing newline', () => {
    const s = signedString('POST', '/v1/status', '1800000000000', 'nonce', utf8('{}'));
    expect(s.split('\n')).toHaveLength(6);
    expect(s.endsWith('\n')).toBe(false);
    expect(s.startsWith('WB1\nPOST\n/v1/status\n1800000000000\nnonce\n')).toBe(true);
  });
  it('canonicalPath strips the fragment and an empty query only', () => {
    expect(canonicalPath('/v1/events?after=1&limit=2#x')).toBe('/v1/events?after=1&limit=2');
    expect(canonicalPath('/v1/events?')).toBe('/v1/events');
    expect(canonicalPath('/v1/events#frag?')).toBe('/v1/events');
  });
  it('uses 16 random nonce bytes and the signature covers the body', () => {
    const a = signedHeaders(id, 'POST', '/v1/x', 1, utf8('a'));
    const b = signedHeaders(id, 'POST', '/v1/x', 1, utf8('a'));
    expect(a['WB-Nonce']).not.toBe(b['WB-Nonce']);
    expect(a['WB-Nonce']).toHaveLength(22);
    expect(verifySignature(id.signPub, 'POST', '/v1/x', a, utf8('a'))).toBe(true);
    expect(verifySignature(id.signPub, 'POST', '/v1/x', a, utf8('b'))).toBe(false);
    expect(verifySignature(id.signPub, 'GET', '/v1/x', a, utf8('a'))).toBe(false);
  });
});

describe('req 6: clock offset', () => {
  it('offset = serverTime - (send + receive)/2', () => {
    const c = new ClockOffset();
    c.updateRoundTrip(10_000, 1_000, 3_000);
    expect(c.milliseconds).toBe(8_000);
    expect(c.now(5_000)).toBe(13_000);
  });
  it('keeps the old value when the new one is beyond one year or overflows', () => {
    const c = new ClockOffset();
    c.updateRoundTrip(5_000, 0, 0);
    c.updateRoundTrip(5_000 + 2 * 365 * 86_400_000, 0, 0);
    expect(c.milliseconds).toBe(5_000);
    c.updateRoundTrip(Number.MAX_SAFE_INTEGER, Number.MAX_SAFE_INTEGER, Number.MAX_SAFE_INTEGER);
    expect(c.milliseconds).toBe(5_000);
    c.updateFromSkew(Number.NaN, 0);
    expect(c.milliseconds).toBe(5_000);
  });
});

describe('req 7: time budgets', () => {
  const now = 1_800_000_000_000;
  it('clamps the relay offset to +-60 s for sealing and reading', () => {
    expect(clampOffset(500_000)).toBe(60_000);
    expect(clampOffset(-500_000)).toBe(-60_000);
    expect(clampOffsetForSealing(30_000)).toBe(30_000);
    expect(clampOffsetForSealing(-61_000)).toBe(-60_000);
  });
  it('a sealed time is plausible only between 2020-01-01 and now + 1 year', () => {
    expect(plausible(BigInt(EARLIEST_MS - 1), now)).toBe(false);
    expect(plausible(BigInt(EARLIEST_MS), now)).toBe(true);
    expect(plausible(BigInt(now + 365 * 86_400_000), now)).toBe(true);
    expect(plausible(BigInt(now + 365 * 86_400_000 + 1), now)).toBe(false);
    expect(plausible(2n ** 62n, now)).toBe(false);
    expect(plausible(Number.NaN, now)).toBe(false);
  });
  it('isFuture allows the relay skew (120 s) and treats an implausible time as future', () => {
    expect(isFuture(BigInt(now + 120_000), now, 0)).toBe(false);
    expect(isFuture(BigInt(now + 120_001), now, 0)).toBe(true);
    expect(isFuture(BigInt(now + 120_001), now, 60_000)).toBe(false);
    // the relay's offset is clamped to 60 s however large it claims to be (never more than skew in total)
    expect(isFuture(BigInt(now + 180_001), now, 10 ** 15)).toBe(true);
    expect(isFuture(BigInt(now + 180_000), now, 10 ** 15)).toBe(false);
    expect(isFuture(0n, now, 0)).toBe(true);
  });
  it('updatedAt never exceeds the sealed time (plus grace when alive) or now, and is null for implausible input', () => {
    const sealed = BigInt(now - 10_000);
    expect(updatedAt(sealed, now, false, 0, now)).toBe(now - 10_000);
    expect(updatedAt(sealed, now - 20_000, false, 0, now)).toBe(now - 20_000);
    expect(updatedAt(sealed, now, true, 0, now)).toBe(now);
    expect(updatedAt(0n, now, false, 0, now)).toBeNull();
    expect(updatedAt(sealed, 0, false, 0, now)).toBeNull();
  });
  it('req 17 age: more than 120 s ahead is future, older than 10 minutes is stale', () => {
    expect(eventAge(BigInt(now + 121_000), now)).toBe('future');
    expect(eventAge(BigInt(now + 120_000), now)).toBe('fresh');
    expect(eventAge(BigInt(now - 600_000), now)).toBe('fresh');
    expect(eventAge(BigInt(now - 600_001), now)).toBe('stale');
  });
});
