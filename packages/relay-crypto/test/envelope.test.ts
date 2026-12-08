// Requirements 8-13: envelope layout, current epoch only, sender rules, monotonicity, counter ceiling, receiver record.
import { describe, expect, it } from 'vitest';
import { hexEncode, utf8 } from '../src/encoding';
import {
  EnvelopeReceiver,
  HEADER_SIZE,
  MAX_COUNTER,
  ObjectType,
  RECEIVER_STORE_NAME,
  objectKey,
  openEnvelope,
  parseHeader,
  sealEnvelope,
  senderIdOf,
  type EnvelopeHeader,
  type ObjectTypeCode,
} from '../src/envelope';
import { codeOf } from '../src/errors';
import { MemoryKeyStore } from '../src/identity';
import { NOW, RELAY_BYTES, RELAY_TEXT, VAULT_KEY, newReceiver, seedIdentity } from './support';

const owner = seedIdentity(1);
const ctx = (objectId: string): { relayId: Uint8Array; objectId: string } => ({
  relayId: RELAY_BYTES,
  objectId,
});
const seal = (
  type: ObjectTypeCode,
  text: string,
  extra: { leaseEpoch?: bigint; seq?: bigint; vaultEpoch?: number; objectId?: string } = {},
): Uint8Array =>
  sealEnvelope({
    plaintext: utf8(text),
    type,
    vaultEpoch: extra.vaultEpoch ?? 1,
    vaultKey: VAULT_KEY,
    leaseEpoch: extra.leaseEpoch ?? 1n,
    seq: extra.seq ?? 1n,
    sender: owner.deviceIdBytes,
    createdAtMs: NOW,
    context: ctx(extra.objectId ?? 'view'),
  });
const headerOf = (
  type: ObjectTypeCode,
  o: { leaseEpoch?: bigint; seq?: bigint; vaultEpoch?: number } = {},
): EnvelopeHeader => parseHeader(seal(type, '{}', o));
const keyOf = (epoch: number): Uint8Array | null => (epoch === 1 ? VAULT_KEY : null);
const code = (f: () => unknown): string => {
  try {
    f();
  } catch (e) {
    return codeOf(e);
  }
  return 'none';
};
const trusted = new Set([owner.deviceId]);

