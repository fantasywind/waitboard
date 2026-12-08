import { describe, expect, it } from 'vitest';
import {
  genesisDigest,
  MemoryKeyStore,
  RelaySession,
  saveIdentity,
  VaultKeyring,
  verifyLeave,
  base64urlDecode,
  RelayApiError,
  type LeaveDeclaration,
  type RelayHttpClient,
} from '@waitboard/relay-crypto';
import { leaveRelay } from '../src/node/leave';
import { FakeRelay } from './support/fakeRelay';
import { RELAY_TEXT, seedIdentity } from './support/world';

const setup = (): { relay: FakeRelay; store: MemoryKeyStore; session: RelaySession } => {
  const relay = new FakeRelay();
  const agent = seedIdentity(3);
  const store = new MemoryKeyStore();
  saveIdentity(store, agent);
  const keyring = new VaultKeyring(store);
  const relayBytes = new Uint8Array(16).fill(7);
  keyring.install(new Uint8Array(32).fill(5), 1, genesisDigest(relayBytes), seedIdentity(1).deviceId);
  const session = new RelaySession({
    config: {
      relayURL: 'https://relay.example',
      relayId: RELAY_TEXT,
      deviceId: agent.deviceId,
      kind: 'agent-vm',
      role: 'agent',
    },
    identity: agent,
    keyring,
    api: relay.api(agent.deviceId),
    store,
    trustedSeeds: new Map([[seedIdentity(1).deviceId, 'owner']]),
  });
  return { relay, store, session };
};

describe('leaveRelay', () => {
  it('sends a signed declaration for the epoch it holds and forgets the identity', async () => {
    const { store, session } = setup();
    const sent: { deviceId: string; leave: LeaveDeclaration | undefined }[] = [];
    const client: Pick<RelayHttpClient, 'revokeDevice'> = {
      revokeDevice: (deviceId, leave) => {
        sent.push({ deviceId, leave });
        return Promise.resolve();
      },
    };
    const failure = await leaveRelay(session, client, store);
    expect(failure).toBeNull();
    expect(store.names()).toEqual([]);
    expect(sent).toHaveLength(1);
    expect(sent[0]?.deviceId).toBe(session.deviceId);
    const body = { leave: sent[0]?.leave as LeaveDeclaration };
    expect(body.leave.vaultEpoch).toBe(1);
    expect(
      verifyLeave(
        body.leave,
        session.deviceId,
        session.identity.signPub,
        session.identity.kxPub,
        session.relayId.bytes,
        body.leave.timestamp,
      ),
    ).toBe(true);
    expect(base64urlDecode(body.leave.sig)).not.toBeNull();
  });

  it('forgets the identity even when the relay does not take the declaration', async () => {
    const { store, session } = setup();
    const client: Pick<RelayHttpClient, 'revokeDevice'> = {
      revokeDevice: () => Promise.reject(new RelayApiError('unreachable')),
    };
    const failure = await leaveRelay(session, client, store);
    expect(failure).toBeInstanceOf(RelayApiError);
    expect(store.names()).toEqual([]);
  });
});
