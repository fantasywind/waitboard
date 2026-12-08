// The sealed Live Activity card is the same bytes in TypeScript and Swift (relay DESIGN 7.5): docs/relay/vectors/live-widget.json is reproduced here and by
// Swift's LiveSealTests (Tests/WaitBoardRelayTests).
import { readFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import { describe, expect, it } from 'vitest';
import {
  hexDecode,
  hexEncode,
  liveAad,
  openLiveWidget,
  sealLiveWidget,
  utf8,
  utf8Decode,
} from '@waitboard/relay-crypto';
import { decodeLiveSealed, encodeLiveSealed } from '@waitboard/engine';

interface Vector {
  key: string;
  nonce: string;
  target: string;
  collapseId: string;
  stage: 'start' | 'update' | 'end';
  sealedAt: number;
  plaintext: string;
  aad: string;
  w: string;
}
const v = JSON.parse(
  readFileSync(
    fileURLToPath(new URL('../../../docs/relay/vectors/live-widget.json', import.meta.url)),
    'utf8',
  ),
) as Vector;
const bytes = (h: string): Uint8Array => hexDecode(h) ?? new Uint8Array(0);
const ctx = { target: v.target, collapseId: v.collapseId, stage: v.stage } as const;

describe('the sealed live card vector', () => {
  it('has the authenticated data, the seal and the open that Swift has', () => {
    expect(hexEncode(liveAad(ctx))).toBe(v.aad);
    expect(sealLiveWidget(bytes(v.key), utf8(v.plaintext), ctx, bytes(v.nonce))).toBe(v.w);
    expect(utf8Decode(openLiveWidget(bytes(v.key), v.w, ctx) ?? new Uint8Array(0))).toBe(v.plaintext);
  });

  it('reads and writes the plaintext byte for byte', () => {
    const card = decodeLiveSealed(v.plaintext);
    expect(card.sealedAt).toBe(v.sealedAt);
    expect(card.state.rows.map((r) => r.phase)).toEqual(['failed', 'running', 'queued']);
    expect(encodeLiveSealed(card.state, card.sealedAt)).toBe(v.plaintext);
  });

  it('refuses a sealed card that is not a card', () => {
    expect(() => decodeLiveSealed('{"sealedAt":1.5,"state":{}}')).toThrow();
    expect(() => decodeLiveSealed('{"state":{}}')).toThrow();
    expect(() => decodeLiveSealed('[]')).toThrow();
    expect(() => decodeLiveSealed('nope')).toThrow();
  });
});
