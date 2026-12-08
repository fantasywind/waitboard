import { describe, expect, it, vi } from 'vitest';
import {
  base64urlDecode,
  base64urlEncode,
  codeOf,
  newLiveKey,
  ObjectType,
  openLiveWidget,
  RelayObjectId,
  utf8Decode,
  type DeviceIdentity,
  type ReceivedView,
} from '@waitboard/relay-crypto';
import {
  decodeLiveSealed,
  decodePayload,
  encodeBody,
  encodeLiveState,
  type PlannedLive,
} from '@waitboard/engine';
import { WireJson } from '../src/runtime/wire';
import { RuntimeTiming } from '../src/runtime/runtime';
import { AgentRuntime } from '../src/runtime/runtime';
import { makeWorld, seedIdentity, sessionFor, ticks, type World } from './support/world';

const holder = async (w: World): Promise<void> => {
  w.runtime.start();
  await ticks(w, 6);
};

describe('AgentRuntime lease and holder', () => {
  it('connects, takes a free lease, starts cold and publishes a view the owner can read', async () => {
    const w = await makeWorld();
    await holder(w);
    expect(w.runtime.lease.state).toBe('holder');
    expect(w.lines).toContain('hand-over: none, cold start');
    expect(w.lines.some((l) => l.startsWith('lease: holder epoch=1'))).toBe(true);
    expect(w.relay.views).not.toBeNull();
    // the owner opens the view with its own session: trusted holder, current epoch
    const seen = w.ownerSession.acceptView<unknown>(
      Buffer.from(w.relay.views?.viewEnv ?? '', 'base64url'),
      w.relay.views?.receivedAt ?? 0,
      w.agent.deviceId,
    ) as ReceivedView<unknown> | null;
    expect(seen).not.toBeNull();
    const decoded = decodePayload('view', JSON.stringify({ schema: 1, body: seen?.view }));
    expect(decoded.body.polledAt).toBeGreaterThan(0);
    expect(w.runtime.status.lastPollAt).not.toBeNull();
  });

  it('forces a board poll when it becomes holder, then lets the engine pace the rest', async () => {
    const w = await makeWorld();
    await holder(w);
    const posts = w.relay.count('postView');
    expect(posts).toBeGreaterThanOrEqual(1);
    await ticks(w, 20);
    // nothing is due within 20 s of an idle board (idle interval is 60 s), so no further view is posted
    expect(w.relay.count('postView')).toBe(posts);
  });

  it("warm starts from the previous holder's handoff", async () => {
    const w = await makeWorld();
    // the owner held the lease and released it with a handoff of its engine state
    const ownerApi = w.relay.api(w.owner.deviceId);
    const grant = await ownerApi.acquire();
    const state = new WireJson(encodeBody('handoff', w.engine.exportHandoff().body));
    const blob = await w.ownerSession.uploadHandoff(state, grant.epoch);
    await ownerApi.release(grant.epoch, 'sleep', blob);
    // the agent saw the owner as holder of that epoch before it was released
    w.relay.lease = { state: 'FREE', holder: null, epoch: grant.epoch };
    w.runtime.start();
    // tell the runtime who held epoch 1 (it learns this from lease messages)
    await w.runtime.lease.handle({
      kind: 'lease',
      lease: { state: 'HELD', holder: w.owner.deviceId, epoch: grant.epoch },
    });
    await ticks(w, 6);
    expect(w.runtime.lease.state).toBe('holder');
    expect(w.lines.some((l) => l.startsWith('hand-over: warm start from epoch 1'))).toBe(true);
  });

  it("refuses a handoff that a device other than the epoch's holder sealed", async () => {
    const w = await makeWorld();
    const ownerApi = w.relay.api(w.owner.deviceId);
    const grant = await ownerApi.acquire();
    const blob = await w.ownerSession.uploadHandoff(
      new WireJson(encodeBody('handoff', w.engine.exportHandoff().body)),
      grant.epoch,
    );
    await ownerApi.release(grant.epoch, 'sleep', blob);
    w.runtime.start();
    // this device saw somebody else hold epoch 1 before it was released
    w.relay.lease = { state: 'HELD', holder: 'someoneelse', epoch: grant.epoch };
    await ticks(w, 2);
    w.relay.lease = { state: 'FREE', holder: null, epoch: grant.epoch };
    await ticks(w, 20); // the next status report (15 s) learns that the lease is free
    expect(w.runtime.lease.state).toBe('holder');
    expect(w.lines).toContain('hand-over: previous state unusable, cold start');
  });

  it('takes a handoff of an epoch it never saw held (any trusted sender)', async () => {
    const w = await makeWorld();
    const ownerApi = w.relay.api(w.owner.deviceId);
    const grant = await ownerApi.acquire();
    const blob = await w.ownerSession.uploadHandoff(
      new WireJson(encodeBody('handoff', w.engine.exportHandoff().body)),
      grant.epoch,
    );
    await ownerApi.release(grant.epoch, 'sleep', blob);
    w.runtime.start();
    await ticks(w, 6);
    expect(w.lines.some((l) => l.startsWith('hand-over: warm start'))).toBe(true);
  });

  it('on shutdown uploads a handoff and releases within the budget', async () => {
    const w = await makeWorld();
    await holder(w);
    await w.runtime.shutdown();
    const rel = w.relay.released.at(-1);
    expect(rel?.reason).toBe('released');
    expect(rel?.blob).not.toBeNull();
    expect(w.relay.lease.state).toBe('FREE');
    expect(w.relay.handoff?.blobId).toBe(rel?.blob);
  });

  it('releases without a handoff when the upload does not finish in 3 s', async () => {
    const w = await makeWorld();
    await holder(w);
    w.relay.stallHandoff = true;
    const done = w.runtime.shutdown();
    // let the upload start and the budget timer register, then let 3 s pass
    await new Promise<void>((r) => setTimeout(r, 20));
    const budget = w.timers.find((t) => t.ms === 3000);
    expect(budget).toBeDefined();
    budget?.resolve();
    await done;
    expect(w.relay.released.at(-1)?.blob).toBeNull();
    expect(w.relay.lease.state).toBe('FREE');
  });

  it('uploads a periodic handoff every 300 s while it holds the lease', async () => {
    const w = await makeWorld();
    await holder(w);
    const before = w.relay.count('createHandoff');
    await ticks(w, 650, 1000);
    // two sealings per upload would double-count: the relay is asked once per upload
    expect(w.relay.count('createHandoff') - before).toBe(2);
  });
});

