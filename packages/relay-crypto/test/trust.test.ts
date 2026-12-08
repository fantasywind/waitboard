// Requirements 20, 21, 22: the trust chain, chainRevoked vs relayFlagged, the trust record.
import { describe, expect, it } from 'vitest';
import { base64urlEncode } from '../src/encoding';
import { codeOf } from '../src/errors';
import { MemoryKeyStore, type DeviceRole } from '../src/identity';
import type { DeviceRecord } from '../src/relayApi';
import { RelaySession } from '../src/session';
import { deviceRecord, signApproval } from '../src/testing';
import {
  TRUST_RECORD_NAME,
  TrustChain,
  loadTrustRecord,
  saveTrustRecord,
  TRUST_RECORD_VERSION,
} from '../src/trust';
import { RELAY_TEXT, admit, makeWorld, seedIdentity } from './support';

const owner = seedIdentity(1);
const A = seedIdentity(3);
const B = seedIdentity(4);
const C = seedIdentity(5);
const chain = (revoked: string[] = []): TrustChain =>
  new TrustChain(new Map<string, DeviceRole>([[owner.deviceId, 'owner']]), RELAY_TEXT, revoked);
const ownerRec = deviceRecord(owner, 'mac', 'owner');

describe('req 20: trust chain', () => {
  it('trust propagates from a trusted owner to the devices it approved, and on through owners it approved', () => {
    const t = chain();
    const a = admit(owner, A, 'mac', 'owner');
    const b = admit(A, B, 'agent-vm', 'agent', [A.deviceId]);
    t.update([ownerRec, a.record, b.record]);
    expect([...t.trusted].sort()).toEqual([owner.deviceId, A.deviceId, B.deviceId].sort());
    expect(t.isOwner(A.deviceId)).toBe(true);
    expect(t.isOwner(B.deviceId)).toBe(false);
  });

  it('a record whose approval is null (as the relay lists the setup device) is just unapproved, never a TypeError', () => {
    const t = chain();
    const nulled = {
      ...admit(owner, A, 'mac', 'owner').record,
      approval: null,
      approvalSig: null,
    } as unknown as DeviceRecord;
    expect(() => t.update([ownerRec, nulled])).not.toThrow();
    expect([...t.trusted]).toEqual([owner.deviceId]);
  });

  it('an agent cannot vouch for anyone: a device it approved stays untrusted', () => {
    const t = chain();
    const a = admit(owner, A, 'agent-vm', 'agent');
    const b = admit(A, B, 'agent-vm', 'agent', [A.deviceId]);
    t.update([ownerRec, a.record, b.record]);
    expect(t.trusted.has(A.deviceId)).toBe(true);
    expect(t.trusted.has(B.deviceId)).toBe(false);
  });

  it('never trusts backwards: a forged "evil approved the trusted owner" edge adds nothing and removes nothing', () => {
    const t = chain();
    const forged = admit(C, owner, 'mac', 'owner', [C.deviceId]);
    const evil = deviceRecord(C, 'mac', 'owner');
    t.update([
      evil,
      { ...ownerRec, approval: forged.approval, approvalSig: forged.signature, approvedBy: C.deviceId },
    ]);
    expect(t.trusted.has(C.deviceId)).toBe(false);
    expect(t.trusted.has(owner.deviceId)).toBe(true);
  });

  it("ignores the relay's own role claim: an agent listed as owner stays an agent", () => {
    const t = chain();
    const a = admit(owner, A, 'agent-vm', 'agent');
    t.update([ownerRec, { ...a.record, role: 'owner' }]);
    expect(t.isOwner(A.deviceId)).toBe(false);
    // and a signed owner role is only honoured when the signature says so
    const b = admit(owner, B, 'mac', 'owner');
    t.update([ownerRec, { ...b.record, role: 'agent' }]);
    expect(t.isOwner(B.deviceId)).toBe(true);
  });

  it('a device id listed twice is ignored entirely, and a missing approval leaves the device untrusted', () => {
    const t = chain();
    const a = admit(owner, A, 'mac', 'owner');
    t.update([ownerRec, a.record, { ...a.record }]);
    expect(t.trusted.has(A.deviceId)).toBe(false);
    t.update([ownerRec, { ...a.record, approval: undefined, approvalSig: undefined }]);
    expect(t.trusted.has(A.deviceId)).toBe(false);
  });

  it('an approval must name this relay, agree with the record kind, carry a valid signature and the record keys', () => {
    const a = admit(owner, A, 'mac', 'owner');
    const t1 = chain();
    t1.update([ownerRec, { ...a.record, kind: 'ios' }]);
    expect(t1.trusted.has(A.deviceId)).toBe(false);
    const other = { ...a.approval, relayId: base64urlEncode(new Uint8Array(16).fill(1)) };
    const t2 = chain();
    t2.update([ownerRec, { ...a.record, approval: other, approvalSig: signApproval(other, owner) }]);
    expect(t2.trusted.has(A.deviceId)).toBe(false);
    const t3 = chain();
    t3.update([
      ownerRec,
      { ...a.record, approvalSig: a.signature.slice(0, 5) + 'AAAA' + a.signature.slice(9) },
    ]);
    expect(t3.trusted.has(A.deviceId)).toBe(false);
    const t4 = chain();
    t4.update([ownerRec, { ...a.record, kxPub: base64urlEncode(B.kxPub) }]);
    expect(t4.trusted.has(A.deviceId)).toBe(false);
  });

  it('refuses non-canonical ids in seeds and lists', () => {
    const t = new TrustChain(new Map<string, DeviceRole>([['NOT-AN-ID', 'owner']]), RELAY_TEXT);
    expect(t.trusted.size).toBe(0);
    const a = admit(owner, A, 'mac', 'owner');
    const c = chain();
    c.update([ownerRec, { ...a.record, deviceId: 'zz' }]);
    expect(c.trusted.size).toBe(1);
  });
});

