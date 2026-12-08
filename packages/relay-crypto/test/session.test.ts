// Requirements 7, 9-11, 14, 17 through the session: views, handoffs, events, waits, manifests, meta.
import { describe, expect, it } from 'vitest';
import { base64urlEncode, utf8 } from '../src/encoding';
import { ObjectType, parseHeader, sealEnvelope } from '../src/envelope';
import { codeOf } from '../src/errors';
import type { DeviceRecord, EventPost, HandoffRef, StoredManifest, StoredWait } from '../src/relayApi';
import {
  MAX_EVENTS_PER_POST,
  PREFS_ACCEPTED_NAME,
  RelayObjectId,
  comparePrefsStamp,
  eventId,
  jsonCodec,
  parsePrefsStamp,
  type PrefsStamp,
} from '../src/session';
import { NOW, RELAY_BYTES, VAULT_KEY, makeOwnerSession, makeWorld, seedIdentity } from './support';

const code = async (f: () => unknown): Promise<string> => {
  try {
    await f();
  } catch (e) {
    return codeOf(e);
  }
  return 'none';
};

describe('views (req 7, 9, 10, 11)', () => {
  it('an owner view is accepted by an agent whose holder is that owner, once', async () => {
    const w = makeWorld();
    const owner = makeOwnerSession(w);
    const posted: { viewEnv?: string }[] = [];
    (owner.api as unknown as { postView: (v: { viewEnv?: string }) => Promise<void> }).postView = (v) => {
      posted.push(v);
      return Promise.resolve();
    };
    await owner.publishView({ n: 1 }, 5, NOW);
    const data = Uint8Array.from(Buffer.from(posted[0]?.viewEnv ?? '', 'base64url'));
    const got = w.session.acceptView<{ n: number }>(data, NOW, w.owner.deviceId);
    expect(got?.view).toEqual({ n: 1 });
    expect(() => w.session.acceptView(data, NOW, w.owner.deviceId)).toThrow(/staleSequence/);
  });

  it('refuses a view from a device that is not the current holder or not trusted', async () => {
    const w = makeWorld();
    const owner = makeOwnerSession(w);
    const env = owner.seal({ n: 1 }, ObjectType.view, RelayObjectId.view, 1, 1);
    expect(() => w.session.acceptView(env, NOW, w.agent.deviceId)).toThrow(/notHolder/);
    const stranger = seedIdentity(9);
    const forged = sealEnvelope({
      plaintext: jsonCodec.encode({ n: 1 }, 1),
      type: ObjectType.view,
      vaultEpoch: 1,
      vaultKey: VAULT_KEY,
      leaseEpoch: 1n,
      seq: 1n,
      sender: stranger.deviceIdBytes,
      createdAtMs: NOW,
      context: { relayId: RELAY_BYTES, objectId: 'view' },
    });
    expect(() => w.session.acceptView(forged, NOW, stranger.deviceId)).toThrow(/untrustedSender/);
  });

  it('refuses a view sealed more than 120 s ahead (plus the 60 s the relay offset may move it) and one before 2020', () => {
    const w = makeWorld({}, {});
    const owner = makeOwnerSession(w);
    const ahead = (ms: number, seq: bigint): Uint8Array =>
      sealEnvelope({
        plaintext: jsonCodec.encode({}, 1),
        type: ObjectType.view,
        vaultEpoch: 1,
        vaultKey: VAULT_KEY,
        leaseEpoch: 1n,
        seq,
        sender: w.owner.deviceIdBytes,
        createdAtMs: ms,
        context: { relayId: RELAY_BYTES, objectId: 'view' },
      });
    expect(owner.deviceId).toBe(w.owner.deviceId);
    expect(() => w.session.acceptView(ahead(NOW + 121_000, 1n), NOW, w.owner.deviceId)).toThrow(
      /futureDated/,
    );
    expect(() => w.session.acceptView(ahead(1_000_000, 2n), NOW, w.owner.deviceId)).toThrow(/futureDated/);
    expect(w.session.acceptView(ahead(NOW + 119_000, 3n), NOW, w.owner.deviceId)).not.toBeNull();
  });

  it('a holder posts a full envelope first, bare unchanged posts after, and a full one again after the 60 s keep-alive', async () => {
    const posts: { unchanged?: boolean; viewEnv?: string; polledAt: number }[] = [];
    const w = makeWorld({ postView: (v) => (posts.push(v), Promise.resolve()) });
    expect(await w.session.publishView({ a: 1 }, 4, NOW)).toBe(true);
    expect(await w.session.publishView({ a: 1 }, 4, NOW + 5_000)).toBe(false);
    expect(await w.session.publishView({ a: 2 }, 4, NOW + 6_000)).toBe(true);
    expect(await w.session.publishView({ a: 2 }, 4, NOW + 7_000)).toBe(false);
    expect(await w.session.publishView({ a: 2 }, 4, NOW + 6_000 + 60_000)).toBe(true);
    expect(posts.map((p) => p.unchanged === true)).toEqual([false, true, false, true, false]);
    expect(posts[1]?.viewEnv).toBeUndefined();
  });

  it('seals with the relay offset limited to 60 s however large the relay claims it is', async () => {
    const posts: { viewEnv?: string }[] = [];
    const w = makeWorld({ clockOffsetMs: 10 ** 12, postView: (v) => (posts.push(v), Promise.resolve()) });
    await w.session.publishView({ a: 1 }, 1, NOW);
    const h = parseHeader(Uint8Array.from(Buffer.from(posts[0]?.viewEnv ?? '', 'base64url')));
    expect(h.createdAt).toBe(BigInt(NOW + 60_000));
  });

  it('sealedTime credits only an authenticated, current-epoch view from the holder and takes the older of it and the last applied', () => {
    const w = makeWorld();
    const owner = makeOwnerSession(w);
    const older = owner.seal({ n: 1 }, ObjectType.view, 'view', 1, 1);
    expect(w.session.sealedTime(older, w.owner.deviceId, NOW)).toBe(BigInt(NOW));
    expect(w.session.sealedTime(older, w.agent.deviceId, NOW)).toBeNull();
    // a header seen before is memoised (it was authenticated then); a fresh session must open the whole envelope, so a flipped tag fails
    const fresh = makeWorld();
    const tampered = older.slice();
    tampered[tampered.length - 1] = (tampered[tampered.length - 1] ?? 0) ^ 1;
    expect(fresh.session.sealedTime(tampered, w.owner.deviceId, NOW)).toBeNull();
    expect(w.session.sealedTime(older.subarray(0, 40), w.owner.deviceId, NOW)).toBeNull();
  });
});

