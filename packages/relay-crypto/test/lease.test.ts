// Requirements 15 and 16: lease epoch jumps and lease timing, on a fake monotonic clock.
import { readFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import { describe, expect, it } from 'vitest';
import { AGENT_CONDITIONS, LeaseClient, LeaseTiming, computeStatus, type StopReason } from '../src/lease';
import { RelayApiError, type StatusReply } from '../src/relayApi';
import { scriptedRelay } from '../src/testing';
import { seedIdentity } from './support';

const me = seedIdentity(3).deviceId;
const free = (epoch = 1): StatusReply => ({
  lease: { state: 'FREE', epoch },
  offer: false,
  demand: { viewers: 0, waits: 0 },
});

interface Harness {
  readonly lease: LeaseClient;
  readonly clock: { t: number };
  readonly logs: string[];
  readonly stops: StopReason[];
  readonly calls: string[];
}

function harness(
  o: { ttlMs?: number; acquireEpoch?: number; renewFails?: boolean; floor?: number | null } = {},
): Harness {
  const clock = { t: 1_000_000 };
  const logs: string[] = [];
  const stops: StopReason[] = [];
  const api = scriptedRelay({
    postStatus: () => Promise.resolve(free()),
    acquire: () => Promise.resolve({ epoch: o.acquireEpoch ?? 5, ttlMs: o.ttlMs ?? 45_000 }),
    renew: () =>
      o.renewFails === true
        ? Promise.reject(new RelayApiError('unreachable'))
        : Promise.resolve({ ttlMs: o.ttlMs ?? 45_000, yield: false, demand: { viewers: 0, waits: 0 } }),
    release: () => Promise.resolve(),
  });
  const lease = new LeaseClient(me, 'agent-vm', api, () => clock.t, {
    conditions: () => AGENT_CONDITIONS,
    didStopHolding: (r) => void stops.push(r),
  });
  lease.log = (l) => void logs.push(l);
  lease.persistedEpochFloor = () => o.floor ?? null;
  return { lease, clock, logs, stops, calls: api.calls };
}

const becomeHolder = async (h: Harness): Promise<void> => {
  h.lease.start();
  await h.lease.tick(); // connect
  await h.lease.tick(); // acquire (lease is FREE)
};

describe('agent conditions', () => {
  it('are constant: eligible, plugged in, never viewing, agent tier', () => {
    const s = computeStatus(AGENT_CONDITIONS, 'agent-vm');
    expect(s).toMatchObject({ eligible: true, tier: 'agent', viewing: false });
    expect(computeStatus({ ...AGENT_CONDITIONS, viewing: true }, 'agent-vm').viewing).toBe(false);
  });
});

describe('req 15: lease epoch jumps', () => {
  const announce = (h: Harness, epoch: number): Promise<void> =>
    h.lease.handle({ kind: 'lease', lease: { state: 'HELD', holder: 'x', epoch } });

  it('accepts at most 1000 above the highest seen (plus 0.2 per elapsed second) and refuses 10,000 and 2^41', async () => {
    const h = harness();
    await announce(h, 10);
    await announce(h, 1010);
    expect(h.lease.lastKnownLease?.epoch).toBe(1010);
    await announce(h, 2011);
    expect(h.lease.lastKnownLease?.epoch).toBe(1010);
    await announce(h, 11_010);
    expect(h.lease.lastKnownLease?.epoch).toBe(1010);
    await announce(h, 2 ** 41);
    expect(h.lease.lastKnownLease?.epoch).toBe(1010);
    expect(h.logs.length).toBe(3);
    expect(h.logs.every((l) => l.startsWith('lease epoch refused'))).toBe(true);
  });

  it('allows 0.2 more per elapsed second', async () => {
    const h = harness();
    await announce(h, 10);
    h.clock.t += 10_000; // +2 epochs allowed
    await announce(h, 10 + 1002);
    expect(h.lease.lastKnownLease?.epoch).toBe(1012);
    await announce(h, 1012 + 1001);
    expect(h.lease.lastKnownLease?.epoch).toBe(1012);
  });

  it('after a restart the baseline is what the receiver persisted', async () => {
    const h = harness({ floor: 500 });
    await announce(h, 1600);
    expect(h.lease.lastKnownLease).toBeNull();
    await announce(h, 1500);
    expect(h.lease.lastKnownLease?.epoch).toBe(1500);
  });

  it('refuses an epoch above 2^40 even as the first one seen, and a grant the epoch check refuses never makes this device holder', async () => {
    const h = harness();
    await announce(h, 2 ** 40 + 1);
    expect(h.lease.lastKnownLease).toBeNull();
    const g = harness({ acquireEpoch: 2 ** 41 });
    await becomeHolder(g);
    expect(g.lease.state).toBe('follower');
  });
});

describe('req 16: lease timing', () => {
  it('clamps a granted TTL to 45 s: a 10 minute grant still fences after 28 s', async () => {
    expect(LeaseTiming.clampedTTL(600_000)).toBe(45_000);
    expect(LeaseTiming.clampedTTL(-5)).toBe(0);
    expect(LeaseTiming.clampedTTL(Number.NaN)).toBe(0);
    const h = harness({ ttlMs: 600_000, renewFails: true });
    await becomeHolder(h);
    expect(h.lease.state).toBe('holder');
    expect(h.lease.mayRequestGitHub).toBe(true);
    h.clock.t += 27_999;
    expect(h.lease.mayRequestGitHub).toBe(true);
    h.clock.t += 1; // 28 s = 45 s - 15 s fence margin - 2 s guard
    expect(h.lease.mayRequestGitHub).toBe(false);
    await h.lease.tick();
    expect(h.lease.state).not.toBe('holder');
    expect(h.stops).toContain('fenced');
  });

  it('only a holder may request GitHub, never a follower', async () => {
    const h = harness();
    h.lease.start();
    await h.lease.tick();
    expect(h.lease.state).toBe('follower');
    expect(h.lease.mayRequestGitHub).toBe(false);
  });

  it('a successful renew moves the deadline on the monotonic clock', async () => {
    const h = harness();
    await becomeHolder(h);
    h.clock.t += 15_000;
    await h.lease.tick(); // renew
    h.clock.t += 20_000;
    expect(h.lease.mayRequestGitHub).toBe(true);
  });

  it('every deadline runs on the injected monotonic clock, never on wall time', () => {
    const src = readFileSync(fileURLToPath(new URL('../src/lease.ts', import.meta.url)), 'utf8');
    expect(src).not.toMatch(/Date\.now|new Date|performance\.now/);
  });
});

describe('resume after a restart', () => {
  const heldOf = async (): Promise<
    ReturnType<typeof harness> & { held: NonNullable<LeaseClient['held']> }
  > => {
    const h = harness();
    await becomeHolder(h);
    const held = h.lease.held;
    if (held === null) throw new Error('not holding');
    return { ...h, held };
  };

  it('reports the held lease only to the holder', async () => {
    const h = harness();
    expect(h.lease.held).toBeNull();
    h.lease.start();
    await h.lease.tick();
    expect(h.lease.held).toBeNull();
    await h.lease.tick();
    expect(h.lease.held).toMatchObject({ epoch: 5, ttl: 45_000 });
  });

  it('takes a lease back as the holder, without acquiring, and renews on the next tick', async () => {
    const first = await heldOf();
    const second = harness();
    second.clock.t = first.clock.t + 10_000;
    second.lease.start();
    await second.lease.tick(); // connect
    expect(await second.lease.resume(first.held)).toBe(true);
    expect(second.lease.state).toBe('holder');
    expect(second.lease.leaseEpoch).toBe(5);
    await second.lease.tick();
    expect(second.calls).not.toContain('acquire');
    expect(second.calls).toContain('renew');
  });

  it('refuses once the self-fence deadline has passed', async () => {
    const first = await heldOf();
    const second = harness();
    second.clock.t = first.clock.t + 40_000; // 45 s ttl - 15 s margin - 2 s guard = 28 s
    second.lease.start();
    await second.lease.tick();
    expect(await second.lease.resume(first.held)).toBe(false);
    expect(second.lease.state).not.toBe('holder');
  });

  it('refuses a renewal time in the future and a lease already held', async () => {
    const first = await heldOf();
    const second = harness();
    second.lease.start();
    await second.lease.tick();
    expect(await second.lease.resume({ ...first.held, renewedAt: second.clock.t + 1 })).toBe(false);
    expect(await first.lease.resume(first.held)).toBe(false);
  });

  it('does not allow GitHub requests until a renewal has confirmed the resumed lease', async () => {
    const first = await heldOf();
    const second = harness();
    second.lease.start();
    await second.lease.tick();
    expect(await second.lease.resume(first.held)).toBe(true);
    expect(second.lease.mayRequestGitHub).toBe(false);
    await second.lease.tick();
    expect(second.lease.mayRequestGitHub).toBe(true);
  });

  it('drops a resumed lease whose first renewal fails, whatever the failure', async () => {
    const first = await heldOf();
    const second = harness({ renewFails: true });
    second.lease.start();
    await second.lease.tick();
    expect(await second.lease.resume(first.held)).toBe(true);
    await second.lease.tick();
    expect(second.lease.state).not.toBe('holder');
    expect(second.lease.mayRequestGitHub).toBe(false);
    expect(second.stops).toEqual(['lost']);
  });

  it('refuses an epoch below the persisted floor', async () => {
    const first = await heldOf();
    const second = harness({ floor: 10 });
    second.lease.start();
    await second.lease.tick();
    expect(await second.lease.resume(first.held)).toBe(false);
  });
});