describe('req 21: chainRevoked vs relayFlagged', () => {
  const list = (flagged: string[] = []): DeviceRecord[] => {
    const a = admit(owner, A, 'mac', 'owner');
    const b = admit(A, B, 'agent-vm', 'agent', [A.deviceId]);
    return [ownerRec, a.record, b.record].map((d) =>
      flagged.includes(d.deviceId) ? { ...d, revoked: true } : d,
    );
  };

  it('a device the relay flags (and its subtree) is untrusted only while the relay says so, and is never stored', () => {
    const t = chain();
    t.update(list([A.deviceId]));
    expect(t.trusted.has(A.deviceId)).toBe(false);
    expect(t.trusted.has(B.deviceId)).toBe(false);
    expect([...t.relayFlagged]).toEqual([A.deviceId]);
    expect(t.chainRevoked.size).toBe(0);
    t.update(list());
    expect(t.trusted.has(A.deviceId)).toBe(true);
    expect(t.trusted.has(B.deviceId)).toBe(true);
    expect(t.relayFlagged.size).toBe(0);
  });

  it('chainRevoked only grows (from the chain or own revocations) and a revoked id stays out whatever the list says', () => {
    const t = chain();
    t.update(list());
    t.markRevoked([A.deviceId]);
    t.update(list());
    expect(t.trusted.has(A.deviceId)).toBe(false);
    expect(t.trusted.has(B.deviceId)).toBe(false);
    expect(t.chainRevoked.has(A.deviceId)).toBe(true);
    // flagging an id that is already chain-revoked does not move it into relayFlagged
    t.update(list([A.deviceId]));
    expect(t.relayFlagged.has(A.deviceId)).toBe(false);
    // a revoked seed never becomes trusted
    expect(chain([owner.deviceId]).trusted.has(owner.deviceId)).toBe(false);
  });
});