describe('handoff (req 9, 10, 11, 14)', () => {
  const upload = async (
    w: ReturnType<typeof makeWorld>,
    state: unknown,
    leaseEpoch: number,
  ): Promise<{ ref: HandoffRef; data: Uint8Array; blobId: string }> => {
    const owner = makeOwnerSession(w, {});
    const chunks: Uint8Array[] = [];
    let committed = '';
    Object.assign(owner.api, {
      createHandoff: () => Promise.resolve('blob1'),
      putHandoffChunk: (_b: string, _i: number, d: Uint8Array) => (chunks.push(d.slice()), Promise.resolve()),
      commitHandoff: (_b: string, sha: string) => ((committed = sha), Promise.resolve()),
    });
    const blobId = await owner.uploadHandoff(state, leaseEpoch);
    const data = Uint8Array.from(Buffer.concat(chunks));
    expect(committed).toMatch(/^[0-9a-f]{64}$/);
    return { ref: { blobId, size: data.length, leaseEpoch }, data, blobId };
  };

  it('uploads sealed twice (same size), chunked at 1 MiB, and a follower reads it back', async () => {
    const w = makeWorld();
    const { ref, data } = await upload(w, { big: 'y'.repeat(100) }, 3);
    Object.assign(w.api, { getHandoff: () => Promise.resolve(data) });
    const r = await w.session.downloadHandoff<{ big: string }>(ref, w.owner.deviceId, 3);
    expect(r.kind).toBe('state');
    if (r.kind === 'state') expect(r.state.big).toHaveLength(100);
  });

  it('req 14: a handoff whose leaseEpoch exceeds the one this device was granted is unreadable', async () => {
    const w = makeWorld();
    const { ref, data } = await upload(w, { a: 1 }, 7);
    Object.assign(w.api, { getHandoff: () => Promise.resolve(data) });
    expect((await w.session.downloadHandoff(ref, null, 6)).kind).toBe('unreadable');
    expect((await w.session.downloadHandoff(ref, null, 7)).kind).toBe('state');
  });

  it('req 14: the lease epoch in the header must be the one the relay announced', async () => {
    const w = makeWorld();
    const { data } = await upload(w, { a: 1 }, 7);
    Object.assign(w.api, { getHandoff: () => Promise.resolve(data) });
    expect(
      (await w.session.downloadHandoff({ blobId: 'blob1', size: data.length, leaseEpoch: 8 }, null, 99)).kind,
    ).toBe('unreadable');
  });

  it('req 11: an older or repeated handoff is refused, and a wrong expected sender', async () => {
    const w = makeWorld();
    const first = await upload(w, { a: 1 }, 2);
    Object.assign(w.api, { getHandoff: () => Promise.resolve(first.data) });
    expect((await w.session.downloadHandoff(first.ref, w.agent.deviceId, 2)).kind).toBe('unreadable');
    expect((await w.session.downloadHandoff(first.ref, w.owner.deviceId, 2)).kind).toBe('state');
    expect((await w.session.downloadHandoff(first.ref, w.owner.deviceId, 2)).kind).toBe('unreadable');
  });

  it('req 9: a handoff sealed under another vault epoch is unreadable', async () => {
    const w = makeWorld();
    const old = sealEnvelope({
      plaintext: jsonCodec.encode({ a: 1 }, 1),
      type: ObjectType.handoff,
      vaultEpoch: 0,
      vaultKey: VAULT_KEY,
      leaseEpoch: 2n,
      seq: 1n,
      sender: w.owner.deviceIdBytes,
      createdAtMs: NOW,
      context: { relayId: RELAY_BYTES, objectId: 'handoff/blob1' },
    });
    Object.assign(w.api, { getHandoff: () => Promise.resolve(old) });
    expect((await w.session.downloadHandoff({ blobId: 'blob1', size: old.length, leaseEpoch: 2 })).kind).toBe(
      'unreadable',
    );
  });

  it('a newer payload schema reads as unsupportedSchema (cold start), a failed fetch as unreadable', async () => {
    const w = makeWorld();
    const owner = makeOwnerSession(w);
    const future = sealEnvelope({
      plaintext: new TextEncoder().encode(JSON.stringify({ schema: 2, body: {} })),
      type: ObjectType.handoff,
      vaultEpoch: 1,
      vaultKey: VAULT_KEY,
      leaseEpoch: 2n,
      seq: 1n,
      sender: w.owner.deviceIdBytes,
      createdAtMs: NOW,
      context: { relayId: RELAY_BYTES, objectId: 'handoff/blob1' },
    });
    expect(owner.deviceId).toBe(w.owner.deviceId);
    Object.assign(w.api, { getHandoff: () => Promise.resolve(future) });
    expect(
      (await w.session.downloadHandoff({ blobId: 'blob1', size: future.length, leaseEpoch: 2 })).kind,
    ).toBe('unsupportedSchema');
    Object.assign(w.api, { getHandoff: () => Promise.reject(new Error('x')) });
    expect((await w.session.downloadHandoff({ blobId: 'blob1', size: 1, leaseEpoch: 2 })).kind).toBe(
      'unreadable',
    );
  });
});

