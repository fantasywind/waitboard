// Requirements 18 and 19: the keyring, wrap acceptance, the chain and the owner attestation.
import { describe, expect, it } from 'vitest';
import { base64urlEncode } from '../src/encoding';
import { refreshVaultKey } from '../src/enrollment';
import { codeOf } from '../src/errors';
import { MemoryKeyStore, type DeviceIdentity, type KeyStore } from '../src/identity';
import { RelayApiError, type DeviceRecord, type VaultWrapReply } from '../src/relayApi';
import { deviceRecord, rotateVault, wrapReplyOf } from '../src/testing';
import { VaultKeyring, WRAP_SIZE, genesisDigest, openWrap, sealWrap, unwrap } from '../src/vault';
import { loadTrustRecord } from '../src/trust';
import { admit, makeWorld, RELAY_BYTES, RELAY_TEXT, VAULT_KEY, seedIdentity, type World } from './support';

const failing = (inner: MemoryKeyStore, pred: (name: string) => boolean): KeyStore => ({
  read: (n) => inner.read(n),
  write: (n, d) => {
    if (pred(n)) throw new Error('disk full');
    inner.write(n, d);
  },
  remove: (n) => inner.remove(n),
  names: () => inner.names(),
});

describe('req 18: keyring', () => {
  it('holds only the current epoch: installing a newer one forgets the old key and the store is written before the pointer', () => {
    const store = new MemoryKeyStore();
    const ring = new VaultKeyring(store);
    ring.install(new Uint8Array(32).fill(1), 1);
    ring.install(new Uint8Array(32).fill(2), 2, new Uint8Array(32), seedIdentity(1).deviceId);
    expect(ring.keyFor(1)).toBeNull();
    expect(ring.keyFor(2)).toEqual(new Uint8Array(32).fill(2));
    expect(store.names().filter((n) => n.startsWith('vault.key.'))).toEqual(['vault.key.2']);
    expect(ring.issuer).toBe(seedIdentity(1).deviceId);
    expect(new VaultKeyring(store).epoch).toBe(2);
  });
  it('never goes back to an older epoch', () => {
    const ring = new VaultKeyring(new MemoryKeyStore());
    ring.install(new Uint8Array(32).fill(2), 2);
    ring.install(new Uint8Array(32).fill(1), 1);
    expect(ring.epoch).toBe(2);
  });
  it('a failed write leaves the keyring unchanged and the epoch pointer unwritten', () => {
    const inner = new MemoryKeyStore();
    const ring = new VaultKeyring(failing(inner, (n) => n === 'vault.current'));
    expect(() => ring.install(new Uint8Array(32).fill(1), 1)).toThrow('disk full');
    expect(ring.hasKey).toBe(false);
    expect(ring.epoch).toBe(0);
    const ring2 = new VaultKeyring(inner);
    expect(ring2.hasKey).toBe(false);
  });
  it('a restart drops every other epoch key a crash left behind', () => {
    const store = new MemoryKeyStore();
    new VaultKeyring(store).install(new Uint8Array(32).fill(1), 1);
    store.write('vault.key.7', new Uint8Array(32));
    new VaultKeyring(store);
    expect(store.names()).not.toContain('vault.key.7');
  });
});

describe('req 19: wrap', () => {
  it('is exactly 93 bytes and opens only for its recipient, epoch and relay', () => {
    const me = seedIdentity(3);
    const w = sealWrap(VAULT_KEY, me.kxPub, me.deviceIdBytes, 2, RELAY_BYTES);
    expect(w).toHaveLength(WRAP_SIZE);
    expect(unwrap(w, me, RELAY_BYTES, 2)).toEqual(VAULT_KEY);
    for (const [id, relay, epoch] of [
      [seedIdentity(4), RELAY_BYTES, 2],
      [me, new Uint8Array(16).fill(1), 2],
      [me, RELAY_BYTES, 3],
    ] as const) {
      expect(() => openWrap(w, id, relay, epoch)).toThrow();
    }
    expect(() => unwrap(w.subarray(0, 92), me, RELAY_BYTES, 2)).toThrow(/badWrap/);
    expect(() => unwrap(Uint8Array.from([...w, 0]), me, RELAY_BYTES, 2)).toThrow(/badWrap/);
  });
});

interface Setup {
  readonly w: World;
  readonly records: DeviceRecord[];
}

/** An agent world where the relay is at epoch 2 and shows both devices. */
function setup(): Setup {
  const w = makeWorld();
  const a = admit(w.owner, w.agent, 'agent-vm', 'agent');
  const records = [deviceRecord(w.owner, 'mac', 'owner'), a.record];
  return { w, records };
}

