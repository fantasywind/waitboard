// Requirements 23, 24 and 26: pairing from the agent side, the leave declaration, role limits.
import { describe, expect, it } from 'vitest';
import { base64urlEncode } from '../src/encoding';
import { join, restore } from '../src/enrollment';
import { codeOf } from '../src/errors';
import type { JoinApi } from '../src/enrollment';
import { MemoryKeyStore } from '../src/identity';
import {
  finishPairing,
  isRelayUrlAllowed,
  makeClaim,
  parsePairingLink,
  type PairingLink,
} from '../src/pairing';
import { isFresh, leaveMessage, signLeave, verifyLeave } from '../src/leave';
import type { Approval } from '../src/relayApi';
import {
  approvePairing,
  claimMeta,
  newPairingLink,
  pairingUrl,
  signApproval,
  verifyClaim,
} from '../src/testing';
import { genesisDigest } from '../src/vault';
import * as pkg from '../src/index';
import { NOW, RELAY, RELAY_BYTES, RELAY_TEXT, VAULT_KEY, seedIdentity } from './support';

const owner = seedIdentity(1);
const me = seedIdentity(3);
const code = (f: () => unknown): string => {
  try {
    f();
  } catch (e) {
    return codeOf(e);
  }
  return 'none';
};
const base = newPairingLink('https://relay.example', owner);
const url = (o: Partial<Record<string, string>> = {}): string => {
  const p: Record<string, string> = {
    v: '1',
    u: 'https://relay.example',
    p: base.pairingId,
    c: base.code,
    f: base.approverFingerprint,
    r: 'owner',
    ...o,
  };
  return `waitboard://pair?${Object.entries(p)
    .filter(([, v]) => v !== '')
    .map(([k, v]) => `${k}=${encodeURIComponent(v)}`)
    .join('&')}`;
};

describe('req 23: link', () => {
  it('parses a valid link and round-trips the one an owner shows', () => {
    expect(parsePairingLink(pairingUrl(base))).toEqual(base);
  });
  it.each([
    ['v is not 1', url({ v: '2' }), 'insecureRelayURL'],
    ['v is missing', url({ v: '' }), 'insecureRelayURL'],
    ['r is agent', url({ r: 'agent' }), 'approverNotOwner'],
    ['r is missing', url({ r: '' }), 'insecureRelayURL'],
    ['p is not 26 characters', url({ p: base.pairingId.slice(1) }), 'insecureRelayURL'],
    ['c has non-zero padding bits', url({ c: 'a'.repeat(25) + 'b' }), 'insecureRelayURL'],
    ['c is uppercase', url({ c: base.code.toUpperCase() }), 'insecureRelayURL'],
    ['relay is http on a public host', url({ u: 'http://relay.example' }), 'insecureRelayURL'],
    ['relay has credentials', url({ u: 'https://user:pw@relay.example' }), 'insecureRelayURL'],
    ['host is not pair', url().replace('//pair', '//other'), 'badLink'],
    ['scheme is not waitboard', url().replace('waitboard:', 'https:'), 'badLink'],
  ])('refuses a link where %s', (_n, text, expected) => {
    expect(code(() => parsePairingLink(text))).toBe(expected);
  });
  it('http is allowed for loopback, *.localhost and WB_ALLOW_HTTP_HOSTS only', () => {
    for (const ok of [
      'http://localhost:8787',
      'http://127.0.0.1',
      'http://[::1]:1',
      'http://a.localhost',
      'https://x.example',
    ])
      expect(isRelayUrlAllowed(ok)).toBe(true);
    for (const bad of [
      'http://example.com',
      'http://127.0.0.1.evil.com',
      'ftp://localhost',
      'https://u@x.example',
      'https://x\n.example',
      'localhost',
    ])
      expect(isRelayUrlAllowed(bad)).toBe(false);
    expect(isRelayUrlAllowed('http://relay.lan', ['relay.lan'])).toBe(true);
  });
});

