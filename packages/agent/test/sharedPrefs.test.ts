// The agent reads the preferences the owners share (relay 8.5, type 6) and hands them to its engine; it never writes them.
import { describe, expect, it, vi } from 'vitest';
import { ObjectType, RelayObjectId, type RelaySession } from '@waitboard/relay-crypto';
import { defaultSharedPrefs, type SharedPrefs } from '@waitboard/engine';
import { RuntimeTiming } from '../src/runtime/runtime';
import { makeWorld, seedIdentity, sessionFor, ticks, type World } from './support/world';

const AT = 1_800_000_000_000;
/** What an owner seals: the preferences plus the order stamp (`prefsRev`, `writtenAt`). */
const stamped = (body: unknown, rev: number, at = AT + rev): unknown => ({
  ...(body as object),
  prefsRev: rev,
  writtenAt: at,
});
const sealAs = (w: World, body: unknown, rev = 1, session: RelaySession = w.ownerSession): Uint8Array =>
  session.seal(stamped(body, rev), ObjectType.sharedPrefs, RelayObjectId.sharedPrefs);

const full = (over: Partial<SharedPrefs>): SharedPrefs => ({ ...defaultSharedPrefs(), ...over });

describe('AgentRuntime shared preferences', () => {
  it('applies what an owner shared to its engine, and again when only the version moved', async () => {
    const w = await makeWorld();
    const spy = vi.spyOn(w.engine, 'setPrefs');
    w.runtime.start();
    await ticks(w, 2);
    expect(spy).not.toHaveBeenCalled();
    expect(w.relay.count('sharedPrefs')).toBeGreaterThanOrEqual(1);

    w.relay.putSharedPrefs(sealAs(w, full({ markedTargets: ['acme/widget#12'], notifyOn: 'allDevices' })));
    await ticks(w, 25);
    expect(spy).toHaveBeenCalledTimes(1);
    const arg = spy.mock.calls[0]?.[0];
    expect(arg?.shared.markedTargets).toEqual(['acme/widget#12']);
    expect(arg?.shared.notifyOn).toBe('allDevices');
    expect(
      w.lines.some((l) => l.includes('shared preferences version 1 applied (markedTargets, notifyOn)')),
    ).toBe(true);
    // the content is never logged, only the field names
    expect(w.lines.join('\n')).not.toContain('acme/widget');

    w.relay.putSharedPrefs(
      sealAs(w, full({ markedTargets: ['acme/widget#12'], notifyOn: 'allDevices', historyDays: 7 }), 2),
    );
    await ticks(w, 25);
    expect(spy).toHaveBeenCalledTimes(2);
    expect(spy.mock.calls[1]?.[0].shared.historyDays).toBe(7);
  });

  it('reads on the holder as well and keeps the poll interval it is given', async () => {
    const w = await makeWorld();
    const spy = vi.spyOn(w.engine, 'setPrefs');
    w.relay.putSharedPrefs(sealAs(w, full({ activePollSeconds: 30 })));
    w.runtime.start();
    await ticks(w, 6);
    expect(w.runtime.lease.state).toBe('holder');
    expect(spy).toHaveBeenCalledTimes(1);
    expect(spy.mock.calls[0]?.[0].shared.activePollSeconds).toBe(30);
  });

  it('asks the relay no more often than prefsEveryMs', async () => {
    const w = await makeWorld();
    w.runtime.start();
    await ticks(w, 61);
    const reads = w.relay.count('sharedPrefs');
    expect(reads).toBeLessThanOrEqual(Math.ceil(61_000 / RuntimeTiming.prefsEveryMs) + 1);
    expect(reads).toBeGreaterThanOrEqual(3);
  });

  it('keeps the values in use for a field out of range and applies the others', async () => {
    const w = await makeWorld();
    const spy = vi.spyOn(w.engine, 'setPrefs');
    w.relay.putSharedPrefs(
      sealAs(w, { ...full({ historyDays: 7 }), activePollSeconds: 1, extraRepos: ['../x'] }),
    );
    w.runtime.start();
    await ticks(w, 3);
    const shared = spy.mock.calls[0]?.[0].shared;
    expect(shared?.historyDays).toBe(7);
    expect(shared?.activePollSeconds).toBe(15);
    expect(shared?.extraRepos).toEqual([]);
  });

  it('ignores preferences that a device other than a trusted owner sealed, and keeps what it has', async () => {
    const w = await makeWorld();
    const spy = vi.spyOn(w.engine, 'setPrefs');
    // a stranger holding the same vault key (a revoked device, say) seals preferences as itself
    const stranger = sessionFor(w.relay, seedIdentity(9), 'mac', 'owner', new Map(), () =>
      w.ports.clock.now(),
    );
    w.relay.putSharedPrefs(
      stranger.seal(
        stamped(full({ markedTargets: ['evil/repo#1'] }), 5),
        ObjectType.sharedPrefs,
        RelayObjectId.sharedPrefs,
      ),
    );
    w.runtime.start();
    await ticks(w, 3);
    expect(spy).not.toHaveBeenCalled();
    expect(w.lines.some((l) => l.includes('shared preferences version 1 refused'))).toBe(true);
    // a good one afterwards is taken
    w.relay.putSharedPrefs(sealAs(w, full({ historyDays: 7 }), 6));
    await ticks(w, 25);
    expect(spy).toHaveBeenCalledTimes(1);
  });

  it('ignores an envelope that is not what the relay says it is', async () => {
    const w = await makeWorld();
    const spy = vi.spyOn(w.engine, 'setPrefs');
    // sealed as a manifest (wrong type) and as another object id: neither opens as shared preferences
    w.relay.putSharedPrefs(
      w.ownerSession.seal(
        stamped(full({ historyDays: 7 }), 1),
        ObjectType.manifest,
        RelayObjectId.manifest(w.owner.deviceId),
      ),
    );
    w.runtime.start();
    await ticks(w, 3);
    w.relay.putSharedPrefs(
      w.ownerSession.seal(stamped(full({ historyDays: 8 }), 2), ObjectType.sharedPrefs, 'view'),
    );
    await ticks(w, 25);
    w.relay.putSharedPrefs(new Uint8Array([1, 2, 3]));
    await ticks(w, 25);
    expect(spy).not.toHaveBeenCalled();
  });

  it('does not go back to an older version the relay serves later', async () => {
    const w = await makeWorld();
    const spy = vi.spyOn(w.engine, 'setPrefs');
    w.relay.putSharedPrefs(sealAs(w, full({ historyDays: 7 })));
    const older = w.relay.prefs;
    w.runtime.start();
    await ticks(w, 3);
    w.relay.putSharedPrefs(sealAs(w, full({ historyDays: 90 }), 2));
    await ticks(w, 25);
    expect(spy).toHaveBeenCalledTimes(2);
    w.relay.prefs = older === null ? null : { ...older, version: 1 };
    await ticks(w, 25);
    expect(spy).toHaveBeenCalledTimes(2);
  });

  it('plans deliveries with the shared notifyOn', async () => {
    const w = await makeWorld();
    const plan = vi.spyOn(w.engine, 'planDeliveries');
    w.relay.putSharedPrefs(sealAs(w, full({ notifyOn: 'allDevices' })));
    w.runtime.start();
    await ticks(w, 6);
    expect(plan).toHaveBeenCalled();
    expect(plan.mock.calls.every((c) => c[1] === 'allDevices')).toBe(true);
  });
  it('takes the newest copy after missing many writes while it could not read', async () => {
    const w = await makeWorld();
    const spy = vi.spyOn(w.engine, 'setPrefs');
    w.relay.putSharedPrefs(sealAs(w, full({ historyDays: 7 }), 1));
    w.runtime.start();
    await ticks(w, 3);
    w.relay.putSharedPrefs(sealAs(w, full({ historyDays: 90 }), 12));
    await ticks(w, 25);
    expect(spy).toHaveBeenCalledTimes(2);
    expect(spy.mock.calls[1]?.[0].shared.historyDays).toBe(90);
  });

  it('refuses a copy that carries no order stamp', async () => {
    const w = await makeWorld();
    const spy = vi.spyOn(w.engine, 'setPrefs');
    w.relay.putSharedPrefs(
      w.ownerSession.seal(full({ historyDays: 7 }), ObjectType.sharedPrefs, RelayObjectId.sharedPrefs),
    );
    w.runtime.start();
    await ticks(w, 3);
    expect(spy).not.toHaveBeenCalled();
    expect(w.lines.some((l) => l.includes('refused'))).toBe(true);
  });
});

