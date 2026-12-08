// The cloud agent in workerd: alarm stepping, eviction, idempotency, wipe on disable and revoke, nothing in the clear.
import { runDurableObjectAlarm, runInDurableObject } from 'cloudflare:test';
import { afterEach, describe, expect, it } from 'vitest';
import { ALARM_FOLLOWER_MS, ALARM_HOLDER_MS, LINGER_MS } from '../../src/cloudflare/cloud-agent';
import { S, agentStub, cloudWorld, github, hubStub, sleep } from './cloud-world';
import type { CloudWorld, Member } from './cloud-world';
import type { DeviceIdentity } from '@waitboard/relay-crypto';

const TOKEN = 'github_pat_secret_value_0123456789';
let w: CloudWorld;
afterEach(async () => {
  await agentStub().stop();
});

const schedule = (): Promise<{
  alarm: number | null;
  phase: string | null;
  lingerSince: number | null;
  failures: number;
}> => runInDurableObject(agentStub(), (a) => a.scheduleForTest());

/** Enable the agent, let the Mac sleep, and step until the agent holds the lease and has posted its event for the failing round. */
async function takeOver(): Promise<{ phone: Member; agent: DeviceIdentity; bundle: string }> {
  w = await cloudWorld();
  await w.publishSessions();
  const phone = await w.joinPhone();
  const { agent, bundle } = await w.enableCloudAgent();
  await w.macSleeps();
  await w.advance(6 * S);
  await sleep(50);
  for (let i = 0; i < 3; i++) await w.agentStep(15 * S);
  await github.round(2);
  for (let i = 0; i < 3; i++) await w.agentStep(15 * S);
  return { phone, agent, bundle };
}

const kinds = async (m: Member): Promise<string[]> =>
  (await w.eventsFor(m)).map((x) => String(x.event['kind']));