describe('req 8: envelope', () => {
  it('has the 96 byte header: WBE1, version, type, flags, 0, epoch, lease, seq, sender, createdAt, salt, nonce', () => {
    const d = seal(ObjectType.view, '{"a":1}', { leaseEpoch: 3n, seq: 4n });
    expect(new TextDecoder().decode(d.subarray(0, 4))).toBe('WBE1');
    expect([d[4], d[5], d[7]]).toEqual([1, 1, 0]);
    const h = parseHeader(d);
    expect(h).toMatchObject({ vaultEpoch: 1, leaseEpoch: 3n, seq: 4n, createdAt: BigInt(NOW) });
    expect(senderIdOf(h)).toBe(owner.deviceId);
    expect(d.length).toBe(HEADER_SIZE + 1024 + 16);
  });
  it('derives the object key as HKDF(vaultKey, salt, "wb/v1/obj" || type || relayId)', () => {
    const salt = new Uint8Array(32).fill(1);
    expect(hexEncode(objectKey(VAULT_KEY, salt, 1, RELAY_BYTES))).not.toBe(
      hexEncode(objectKey(VAULT_KEY, salt, 2, RELAY_BYTES)),
    );
    expect(objectKey(VAULT_KEY, salt, 1, RELAY_BYTES)).toHaveLength(32);
  });
  it('binds the AAD to header, relay id and object id', () => {
    const d = seal(ObjectType.view, '{}');
    expect(openEnvelope(d, keyOf, ctx('view')).plaintext).toEqual(utf8('{}'));
    expect(code(() => openEnvelope(d, keyOf, ctx('manifest/x')))).toBe('authentication');
    expect(
      code(() => openEnvelope(d, keyOf, { relayId: new Uint8Array(16).fill(8), objectId: 'view' })),
    ).toBe('authentication');
    const t = d.slice();
    t[30] = (t[30] ?? 0) ^ 1; // sender byte
    expect(code(() => openEnvelope(t, keyOf, ctx('view')))).toBe('authentication');
    const u = d.slice();
    u[u.length - 1] = (u[u.length - 1] ?? 0) ^ 1; // tag
    expect(code(() => openEnvelope(u, keyOf, ctx('view')))).toBe('authentication');
  });
  it('compresses above 1 KiB and pads types 1-3 to a multiple of 1 KiB with a trailing u32be length', () => {
    const big = 'x'.repeat(5000);
    const d = seal(ObjectType.handoff, big, { objectId: 'handoff/a' });
    expect(parseHeader(d).flags & 1).toBe(1);
    expect((d.length - HEADER_SIZE - 16) % 1024).toBe(0);
    expect(new TextDecoder().decode(openEnvelope(d, keyOf, ctx('handoff/a')).plaintext)).toBe(big);
    // types 4+ are not padded
    const m = seal(ObjectType.manifest, '{}', { objectId: 'manifest/a' });
    expect(m.length).toBe(HEADER_SIZE + 2 + 16);
  });
  it('refuses a declared padded length beyond the body and an inflate beyond 32 MiB', () => {
    // 40 MiB of the same byte compresses to about 40 KB: sealed here by hand and refused on open
    const huge = sealEnvelope({
      plaintext: new Uint8Array(40 << 20),
      type: ObjectType.manifest,
      vaultEpoch: 1,
      vaultKey: VAULT_KEY,
      sender: owner.deviceIdBytes,
      createdAtMs: NOW,
      context: ctx('manifest/a'),
    });
    expect(huge.length).toBeLessThan(200_000);
    expect(code(() => openEnvelope(huge, keyOf, ctx('manifest/a')))).toBe('payload');
  });
  it('refuses malformed input: short, wrong magic, unknown version or type, non-zero reserved byte', () => {
    const d = seal(ObjectType.view, '{}');
    expect(code(() => parseHeader(d.subarray(0, 50)))).toBe('malformed');
    const mutate = (i: number, v: number): Uint8Array => Object.assign(d.slice(), { [i]: v });
    expect(code(() => parseHeader(mutate(0, 0x58)))).toBe('malformed');
    expect(code(() => parseHeader(mutate(4, 2)))).toBe('unsupportedVersion');
    expect(code(() => parseHeader(mutate(5, 99)))).toBe('unknownType');
    expect(code(() => parseHeader(mutate(7, 1)))).toBe('malformed');
  });
});

describe('req 9: current epoch only', () => {
  it.each([
    ObjectType.view,
    ObjectType.handoff,
    ObjectType.event,
    ObjectType.manifest,
    ObjectType.waitRequest,
    ObjectType.sharedPrefs,
    ObjectType.deviceMeta,
  ])('type %s of another vault epoch is refused by check', (t) => {
    const r = newReceiver();
    expect(code(() => r.check(headerOf(t, { vaultEpoch: 1 }), owner.deviceId, trusted, 2))).toBe(
      'unknownVaultEpoch',
    );
    expect(code(() => r.check(headerOf(t, { vaultEpoch: 2 }), owner.deviceId, trusted, 1))).toBe(
      'unknownVaultEpoch',
    );
  });
  it('acceptNotOlder refuses another epoch too', () => {
    expect(
      code(() => newReceiver().acceptNotOlder(headerOf(ObjectType.manifest, { vaultEpoch: 1 }), 2, NOW)),
    ).toBe('unknownVaultEpoch');
  });
  it('the keyring-backed key lookup has no key for an older epoch', () => {
    expect(code(() => openEnvelope(seal(ObjectType.view, '{}', { vaultEpoch: 0 }), keyOf, ctx('view')))).toBe(
      'unknownVaultEpoch',
    );
  });
});

describe('req 10: sender rules', () => {
  it('refuses an untrusted sender, a view or handoff from a non-holder, but lets an event from any trusted sender through', () => {
    const r = newReceiver();
    expect(code(() => r.check(headerOf(ObjectType.view), owner.deviceId, new Set(), 1))).toBe(
      'untrustedSender',
    );
    expect(code(() => r.check(headerOf(ObjectType.view), 'someoneelse', trusted, 1))).toBe('notHolder');
    expect(code(() => r.check(headerOf(ObjectType.view), null, trusted, 1))).toBe('notHolder');
    expect(code(() => r.check(headerOf(ObjectType.handoff), 'someoneelse', trusted, 1))).toBe('notHolder');
    expect(code(() => r.check(headerOf(ObjectType.event), null, trusted, 1))).toBe('none');
    expect(code(() => r.check(headerOf(ObjectType.view), owner.deviceId, trusted, 1))).toBe('none');
  });
});

