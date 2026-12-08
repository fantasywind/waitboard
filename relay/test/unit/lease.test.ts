import { describe, expect, it } from 'vitest';
import { LEASE_TTL, MIN_HOLD, SCORE_MARGIN } from '../../src/core/constants';
import type { Candidate } from '../../src/core/lease';
import {
  bestCandidate,
  cloudAgentDecision,
  compareCandidates,
  freedPatch,
  findChallenger,
  grantedPatch,
  isDebounced,
  isFresh,
  toCandidate,
} from '../../src/core/lease';
import type { DeviceRow, LeaseRow } from '../../src/core/types';

const cand = (o: Partial<Candidate> & { id: string }): Candidate => ({
  kind: 'mac',
  tier: 'human',
  score: 100,
  usable: true,
  skipped: false,
  ...o,
});

const row = (o: Partial<DeviceRow>): DeviceRow => ({
  device_id: 'd',
  kind: 'mac',
  role: 'owner',
  sign_pub: '',
  kx_pub: '',
  approval: null,
  approval_sig: null,
  approved_by: null,
  meta_env: null,
  status_env: null,
  eligible: 1,
  score: 100,
  tier: 'human',
  viewing: 0,
  ineligible_reason: null,
  protocol: 1,
  schema_v: 1,
  status_at: 1000,
  eligible_since: 0,
  debounce: 0,
  skip_until: null,
  push_token: null,
  push_env: null,
  la_start_token: null,
  la_token: null,
  created_at: 0,
  last_seen: 0,
  revoked_at: null,
  leave: null,
  ...o,
});

describe('candidate ranking (4.5)', () => {
  it('orders by tier, then score, then smaller device id', () => {
    const human = cand({ id: 'b', score: 10 });
    const agent = cand({ id: 'a', tier: 'agent', kind: 'agent-vm', score: 900 });
    expect([agent, human].sort(compareCandidates).map((c) => c.id)).toEqual(['b', 'a']);
    expect(
      [cand({ id: 'z', score: 50 }), cand({ id: 'a', score: 50 }), cand({ id: 'm', score: 60 })]
        .sort(compareCandidates)
        .map((c) => c.id),
    ).toEqual(['m', 'a', 'z']);
  });

  it('VM agent beats cloud agent; unusable and skipped devices never win', () => {
    const vm = cand({ id: 'v', tier: 'agent', kind: 'agent-vm', score: 20 });
    const cf = cand({ id: 'c', tier: 'agent', kind: 'agent-cf', score: 10 });
    expect(bestCandidate([cf, vm])?.id).toBe('v');
    expect(bestCandidate([cand({ id: 'x', usable: false }), cand({ id: 'y', skipped: true })])).toBeNull();
  });

  it('toCandidate honours eligibility, freshness, debounce and skip windows', () => {
    expect(toCandidate(row({}), 1000 + 40_000).usable).toBe(true);
    expect(toCandidate(row({}), 1000 + 40_001).usable).toBe(false);
    expect(isFresh(row({ status_at: null }), 0)).toBe(false);
    expect(toCandidate(row({ eligible: 0 }), 1000).usable).toBe(false);
    expect(toCandidate(row({ revoked_at: 1 }), 1000).usable).toBe(false);
    expect(isDebounced(row({ debounce: 1, eligible_since: 5000 }), 14_999)).toBe(true);
    expect(isDebounced(row({ debounce: 1, eligible_since: 5000 }), 15_000)).toBe(false);
    expect(isDebounced(row({ debounce: 1, eligible_since: null }), 99_999)).toBe(true);
    expect(toCandidate(row({ skip_until: 5000 }), 4999).skipped).toBe(true);
    expect(toCandidate(row({ skip_until: 5000 }), 5000).skipped).toBe(false);
  });
});