describe('events (req 17)', () => {
  const makeEvent = (w: ReturnType<typeof makeWorld>, targets: string[]): EventPost =>
    makeOwnerSession(w).makeEvent({ kind: 'done' }, 'c1', ['k2', 'k1'], targets, 4);

  it('id = base32(SHA-256(collapseId | sorted keys)[0..16])', () => {
    expect(eventId('c', ['b', 'a'])).toBe(eventId('c', ['a', 'b']));
    expect(eventId('c', ['a'])).not.toBe(eventId('d', ['a']));
    expect(eventId('c', ['a'])).toHaveLength(26);
  });

  it('a sealed audience that excludes this device is refused, an empty one or one that includes it is accepted', () => {
    const w = makeWorld();
    const other = seedIdentity(8).deviceId;
    const e1 = makeEvent(w, [other]);
    expect(() => w.session.openEvent(e1.id, e1.eventEnv)).toThrow(/notTarget/);
    const e2 = makeEvent(w, []);
    expect(w.session.openEvent<{ kind: string }>(e2.id, e2.eventEnv)?.event.kind).toBe('done');
    const e3 = makeEvent(w, [w.agent.deviceId, other]);
    expect(w.session.openEvent(e3.id, e3.eventEnv)).not.toBeNull();
  });

  it('refuses an event redirected under another event id, an untrusted sender, and a bad envelope string', () => {
    const w = makeWorld();
    const e = makeEvent(w, []);
    expect(() => w.session.openEvent('someotherid', e.eventEnv)).toThrow(/authentication/);
    expect(() => w.session.openEvent(e.id, '***')).toThrow(/malformed/);
    const stranger = seedIdentity(9);
    const forged = sealEnvelope({
      plaintext: jsonCodec.encode({ targets: [], event: {} }, 1),
      type: ObjectType.event,
      vaultEpoch: 1,
      vaultKey: VAULT_KEY,
      leaseEpoch: 1n,
      seq: 1n,
      sender: stranger.deviceIdBytes,
      createdAtMs: NOW,
      context: { relayId: RELAY_BYTES, objectId: 'ev' },
    });
    expect(() => w.session.openEvent('ev', base64urlEncode(forged))).toThrow(/untrustedSender/);
  });

  it.each([
    ['targets as a text (a substring match would let it through)', { targets: 'abc', event: {} }],
    ['targets holding a non-text', { targets: [1], event: {} }],
    ['targets missing', { event: {} }],
  ])('refuses a sealed payload with %s', (_n, body) => {
    const w = makeWorld();
    const env = makeOwnerSession(w).seal(body, ObjectType.event, RelayObjectId.event('ev'), 0, NOW);
    expect(() => w.session.openEvent('ev', base64urlEncode(env))).toThrow(/payload/);
  });

  it('a payload without a body is refused, a newer schema is still ignored', () => {
    const none = utf8('{"schema":1}');
    expect(() => jsonCodec.decode(none, 1)).toThrow(/payload/);
    expect(() => jsonCodec.decode(utf8('{"schema":1,"body":null}'), 1)).toThrow(/payload/);
    expect(jsonCodec.decode(utf8('{"schema":2}'), 1)).toBeNull();
  });

  it('collapseId is cut at 64 characters in the post but the id uses the whole one', () => {
    const w = makeWorld();
    const long = 'c'.repeat(100);
    const e = w.session.makeEvent({}, long, ['a'], [], 1);
    expect(e.collapseId).toHaveLength(64);
    expect(e.id).toBe(eventId(long, ['a']));
  });
});