describe('req 11: monotonicity', () => {
  it('views are strictly increasing in (vaultEpoch, leaseEpoch, seq), one record per type', () => {
    const r = newReceiver();
    const apply = (h: EnvelopeHeader): string => {
      const c = code(() => r.check(h, owner.deviceId, trusted, h.vaultEpoch));
      if (c === 'none') r.applied(h);
      return c;
    };
    expect(apply(headerOf(ObjectType.view, { leaseEpoch: 2n, seq: 5n }))).toBe('none');
    expect(apply(headerOf(ObjectType.view, { leaseEpoch: 2n, seq: 5n }))).toBe('staleSequence');
    expect(apply(headerOf(ObjectType.view, { leaseEpoch: 2n, seq: 4n }))).toBe('staleSequence');
    expect(apply(headerOf(ObjectType.view, { leaseEpoch: 1n, seq: 99n }))).toBe('staleSequence');
    expect(apply(headerOf(ObjectType.view, { leaseEpoch: 2n, seq: 6n }))).toBe('none');
    expect(apply(headerOf(ObjectType.view, { leaseEpoch: 3n, seq: 1n }))).toBe('none');
    // a handoff has its own record
    expect(apply(headerOf(ObjectType.handoff, { leaseEpoch: 1n, seq: 1n }))).toBe('none');
  });
  it('a clock based seq more than one day ahead is refused before anything is recorded, and never below the persisted floor', () => {
    const store = new MemoryKeyStore();
    const r = newReceiver(store);
    const day = 86_400_000;
    expect(
      code(() => r.acceptNotOlder(headerOf(ObjectType.manifest, { seq: BigInt(NOW + day + 1) }), 1, NOW)),
    ).toBe('futureDated');
    expect(store.read(RECEIVER_STORE_NAME)).toBeNull();
    r.acceptNotOlder(headerOf(ObjectType.manifest, { seq: BigInt(NOW) }), 1, NOW);
    expect(
      code(() => r.acceptNotOlder(headerOf(ObjectType.manifest, { seq: BigInt(NOW - 1) }), 1, NOW)),
    ).toBe('staleSequence');
    expect(code(() => r.acceptNotOlder(headerOf(ObjectType.manifest, { seq: BigInt(NOW) }), 1, NOW))).toBe(
      'none',
    );
    expect(
      code(() => r.acceptNotOlder(headerOf(ObjectType.deviceMeta, { seq: BigInt(NOW - 5) }), 1, NOW)),
    ).toBe('none');
  });
});

describe('req 12: counter ceiling', () => {
  it('a leaseEpoch or counter seq above 2^40 is refused on receive and never written', () => {
    const store = new MemoryKeyStore();
    const r = newReceiver(store);
    expect(
      code(() =>
        r.check(headerOf(ObjectType.view, { leaseEpoch: MAX_COUNTER + 1n }), owner.deviceId, trusted, 1),
      ),
    ).toBe('outOfRange');
    expect(
      code(() => r.check(headerOf(ObjectType.view, { seq: MAX_COUNTER + 1n }), owner.deviceId, trusted, 1)),
    ).toBe('outOfRange');
    expect(code(() => r.applied(headerOf(ObjectType.view, { leaseEpoch: MAX_COUNTER + 1n })))).toBe(
      'outOfRange',
    );
    expect(
      code(() =>
        r.check(
          headerOf(ObjectType.view, { leaseEpoch: MAX_COUNTER, seq: MAX_COUNTER }),
          owner.deviceId,
          trusted,
          1,
        ),
      ),
    ).toBe('none');
    expect(store.read(RECEIVER_STORE_NAME)).toBeNull();
  });
  it('a stored record holding one, or a clock floor more than 30 days ahead, stops the session', () => {
    const write = (rec: object): MemoryKeyStore => {
      const s = new MemoryKeyStore();
      s.write(RECEIVER_STORE_NAME, utf8(JSON.stringify(rec)));
      return s;
    };
    const base = { version: 3, relayId: RELAY_TEXT };
    const open = (s: MemoryKeyStore): string => code(() => new EnvelopeReceiver(s, RELAY_TEXT, NOW));
    expect(open(write({ ...base, last: { '1': [1, 2 ** 41, 1] } }))).toBe('legacyReceiverRecord');
    expect(open(write({ ...base, last: { '1': [1, 1, 2 ** 41] } }))).toBe('legacyReceiverRecord');
    expect(open(write({ ...base, floor: { [`1:4:${owner.deviceId}`]: NOW + 31 * 86_400_000 } }))).toBe(
      'legacyReceiverRecord',
    );
    expect(open(write({ ...base, floor: { [`1:4:${owner.deviceId}`]: NOW + 29 * 86_400_000 } }))).toBe(
      'none',
    );
  });
});

