// A Live Activity stage as a holder posts it: what the relay sees in clear, which token each stage is pushed to, and what the push carries.
// The planner and the runtime wiring are tested in packages/engine and packages/agent; this is the relay's side of the same flow.
import { describe, expect, it } from 'vitest';
import {
  base32Encode,
  genesisDigest,
  identityFrom,
  MemoryKeyStore,
  RelaySession,
  VaultKeyring,
  type RelayApi,
} from '@waitboard/relay-crypto';
import { apnsHeaders, apnsPayload } from '../../src/core/apns';
import { pushTarget } from '../../src/core/events';
import type { DeviceRow } from '../../src/core/types';

const RELAY_BYTES = new Uint8Array(16).fill(7);
const holderIdentity = identityFrom(new Uint8Array(32).fill(3), new Uint8Array(32).fill(0x83));
const phoneId = 'phonephonephonephonephonephonephone';
const WIDGET = 'Aq-_'.repeat(20);

const holder = (): RelaySession => {
  const store = new MemoryKeyStore();
  const keyring = new VaultKeyring(store);
  keyring.install(new Uint8Array(32).fill(5), 1, genesisDigest(RELAY_BYTES), holderIdentity.deviceId);
  return new RelaySession({
    config: {
      relayURL: 'https://relay.example',
      relayId: base32Encode(RELAY_BYTES),
      deviceId: holderIdentity.deviceId,
      kind: 'mac',
      role: 'owner',
    },
    identity: holderIdentity,
    keyring,
    api: { clockOffsetMs: 0 } as RelayApi,
    store,
    now: () => 1_800_000_000_000,
  });
};

const state = {
  type: 'live',
  rowId: 'acme/secret-repo#219',
  repo: 'acme/secret-repo',
  ref: '#219',
  title: 'Add rate limiting',
  phase: 'running',
  done: 1,
  total: 3,
  line: 'integration running',
  failedNames: ['lint'],
};

const phone = (over: Partial<DeviceRow> = {}): DeviceRow =>
  ({
    device_id: phoneId,
    kind: 'ios',
    push_token: 'cd'.repeat(32),
    push_env: 'production',
    la_start_token: '11'.repeat(32),
    la_token: '22'.repeat(32),
    revoked_at: null,
    ...over,
  }) as DeviceRow;

describe('a holder-built live post at the relay', () => {
  const session = holder();
  const stages = ['start', 'update', 'end'] as const;

  it('shows the relay only the stage, an opaque collapse id and the targets', () => {
    for (const stage of stages) {
      const post = session.makeEvent(
        { ...state, stage },
        'live-mo4x9z',
        [`live-mo4x9z:${stage}:1`],
        [phoneId],
        1,
        stage,
      );
      expect(post.live).toBe(stage);
      expect(post.targets).toEqual([phoneId]);
      expect(post.collapseId).toBe('live-mo4x9z');
      // everything the relay can read: the post as sent and the headers and payload of the push it makes from it
      const push = {
        token: 'aa',
        environment: 'production' as const,
        collapseId: post.collapseId,
        eventId: post.id,
        envelope: post.eventEnv,
        live: stage,
        liveWidget: WIDGET,
      };
      // the sealed fields are random base64url: short words like "219" can occur in them by chance, so they are left out of the text search
      const sealedFields = new Set(['eventEnv', 'envelope', 'liveWidget', 'w']);
      const seen = JSON.stringify(
        [post, apnsHeaders(push, 'app.test', 0), apnsPayload(push, 0)],
        (k, v: unknown) => (sealedFields.has(k) ? '<sealed>' : v),
      );
      expect(seen).not.toMatch(/secret-repo|219|rate limiting|integration|lint|running|failed/i);
      expect(apnsPayload(push, 0).aps['content-state']).toEqual({
        v: 2,
        id: post.id,
        c: 'live-mo4x9z',
        s: stage,
        w: WIDGET,
      });
      // the vault-sealed envelope is not in the push at all
      expect(JSON.stringify(apnsPayload(push, 0))).not.toContain(post.eventEnv);
    }
  });

  it('picks the push-to-start token for a start and the activity token for an update and an end', () => {
    const d = phone();
    expect(pushTarget(d, 'start')).toEqual({ token: '11'.repeat(32), env: 'production' });
    expect(pushTarget(d, 'update')).toEqual({ token: '22'.repeat(32), env: 'production' });
    expect(pushTarget(d, 'end')).toEqual({ token: '22'.repeat(32), env: 'production' });
    // never the alert token, and nothing without the right token
    expect(pushTarget(phone({ la_token: null }), 'update')).toBeNull();
    expect(pushTarget(phone({ la_start_token: null }), 'start')).toBeNull();
    expect(pushTarget(phone({ revoked_at: 1 }), 'start')).toBeNull();
    expect(pushTarget(phone({ kind: 'mac' }), 'start')).toBeNull();
  });
});