describe('waits, manifests, meta (req 9, 11)', () => {
  it('fetchWaits keeps only waits sealed by a trusted device under the current epoch with their own id, and skips replays', async () => {
    const w = makeWorld();
    const ownerSession = makeOwnerSession(w);
    const good = ownerSession.seal(
      { id: 'w1', expiresAt: NOW + 1000 },
      ObjectType.waitRequest,
      RelayObjectId.wait('w1'),
      0,
      NOW,
    );
    const swapped = ownerSession.seal(
      { id: 'w2', expiresAt: NOW + 1000 },
      ObjectType.waitRequest,
      RelayObjectId.wait('wX'),
      0,
      NOW + 1,
    );
    const stale = ownerSession.seal(
      { id: 'w3', expiresAt: NOW + 1000 },
      ObjectType.waitRequest,
      RelayObjectId.wait('w3'),
      0,
      NOW - 10,
    );
    const stored: StoredWait[] = [
      {
        cursor: 1,
        id: 'w1',
        expiresAt: NOW + 1000,
        creator: w.owner.deviceId,
        waitEnv: base64urlEncode(good),
      },
      {
        cursor: 2,
        id: 'w2',
        expiresAt: NOW + 1000,
        creator: w.owner.deviceId,
        waitEnv: base64urlEncode(swapped),
      },
      {
        cursor: 3,
        id: 'w3',
        expiresAt: NOW + 1000,
        creator: w.owner.deviceId,
        waitEnv: base64urlEncode(stale),
      },
      { cursor: 4, id: 'w4', expiresAt: NOW + 1000, creator: w.owner.deviceId, waitEnv: '***' },
    ];
    Object.assign(w.api, { waits: () => Promise.resolve(stored) });
    const r = await w.session.fetchWaits<{ id: string }>(0, NOW);
    expect(r.waits.map((x) => x.id)).toEqual(['w1']);
    expect(r.cursor).toBe(4);
    // read again: the same object is let through for the caller to deduplicate
    expect((await w.session.fetchWaits<{ id: string }>(0, NOW)).waits.map((x) => x.id)).toEqual(['w1']);
  });

  it('fetchWaits and fetchManifests turn a relay that sends nothing usable into RelayApiError, not a TypeError', async () => {
    const w = makeWorld();
    for (const bad of [null, [null], 'x', [{ cursor: '9e99' }], [{ cursor: 1.5 }]]) {
      Object.assign(w.api, { waits: () => Promise.resolve(bad), manifests: () => Promise.resolve(bad) });
      await expect(w.session.fetchWaits(0, NOW)).rejects.toMatchObject({ kind: 'unreachable' });
      await expect(w.session.fetchManifests(undefined, NOW)).rejects.toMatchObject({ kind: 'unreachable' });
    }
  });

  it('fetchManifests ignores old, foreign-sender and untrusted manifests', async () => {
    const w = makeWorld();
    const ownerSession = makeOwnerSession(w);
    const env = base64urlEncode(
      ownerSession.seal(
        { sessions: [] },
        ObjectType.manifest,
        RelayObjectId.manifest(w.owner.deviceId),
        0,
        NOW,
      ),
    );
    const rec = (deviceId: string, receivedAt: number): StoredManifest => ({
      deviceId,
      receivedAt,
      manifestEnv: env,
    });
    Object.assign(w.api, {
      manifests: () =>
        Promise.resolve([
          rec(w.owner.deviceId, NOW - 1000),
          rec(w.agent.deviceId, NOW),
          rec(w.owner.deviceId, NOW - 8 * 86_400_000),
        ]),
    });
    const m = await w.session.fetchManifests<{ sessions: unknown[] }>(7 * 86_400_000, NOW);
    expect([...m.keys()]).toEqual([w.owner.deviceId]);
  });

  it('openMeta needs the record id to be the sender and trusted; sharedPrefs only from a trusted owner', () => {
    const w = makeWorld();
    const ownerSession = makeOwnerSession(w);
    const metaEnv = ownerSession.sealMeta({ name: 'Mac', model: 'x' });
    const record: DeviceRecord = {
      deviceId: w.owner.deviceId,
      kind: 'mac',
      role: 'owner',
      signPub: '',
      kxPub: '',
      metaEnv,
    };
    expect(w.session.openMeta(record, undefined, NOW)).toEqual({ name: 'Mac', model: 'x' });
    expect(w.session.openMeta({ ...record, deviceId: w.agent.deviceId }, undefined, NOW)).toBeNull();
    const prefs = ownerSession.seal({ p: 1 }, ObjectType.sharedPrefs, RelayObjectId.sharedPrefs, 0, NOW);
    expect(w.session.openSharedPrefs<{ p: number }>(prefs, NOW)).toEqual({ p: 1 });
    const agentPrefs = w.session.seal({ p: 1 }, ObjectType.sharedPrefs, RelayObjectId.sharedPrefs, 0, NOW);
    expect(w.session.openSharedPrefs(agentPrefs, NOW)).toBeNull();
  });

  it('openStampedPrefs takes only a strictly newer stamp and remembers it across a restart', () => {
    const w = makeWorld();
    const ownerSession = makeOwnerSession(w);
    const seal = (body: object, seq = 0): Uint8Array =>
      ownerSession.seal(body, ObjectType.sharedPrefs, RelayObjectId.sharedPrefs, 0, NOW + seq);
    const r2 = seal({ p: 2, prefsRev: 2, writtenAt: NOW }, 1);
    expect(w.session.openStampedPrefs<{ p: number }>(r2, NOW).kind).toBe('ok');
    expect(w.session.acceptedPrefsStamp).toEqual({ epoch: 1, rev: 2, at: NOW, sender: w.owner.deviceId });
    // the same copy again, and an older revision sealed later, change nothing
    expect(w.session.openStampedPrefs(r2, NOW).kind).toBe('notNewer');
    const older = seal({ p: 1, prefsRev: 1, writtenAt: NOW + 5 }, 2);
    expect(w.session.openStampedPrefs(older, NOW).kind).toBe('notNewer');
    expect(w.session.openStampedPrefs(seal({ p: 3, prefsRev: 2, writtenAt: NOW + 1 }, 3), NOW).kind).toBe(
      'ok',
    );
    const again = makeSessionOn(w);
    expect(again.acceptedPrefsStamp).toEqual({ epoch: 1, rev: 2, at: NOW + 1, sender: w.owner.deviceId });
    expect(again.openStampedPrefs(r2, NOW).kind).toBe('notNewer');
  });

  it('openStampedPrefs takes a copy however many revisions it is ahead, and rejects bad stamps, future times and a replayed counter', () => {
    const w = makeWorld();
    const ownerSession = makeOwnerSession(w);
    let seq = 0;
    const seal = (body: object): Uint8Array =>
      ownerSession.seal(body, ObjectType.sharedPrefs, RelayObjectId.sharedPrefs, 0, NOW + ++seq);
    expect(w.session.openStampedPrefs(seal({ prefsRev: 1, writtenAt: NOW }), NOW).kind).toBe('ok');
    // ten writes missed in between: the newest is still taken
    expect(w.session.openStampedPrefs(seal({ prefsRev: 11, writtenAt: NOW }), NOW).kind).toBe('ok');
    expect(w.session.openStampedPrefs(seal({ prefsRev: 5_000_000, writtenAt: NOW }), NOW).kind).toBe('ok');
    expect(w.session.nextPrefsRev()).toBe(5_000_001);
    for (const bad of [
      {},
      { prefsRev: 0, writtenAt: NOW },
      { prefsRev: 9, writtenAt: -1 },
      { prefsRev: 9_000_000, writtenAt: NOW + 2 * 86_400_000 },
    ])
      expect(w.session.openStampedPrefs(seal({ p: 9, ...bad }), NOW).kind).toBe('rejected');
    expect(w.session.acceptedPrefsStamp?.rev).toBe(5_000_000);
    // an unreadable copy is not a rejected one
    expect(w.session.openStampedPrefs(new Uint8Array([1, 2, 3]), NOW).kind).toBe('unreadable');
  });

  it('openStampedPrefs refuses the same counter again when no stamp is known yet', () => {
    const w = makeWorld();
    const ownerSession = makeOwnerSession(w);
    const env = ownerSession.seal(
      { prefsRev: 1, writtenAt: NOW },
      ObjectType.sharedPrefs,
      RelayObjectId.sharedPrefs,
      0,
      NOW + 1,
    );
    w.session.receiver.acceptNotOlder(parseHeader(env), 1, NOW); // the counter was seen, the stamp was not recorded
    expect(w.session.acceptedPrefsStamp).toBeNull();
    expect(w.session.openStampedPrefs(env, NOW).kind).toBe('rejected');
  });

  it('keeps the newest stamp as a floor after a revocation, and starts revisions at 1 in a new epoch', () => {
    const w = makeWorld();
    const ownerSession = makeOwnerSession(w);
    const env = ownerSession.seal(
      { prefsRev: 900, writtenAt: NOW },
      ObjectType.sharedPrefs,
      RelayObjectId.sharedPrefs,
      0,
      NOW + 1,
    );
    expect(w.session.openStampedPrefs(env, NOW).kind).toBe('ok');
    w.session.markRevokedAll([w.owner.deviceId]);
    expect(w.session.acceptedPrefsStamp?.rev).toBe(900);
    expect(w.session.nextPrefsRev()).toBe(901);
    // a record of an earlier epoch is a floor for that epoch only
    const sender = w.owner.deviceId;
    w.store.write(PREFS_ACCEPTED_NAME, utf8(JSON.stringify({ rev: 900, at: NOW, sender, epoch: 0 })));
    expect(w.session.nextPrefsRev()).toBe(1);
    // a record without an epoch (an earlier build) counts as the current one
    w.store.write(PREFS_ACCEPTED_NAME, utf8(JSON.stringify({ rev: 7, at: NOW, sender })));
    expect(w.session.acceptedPrefsStamp).toEqual({ epoch: 1, rev: 7, at: NOW, sender });
  });

  it('reads a stamp only from integers in range', () => {
    expect(parsePrefsStamp({ prefsRev: 1.5, writtenAt: 1 }, 's', 1)).toBeNull();
    expect(parsePrefsStamp({ prefsRev: 1, writtenAt: 1 }, 's', 2)).toEqual({
      epoch: 2,
      rev: 1,
      at: 1,
      sender: 's',
    });
    expect(parsePrefsStamp(null, 's', 1)).toBeNull();
    expect(parsePrefsStamp({ prefsRev: Number.MAX_SAFE_INTEGER + 1, writtenAt: 1 }, 's', 1)).toBeNull();
    expect(parsePrefsStamp({ prefsRev: Number.MAX_SAFE_INTEGER, writtenAt: 1 }, 's', 1)?.rev).toBe(
      Number.MAX_SAFE_INTEGER,
    );
  });

  it('orders prefs stamps by epoch, revision, time and sender id', () => {
    const at = (rev: number, t: number, sender: string, epoch = 1): PrefsStamp => ({
      epoch,
      rev,
      at: t,
      sender,
    });
    expect(comparePrefsStamp(at(1, 0, 'a', 2), at(900, 9, 'z', 1))).toBe(1);
    expect(comparePrefsStamp(at(2, 0, 'a'), at(1, 9, 'z'))).toBe(1);
    expect(comparePrefsStamp(at(1, 5, 'a'), at(1, 6, 'z'))).toBe(-1);
    expect(comparePrefsStamp(at(1, 5, 'b'), at(1, 5, 'a'))).toBe(1);
    expect(comparePrefsStamp(at(1, 5, 'a'), at(1, 5, 'a'))).toBe(0);
  });

  it('resealAfterRotation seals meta and manifest again once per epoch and records it', async () => {
    const puts: string[] = [];
    const w = makeWorld({
      putMeta: () => (puts.push('meta'), Promise.resolve()),
      putManifest: () => (puts.push('manifest'), Promise.resolve()),
    });
    w.session.rememberMeta({ name: 'a', model: 'b' });
    await w.session.resealAfterRotation({ sessions: [] });
    expect(puts).toEqual(['meta', 'manifest']);
    expect(w.session.publishedEpoch).toBe(1);
    await w.session.resealAfterRotation({ sessions: [] });
    expect(puts).toHaveLength(2);
  });

  it('a session refuses to start on an unreadable receiver or trust record (req 13, 22)', () => {
    const w = makeWorld();
    w.store.write('receiver', new TextEncoder().encode('not json'));
    expect(codeOf(catchThrown(() => makeSessionOn(w)))).toBe('corruptTrustRecord');
  });
});

