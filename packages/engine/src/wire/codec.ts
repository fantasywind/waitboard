// A small codec combinator set for wire v1. Each codec maps between an engine value (epoch ms, readonly arrays, optional fields)
// and the JSON value Swift `Codable` writes (ISO 8601 dates, enum-with-payload objects, absent keys for nil).
// Hand-written instead of zod: the bundle stays small and nothing outside ES2020 is needed (DESIGN 3.4 implementation note).
import { formatISO, parseISO } from '../util';

/** Thrown inside a codec; `decodePayload` turns it into `EngineSchemaError`. */
export class DecodeFailure extends Error {
  constructor(
    readonly path: string,
    readonly expected: string,
  ) {
    super(`${path}: expected ${expected}`);
    this.name = 'DecodeFailure';
  }
}

export interface Codec<T> {
  encode(value: T): unknown;
  decode(json: unknown, path: string): T;
}

const isObject = (j: unknown): j is Readonly<Record<string, unknown>> =>
  typeof j === 'object' && j !== null && !Array.isArray(j);

export const str: Codec<string> = {
  encode: (v) => v,
  decode: (j, p) => {
    if (typeof j !== 'string') throw new DecodeFailure(p, 'string');
    return j;
  },
};

export const num: Codec<number> = {
  encode: (v) => v,
  decode: (j, p) => {
    if (typeof j !== 'number' || !Number.isFinite(j)) throw new DecodeFailure(p, 'number');
    return j;
  },
};

export const int: Codec<number> = {
  encode: (v) => v,
  decode: (j, p) => {
    if (typeof j !== 'number' || !Number.isSafeInteger(j)) throw new DecodeFailure(p, 'integer');
    return j;
  },
};

export const bool: Codec<boolean> = {
  encode: (v) => v,
  decode: (j, p) => {
    if (typeof j !== 'boolean') throw new DecodeFailure(p, 'boolean');
    return j;
  },
};

/** Epoch ms in the engine, `2026-12-05T03:04:05Z` on the wire (sub-second part dropped, as `JSONEncoder.iso8601`). */
export const date: Codec<number> = {
  encode: (v) => formatISO(v),
  decode: (j, p) => {
    const ms = typeof j === 'string' ? parseISO(j) : null;
    if (ms === null) throw new DecodeFailure(p, 'ISO 8601 date');
    return ms;
  },
};

export const oneOf = <T extends string>(...values: readonly T[]): Codec<T> => ({
  encode: (v) => v,
  decode: (j, p) => {
    const found = values.find((v) => v === j);
    if (found === undefined) throw new DecodeFailure(p, values.join(' | '));
    return found;
  },
});

export const arr = <T>(c: Codec<T>): Codec<readonly T[]> => ({
  encode: (v) => v.map((x) => c.encode(x)),
  decode: (j, p) => {
    if (!Array.isArray(j)) throw new DecodeFailure(p, 'array');
    return j.map((x: unknown, i) => c.decode(x, `${p}[${i}]`));
  },
});

/** A set written as a sorted array (Swift `Set` order is unspecified; the engine sorts so the bytes are stable). */
export const sortedStrings: Codec<readonly string[]> = {
  encode: (v) => [...v].sort((a, b) => (a < b ? -1 : a > b ? 1 : 0)),
  decode: (j, p) => arr(str).decode(j, p),
};

/** An object used as a dictionary with string keys (also `[Int: T]`, whose keys Swift writes as decimal strings). */
export const record = <T>(c: Codec<T>): Codec<Readonly<Record<string, T>>> => ({
  encode: (v) => Object.fromEntries(Object.entries(v).map(([k, x]) => [k, c.encode(x)] as const)),
  decode: (j, p) => {
    if (!isObject(j)) throw new DecodeFailure(p, 'object');
    return Object.fromEntries(Object.entries(j).map(([k, x]) => [k, c.decode(x, `${p}.${k}`)] as const));
  },
});

/** `[Double?]`: Swift writes `null` for a nil element. */
export const nullable = <T>(c: Codec<T>): Codec<T | null> => ({
  encode: (v) => (v === null ? null : c.encode(v)),
  decode: (j, p) => (j === null ? null : c.decode(j, p)),
});

type FieldKind = 'req' | 'opt' | 'def';
export interface Field<T> {
  readonly codec: Codec<T>;
  readonly kind: FieldKind;
  readonly fallback?: T;
}

export const req = <T>(codec: Codec<T>): Field<T> => ({ codec, kind: 'req' });
export const opt = <T>(codec: Codec<T>): Field<T> => ({ codec, kind: 'opt' });
/** Absent on decode reads as `fallback` (Swift `decodeIfPresent ?? default`); always written. */
export const withDefault = <T>(codec: Codec<T>, fallback: T): Field<T> => ({ codec, kind: 'def', fallback });

type Shape<T> = { readonly [K in keyof T]-?: Field<NonNullable<T[K]>> };

export function obj<T extends object>(shape: Shape<T>): Codec<T> {
  const keys = Object.keys(shape) as (keyof T & string)[];
  return {
    encode: (v) =>
      Object.fromEntries(
        keys.flatMap((k) => {
          const x: unknown = v[k];
          const field = shape[k] as Field<unknown>;
          return x === undefined ? [] : [[k, field.codec.encode(x)] as const];
        }),
      ),
    decode: (j, p) => {
      if (!isObject(j)) throw new DecodeFailure(p, 'object');
      return Object.fromEntries(
        keys.flatMap((k) => {
          const raw = j[k];
          const field = shape[k] as Field<unknown>;
          if (raw === undefined || raw === null) {
            if (field.kind === 'req') throw new DecodeFailure(`${p}.${k}`, 'a value');
            return field.kind === 'def' ? [[k, field.fallback] as const] : [];
          }
          return [[k, field.codec.decode(raw, `${p}.${k}`)] as const];
        }),
      ) as T;
    },
  };
}

export const custom = <T>(encode: (v: T) => unknown, decode: (j: unknown, p: string) => T): Codec<T> => ({
  encode,
  decode,
});

export const asObject = (j: unknown, p: string): Readonly<Record<string, unknown>> => {
  if (!isObject(j)) throw new DecodeFailure(p, 'object');
  return j;
};

/** Canonical JSON: keys sorted recursively, no whitespace, `/` not escaped. */
export function canonicalJSON(v: unknown): string {
  if (Array.isArray(v)) return `[${v.map(canonicalJSON).join(',')}]`;
  if (isObject(v)) {
    return `{${Object.keys(v)
      .filter((k) => v[k] !== undefined)
      .sort((a, b) => (a < b ? -1 : a > b ? 1 : 0))
      .map((k) => `${JSON.stringify(k)}:${canonicalJSON(v[k])}`)
      .join(',')}}`;
  }
  return JSON.stringify(v) ?? 'null';
}
