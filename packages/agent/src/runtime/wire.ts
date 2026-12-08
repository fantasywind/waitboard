// The payload codec of the agent: what `RelaySession` seals is `{schema, body}`, and the body is written by the engine's wire v1 codecs
// (Swift `Codable` shapes, fractions included). relay-crypto's default `jsonCodec` writes integers only, so the agent injects this one.
// Reading stays the default: the body comes back as plain JSON and the runtime hands it to the engine's decoders.
import { jsonCodec, utf8, type PayloadCodec } from '@waitboard/relay-crypto';

/** A body the engine already wrote as canonical JSON; the codec inserts the text as it is. */
export class WireJson {
  constructor(readonly json: string) {}
}

const cmp = (a: string, b: string): number => (a < b ? -1 : a > b ? 1 : 0);

/** Canonical JSON (keys sorted, no whitespace) over plain values, with `WireJson` leaves. */
export function writeCanonical(v: unknown): string {
  if (v instanceof WireJson) return v.json;
  if (Array.isArray(v)) return `[${v.map(writeCanonical).join(',')}]`;
  if (typeof v === 'object' && v !== null) {
    const o = v as Readonly<Record<string, unknown>>;
    return `{${Object.keys(o)
      .filter((k) => o[k] !== undefined)
      .sort(cmp)
      .map((k) => `${JSON.stringify(k)}:${writeCanonical(o[k])}`)
      .join(',')}}`;
  }
  return JSON.stringify(v) ?? 'null';
}

export const wireCodec: PayloadCodec = {
  encode: (body, schema) => utf8(writeCanonical({ schema, body })),
  decode: jsonCodec.decode,
};