describe('req 23: claim and result', () => {
  it('the claim carries a MAC under the pairing code and a self signature, and the metadata is sealed under HKDF(c, "wb/v1/pairmeta")', () => {
    const claim = makeClaim(base, me, 'agent-vm', { name: 'vm', model: 'x' });
    expect(verifyClaim(claim, base)).toEqual({ signPub: me.signPub, kxPub: me.kxPub });
    expect(claimMeta(claim, base)).toEqual({ name: 'vm', model: 'x' });
    const otherLink: PairingLink = { ...base, code: newPairingLink('https://relay.example', owner).code };
    expect(code(() => verifyClaim(claim, otherLink))).toBe('macMismatch');
    expect(claimMeta(claim, otherLink)).toBeNull();
    expect(code(() => verifyClaim({ ...claim, kind: 'mac' }, base))).toBe('macMismatch');
  });

  const approve = (
    o: Partial<Parameters<typeof approvePairing>[0]> = {},
  ): { approval: Approval; signature: string } =>
    approvePairing({
      link: base,
      claim: makeClaim(base, me, 'agent-vm', { name: 'a', model: 'b' }),
      approver: owner,
      relay: RELAY,
      vaultKey: VAULT_KEY,
      vaultEpoch: 1,
      vaultDigest: genesisDigest(RELAY_BYTES),
      role: 'agent',
      trusted: [owner.deviceId],
      trustedOwners: [owner.deviceId],
      revoked: [],
      ...o,
    });
  const finish = (a: Approval, sig: string, id = me, link = base): ReturnType<typeof finishPairing> =>
    finishPairing(link, id, a, sig, owner.signPub, owner.kxPub, RELAY);
  const resign = (a: Approval): { approval: Approval; signature: string } => ({
    approval: a,
    signature: signApproval(a, owner),
  });

  it('accepts a valid result, unwraps the vault key and takes the approver as issuer', () => {
    const { approval, signature } = approve();
    const r = finish(approval, signature);
    expect(r.vaultKey).toEqual(VAULT_KEY);
    expect(r.epoch).toBe(1);
    expect(r.issuer).toBe(owner.deviceId);
  });

  it('refuses a swapped approver key, a bad signature, another relay, another pairing, another device, a missing own wrap', () => {
    const { approval, signature } = approve();
    const evil = seedIdentity(9);
    expect(code(() => finishPairing(base, me, approval, signature, evil.signPub, evil.kxPub, RELAY))).toBe(
      'fingerprintMismatch',
    );
    expect(code(() => finish(approval, signature.slice(0, 5) + 'AAAA' + signature.slice(9)))).toBe(
      'badApprovalSignature',
    );
    expect(
      code(() =>
        finish(
          ...(Object.values(
            resign({ ...approval, relayId: base64urlEncode(new Uint8Array(16).fill(1)) }),
          ) as [Approval, string]),
        ),
      ),
    ).toBe('wrongRelay');
    expect(
      code(() =>
        finish(...(Object.values(resign({ ...approval, pairingId: 'x'.repeat(26) })) as [Approval, string])),
      ),
    ).toBe('wrongPairing');
    expect(code(() => finish(approval, signature, seedIdentity(4)))).toBe('wrongDevice');
    const noWrap = resign({ ...approval, wraps: [] });
    expect(code(() => finish(noWrap.approval, noWrap.signature))).toBe('wrongDevice');
  });

  it('requires revokedDeviceIds (canonical, without approver or self) and a vaultDigest that equals genesis for epoch 1', () => {
    const { approval } = approve();
    const without = { ...approval } as { -readonly [K in keyof Approval]: Approval[K] };
    delete without.revokedDeviceIds;
    const cases: Approval[] = [
      without,
      { ...approval, revokedDeviceIds: ['bad'] },
      { ...approval, revokedDeviceIds: [owner.deviceId] },
      { ...approval, revokedDeviceIds: [me.deviceId] },
      { ...approval, vaultDigest: undefined },
      { ...approval, vaultDigest: base64urlEncode(new Uint8Array(32)) },
      { ...approval, vaultDigest: base64urlEncode(new Uint8Array(31)) },
      { ...approval, vaultIssuer: 'bad' },
    ];
    for (const c of cases) {
      const s = resign(c);
      expect(code(() => finish(s.approval, s.signature))).toBe('missingRevocationState');
    }
  });

  it('refuses a wrap that is not 93 bytes and a wrap for another epoch', () => {
    const { approval } = approve();
    const short = resign({
      ...approval,
      wraps: [{ deviceId: me.deviceId, wrap: base64urlEncode(new Uint8Array(40)) }],
    });
    expect(code(() => finish(short.approval, short.signature))).toBe('badWrap');
    const wrongEpoch = resign({
      ...approval,
      vaultEpoch: 2,
      vaultDigest: base64urlEncode(new Uint8Array(32).fill(1)),
    });
    expect(code(() => finish(wrongEpoch.approval, wrongEpoch.signature))).toBe('wrongRecipient');
  });

  it('the owner side refuses to sign an approval without a chain digest after epoch 1', () => {
    expect(code(() => approve({ vaultEpoch: 2, vaultDigest: null }))).toBe('missingVaultDigest');
  });
});