describe('AgentRuntime manifests, waits and events', () => {
  it('fetches manifests every 60 s and publishes its own every 300 s', async () => {
    const w = await makeWorld();
    w.runtime.start();
    await ticks(w, 130);
    // as follower or holder: the fetch is a follower step, so check the publish count and the holder-free window
    expect(w.relay.count('putManifest')).toBe(1);
    await ticks(w, 200);
    expect(w.relay.count('putManifest')).toBe(2);
  });

  it('follows another holder: applies its view and reads manifests every 60 s', async () => {
    const w = await makeWorld();
    // the owner holds the lease and published a view
    const ownerApi = w.relay.api(w.owner.deviceId);
    const grant = await ownerApi.acquire();
    const ownerEngineView = new WireJson(encodeBody('view', w.engine.view().body));
    await w.ownerSession.publishView(ownerEngineView, grant.epoch, w.ports.clock.now());
    w.runtime.start();
    await ticks(w, 130);
    expect(w.runtime.lease.state).toBe('follower');
    expect(w.runtime.status.lastViewAt).not.toBeNull();
    expect(w.relay.count('manifests')).toBe(3);
    expect(w.relay.count('acquire')).toBe(1); // only the owner's
  });

  it('tracks a wait that reached the holder through the relay', async () => {
    const w = await makeWorld();
    await holder(w);
    const wait = {
      id: 'w1',
      kind: 'pr',
      repo: 'acme/app',
      pr: 7,
      createdAt: w.ports.clock.now(),
      expiresAt: w.ports.clock.now() + 600_000,
    } as const;
    // a Mac seals the Swift wire shape (dates are not epoch ms there); `forwardWait` only reads id and expiresAt
    await w.ownerSession.forwardWait(
      Object.assign(new WireJson(encodeBody('waitRequest', wait)), {
        id: wait.id,
        expiresAt: wait.expiresAt,
      }),
    );
    // the next renew reports the new waits cursor; the holder fetches the wait and looks at its target at once
    const before = w.ports.http.requests.length;
    await ticks(w, 20);
    expect(w.relay.count('waits')).toBeGreaterThanOrEqual(1);
    expect(w.ports.http.requests.length).toBeGreaterThan(before);
    expect(w.engine.waitState().waits.map((a) => a.id)).toContain('w1');
  });

  it('does not show an event aimed at someone else and logs why', async () => {
    const w = await makeWorld();
    const post = w.ownerSession.makeEvent(
      new WireJson(
        encodeBody('event', {
          id: 'e1',
          kind: 'ciFailed',
          passCount: 0,
          failCount: 1,
          entries: [],
          sessionKey: '',
          groupName: '',
          queued: 0,
          oldestWait: 0,
          thresholdMinutes: 0,
          trainName: '',
          stallText: '',
          dedupeKeys: ['k'],
        }),
      ),
      'c1',
      ['k'],
      [w.owner.deviceId],
      1,
    );
    await w.relay.api(w.owner.deviceId).postEvents(1, [post]);
    w.runtime.start();
    await ticks(w, 8);
    expect(w.lines.some((l) => l.includes('refused') && l.includes('notTarget'))).toBe(true);
  });

  it('keeps going when a step throws', async () => {
    const w = await makeWorld();
    w.relay.api = ((orig) => (me: string) => ({
      ...orig(me),
      devices: () => Promise.reject(new Error('boom')),
    }))(w.relay.api.bind(w.relay));
    w.runtime.start();
    await ticks(w, 3);
    expect(w.runtime.lease.state).not.toBe('standalone');
  });
});