import { RelaySession } from '../src/session';
function makeSessionOn(w: ReturnType<typeof makeWorld>): RelaySession {
  return new RelaySession({
    config: w.config,
    identity: w.agent,
    keyring: w.keyring,
    api: w.api,
    store: w.store,
    now: () => NOW,
  });
}
function catchThrown(f: () => unknown): unknown {
  try {
    f();
  } catch (e) {
    return e;
  }
  return null;
}
void code;

describe('posting events in batches', () => {
  it('sends at most MAX_EVENTS_PER_POST events per request, in order, and stops at the first failed batch', async () => {
    const w = makeWorld();
    const owner = makeOwnerSession(w);
    const batches: number[][] = [];
    let failAt = -1;
    (
      owner.api as unknown as { postEvents: (e: number, ev: readonly EventPost[]) => Promise<number> }
    ).postEvents = (_epoch, ev) => {
      if (batches.length === failAt) return Promise.reject(new Error('unreachable'));
      batches.push(ev.map((e) => Number(e.id)));
      return Promise.resolve(batches.length);
    };
    const mk = (n: number): readonly EventPost[] =>
      Array.from({ length: n }, (_, i) => ({
        id: String(i),
        collapseId: 'c',
        targets: ['t'],
        eventEnv: 'e',
      }));
    expect(MAX_EVENTS_PER_POST).toBe(50);
    expect(await owner.postEvents(mk(120), 1)).toBe(3);
    expect(batches.map((b) => b.length)).toEqual([50, 50, 20]);
    expect(batches.flat()).toEqual(Array.from({ length: 120 }, (_, i) => i));
    batches.length = 0;
    await owner.postEvents(mk(50), 1);
    expect(batches.map((b) => b.length)).toEqual([50]);
    batches.length = 0;
    failAt = 1;
    await expect(owner.postEvents(mk(120), 1)).rejects.toThrow('unreachable');
    expect(batches.map((b) => b.length)).toEqual([50]);
  });
});