describe('CloudAgent', () => {
  it('the relay starts it after the Mac sleeps; it enrolls, takes the lease and the event reaches the phone', async () => {
    const { phone, agent } = await takeOver();
    expect(await agentStub().state()).toBe('running');
    const status = await w.owner.client.postStatus({
      eligible: false,
      score: 0,
      tier: 'human',
      viewing: false,
      protocol: 1,
      schema: 1,
    });
    expect(status.lease.holder).toBe(agent.deviceId);
    expect(await kinds(phone)).toContain('ciFailed');
    // GitHub saw the token, attached by the host
    const log = await github.log();
    expect(log.length).toBeGreaterThan(0);
    expect(log.every((l) => l.endsWith(TOKEN))).toBe(true);
  });

  it('runs one step per alarm and schedules the next 10 s (holder) or 15 s (follower) ahead', async () => {
    w = await cloudWorld();
    await w.publishSessions();
    await w.joinPhone();
    await w.enableCloudAgent();
    await w.macSleeps();
    await w.advance(6 * S);
    await sleep(50);
    // the first alarm is due now; a new instance connects and takes the free lease in the same step (a follower would be 15 s)
    expect((await schedule()).alarm).toBe(w.now());
    expect(await w.agentStep()).toBe(true);
    expect((await schedule()).alarm).toBe(w.now() + ALARM_HOLDER_MS);
    await w.agentStep(ALARM_HOLDER_MS);
    await w.agentStep(ALARM_HOLDER_MS);
    expect(await agentStub().state()).toBe('running');
    const s = await schedule();
    expect(s.alarm).toBe(w.now() + ALARM_HOLDER_MS);
    expect(s.failures).toBe(0);
  });

  it('survives an eviction: it reopens its sealed enrollment, does not enroll again and posts nothing twice', async () => {
    const { phone, agent } = await takeOver();
    const before = await w.rawEvents();
    expect(before).toHaveLength(1);
    const devicesBefore = (await w.owner.client.devices()).devices.length;
    await runInDurableObject(agentStub(), (a) => {
      a.forgetHostForTest();
    });
    // the lease is still the agent's for 45 s; a fresh instance learns it is the holder again once it expires or the relay offers
    for (let i = 0; i < 6; i++) await w.agentStep(15 * S);
    expect(await agentStub().state()).toBe('running');
    expect((await w.owner.client.devices()).devices).toHaveLength(devicesBefore);
    const status = await w.owner.client.postStatus({
      eligible: false,
      score: 0,
      tier: 'human',
      viewing: false,
      protocol: 1,
      schema: 1,
    });
    expect(status.lease.holder).toBe(agent.deviceId);
    // the engine checkpoint came back: the same failure is not announced again
    expect(await w.rawEvents()).toHaveLength(1);
    expect(await kinds(phone)).toEqual(['ciFailed']);
  });

  it('an instance evicted before every alarm keeps the lease: no gap, no new epoch, no second event', async () => {
    const { agent } = await takeOver();
    const holderOf = async (): Promise<string | null | undefined> =>
      (
        await w.owner.client.postStatus({
          eligible: false,
          score: 0,
          tier: 'human',
          viewing: false,
          protocol: 1,
          schema: 1,
        })
      ).lease.holder;
    const epochOf = async (): Promise<number> =>
      (
        await w.owner.client.postStatus({
          eligible: false,
          score: 0,
          tier: 'human',
          viewing: false,
          protocol: 1,
          schema: 1,
        })
      ).lease.epoch;
    const epoch = await epochOf();
    for (let i = 0; i < 8; i++) {
      await runInDurableObject(agentStub(), (a) => {
        a.forgetHostForTest();
      });
      await w.agentStep(ALARM_HOLDER_MS);
      // 10 s apart is well inside the 45 s TTL: the lease never lapses, so it is never somebody else's
      expect(await holderOf()).toBe(agent.deviceId);
    }
    expect(await epochOf()).toBe(epoch);
    expect(await w.rawEvents()).toHaveLength(1);
  });

  it('an instance evicted before every alarm still polls GitHub when the board changes, and the event goes out', async () => {
    w = await cloudWorld();
    await w.publishSessions();
    const phone = await w.joinPhone();
    await w.enableCloudAgent();
    await w.macSleeps();
    await w.advance(6 * S);
    await sleep(50);
    const evictedStep = async (ms: number): Promise<void> => {
      await runInDurableObject(agentStub(), (a) => {
        a.forgetHostForTest();
      });
      await w.agentStep(ms);
    };
    // the first minutes on the quiet board: every alarm is a fresh instance
    for (let i = 0; i < 8; i++) await evictedStep(i === 0 ? 0 : ALARM_HOLDER_MS);
    const quiet = (await github.log()).length;
    expect(quiet).toBeGreaterThan(0);
    expect(await kinds(phone)).toEqual([]);
    // the board changes; the engine's own interval (60 s when idle) has to bring a poll even though no instance lives that long
    await github.round(2);
    for (let i = 0; i < 12; i++) await evictedStep(ALARM_HOLDER_MS);
    expect((await github.log()).length).toBeGreaterThan(quiet);
    expect(await kinds(phone)).toEqual(['ciFailed']);
    expect(await w.rawEvents()).toHaveLength(1);
  });

  it('an alarm that is retried after a crash does not post the event twice, even when the checkpoint was lost', async () => {
    const { phone } = await takeOver();
    expect(await w.rawEvents()).toHaveLength(1);
    // a crash between a step and the next alarm: the alarm throws, the platform runs it again
    await runInDurableObject(agentStub(), (a) => {
      a.crashAfterNextStepForTest();
    });
    await w.advance(ALARM_HOLDER_MS);
    await expect(runDurableObjectAlarm(agentStub())).rejects.toThrow(/crash after step/);
    await w.agentStep(ALARM_HOLDER_MS);
    expect(await w.rawEvents()).toHaveLength(1);
    // the worst case: the checkpoint and the notified keys are gone too, so the engine plans the same event again; its id is the same
    await runInDurableObject(agentStub(), (a, state) => {
      state.storage.sql.exec('DELETE FROM kv').toArray();
      state.storage.sql.exec('DELETE FROM notified').toArray();
      a.forgetHostForTest();
    });
    for (let i = 0; i < 8; i++) await w.agentStep(15 * S);
    expect(await w.rawEvents()).toHaveLength(1);
    expect(await kinds(phone)).toEqual(['ciFailed']);
  });

  it('leaves the lease and goes off when another device holds it for a minute, keeping its keys', async () => {
    const { agent } = await takeOver();
    // the Mac wakes up and takes the lease over from the agent (the relay asks the holder to yield, the agent hands over)
    const human = {
      eligible: true,
      score: 100,
      tier: 'human',
      viewing: false,
      protocol: 1,
      schema: 1,
    } as const;
    await w.owner.client.postStatus(human);
    let macEpoch = 0;
    for (let i = 0; i < 8 && macEpoch === 0; i++) {
      await w.agentStep(ALARM_HOLDER_MS);
      try {
        macEpoch = (await w.owner.client.acquire()).epoch;
      } catch {
        // not free yet
      }
    }
    expect(macEpoch).toBeGreaterThan(0);
    // the Mac keeps renewing; the agent lingers for LINGER_MS and then goes off
    for (let i = 0; i < 8 && (await agentStub().state()) !== 'off'; i++) {
      await w.agentStep(ALARM_FOLLOWER_MS);
      await w.owner.client.renew(macEpoch, human);
    }
    const holder = (await w.owner.client.postStatus(human)).lease.holder;
    expect(holder).toBe(w.owner.identity.deviceId);
    expect(LINGER_MS).toBe(60_000);
    expect(await agentStub().state()).toBe('off');
    const s = await schedule();
    expect(s.alarm).toBeNull();
    // no snapshot of a held lease is left behind for a later start to resume
    const dump = await runInDurableObject(agentStub(), (a) => a.dumpForTest());
    expect(dump).not.toMatch(/"k":"runtime","v":"/);
    expect(s.phase).toBe('idle');
    const rows = await runInDurableObject(agentStub(), (a) => a.sealedRowsForTest().map((r) => r.name));
    expect(rows).toContain('bundle');
    expect(rows).toContain('signKey');
    expect(agent.deviceId).toBeTruthy();
  });

  it('disable wipes its storage and deletes its alarm', async () => {
    await takeOver();
    expect((await runInDurableObject(agentStub(), (a) => a.sealedRowsForTest())).length).toBeGreaterThan(0);
    const agentId =
      (await w.owner.client.devices()).devices.find((d) => d.kind === 'agent-cf')?.deviceId ?? '';
    const res = await w.owner.client.send('DELETE', '/v1/agent/cloud', {
      body: await w.rotation(agentId),
    });
    expect(res.status).toBe(204);
    await sleep(100);
    expect(await agentStub().state()).toBe('off');
    expect((await schedule()).alarm).toBeNull();
    expect(await runInDurableObject(agentStub(), (a) => a.sealedRowsForTest())).toEqual([]);
    expect(await runInDurableObject(agentStub(), (a) => a.dumpForTest())).toBe('');
    expect(await w.agentStep()).toBe(false);
  });

  it('a revoked agent never runs again, not even an alarm that was already scheduled', async () => {
    const { agent } = await takeOver();
    const res = await w.owner.client.send('POST', `/v1/devices/${agent.deviceId}/revoke`, {
      body: await w.rotation(agent.deviceId),
    });
    expect(res.status).toBe(200);
    await sleep(100);
    expect((await schedule()).alarm).toBeNull();
    expect(await runInDurableObject(agentStub(), (a) => a.sealedRowsForTest())).toEqual([]);
    // an alarm set before the revocation reached it (or set again by mistake) finds nothing to run
    await runInDurableObject(agentStub(), async (_a, state) => {
      await state.storage.setAlarm(w.now() + 1);
    });
    const githubBefore = (await github.log()).length;
    await w.advance(5 * S);
    expect(await w.agentStep()).toBe(true);
    expect((await github.log()).length).toBe(githubBefore);
    expect((await schedule()).alarm).toBeNull();
    expect(await agentStub().state()).toBe('off');
  });

  it('stops itself when the relay says it was revoked but the stop call never arrived', async () => {
    const { agent } = await takeOver();
    // the hub no longer reaches the agent (a lost call): only the relay's answer can tell it
    await runInDurableObject(hubStub(), (hub) => {
      hub.setLiveAgentForTest(false);
    });
    await w.owner.client.send('POST', `/v1/devices/${agent.deviceId}/revoke`, {
      body: await w.rotation(agent.deviceId),
    });
    await sleep(100);
    expect((await runInDurableObject(agentStub(), (a) => a.sealedRowsForTest())).length).toBeGreaterThan(0);
    const githubBefore = (await github.log()).length;
    await w.agentStep(ALARM_HOLDER_MS);
    expect(await agentStub().state()).toBe('off');
    expect((await schedule()).alarm).toBeNull();
    expect(await runInDurableObject(agentStub(), (a) => a.sealedRowsForTest())).toEqual([]);
    expect(await runInDurableObject(agentStub(), (a) => a.dumpForTest())).toBe('');
    // it stopped at the relay's answer, before polling GitHub for another round
    expect((await github.log()).length).toBe(githubBefore);
  });

  it('stops itself when the relay no longer knows the device (a reset) and the stop call never arrived', async () => {
    await takeOver();
    await runInDurableObject(hubStub(), (hub) => {
      hub.setLiveAgentForTest(false);
      hub.forgetDevicesForTest();
    });
    const githubBefore = (await github.log()).length;
    await w.agentStep(ALARM_HOLDER_MS);
    expect(await agentStub().state()).toBe('off');
    expect((await schedule()).alarm).toBeNull();
    expect(await runInDurableObject(agentStub(), (a) => a.sealedRowsForTest())).toEqual([]);
    expect((await github.log()).length).toBe(githubBefore);
  });

  it('the relay repeats a stop call that was lost until the agent has it, then stops asking', async () => {
    const { agent } = await takeOver();
    await runInDurableObject(hubStub(), async (hub) => {
      hub.setLiveAgentForTest(false);
      hub.loseStopsForTest(2);
    });
    await w.owner.client.send('POST', `/v1/devices/${agent.deviceId}/revoke`, {
      body: await w.rotation(agent.deviceId),
    });
    await sleep(100);
    const stops = async (): Promise<number> =>
      (await runInDurableObject(hubStub(), (hub) => hub.testStats())).agentStops;
    expect(await stops()).toBe(1);
    await w.advance(31 * S);
    expect(await stops()).toBe(2);
    await w.advance(31 * S);
    expect(await stops()).toBe(3);
    // the third call got through: no more calls
    await w.advance(120 * S);
    expect(await stops()).toBe(3);
  });

  it('keeps counting when the wall clock steps back inside one instance, so the fence is never extended', async () => {
    await takeOver();
    const a = await runInDurableObject(agentStub(), (x) => x.monotonicForTest());
    await runInDurableObject(agentStub(), (x) => {
      x.stepClockForTest(w.now() - 60 * S);
    });
    await sleep(30);
    const b = await runInDurableObject(agentStub(), (x) => x.monotonicForTest());
    await sleep(30);
    const c = await runInDurableObject(agentStub(), (x) => x.monotonicForTest());
    // the old clock (max of the last reading and the wall clock) stood still at `a` here
    expect(b).toBeGreaterThan(a);
    expect(c).toBeGreaterThanOrEqual(b);
    // it did not follow the wall clock back
    expect(c).toBeGreaterThan(w.now() - 30 * S);
  });

  it('holds nothing in the clear: not the token, not the keys, not the vault key', async () => {
    const { bundle } = await takeOver();
    const parsed = JSON.parse(bundle) as { signPriv: string; kxPriv: string; githubToken: string };
    const dump = await runInDurableObject(agentStub(), (a) => a.dumpForTest());
    for (const secret of [
      parsed.githubToken,
      parsed.signPriv,
      parsed.kxPriv,
      'github_pat',
      'signPriv',
      'githubToken',
    ])
      expect(dump).not.toContain(secret);
    const rows = await runInDurableObject(agentStub(), (a) =>
      a.sealedRowsForTest().map((r) => ({ name: r.name, bytes: Array.from(r.sealed) })),
    );
    expect(rows.length).toBeGreaterThan(3);
    const text = (b: number[]): string => b.map((c) => String.fromCharCode(c)).join('');
    for (const r of rows) {
      expect(r.bytes.length).toBeGreaterThan(28);
      expect(text(r.bytes)).not.toContain(parsed.githubToken);
      expect(text(r.bytes)).not.toContain('github_pat');
    }
    // the 32 bytes of the vault key (0x42 repeated) are in no row
    expect(dump).not.toContain('B'.repeat(32));
  });
});
