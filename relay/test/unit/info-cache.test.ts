import { describe, expect, it } from 'vitest';
import { InfoCache } from '../../src/http/info-cache';

describe('InfoCache', () => {
  it('serves a stored body until the TTL has passed, then asks again', () => {
    const c = new InfoCache(5000);
    expect(c.get(1000)).toBeNull();
    c.set('{"a":1}', 1000);
    expect(c.get(1000)).toBe('{"a":1}');
    expect(c.get(5999)).toBe('{"a":1}');
    expect(c.get(6000)).toBeNull();
  });

  it('clear drops the entry, a clock that went backwards is a miss, and a zero TTL never caches', () => {
    const c = new InfoCache(5000);
    c.set('x', 1000);
    expect(c.get(500)).toBeNull();
    c.clear();
    expect(c.get(1001)).toBeNull();
    const off = new InfoCache(0);
    off.set('x', 1000);
    expect(off.get(1000)).toBeNull();
  });
});
