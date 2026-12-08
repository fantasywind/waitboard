/**
 * The one form of a request target that is signed (DESIGN 2.4): the WHATWG URL `pathname + search`, so dot segments are
 * resolved and a missing path is "/". HTTP requests, the Node upgrade and the Durable Object upgrade all use it; the raw
 * request line is never signed.
 */
export const canonicalPath = (u: URL): string => u.pathname + u.search;

/** Canonical form of a raw request target such as `req.url`; null when it is not an origin-form target. */
export function canonicalTarget(target: string): string | null {
  // "//host/x" would parse as a network-path reference and "*" or absolute URLs are not origin-form
  if (!target.startsWith('/') || target.startsWith('//')) return null;
  try {
    return canonicalPath(new URL(target, 'http://relay.invalid'));
  } catch {
    return null;
  }
}