describe('AgentRuntime loop', () => {
  it('ticks once per second until stop settles', async () => {
    const w = await makeWorld();
    w.runtime.start();
    let stop!: () => void;
    const stopped = new Promise<void>((r) => (stop = r));
    let seen = 0;
    const loop = w.runtime.run(stopped, () => {
      seen += 1;
    });
    for (let i = 0; i < 5; i++) {
      await new Promise<void>((r) => setTimeout(r, 10));
      const t = w.timers.shift();
      expect(t?.ms).toBe(RuntimeTiming.tickEveryMs);
      w.ports.clock.advance(1000);
      t?.resolve();
    }
    stop();
    await loop;
    expect(seen).toBeGreaterThanOrEqual(5);
  });
});

describe('portable runtime', () => {
  it('imports nothing from node', async () => {
    const { readFileSync, readdirSync } = await import('node:fs');
    const dir = new URL('../src/runtime/', import.meta.url);
    for (const f of readdirSync(dir)) {
      const text = readFileSync(new URL(f, dir), 'utf8');
      expect(text, f).not.toMatch(/from 'node:/);
      expect(text, f).not.toMatch(/\bsetTimeout\b|\bfetch\(/);
    }
    expect(codeOf(new Error('x'))).toBe('other');
    expect(ObjectType.view).toBeDefined();
    expect(RelayObjectId.view).toBe('view');
  });
});

describe('AgentRuntime snapshot and restore (an evicted host)', () => {
  /** A new runtime with a new session over the same relay, as after an eviction. */
  const reborn = (w: World): { runtime: AgentRuntime; lines: string[] } => {
    const lines: string[] = [];
    const now = (): number => w.ports.clock.now();
    const session = sessionFor(
      w.relay,
      w.agent,
      'agent-vm',
      'agent',
      new Map([[w.owner.deviceId, 'owner']]),
      now,
    );
    const runtime = new AgentRuntime({
      session,
      engine: w.engine,
      kind: 'agent-vm',
      clock: w.ports.clock,
      delay: () => new Promise<void>(() => undefined),
      log: (l) => lines.push(l),
    });
    return { runtime, lines };
  };

  it('survives a JSON round trip and resumes the lease without acquiring again or bumping the epoch', async () => {
    const w = await makeWorld();
    await holder(w);
    const epoch = w.runtime.lease.leaseEpoch;
    const snap = JSON.parse(JSON.stringify(w.runtime.snapshot())) as ReturnType<AgentRuntime['snapshot']>;
    expect(snap.held?.epoch).toBe(epoch);
    w.ports.clock.advance(10_000);
    const acquires = w.relay.count('acquire');
    const b = reborn(w);
    b.runtime.start();
    await b.runtime.lease.tick(); // connect
    await b.runtime.restore(snap);
    expect(b.runtime.lease.state).toBe('holder');
    expect(b.lines).toContain(`lease: resumed epoch ${epoch}`);
    await b.runtime.tick();
    expect(w.relay.count('acquire')).toBe(acquires);
    expect(b.runtime.lease.leaseEpoch).toBe(epoch);
  });

  it('keeps the view sequence going so the relay does not see a stale post', async () => {
    const w = await makeWorld();
    await holder(w);
    const snap = w.runtime.snapshot();
    expect(snap.viewSeq).toBeGreaterThanOrEqual(1);
    w.ports.clock.advance(5_000);
    const b = reborn(w);
    b.runtime.start();
    await b.runtime.lease.tick();
    await b.runtime.restore(snap);
    expect(b.runtime.snapshot().viewSeq).toBe(snap.viewSeq);
  });

  it('reads manifests and devices again before its first poll, because the engine and the device list live in memory only', async () => {
    const w = await makeWorld();
    await holder(w);
    const snap = w.runtime.snapshot();
    w.ports.clock.advance(5_000);
    const manifests = w.relay.count('manifests');
    const devices = w.relay.count('devices');
    const b = reborn(w);
    b.runtime.start();
    await b.runtime.lease.tick();
    await b.runtime.restore(snap);
    await b.runtime.tick();
    expect(w.relay.count('manifests')).toBe(manifests + 1);
    expect(w.relay.count('devices')).toBe(devices + 1);
  });

  it('hands the host the snapshot with the next view sequence number before each publish, so a kill after the publish repeats nothing', async () => {
    const w = await makeWorld();
    const seen: number[] = [];
    const lines: string[] = [];
    const now = (): number => w.ports.clock.now();
    const session = sessionFor(
      w.relay,
      w.agent,
      'agent-vm',
      'agent',
      new Map([[w.owner.deviceId, 'owner']]),
      now,
    );
    const runtime = new AgentRuntime({
      session,
      engine: w.engine,
      kind: 'agent-vm',
      clock: w.ports.clock,
      delay: () => new Promise<void>(() => undefined),
      log: (l) => lines.push(l),
      beforePublish: (next) => void seen.push(next.viewSeq),
    });
    runtime.start();
    for (let i = 0; i < 6; i++) {
      await runtime.tick();
      w.ports.clock.advance(1000);
    }
    expect(seen.length).toBeGreaterThanOrEqual(1);
    // the number promised before the last publish is the one the session used
    expect(runtime.snapshot().viewSeq).toBe(seen[seen.length - 1]);
    expect(seen).toEqual([...seen].sort((a, b) => a - b));
  });

  it('starts as a follower when the lease cannot be resumed any more', async () => {
    const w = await makeWorld();
    await holder(w);
    const snap = w.runtime.snapshot();
    w.ports.clock.advance(60_000);
    const b = reborn(w);
    b.runtime.start();
    await b.runtime.lease.tick();
    await b.runtime.restore(snap);
    expect(b.runtime.lease.state).not.toBe('holder');
  });
});

describe('AgentRuntime Live Activity events', () => {
  const live = {
    type: 'live',
    v: 2,
    rows: [
      {
        rowId: 'acme/secret-repo#219',
        repo: 'acme/secret-repo',
        ref: '#219',
        phase: 'running',
        done: 1,
        total: 3,
        failedCount: 0,
        train: false,
      },
    ],
    waiting: 1,
    startedAt: 1_800_000_000_000,
    updatedAt: 1_800_000_000_000,
  } as const;

  /** Phones whose sealed metadata carries a widget key (`liveKeyIndexes`) or not (an older build). */
  const phonesWorld = async (
    seeds: readonly number[],
    withKey: (n: number) => boolean = () => true,
  ): Promise<{
    w: World;
    phones: { id: DeviceIdentity; key: Uint8Array; session: ReturnType<typeof sessionFor> }[];
  }> => {
    const ids = seeds.map((n) => seedIdentity(n));
    const w = await makeWorld('agent-vm', ids);
    const phones = ids.map((id, i) => {
      const session = sessionFor(w.relay, id, 'ios', 'owner', new Map([[w.agent.deviceId, 'agent']]), () =>
        w.ports.clock.now(),
      );
      return { id, key: newLiveKey(), session, has: withKey(seeds[i] ?? 0) };
    });
    w.relay.records = [
      ...phones.map((p) => ({
        deviceId: p.id.deviceId,
        kind: 'ios' as const,
        role: 'owner' as const,
        signPub: '',
        kxPub: '',
        metaEnv: p.session.sealMeta({
          name: 'iPhone',
          model: 'iPhone',
          ...(p.has ? { liveKey: base64urlEncode(p.key) } : {}),
        }),
      })),
      { deviceId: w.owner.deviceId, kind: 'mac' as const, role: 'owner' as const, signPub: '', kxPub: '' },
    ];
    return { w, phones };
  };
  const phoneWorld = async (): Promise<{
    w: World;
    phone: DeviceIdentity;
    key: Uint8Array;
    session: ReturnType<typeof sessionFor>;
  }> => {
    const { w, phones } = await phonesWorld([9]);
    const p = phones[0];
    if (p === undefined) throw new Error('no phone');
    return { w, phone: p.id, key: p.key, session: p.session };
  };
  const startFor = (targets: readonly string[]): PlannedLive => ({
    stage: 'start',
    collapseId: 'live-abc',
    dedupeKeys: ['live-abc:start:1'],
    state: live,
    targets,
  });

  it('seals the state for the phone, names only the stage in clear and aims at the phone', async () => {
    const { w, phone, key, session } = await phoneWorld();
    const plan = vi.spyOn(w.engine, 'planLive').mockImplementationOnce((devices) => {
      expect(devices.filter((d) => d.isPhone === true).map((d) => d.id)).toEqual([phone.deviceId]);
      return [startFor([phone.deviceId])];
    });
    await holder(w);
    expect(plan).toHaveBeenCalled();
    const post = w.relay.posts.find((p) => p.live !== undefined);
    expect(post?.live).toBe('start');
    expect(post?.targets).toEqual([phone.deviceId]);
    expect(post?.collapseId).toBe('live-abc');
    // nothing the relay can read mentions the row, the repo or the phase
    expect(JSON.stringify(post)).not.toMatch(/secret-repo|219|running|rate limiting/i);
    // the event body is still sealed under the vault key (the socket and catch-up path), and the widget card under the phone's own key
    const opened = session.openEvent<unknown>(post?.id ?? '', post?.eventEnv ?? '');
    expect(opened?.event).toEqual(JSON.parse(encodeLiveState(live)));
    const ctx = { target: phone.deviceId, collapseId: 'live-abc', stage: 'start' } as const;
    const plain = openLiveWidget(key, post?.liveWidget ?? '', ctx);
    expect(plain).not.toBeNull();
    const card = decodeLiveSealed(utf8Decode(plain ?? new Uint8Array(0)));
    expect(card.state.rows[0]?.rowId).toBe(live.rows[0].rowId);
    // sealed at the relay-corrected time of the post, which is within the run
    expect(card.sealedAt).toBeGreaterThan(1_800_000_000_000);
    expect(card.sealedAt).toBeLessThanOrEqual(w.ports.clock.now());
    // another phone, another activity, another stage, another key: none of them opens it
    expect(openLiveWidget(key, post?.liveWidget ?? '', { ...ctx, target: w.owner.deviceId })).toBeNull();
    expect(openLiveWidget(key, post?.liveWidget ?? '', { ...ctx, collapseId: 'live-abd' })).toBeNull();
    expect(openLiveWidget(key, post?.liveWidget ?? '', { ...ctx, stage: 'end' })).toBeNull();
    expect(openLiveWidget(newLiveKey(), post?.liveWidget ?? '', ctx)).toBeNull();
  });

  it('posts once per phone, each under its own key and with its own event id', async () => {
    const { w, phones } = await phonesWorld([9, 10]);
    vi.spyOn(w.engine, 'planLive').mockImplementationOnce(() => [startFor(phones.map((p) => p.id.deviceId))]);
    await holder(w);
    const posts = w.relay.posts.filter((p) => p.live !== undefined);
    expect(posts).toHaveLength(2);
    expect(new Set(posts.map((p) => p.id)).size).toBe(2);
    for (const phone of phones) {
      const own = posts.find((p) => p.targets.join() === phone.id.deviceId);
      const ctx = { target: phone.id.deviceId, collapseId: 'live-abc', stage: 'start' } as const;
      expect(openLiveWidget(phone.key, own?.liveWidget ?? '', ctx)).not.toBeNull();
      // the other phone's post, even with the right collapse id and stage, is not for this one
      const foreign = posts.find((p) => p !== own);
      expect(openLiveWidget(phone.key, foreign?.liveWidget ?? '', ctx)).toBeNull();
    }
    // a fresh nonce for every seal
    const [a, b] = posts.map(
      (p) => base64urlDecode(p.liveWidget ?? '')?.subarray(0, 12) ?? new Uint8Array(0),
    );
    expect(Buffer.from(a ?? []).equals(Buffer.from(b ?? []))).toBe(false);
  });

  it('does not make a phone without a widget key a target (an older build): nobody to draw it, no post', async () => {
    const { w, phones } = await phonesWorld([9, 10], (n) => n === 10);
    const plan = vi.spyOn(w.engine, 'planLive').mockImplementationOnce((devices) => {
      expect(devices.filter((d) => d.isPhone === true).map((d) => d.id)).toEqual([phones[1]?.id.deviceId]);
      return [startFor(devices.filter((d) => d.isPhone === true).map((d) => d.id))];
    });
    await holder(w);
    expect(plan).toHaveBeenCalled();
    expect(w.relay.posts.filter((p) => p.live !== undefined).map((p) => p.targets)).toEqual([
      [phones[1]?.id.deviceId],
    ]);
  });

  it('rolls the planner back when no phone could be sealed for the stage, as the Swift holder does', async () => {
    const { w, phone } = await phoneWorld();
    vi.spyOn(w.engine, 'planLive').mockImplementation(() => [startFor(['a-phone-with-no-key'])]);
    const restore = vi.spyOn(w.engine, 'restoreLiveTrack');
    await holder(w);
    expect(w.relay.posts.filter((p) => p.live !== undefined)).toEqual([]);
    expect(restore).toHaveBeenCalledWith(null);
    expect(phone.deviceId).not.toBe('a-phone-with-no-key');
  });

  it('rolls the planner back when the stage did not reach the relay, and not when it did', async () => {
    const ok = await phoneWorld();
    vi.spyOn(ok.w.engine, 'planLive').mockImplementationOnce(() => [startFor([ok.phone.deviceId])]);
    const kept = vi.spyOn(ok.w.engine, 'restoreLiveTrack');
    await holder(ok.w);
    expect(ok.w.relay.posts.filter((p) => p.live !== undefined)).toHaveLength(1);
    expect(kept).not.toHaveBeenCalled();

    const bad = await phoneWorld();
    bad.w.relay.failPostEvents = true;
    vi.spyOn(bad.w.engine, 'planLive').mockImplementationOnce(() => [startFor([bad.phone.deviceId])]);
    const restore = vi.spyOn(bad.w.engine, 'restoreLiveTrack');
    await holder(bad.w);
    expect(restore).toHaveBeenCalledWith(null);
  });

  it('posts a stage for many phones in batches of at most fifty', async () => {
    const { w, phones } = await phonesWorld(Array.from({ length: 60 }, (_, i) => 100 + i));
    vi.spyOn(w.engine, 'planLive').mockImplementationOnce(() => [startFor(phones.map((p) => p.id.deviceId))]);
    await holder(w);
    expect(w.relay.posts.filter((p) => p.live !== undefined)).toHaveLength(60);
    expect(Math.max(...w.relay.postSizes)).toBeLessThanOrEqual(50);
    expect(w.relay.postSizes.filter((n) => n > 0).reduce((a, b) => a + b, 0)).toBe(w.relay.posts.length);
  });

  it('posts nothing for a board that calls for no stage', async () => {
    const { w } = await phoneWorld();
    await holder(w);
    expect(w.relay.posts.filter((p) => p.live !== undefined)).toEqual([]);
  });

  it('keeps what the planner remembers in the snapshot', async () => {
    const { w } = await phoneWorld();
    await holder(w);
    const track = { liveId: 'live-abc', state: live, tracked: live.rows, pushedAt: 1_800_000_000_000 };
    w.engine.restoreLiveTrack(track);
    const snap = JSON.parse(JSON.stringify(w.runtime.snapshot())) as ReturnType<AgentRuntime['snapshot']>;
    expect(snap.live).toEqual(track);
  });
});

describe('AgentRuntime Live Activity across a change of holder', () => {
  const track = {
    liveId: 'live-mo4x9z',
    pushedAt: 1_800_000_060_000,
    tracked: [
      {
        rowId: 'acme/api#219',
        repo: 'acme/api',
        ref: '#219',
        phase: 'running',
        done: 1,
        total: 3,
        failedCount: 0,
        train: false,
      },
      {
        rowId: 'acme/web#7',
        repo: 'acme/web',
        ref: '#7',
        phase: 'running',
        done: 0,
        total: 1,
        failedCount: 0,
        train: false,
      },
    ],
    state: {
      type: 'live',
      v: 2,
      rows: [
        {
          rowId: 'acme/api#219',
          repo: 'acme/api',
          ref: '#219',
          phase: 'running',
          done: 1,
          total: 3,
          failedCount: 0,
          train: false,
        },
      ],
      waiting: 1,
      startedAt: 1_800_000_000_000,
      updatedAt: 1_800_000_060_000,
    },
  } as const;

  // the previous holder (the owner) releases with a handoff made of this engine's state plus what it says about the activity
  const takeOver = async (w: World, live: { track?: typeof track } | undefined): Promise<void> => {
    const body = { ...w.engine.exportHandoff().body, liveSummary: live };
    const ownerApi = w.relay.api(w.owner.deviceId);
    const grant = await ownerApi.acquire();
    const blob = await w.ownerSession.uploadHandoff(new WireJson(encodeBody('handoff', body)), grant.epoch);
    await ownerApi.release(grant.epoch, 'sleep', blob);
    w.relay.lease = { state: 'FREE', holder: null, epoch: grant.epoch };
    w.runtime.start();
    await w.runtime.lease.handle({
      kind: 'lease',
      lease: { state: 'HELD', holder: w.owner.deviceId, epoch: grant.epoch },
    });
    await ticks(w, 6);
  };

  it('carries on with the activity the previous holder started instead of starting again', async () => {
    const w = await makeWorld();
    await takeOver(w, { track });
    expect(w.lines.some((l) => l.startsWith('hand-over: warm start'))).toBe(true);
    expect(w.engine.liveTrack()).toEqual(track);
    // handed on again, it is still the same activity
    expect(w.engine.exportHandoff().body.liveSummary).toEqual({ track });
  });

  it('knows there is no activity when the previous holder said so', async () => {
    const w = await makeWorld();
    await takeOver(w, {});
    expect(w.engine.liveTrack()).toBeNull();
    expect(w.engine.exportHandoff().body.liveSummary).toEqual({});
  });

  it('treats a handoff of an older build as not knowing, and says so when it hands on', async () => {
    const w = await makeWorld();
    await takeOver(w, undefined);
    expect(w.engine.liveTrack()).toBeNull();
    expect(w.engine.exportHandoff().body.liveSummary).toBeUndefined();
    expect('live' in w.engine.exportHandoff().body).toBe(false);
  });
});
