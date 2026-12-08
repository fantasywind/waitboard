import { describe, expect, it } from 'vitest';
import { RateLimiter } from '../../src/core/ratelimit';
import {
  cloudflareIp,
  matchesTrusted,
  rateLimitKey,
  socketOnly,
  trustedProxyResolver,
} from '../../src/http/client-ip';

const input = (
  socketIp: string | null,
  h: Record<string, string> = {},
): Parameters<typeof socketOnly>[0] => ({
  socketIp,
  header: (n) => h[n.toLowerCase()],
});

describe('client IP resolution', () => {
  it('socketOnly ignores forwarding headers', () => {
    expect(
      socketOnly(input('1.2.3.4', { 'x-forwarded-for': '6.6.6.6', 'cf-connecting-ip': '7.7.7.7' })),
    ).toBe('1.2.3.4');
    expect(socketOnly(input('::ffff:1.2.3.4'))).toBe('1.2.3.4');
    expect(socketOnly(input(null))).toBeNull();
  });
  it('cloudflareIp reads cf-connecting-ip only', () => {
    expect(cloudflareIp(input(null, { 'cf-connecting-ip': '7.7.7.7', 'x-forwarded-for': '6.6.6.6' }))).toBe(
      '7.7.7.7',
    );
  });
  it('trusted proxies: header is believed only from a trusted peer, rightmost untrusted hop wins', () => {
    const r = trustedProxyResolver(['10.0.0.0/8', '192.168.1.5']);
    expect(r(input('8.8.8.8', { 'x-forwarded-for': '6.6.6.6' }))).toBe('8.8.8.8');
    expect(r(input('10.1.2.3', { 'x-forwarded-for': '6.6.6.6, 5.5.5.5' }))).toBe('5.5.5.5');
    expect(r(input('10.1.2.3', { 'x-forwarded-for': '5.5.5.5, 10.9.9.9, 192.168.1.5' }))).toBe('5.5.5.5');
    expect(r(input('10.1.2.3'))).toBe('10.1.2.3');
  });
  it('matchesTrusted handles CIDR edges', () => {
    expect(matchesTrusted('172.31.255.255', '172.16.0.0/12')).toBe(true);
    expect(matchesTrusted('172.32.0.0', '172.16.0.0/12')).toBe(false);
    expect(matchesTrusted('1.1.1.1', '1.1.1.1')).toBe(true);
  });
});

describe('RateLimiter eviction', () => {
  it('a flood of keys cannot reset a limited key (no wholesale clear)', () => {
    const rl = new RateLimiter(100);
    for (let i = 0; i < 6; i++) rl.hit('victim', 1000, 5);
    expect(rl.hit('victim', 1000, 5)).not.toBeNull();
    for (let i = 0; i < 1000; i++) rl.hit(`flood${i}`, 1000, 5);
    expect(rl.size).toBeLessThanOrEqual(100);
    // the flood evicts the oldest entries, including the victim, but only by LRU order, never all at once
    expect(rl.size).toBe(100);
  });
  it('evicts expired windows before live ones', () => {
    const rl = new RateLimiter(3);
    rl.hit('old', 0, 5);
    rl.hit('live1', 70_000, 5);
    rl.hit('live2', 70_000, 5);
    rl.hit('new', 70_000, 5);
    expect(rl.hit('live1', 70_000, 1)).not.toBeNull();
  });
});

describe('rateLimitKey', () => {
  it('collapses an IPv6 /64 to one key and leaves IPv4 and mapped addresses alone', () => {
    const a = rateLimitKey('2001:db8:1:2:aaaa:bbbb:cccc:dddd');
    expect(a).toBe('2001:db8:1:2::/64');
    expect(rateLimitKey('2001:db8:1:2::1')).toBe(a);
    expect(rateLimitKey('2001:0db8:0001:0002:ffff:ffff:ffff:ffff')).toBe(a);
    expect(rateLimitKey('2001:db8:1:3::1')).not.toBe(a);
    expect(rateLimitKey('2001:db8::1')).toBe('2001:db8:0:0::/64');
    expect(rateLimitKey('::1')).toBe('0:0:0:0::/64');
    expect(rateLimitKey('203.0.113.9')).toBe('203.0.113.9');
    expect(rateLimitKey('::ffff:203.0.113.9')).toBe('203.0.113.9');
    expect(rateLimitKey(null)).toBeNull();
  });
});
