// Shared fixtures: deterministic identities, a relay id, a vault key and a session wired to a scripted relay.
import { base32Encode, base64urlEncode } from '../src/encoding';
import { EnvelopeReceiver } from '../src/envelope';
import { identityFrom, MemoryKeyStore, type DeviceIdentity, type DeviceRole } from '../src/identity';
import { parseRelayId, type PairingLink } from '../src/pairing';
import type { Approval, DeviceRecord, RelayApi } from '../src/relayApi';
import { RelaySession, type RelayConfig } from '../src/session';
import { approvePairing, deviceRecord, newPairingLink, scriptedRelay } from '../src/testing';
import { VaultKeyring, genesisDigest, sealWrap } from '../src/vault';
import { makeClaim } from '../src/pairing';

export const seedIdentity = (n: number): DeviceIdentity =>
  identityFrom(new Uint8Array(32).fill(n), new Uint8Array(32).fill(n + 0x80));
export const RELAY_BYTES = new Uint8Array(16).fill(7);
export const RELAY_TEXT = base32Encode(RELAY_BYTES);
export const RELAY = (() => {
  const r = parseRelayId(RELAY_TEXT);
  if (r === null) throw new Error('relay id');
  return r;
})();
export const VAULT_KEY = new Uint8Array(32).fill(5);
export const NOW = 1_800_000_000_000;

export interface World {
  readonly owner: DeviceIdentity;
  readonly agent: DeviceIdentity;
  readonly store: MemoryKeyStore;
  readonly keyring: VaultKeyring;
  readonly config: RelayConfig;
  readonly clock: { now: number };
  readonly api: RelayApi & { readonly calls: string[] };
  readonly session: RelaySession;
}

/** An agent (identity 3) that joined a relay owned by identity 1, at vault epoch 1, with the owner as its only root. */
export function makeWorld(script: Partial<RelayApi> = {}, opts: { role?: DeviceRole } = {}): World {
  const owner = seedIdentity(1);
  const agent = seedIdentity(3);
  const store = new MemoryKeyStore();
  const keyring = new VaultKeyring(store);
  keyring.install(VAULT_KEY, 1, genesisDigest(RELAY_BYTES), owner.deviceId);
  const config: RelayConfig = {
    relayURL: 'https://relay.example',
    relayId: RELAY_TEXT,
    deviceId: agent.deviceId,
    kind: 'agent-vm',
    role: opts.role ?? 'agent',
  };
  const clock = { now: NOW };
  const api = scriptedRelay(script);
  const session = new RelaySession({
    config,
    identity: agent,
    keyring,
    api,
    store,
    trustedSeeds: new Map([[owner.deviceId, 'owner']]),
    now: () => clock.now,
  });
  return { owner, agent, store, keyring, config, clock, api, session };
}

/** A session of the owner (identity 1) at the same vault epoch, used to produce objects the agent receives. */
export function makeOwnerSession(
  w: Pick<World, 'owner' | 'agent'>,
  script: Partial<RelayApi> = {},
  extraTrusted: ReadonlyMap<string, DeviceRole> = new Map(),
): RelaySession {
  const store = new MemoryKeyStore();
  const keyring = new VaultKeyring(store);
  keyring.install(VAULT_KEY, 1, genesisDigest(RELAY_BYTES), w.owner.deviceId);
  const config: RelayConfig = {
    relayURL: 'https://relay.example',
    relayId: RELAY_TEXT,
    deviceId: w.owner.deviceId,
    kind: 'mac',
    role: 'owner',
  };
  return new RelaySession({
    config,
    identity: w.owner,
    keyring,
    api: scriptedRelay(script),
    store,
    trustedSeeds: new Map([[w.agent.deviceId, 'agent'], ...extraTrusted]),
    now: () => NOW,
  });
}

/** A receiver-only world: no session, just what `EnvelopeReceiver.check` takes. */
export const newReceiver = (store = new MemoryKeyStore()): EnvelopeReceiver =>
  new EnvelopeReceiver(store, RELAY_TEXT, NOW);

export interface Admitted {
  readonly link: PairingLink;
  readonly approval: Approval;
  readonly signature: string;
  readonly record: DeviceRecord;
}

/** `approver` admits `child` (kind and role as given) the way an owner device does, at vault epoch 1. */
export function admit(
  approver: DeviceIdentity,
  child: DeviceIdentity,
  kind: 'mac' | 'ios' | 'agent-vm' | 'agent-cf',
  role: DeviceRole,
  trusted: readonly string[] = [approver.deviceId],
): Admitted {
  const link = newPairingLink('https://relay.example', approver);
  const claim = makeClaim(link, child, kind, { name: 'n', model: 'm' });
  const a = approvePairing({
    link,
    claim,
    approver,
    relay: RELAY,
    vaultKey: VAULT_KEY,
    vaultEpoch: 1,
    vaultDigest: genesisDigest(RELAY_BYTES),
    role,
    trusted,
    trustedOwners: [approver.deviceId],
    revoked: [],
  });
  return { link, approval: a.approval, signature: a.signature, record: deviceRecord(child, kind, role, a) };
}

export const wrapFor = (id: DeviceIdentity, epoch: number, key = VAULT_KEY): string =>
  base64urlEncode(sealWrap(key, id.kxPub, id.deviceIdBytes, epoch, RELAY_BYTES));
