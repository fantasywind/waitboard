/** Client IP resolution for rate limits. Forwarding headers are attacker-controlled unless a trusted hop wrote them. */
export interface IpInput {
  header(name: string): string | undefined;
  /** peer address of the TCP connection, when the runtime exposes it */
  socketIp: string | null;
}

export type IpResolver = (input: IpInput) => string | null;

const normalize = (ip: string): string => ip.trim().replace(/^::ffff:/i, '');

const v4ToInt = (ip: string): number | null => {
  const parts = ip.split('.');
  if (parts.length !== 4) return null;
  let n = 0;
  for (const p of parts) {
    const v = Number(p);
    if (!/^\d{1,3}$/.test(p) || v > 255) return null;
    n = n * 256 + v;
  }
  return n;
};

/** Matches an exact address or an IPv4 CIDR such as 172.16.0.0/12. */
export function matchesTrusted(ip: string, entry: string): boolean {
  const addr = normalize(ip);
  const e = entry.trim();
  if (!e.includes('/')) return normalize(e) === addr;
  const [net, bitsText] = e.split('/');
  const a = v4ToInt(addr);
  const n = v4ToInt(normalize(net ?? ''));
  const bits = Number(bitsText);
  if (a === null || n === null || !Number.isInteger(bits) || bits < 0 || bits > 32) return false;
  const size = 2 ** (32 - bits);
  return Math.floor(a / size) === Math.floor(n / size);
}

/** Default: the TCP peer only. Nothing a client sends can change it. */
export const socketOnly: IpResolver = (i) => (i.socketIp ? normalize(i.socketIp) : null);

/** Workers runtime: Cloudflare sets cf-connecting-ip itself and strips client-supplied copies. */
export const cloudflareIp: IpResolver = (i) => i.header('cf-connecting-ip')?.trim() || null;

/**
 * Behind proxies you operate: x-forwarded-for is read only when the TCP peer is trusted, and the rightmost hop that is
 * not itself trusted is the client. Entries are exact addresses or IPv4 CIDRs.
 */
export function trustedProxyResolver(trusted: readonly string[]): IpResolver {
  const isTrusted = (ip: string): boolean => trusted.some((t) => matchesTrusted(ip, t));
  return (i) => {
    const peer = i.socketIp ? normalize(i.socketIp) : null;
    if (!peer || !isTrusted(peer)) return peer;
    const hops = (i.header('x-forwarded-for') ?? '')
      .split(',')
      .map(normalize)
      .filter((h) => h.length > 0);
    for (let k = hops.length - 1; k >= 0; k--) {
      const hop = hops[k];
      if (hop && !isTrusted(hop)) return hop;
    }
    return peer;
  };
}

/**
 * Rate-limit key for an address: IPv4 and ::ffff: mapped addresses unchanged, IPv6 reduced to its /64 prefix because one
 * subscriber normally controls a whole /64 and could otherwise change address for every request.
 */
export function rateLimitKey(ip: string | null): string | null {
  if (!ip) return null;
  const addr = normalize(ip).split('%')[0] ?? '';
  if (!addr.includes(':')) return addr;
  const [head = '', tail = ''] = addr.split('::');
  const headGroups = head === '' ? [] : head.split(':');
  const tailGroups = addr.includes('::') && tail !== '' ? tail.split(':') : [];
  const missing = addr.includes('::') ? Math.max(0, 8 - headGroups.length - tailGroups.length) : 0;
  const groups = [...headGroups, ...Array<string>(missing).fill('0'), ...tailGroups];
  const prefix = groups.slice(0, 4).map((g) => (parseInt(g || '0', 16) || 0).toString(16));
  return `${prefix.join(':')}::/64`;
}