describe('req 23: join (agent side)', () => {
  const makeApi = (script: Partial<JoinApi>): JoinApi => {
    const fail = (): Promise<never> => Promise.reject(new Error('unscripted'));
    return {
      clockOffsetMs: 0,
      info: fail,
      claimPairing: fail,
      pairingResult: fail,
      devices: fail,
      putMeta: () => Promise.resolve(),
      ...script,
    } as unknown as JoinApi;
  };
  const base2 = newPairingLink('https://relay.example', owner);
  const run = async (
    link: PairingLink,
    api: JoinApi,
    store = new MemoryKeyStore(),
  ): ReturnType<typeof join> =>
    join({
      link,
      kind: 'agent-vm',
      meta: { name: 'n', model: 'm' },
      store,
      connect: () => api,
      sleep: () => Promise.resolve(),
      timeoutMs: 1000,
      pollEveryMs: 1,
      now: () => 0,
    });

  it('refuses a link whose approver is not an owner or whose URL is not allowed, before any request', async () => {
    const api = makeApi({});
    await expect(run({ ...base2, approverRole: 'agent' }, api)).rejects.toThrow(/approverNotOwner/);
    await expect(run({ ...base2, relayURL: 'http://example.com' }, api)).rejects.toThrow(/insecureRelayURL/);
  });

  it('claims, waits, verifies, installs the vault key, seeds trust from the signed approval and stores the config', async () => {
    const store = new MemoryKeyStore();
    let claimed = false;
    let polls = 0;
    const joiner = seedIdentity(3);
    store.write('signKey', joiner.signKey);
    store.write('kxKey', joiner.kxKey);
    const api = makeApi({
      info: () => Promise.resolve({ protocols: [1], initialized: true, relayId: RELAY_TEXT }),
      claimPairing: () => ((claimed = true), Promise.resolve()),
      pairingResult: () => {
        polls++;
        if (polls < 2) return Promise.resolve(null);
        const a = approvePairing({
          link: base2,
          claim: makeClaim(base2, joiner, 'agent-vm', { name: 'n', model: 'm' }),
          approver: owner,
          relay: RELAY,
          vaultKey: VAULT_KEY,
          vaultEpoch: 1,
          vaultDigest: genesisDigest(RELAY_BYTES),
          role: 'agent',
          trusted: [owner.deviceId],
          trustedOwners: [owner.deviceId],
          revoked: [seedIdentity(7).deviceId],
        });
        return Promise.resolve({
          approval: a.approval,
          approvalSig: a.signature,
          approverSignPub: base64urlEncode(owner.signPub),
          approverKxPub: base64urlEncode(owner.kxPub),
        });
      },
    });
    const e = await run(base2, api, store);
    expect(claimed).toBe(true);
    expect(polls).toBe(2);
    expect(e.keyring.currentKey).toEqual(VAULT_KEY);
    expect(e.session.trustedDevices.has(owner.deviceId)).toBe(true);
    expect(e.session.isTrustedOwner(owner.deviceId)).toBe(true);
    expect(e.session.chainRevoked.has(seedIdentity(7).deviceId)).toBe(true);
    expect(JSON.parse(new TextDecoder().decode(store.read('config') ?? new Uint8Array()))).toMatchObject({
      relayId: RELAY_TEXT,
      role: 'agent',
      kind: 'agent-vm',
    });
    // a restart: the stored enrollment comes back as a session over the same identity, trust and vault key
    const back = restore(store, { connect: () => api });
    expect(back?.session.deviceId).toBe(e.session.deviceId);
    expect(back?.session.isTrustedOwner(owner.deviceId)).toBe(true);
    expect(back?.session.keyring.currentKey).toEqual(VAULT_KEY);
    expect(restore(new MemoryKeyStore(), { connect: () => api })).toBeNull();
  });

  it('a relay that is not initialized, speaks another protocol, or never answers stops the join', async () => {
    await expect(
      run(
        base2,
        makeApi({ info: () => Promise.resolve({ protocols: [2], initialized: true, relayId: RELAY_TEXT }) }),
      ),
    ).rejects.toThrow(/protocolUnsupported/);
    await expect(
      run(base2, makeApi({ info: () => Promise.resolve({ protocols: [1], initialized: false }) })),
    ).rejects.toThrow(/notInitialized/);
    await expect(
      run(
        base2,
        makeApi({ info: () => Promise.resolve({ protocols: [1], initialized: true, relayId: 'short' }) }),
      ),
    ).rejects.toThrow(/notInitialized/);
    let t = 0;
    const never = makeApi({
      info: () => Promise.resolve({ protocols: [1], initialized: true, relayId: RELAY_TEXT }),
      claimPairing: () => Promise.resolve(),
      pairingResult: () => Promise.resolve(null),
    });
    await expect(
      join({
        link: base2,
        kind: 'agent-vm',
        meta: { name: 'n', model: 'm' },
        store: new MemoryKeyStore(),
        connect: () => never,
        sleep: () => Promise.resolve(),
        timeoutMs: 5,
        pollEveryMs: 1,
        now: () => t++,
      }),
    ).rejects.toThrow(/timedOut/);
  });
});

