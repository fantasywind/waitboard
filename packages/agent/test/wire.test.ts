import { describe, expect, it } from 'vitest';
import { utf8Decode } from '@waitboard/relay-crypto';
import { wireCodec, WireJson, writeCanonical } from '../src/runtime/wire';

describe('wire codec', () => {
  it('writes sorted keys, fractions and engine-written bodies untouched', () => {
    const bytes = wireCodec.encode({ z: 1.5, a: [new WireJson('{"x":0.25}')], t: undefined }, 1);
    expect(utf8Decode(bytes)).toBe('{"body":{"a":[{"x":0.25}],"z":1.5},"schema":1}');
  });

  it('seals an event as targets next to the engine body', () => {
    const text = writeCanonical({ targets: ['b', 'a'], event: new WireJson('{"id":"e"}') });
    expect(text).toBe('{"event":{"id":"e"},"targets":["b","a"]}');
  });

  it('reads the body back as plain JSON and ignores a newer schema', () => {
    const bytes = wireCodec.encode(new WireJson('{"n":0.5}'), 1);
    expect(wireCodec.decode<{ n: number }>(bytes, 1)).toEqual({ n: 0.5 });
    expect(wireCodec.decode(wireCodec.encode(new WireJson('{}'), 2), 1)).toBeNull();
  });
});