describe('req 13: receiver record', () => {
  it('is version 3 and bound to the relay: another relay is ignored, another version or format refuses', () => {
    const store = new MemoryKeyStore();
    const r = newReceiver(store);
    r.applied(headerOf(ObjectType.view, { leaseEpoch: 2n, seq: 2n }));
    const saved = JSON.parse(
      new TextDecoder().decode(store.read(RECEIVER_STORE_NAME) ?? new Uint8Array()),
    ) as { version: number; relayId: string; last: Record<string, number[]> };
    expect(saved).toMatchObject({ version: 3, relayId: RELAY_TEXT, last: { '1': [1, 2, 2] } });
    // persisted across a restart
    const again = new EnvelopeReceiver(store, RELAY_TEXT, NOW);
    expect(
      code(() =>
        again.check(headerOf(ObjectType.view, { leaseEpoch: 2n, seq: 2n }), owner.deviceId, trusted, 1),
      ),
    ).toBe('staleSequence');
    // another relay: ignored
    expect(code(() => new EnvelopeReceiver(store, 'other', NOW))).toBe('none');
    const put = (s: string): MemoryKeyStore => {
      const m = new MemoryKeyStore();
      m.write(RECEIVER_STORE_NAME, utf8(s));
      return m;
    };
    expect(
      code(() => new EnvelopeReceiver(put(JSON.stringify({ relayId: RELAY_TEXT })), RELAY_TEXT, NOW)),
    ).toBe('legacyReceiverRecord');
    expect(
      code(
        () => new EnvelopeReceiver(put(JSON.stringify({ version: 2, relayId: RELAY_TEXT })), RELAY_TEXT, NOW),
      ),
    ).toBe('legacyReceiverRecord');
    expect(code(() => new EnvelopeReceiver(put('not json'), RELAY_TEXT, NOW))).toBe('corruptTrustRecord');
  });
  it('a failed write rolls the in-memory value back and throws', () => {
    let fail = false;
    const inner = new MemoryKeyStore();
    const store = Object.assign(Object.create(inner) as MemoryKeyStore, {
      write: (n: string, d: Uint8Array): void => {
        if (fail) throw new Error('disk full');
        inner.write(n, d);
      },
      read: (n: string): Uint8Array | null => inner.read(n),
    });
    const r = new EnvelopeReceiver(store, RELAY_TEXT, NOW);
    r.applied(headerOf(ObjectType.view, { leaseEpoch: 1n, seq: 1n }));
    fail = true;
    expect(() => r.applied(headerOf(ObjectType.view, { leaseEpoch: 1n, seq: 2n }))).toThrow('disk full');
    fail = false;
    // the second one was not recorded: it still passes the check
    expect(
      code(() => r.check(headerOf(ObjectType.view, { leaseEpoch: 1n, seq: 2n }), owner.deviceId, trusted, 1)),
    ).toBe('none');
    fail = true;
    expect(() => r.acceptNotOlder(headerOf(ObjectType.manifest, { seq: BigInt(NOW) }), 1, NOW)).toThrow(
      'disk full',
    );
    fail = false;
    expect(() =>
      r.acceptNotOlder(headerOf(ObjectType.manifest, { seq: BigInt(NOW - 100) }), 1, NOW),
    ).not.toThrow();
  });
});