describe('req 24: leave', () => {
  it('signs "WBLEAVE1" || relayId || deviceId || u32be(epoch) || u64be(ms)', () => {
    const m = leaveMessage(RELAY_BYTES, me.deviceIdBytes, 2, 1_800_000_000_000);
    expect(new TextDecoder().decode(m.subarray(0, 8))).toBe('WBLEAVE1');
    expect(m).toHaveLength(8 + 16 + 16 + 4 + 8);
    const leave = signLeave(me, RELAY_BYTES, 2, NOW);
    expect(leave).toMatchObject({ vaultEpoch: 2, timestamp: NOW });
    expect(verifyLeave(leave, me.deviceId, me.signPub, me.kxPub, RELAY_BYTES, NOW)).toBe(true);
  });
  it('cannot be moved to another relay, device or epoch, nor forged by another key', () => {
    const leave = signLeave(me, RELAY_BYTES, 2, NOW);
    expect(verifyLeave(leave, me.deviceId, me.signPub, me.kxPub, new Uint8Array(16).fill(1), NOW)).toBe(
      false,
    );
    expect(
      verifyLeave({ ...leave, vaultEpoch: 1 }, me.deviceId, me.signPub, me.kxPub, RELAY_BYTES, NOW),
    ).toBe(false);
    const other = seedIdentity(4);
    expect(verifyLeave(leave, other.deviceId, other.signPub, other.kxPub, RELAY_BYTES, NOW)).toBe(false);
    expect(verifyLeave(leave, me.deviceId, other.signPub, other.kxPub, RELAY_BYTES, NOW)).toBe(false);
    expect(verifyLeave({ ...leave, timestamp: 5 }, me.deviceId, me.signPub, me.kxPub, RELAY_BYTES, NOW)).toBe(
      false,
    );
  });
  it('is fresh for 7 days', () => {
    const leave = signLeave(me, RELAY_BYTES, 1, NOW);
    expect(isFresh(leave, NOW + 7 * 86_400_000)).toBe(true);
    expect(isFresh(leave, NOW + 7 * 86_400_000 + 1)).toBe(false);
  });
});

describe('req 26: role limits', () => {
  it('the package exposes nothing that approves, rotates, revokes or sets up a relay (that half lives in testing.ts only)', () => {
    const names = Object.keys(pkg);
    for (const banned of [
      'approvePairing',
      'rotateVault',
      'revokeDevice',
      'setUp',
      'setup',
      'verifyClaim',
      'newPairingLink',
      'completePendingRotation',
      'confirmRevocation',
      'prepareToApprove',
    ]) {
      expect(names).not.toContain(banned);
    }
  });
  it('a session has no owner methods', () => {
    const s = pkg.RelaySession.prototype as unknown as Record<string, unknown>;
    for (const banned of [
      'prepareToApprove',
      'completePendingRotation',
      'confirmRevocation',
      'rotate',
      'carrySharedPrefs',
    ])
      expect(s[banned]).toBeUndefined();
  });
});