describe('AgentRuntime shared preferences: order across owners', () => {
  const second = seedIdentity(2);
  const secondSession = (w: World): RelaySession =>
    sessionFor(w.relay, second, 'ios', 'owner', new Map(), () => w.ports.clock.now());

  it("does not take another owner's older envelope back, whatever version the relay gives it", async () => {
    const w = await makeWorld('agent-vm', [second]);
    const b = secondSession(w);
    const spy = vi.spyOn(w.engine, 'setPrefs');
    // B wrote revision 2 on top of A's revision 1
    const a1 = sealAs(w, full({ historyDays: 7 }), 1);
    w.relay.putSharedPrefs(a1);
    w.runtime.start();
    await ticks(w, 3);
    w.relay.putSharedPrefs(sealAs(w, full({ historyDays: 90 }), 2, b));
    await ticks(w, 25);
    expect(spy).toHaveBeenCalledTimes(2);
    expect(spy.mock.calls[1]?.[0].shared.historyDays).toBe(90);
    // the relay presents A's old envelope again, with a bigger version
    w.relay.putSharedPrefs(a1);
    await ticks(w, 25);
    expect(spy).toHaveBeenCalledTimes(2);
    expect(w.lines.some((l) => l.includes('ignored (not newer'))).toBe(true);
    expect(w.lines.join('\n')).not.toContain('acme/widget');
  });

  it('settles two writes of the same revision the same way on every device: later time first, then the sender id', async () => {
    const w = await makeWorld('agent-vm', [second]);
    const b = secondSession(w);
    const spy = vi.spyOn(w.engine, 'setPrefs');
    const fromA = stamped(full({ historyDays: 7 }), 3, AT);
    const fromB = stamped(full({ historyDays: 8 }), 3, AT + 1);
    // B's write is later in time: it wins whichever order the agent reads them in
    w.relay.putSharedPrefs(w.ownerSession.seal(fromA, ObjectType.sharedPrefs, RelayObjectId.sharedPrefs));
    w.runtime.start();
    await ticks(w, 3);
    w.relay.putSharedPrefs(b.seal(fromB, ObjectType.sharedPrefs, RelayObjectId.sharedPrefs));
    await ticks(w, 25);
    expect(spy.mock.calls.at(-1)?.[0].shared.historyDays).toBe(8);
    // A's again (same revision, earlier time) does not win back
    w.relay.putSharedPrefs(w.ownerSession.seal(fromA, ObjectType.sharedPrefs, RelayObjectId.sharedPrefs));
    await ticks(w, 25);
    expect(spy.mock.calls.at(-1)?.[0].shared.historyDays).toBe(8);
    expect(spy).toHaveBeenCalledTimes(2);
  });
});
