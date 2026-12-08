import { describe, expect, it } from 'vitest';
import { canonicalPath, canonicalTarget } from '../../src/http/canonical-path';

describe('canonical signed path', () => {
  it('is pathname plus search of the parsed URL, for URLs and raw request targets alike', () => {
    expect(canonicalPath(new URL('https://r.test/v1/events?after=812'))).toBe('/v1/events?after=812');
    expect(canonicalTarget('/v1/events?after=812')).toBe('/v1/events?after=812');
    expect(canonicalTarget('/v1/x/../ws')).toBe('/v1/ws');
    expect(canonicalTarget('/v1/./ws?a=1')).toBe('/v1/ws?a=1');
    expect(canonicalTarget('/v1/ws#frag')).toBe('/v1/ws');
    expect(canonicalTarget('/v1/devices?')).toBe('/v1/devices'); // an empty query is dropped by the URL parser
  });

  it('refuses targets that are not origin-form', () => {
    expect(canonicalTarget('//evil.test/v1/ws')).toBeNull();
    expect(canonicalTarget('http://evil.test/v1/ws')).toBeNull();
    expect(canonicalTarget('*')).toBeNull();
    expect(canonicalTarget('')).toBeNull();
  });
});
