// Lenient readers for GitHub and Claude Code JSON (Swift `as? Int`, `as? String`, ...): a value of the wrong type reads as absent.
export type JsonObject = Readonly<Record<string, unknown>>;

export const isObject = (v: unknown): v is JsonObject =>
  typeof v === 'object' && v !== null && !Array.isArray(v);

export const asObject = (v: unknown): JsonObject | undefined => (isObject(v) ? v : undefined);

export const asArray = (v: unknown): readonly unknown[] | undefined =>
  Array.isArray(v) ? (v as readonly unknown[]) : undefined;

/** Array of objects; elements that are not objects are dropped (Swift `as? [[String: Any]]` would reject the whole array, GitHub never sends such). */
export const objectsOf = (v: unknown): readonly JsonObject[] => (asArray(v) ?? []).filter(isObject);

export const asString = (v: unknown): string | undefined => (typeof v === 'string' ? v : undefined);

export const asInt = (v: unknown): number | undefined =>
  typeof v === 'number' && Number.isInteger(v) ? v : undefined;

export const asNumber = (v: unknown): number | undefined =>
  typeof v === 'number' && Number.isFinite(v) ? v : undefined;

export const asBool = (v: unknown): boolean | undefined => (typeof v === 'boolean' ? v : undefined);

/** Non-empty string or undefined. */
export const asText = (v: unknown): string | undefined => {
  const s = asString(v);
  return s === undefined || s === '' ? undefined : s;
};

export const stringsOf = (v: unknown): readonly string[] | undefined => {
  const a = asArray(v);
  return a !== undefined && a.every((x) => typeof x === 'string') ? (a as readonly string[]) : undefined;
};

export function tryParseJSON(text: string): { readonly value: unknown } | null {
  try {
    return { value: JSON.parse(text) as unknown };
  } catch {
    return null;
  }
}

const B64 = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/';

/** Standard base64 to bytes (`Data(base64Encoded:)`: padding optional-tolerant, anything else invalid gives null). */
export function base64Decode(input: string): readonly number[] | null {
  const s = input.replace(/=+$/, '');
  if (s.length % 4 === 1) return null;
  const out: number[] = [];
  let acc = 0;
  let bits = 0;
  for (const ch of s) {
    const v = B64.indexOf(ch);
    if (v < 0) return null;
    acc = (acc << 6) | v;
    bits += 6;
    if (bits >= 8) {
      bits -= 8;
      out.push((acc >> bits) & 0xff);
    }
  }
  return out;
}

/** UTF-8 bytes to a string; null for invalid sequences (no `TextDecoder` in every runtime). */
export function utf8Decode(bytes: readonly number[]): string | null {
  let out = '';
  for (let i = 0; i < bytes.length;) {
    const b = bytes[i] as number;
    const need =
      b < 0x80 ? 0 : b >= 0xc2 && b < 0xe0 ? 1 : b >= 0xe0 && b < 0xf0 ? 2 : b >= 0xf0 && b < 0xf5 ? 3 : -1;
    if (need < 0) return null;
    let cp = need === 0 ? b : b & (0x3f >> need);
    for (let k = 1; k <= need; k += 1) {
      const c = bytes[i + k];
      if (c === undefined || (c & 0xc0) !== 0x80) return null;
      cp = (cp << 6) | (c & 0x3f);
    }
    if (
      (need === 2 && cp < 0x800) ||
      (need === 3 && (cp < 0x10000 || cp > 0x10ffff)) ||
      (cp >= 0xd800 && cp < 0xe000)
    )
      return null;
    out += String.fromCodePoint(cp);
    i += need + 1;
  }
  return out;
}