const serve = (
  w: World,
  epoch: number,
  records: DeviceRecord[],
  wraps: Record<number, VaultWrapReply>,
): void => {
  Object.assign(w.api, {
    devices: () => Promise.resolve({ vaultEpoch: epoch, devices: records }),
    vaultWrap: (e: number | null) => {
      const r = wraps[e ?? -1];
      return r === undefined
        ? Promise.reject(new RelayApiError('http', 404, 'not_found'))
        : Promise.resolve(r);
    },
  });
};

const rotation = (
  w: World,
  o: {
    signer?: DeviceIdentity;
    revoked?: string | null;
    revokedSet?: string[];
    prev?: Uint8Array;
    epoch?: number;
  } = {},
): ReturnType<typeof rotateVault> =>
  rotateVault(
    o.epoch ?? 1,
    o.prev ?? genesisDigest(RELAY_BYTES),
    [{ deviceId: w.agent.deviceId, kxPub: w.agent.kxPub }],
    RELAY_BYTES,
    o.signer ?? w.owner,
    o.revoked ?? null,
    o.revokedSet ?? [],
  );

const accepted = async (w: World): Promise<string> => {
  try {
    await refreshVaultKey(w.session);
    return 'accepted';
  } catch (e) {
    return codeOf(e) === 'other' ? (e instanceof RelayApiError ? `api:${e.relayCode}` : 'other') : codeOf(e);
  }
};