describe('hand-over rules (4.6)', () => {
  const mac = cand({ id: 'mac', score: 100 });
  const phone = cand({ id: 'phone', kind: 'ios', score: 100 - SCORE_MARGIN });
  const vm = cand({ id: 'vm', tier: 'agent', kind: 'agent-vm', score: 20 });
  const cf = cand({ id: 'cf', tier: 'agent', kind: 'agent-cf', score: 10 });

  it('rule 3: human challenger needs score >= holder + 25 and a 120 s hold', () => {
    const better = cand({ id: 'x', score: phone.score + SCORE_MARGIN });
    expect(findChallenger(phone, [better], MIN_HOLD)?.id).toBe('x');
    expect(findChallenger(phone, [better], MIN_HOLD - 1)).toBeNull();
    expect(
      findChallenger(phone, [cand({ id: 'x', score: phone.score + SCORE_MARGIN - 1 })], MIN_HOLD),
    ).toBeNull();
    expect(findChallenger(mac, [phone], 10 * MIN_HOLD)).toBeNull();
  });

  it('rule 3: an agent never challenges a human, an unusable device never challenges', () => {
    expect(
      findChallenger(phone, [cand({ id: 'v', tier: 'agent', kind: 'agent-vm', score: 999 })], MIN_HOLD),
    ).toBeNull();
    expect(findChallenger(phone, [cand({ id: 'x', score: 999, usable: false })], MIN_HOLD)).toBeNull();
  });

  it('rule 2: any usable human takes over from an agent immediately', () => {
    expect(findChallenger(vm, [cand({ id: 'weak', score: -50 })], 0)?.id).toBe('weak');
    expect(findChallenger(cf, [phone], 0)?.id).toBe('phone');
    expect(findChallenger(vm, [cf], MIN_HOLD)).toBeNull();
  });

  it('rule 4: the VM agent replaces the cloud agent after 120 s with margin 0', () => {
    expect(findChallenger(cf, [vm], MIN_HOLD - 1)).toBeNull();
    expect(findChallenger(cf, [vm], MIN_HOLD)?.id).toBe('vm');
  });
});

describe('patches', () => {
  const lease: LeaseRow = {
    state: 'FREE',
    holder: null,
    epoch: 41,
    granted_at: null,
    expires_at: null,
    successor: null,
    handoff_deadline: null,
    offered_to: null,
    offer_expires_at: null,
    last_release_reason: null,
    freed_at: null,
    yield_blocked_epoch: -1,
  };

  it('a grant increments the epoch and sets the 45 s ttl', () => {
    expect(grantedPatch(lease, 1000, 'd')).toMatchObject({
      state: 'HELD',
      holder: 'd',
      epoch: 42,
      granted_at: 1000,
      expires_at: 1000 + LEASE_TTL,
    });
  });

  it('freeing keeps the epoch (grants advance it) and can carry an offer', () => {
    const p = freedPatch(5, 'expired', { to: 'x', expiresAt: 9 });
    expect(p).toMatchObject({
      state: 'FREE',
      holder: null,
      offered_to: 'x',
      offer_expires_at: 9,
      last_release_reason: 'expired',
      freed_at: 5,
    });
    expect('epoch' in p).toBe(false);
  });
});

describe('cloud agent start decision (8.3)', () => {
  const base = {
    enabled: true,
    hasBundle: true,
    leaseFree: true,
    freeForMs: 6000,
    anyUsableCandidate: false,
    viewers: 0,
    waits: 0,
    lastStartMs: null,
    now: 10_000_000,
  };
  it('starts after 5 s FREE with nobody eligible, once enabled and enrolled', () => {
    expect(cloudAgentDecision(base)).toBe('start');
    expect(cloudAgentDecision({ ...base, freeForMs: 4999 })).toBe('none');
    expect(cloudAgentDecision({ ...base, enabled: false })).toBe('none');
    expect(cloudAgentDecision({ ...base, hasBundle: false })).toBe('none');
    expect(cloudAgentDecision({ ...base, anyUsableCandidate: true })).toBe('none');
    expect(cloudAgentDecision({ ...base, leaseFree: false })).toBe('none');
  });
  it('waits for demand or the 30 minute sweep after a start, with a 60 s cooldown', () => {
    expect(cloudAgentDecision({ ...base, lastStartMs: base.now - 30_000, waits: 1 })).toBe('none');
    expect(cloudAgentDecision({ ...base, lastStartMs: base.now - 120_000 })).toBe('none');
    expect(cloudAgentDecision({ ...base, lastStartMs: base.now - 120_000, viewers: 1 })).toBe('start');
    expect(cloudAgentDecision({ ...base, lastStartMs: base.now - 30 * 60_000 })).toBe('start');
  });
});
