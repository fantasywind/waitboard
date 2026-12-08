// The Live Activity widget seal (relay DESIGN 7.5): ChaCha20-Poly1305 under the phone's own widget key, bound to target, collapse id and stage.
import { describe, expect, it } from 'vitest';
import { base64urlDecode, base64urlEncode, hexEncode, utf8 } from '../src/encoding';
import {
  LIVE_KEY_BYTES,
  LIVE_WIDGET_MAX_CHARS,
  liveAad,
  liveKeyOf,
  newLiveKey,
  openLiveWidget,
  sealLiveWidget,
  type LiveContext,
} from '../src/live';
import { setRandomSource } from '../src/primitives';

const key = new Uint8Array(32).map((_, i) => i);
const nonce = new Uint8Array(12).map((_, i) => 0xa0 + i);
const ctx: LiveContext = { target: 'phonephonephonephonephone', collapseId: 'live-mo4x9z', stage: 'update' };
const plain = utf8('{"sealedAt":1800000000000,"state":{}}');

describe('liveAad', () => {
  it('is the label then each field behind a two byte length, so no field can run into the next', () => {
    const a = liveAad({ target: 'ab', collapseId: 'c', stage: 'end' });
    expect(hexEncode(a)).toBe(
      `${hexEncode(utf8('wb-live-v2'))}0002${hexEncode(utf8('ab'))}0001${hexEncode(utf8('c'))}0003${hexEncode(utf8('end'))}`,
    );
    expect(hexEncode(liveAad({ target: 'a', collapseId: 'bc', stage: 'end' }))).not.toBe(hexEncode(a));
  });
});

describe('sealLiveWidget and openLiveWidget', () => {
  it('opens what it sealed, as nonce || ciphertext || tag in base64url', () => {
    const w = sealLiveWidget(key, plain, ctx, nonce);
    expect(w).toMatch(/^[A-Za-z0-9_-]+$/);
    expect(base64urlDecode(w)?.length).toBe(12 + plain.length + 16);
    expect(openLiveWidget(key, w, ctx)).toEqual(plain);
  });

  it('uses a fresh random nonce for every seal', () => {
    const seen = new Set<string>();
    for (let i = 0; i < 50; i++) seen.add(sealLiveWidget(key, plain, ctx).slice(0, 16));
    expect(seen.size).toBe(50);
  });

  it('fails closed for a card sealed for another phone, activity or stage, under another key, or changed', () => {
    const w = sealLiveWidget(key, plain, ctx, nonce);
    expect(openLiveWidget(key, w, { ...ctx, target: 'otherotherotherotherother' })).toBeNull();
    expect(openLiveWidget(key, w, { ...ctx, collapseId: 'live-mo4x9y' })).toBeNull();
    expect(openLiveWidget(key, w, { ...ctx, stage: 'start' })).toBeNull();
    expect(openLiveWidget(key, w, { ...ctx, stage: 'end' })).toBeNull();
    expect(openLiveWidget(newLiveKey(), w, ctx)).toBeNull();
    const bytes = base64urlDecode(w) ?? new Uint8Array(0);
    for (const at of [0, 11, 12, bytes.length - 1]) {
      const bad = bytes.slice();
      bad[at] = (bad[at] ?? 0) ^ 1;
      expect(openLiveWidget(key, base64urlEncode(bad), ctx), `byte ${at}`).toBeNull();
    }
  });

  it('refuses garbage, short, oversized and non base64url input without throwing', () => {
    expect(openLiveWidget(key, '', ctx)).toBeNull();
    expect(openLiveWidget(key, 'A'.repeat(37), ctx)).toBeNull();
    expect(openLiveWidget(key, 'A'.repeat(LIVE_WIDGET_MAX_CHARS + 1), ctx)).toBeNull();
    expect(openLiveWidget(key, `${'A'.repeat(60)}==`, ctx)).toBeNull();
    expect(openLiveWidget(key, '!'.repeat(60), ctx)).toBeNull();
    expect(openLiveWidget(new Uint8Array(31), 'A'.repeat(60), ctx)).toBeNull();
  });

  it('refuses to seal a card that would not fit, or with a wrong key or nonce size', () => {
    expect(() => sealLiveWidget(key, new Uint8Array(3000), ctx)).toThrow();
    expect(() => sealLiveWidget(new Uint8Array(16), plain, ctx)).toThrow();
    expect(() => sealLiveWidget(key, plain, ctx, new Uint8Array(24))).toThrow();
  });

  it('draws the random nonce from the secure source', () => {
    setRandomSource((n) => new Uint8Array(n).fill(7));
    try {
      expect(sealLiveWidget(key, plain, ctx).startsWith(base64urlEncode(new Uint8Array(12).fill(7)))).toBe(
        true,
      );
    } finally {
      setRandomSource((n) => crypto.getRandomValues(new Uint8Array(n)));
    }
  });
});

describe('liveKeyOf', () => {
  it('reads a strict 32 byte base64url key and nothing else', () => {
    const k = newLiveKey();
    expect(k.length).toBe(LIVE_KEY_BYTES);
    expect(liveKeyOf({ liveKey: base64urlEncode(k) })).toEqual(k);
    expect(liveKeyOf(null)).toBeNull();
    expect(liveKeyOf({})).toBeNull();
    expect(liveKeyOf({ liveKey: base64urlEncode(new Uint8Array(31)) })).toBeNull();
    expect(liveKeyOf({ liveKey: `${base64urlEncode(k)}=` })).toBeNull();
    expect(liveKeyOf({ liveKey: 5 })).toBeNull();
  });
});