describe('req 22: trust record', () => {
  const rec = {
    version: TRUST_RECORD_VERSION,
    relayId: RELAY_TEXT,
    deviceId: A.deviceId,
    seeds: { [owner.deviceId]: 'owner' as const },
    revoked: [] as string[],
  };
  const write = (data: string | object): MemoryKeyStore => {
    const s = new MemoryKeyStore();
    s.write(
      TRUST_RECORD_NAME,
      new TextEncoder().encode(typeof data === 'string' ? data : JSON.stringify(data)),
    );
    return s;
  };
  const code = (f: () => unknown): string => {
    try {
      f();
    } catch (e) {
      return codeOf(e);
    }
    return 'none';
  };

  it('is one record bound to the relay and the device; nothing stored reads as null', () => {
    const s = new MemoryKeyStore();
    expect(loadTrustRecord(s, RELAY_TEXT, A.deviceId)).toBeNull();
    saveTrustRecord(s, rec);
    expect(loadTrustRecord(s, RELAY_TEXT, A.deviceId)).toEqual(rec);
    expect(code(() => loadTrustRecord(s, 'other', A.deviceId))).toBe('trustRecordMismatch');
    expect(code(() => loadTrustRecord(s, RELAY_TEXT, B.deviceId))).toBe('trustRecordMismatch');
  });

  it('unreadable or of another format stops the session', () => {
    expect(code(() => loadTrustRecord(write('{nope'), RELAY_TEXT, A.deviceId))).toBe('corruptTrustRecord');
    expect(code(() => loadTrustRecord(write({ ...rec, version: 1 }), RELAY_TEXT, A.deviceId))).toBe(
      'legacyTrustRecord',
    );
    expect(code(() => loadTrustRecord(write({ [owner.deviceId]: 'owner' }), RELAY_TEXT, A.deviceId))).toBe(
      'legacyTrustRecord',
    );
    expect(
      code(() => loadTrustRecord(write({ ...rec, seeds: { x: 'admin' } }), RELAY_TEXT, A.deviceId)),
    ).toBe('corruptTrustRecord');
    const legacy = write(rec);
    legacy.write('localRevoked', new Uint8Array(1));
    expect(code(() => loadTrustRecord(legacy, RELAY_TEXT, A.deviceId))).toBe('legacyTrustRecord');
  });

  it('every KeyStore error propagates', () => {
    const boom = {
      read: (): never => {
        throw new Error('keychain locked');
      },
      write: (): void => undefined,
      remove: (): void => undefined,
      names: (): string[] => [],
    };
    expect(() => loadTrustRecord(boom, RELAY_TEXT, A.deviceId)).toThrow('keychain locked');
    const w = makeWorld();
    expect(() => w.session.markRevokedAll([owner.deviceId])).not.toThrow();
    expect(() => w.session.markRevokedAll(['bad'])).toThrow(/unattested/);
  });

  it('the session writes only roots and the chain revoked set, and a stored record wins over what the caller passes', () => {
    const w = makeWorld();
    w.session.markRevokedAll([B.deviceId]);
    const stored = loadTrustRecord(w.store, RELAY_TEXT, w.agent.deviceId);
    expect(stored?.revoked).toEqual([B.deviceId]);
    expect(Object.keys(stored?.seeds ?? {}).sort()).toEqual([owner.deviceId, w.agent.deviceId].sort());
    // a restart that is handed the owner as a root again does not take the revocation back
    w.session.markRevokedAll([owner.deviceId]);
    const again = new RelaySession({
      config: w.config,
      identity: w.agent,
      keyring: w.keyring,
      api: w.api,
      store: w.store,
      trustedSeeds: new Map([[owner.deviceId, 'owner']]),
    });
    expect(again.trustedDevices.has(owner.deviceId)).toBe(false);
    expect(again.chainRevoked.has(owner.deviceId)).toBe(true);
  });
});
