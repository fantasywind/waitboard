// An agent and an owner on one fake relay, with the real engine behind the agent.
import {
  genesisDigest,
  identityFrom,
  MemoryKeyStore,
  RelaySession,
  VaultKeyring,
  base32Encode,
  type DeviceIdentity,
  type DeviceKind,
  type DeviceRole,
  type RelayConfig,
} from '@waitboard/relay-crypto';
import { createEngine, type Engine } from '@waitboard/engine';
import { fakePorts, t0, type FakePorts } from '../../../engine/test/support/fakes';
import { AgentRuntime } from '../../src/runtime/runtime';
import { wireCodec } from '../../src/runtime/wire';
import { FakeRelay } from './fakeRelay';

export const seedIdentity = (n: number): DeviceIdentity =>
  identityFrom(new Uint8Array(32).fill(n), new Uint8Array(32).fill(n + 0x80));
const RELAY_BYTES = new Uint8Array(16).fill(7);
export const RELAY_TEXT = base32Encode(RELAY_BYTES);
const VAULT_KEY = new Uint8Array(32).fill(5);

export const sessionFor = (
  relay: FakeRelay,
  me: DeviceIdentity,
  kind: DeviceKind,
  role: DeviceRole,
  others: ReadonlyMap<string, DeviceRole>,
  now: () => number,
): RelaySession => {
  const store = new MemoryKeyStore();
  const keyring = new VaultKeyring(store);
  keyring.install(VAULT_KEY, 1, genesisDigest(RELAY_BYTES), seedIdentity(1).deviceId);
  const config: RelayConfig = {
    relayURL: 'https://relay.example',
    relayId: RELAY_TEXT,
    deviceId: me.deviceId,
    kind,
    role,
  };
  return new RelaySession({
    config,
    identity: me,
    keyring,
    api: relay.api(me.deviceId),
    store,
    trustedSeeds: others,
    now,
    codec: wireCodec,
  });
};

export interface World {
  readonly relay: FakeRelay;
  readonly ports: FakePorts;
  readonly owner: DeviceIdentity;
  readonly agent: DeviceIdentity;
  readonly ownerSession: RelaySession;
  readonly agentSession: RelaySession;
  readonly engine: Engine;
  readonly runtime: AgentRuntime;
  readonly lines: string[];
  /** Pending `delay` calls: resolve them with `fire`. */
  readonly timers: { ms: number; resolve: () => void }[];
}

export async function makeWorld(
  kind: DeviceKind = 'agent-vm',
  extraOwners: readonly DeviceIdentity[] = [],
): Promise<World> {
  const ports = fakePorts();
  const relay = new FakeRelay();
  relay.now = () => ports.clock.now();
  const owner = seedIdentity(1);
  const agent = seedIdentity(3);
  const now = (): number => ports.clock.now();
  const ownerSession = sessionFor(relay, owner, 'mac', 'owner', new Map([[agent.deviceId, 'agent']]), now);
  const agentSession = sessionFor(
    relay,
    agent,
    kind,
    'agent',
    new Map<string, DeviceRole>([
      [owner.deviceId, 'owner'],
      ...extraOwners.map((d) => [d.deviceId, 'owner'] as const),
    ]),
    now,
  );
  const engine = await createEngine(ports, {
    githubAPI: 'https://api.github.test',
    mode: 'follower',
    checkpoint: 'none',
  });
  const lines: string[] = [];
  const timers: { ms: number; resolve: () => void }[] = [];
  const runtime = new AgentRuntime({
    session: agentSession,
    engine,
    kind,
    clock: ports.clock,
    delay: (ms) => new Promise<void>((resolve) => timers.push({ ms, resolve })),
    log: (l) => lines.push(l),
  });
  return { relay, ports, owner, agent, ownerSession, agentSession, engine, runtime, lines, timers };
}

/** Run `n` ticks one second apart. */
export async function ticks(w: World, n: number, stepMs = 1000): Promise<void> {
  for (let i = 0; i < n; i++) {
    await w.runtime.tick();
    w.ports.clock.advance(stepMs);
  }
}

export { t0 };