describe('req 19: refreshVaultKey', () => {
  it('installs the next epoch signed by a trusted owner, with the chain digest and issuer', async () => {
    const { w, records } = setup();
    const r = rotation(w, { revoked: seedIdentity(6).deviceId });
    serve(w, 2, records, { 2: wrapReplyOf(r.rotation, w.agent.deviceId) });
    expect(await accepted(w)).toBe('accepted');
    expect(w.keyring.epoch).toBe(2);
    expect(w.keyring.currentKey).toEqual(r.key);
    expect(w.keyring.digest).toEqual(r.digest);
    expect(w.keyring.issuer).toBe(w.owner.deviceId);
    expect(w.session.chainRevoked.has(seedIdentity(6).deviceId)).toBe(true);
    // persisted before use: a restart still knows
    expect(loadTrustRecord(w.store, RELAY_TEXT, w.agent.deviceId)?.revoked).toContain(
      seedIdentity(6).deviceId,
    );
  });

  it('catches up one epoch at a time', async () => {
    const { w, records } = setup();
    const r2 = rotation(w);
    const r3 = rotateVault(
      2,
      r2.digest,
      [{ deviceId: w.agent.deviceId, kxPub: w.agent.kxPub }],
      RELAY_BYTES,
      w.owner,
    );
    serve(w, 3, records, {
      2: wrapReplyOf(r2.rotation, w.agent.deviceId),
      3: wrapReplyOf(r3.rotation, w.agent.deviceId),
    });
    expect(await accepted(w)).toBe('accepted');
    expect(w.keyring.epoch).toBe(3);
    expect(w.keyring.currentKey).toEqual(r3.key);
  });

  it('does nothing when the relay is at the epoch this device holds', async () => {
    const { w, records } = setup();
    serve(w, 1, records, {});
    expect(await accepted(w)).toBe('accepted');
    expect(w.keyring.epoch).toBe(1);
    expect(w.session.missedRotation).toBe(false);
  });

  it('refuses a wrap that skips an epoch (the relay answers epoch 3 when 2 was asked)', async () => {
    const { w, records } = setup();
    const r2 = rotation(w);
    const r3 = rotateVault(
      2,
      r2.digest,
      [{ deviceId: w.agent.deviceId, kxPub: w.agent.kxPub }],
      RELAY_BYTES,
      w.owner,
    );
    serve(w, 3, records, { 2: wrapReplyOf(r3.rotation, w.agent.deviceId) });
    expect(await accepted(w)).toBe('unattested');
    expect(w.keyring.epoch).toBe(1);
  });

  it.each([
    ['a signer that is not an owner', (w: World) => rotation(w, { signer: w.agent })],
    ['a signer that is not trusted at all', () => undefined],
    [
      'a forked chain (prev is not the stored digest)',
      (w: World) => rotation(w, { prev: new Uint8Array(32).fill(9) }),
    ],
    ['a signer the rotation itself revokes', (w: World) => rotation(w, { revoked: w.owner.deviceId })],
    [
      'a signer listed in the chain revokedSet',
      (w: World) => rotation(w, { revoked: seedIdentity(6).deviceId, revokedSet: [w.owner.deviceId] }),
    ],
  ])('refuses %s', async (_name, make) => {
    const { w, records } = setup();
    const r = make(w) ?? rotation(w, { signer: seedIdentity(9) });
    serve(w, 2, records, { 2: wrapReplyOf(r.rotation, w.agent.deviceId) });
    expect(await accepted(w)).toBe('unattested');
    expect(w.keyring.epoch).toBe(1);
  });

  it('refuses a signer already in chainRevoked', async () => {
    const { w, records } = setup();
    w.session.markRevokedAll([w.owner.deviceId]);
    const r = rotation(w);
    serve(w, 2, records, { 2: wrapReplyOf(r.rotation, w.agent.deviceId) });
    expect(await accepted(w)).toBe('unattested');
  });

  it('refuses a rotation whose revokedSet hides the revoked id, or has a non-canonical id', async () => {
    const { w, records } = setup();
    const r = rotation(w, { revoked: seedIdentity(6).deviceId });
    const reply = wrapReplyOf(r.rotation, w.agent.deviceId);
    serve(w, 2, records, { 2: { ...reply, chain: { prev: reply.chain?.prev ?? '', revokedSet: [] } } });
    expect(await accepted(w)).toBe('unattested');
    serve(w, 2, records, {
      2: {
        ...reply,
        chain: {
          prev: reply.chain?.prev ?? '',
          revokedSet: [...(reply.chain?.revokedSet ?? []), 'NOT-AN-ID'],
        },
      },
    });
    expect(await accepted(w)).toBe('unattested');
  });

  it('refuses a tampered wrap, another recipient, a bad signature and a missing chain, signer or signature', async () => {
    const { w, records } = setup();
    const r = rotation(w);
    const reply = wrapReplyOf(r.rotation, w.agent.deviceId);
    const flip = (s: string): string => s.slice(0, 10) + (s[10] === 'A' ? 'B' : 'A') + s.slice(11);
    const cases: VaultWrapReply[] = [
      { ...reply, wrap: flip(reply.wrap) },
      { ...reply, sig: flip(reply.sig ?? '') },
      { epoch: 2, wrap: reply.wrap },
      { ...reply, signer: undefined },
      { ...reply, sig: undefined },
      { ...reply, chain: undefined },
      {
        ...reply,
        wrap: base64urlEncode(
          sealWrap(r.key, seedIdentity(4).kxPub, seedIdentity(4).deviceIdBytes, 2, RELAY_BYTES),
        ),
      },
    ];
    for (const c of cases) {
      serve(w, 2, records, { 2: c });
      expect(await accepted(w)).toBe('unattested');
    }
    expect(w.keyring.epoch).toBe(1);
  });

  it('refuses a signer whose listed keys do not hash to its id', async () => {
    const { w, records } = setup();
    const r = rotation(w);
    const lying = records.map((d) =>
      d.deviceId === w.owner.deviceId ? { ...d, kxPub: base64urlEncode(seedIdentity(7).kxPub) } : d,
    );
    serve(w, 2, lying, { 2: wrapReplyOf(r.rotation, w.agent.deviceId) });
    expect(await accepted(w)).toBe('unattested');
  });

  it('a relay with no wrap for this device marks the rotation missed and the error propagates', async () => {
    const { w, records } = setup();
    serve(w, 2, records, {});
    expect(await accepted(w)).toBe('api:not_found');
    expect(w.session.missedRotation).toBe(true);
  });

  it('a vault epoch beyond UInt32 is a malformed reply', async () => {
    const { w, records } = setup();
    serve(w, 2 ** 33, records, {});
    expect(await accepted(w)).toBe('api:null');
  });

  it('the revokedSet with its subtrees is persisted before the key is installed (a failed install keeps both)', async () => {
    const { w, records } = setup();
    const child = seedIdentity(6);
    const kid = admit(w.owner, child, 'mac', 'owner');
    const grand = seedIdentity(7);
    const grandAdmitted = admit(child, grand, 'agent-vm', 'agent', [child.deviceId]);
    const r = rotation(w, { revoked: seedIdentity(6).deviceId });
    const all = [...records, kid.record, grandAdmitted.record];
    const inner = new MemoryKeyStore();
    for (const n of w.store.names()) inner.write(n, w.store.read(n) ?? new Uint8Array());
    const flaky = failing(inner, (n) => n === 'vault.current');
    const ring = new VaultKeyring(flaky);
    Object.assign(w.session, { keyring: ring });
    serve(w, 2, all, { 2: wrapReplyOf(r.rotation, w.agent.deviceId) });
    await expect(refreshVaultKey(w.session)).rejects.toThrow('disk full');
    expect(ring.epoch).toBe(1);
    expect(w.session.chainRevoked.has(child.deviceId)).toBe(true);
    // the device that was trusted only through the revoked one goes with it
    expect(w.session.chainRevoked.has(grand.deviceId)).toBe(true);
    expect(loadTrustRecord(w.store, RELAY_TEXT, w.agent.deviceId)?.revoked).toEqual(
      expect.arrayContaining([child.deviceId, grand.deviceId]),
    );
  });
});
