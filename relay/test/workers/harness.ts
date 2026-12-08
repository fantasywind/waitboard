import { env } from 'cloudflare:workers';
import { SELF, evictDurableObject, runDurableObjectAlarm, runInDurableObject } from 'cloudflare:test';
import type { Env } from '../../src/cloudflare/env';
import type { RelayHub } from '../../src/cloudflare/relay-hub';
import type { ApnsPush, RelayConfig, ServerMessage } from '../../src/core/ports';
import type { Sim } from '../support/sim';
import type { Harness } from '../support/types';
import { SETUP_SECRET } from '../support/types';

const START = 1_800_000_000_000;
const tick = (): Promise<void> => new Promise((r) => setTimeout(r, 5));

export function relayStub(): DurableObjectStub<RelayHub> {
  return (env as unknown as Env).RELAY.getByName('relay-v1');
}

/** The Durable Object behind the Worker, driven through SELF with a frozen, test-controlled clock. */
export async function doHarness(config: Partial<RelayConfig> = {}): Promise<Harness> {
  const stub = relayStub();
  let now = START;
  const log = new Map<string, ServerMessage[]>();
  const sockets: WebSocket[] = [];
  await runInDurableObject(stub, async (hub) => {
    hub.setClockForTest(now);
    await hub.resetForTest({ setupSecret: SETUP_SECRET, rateLimitPerMinute: 100_000, ...config });
  });
  const hooks: { agentStarts: number; agentStops: number; pushes: ApnsPush[] } = {
    agentStarts: 0,
    agentStops: 0,
    pushes: [],
  };
  const sync = async (): Promise<void> => {
    const stats = await runInDurableObject(stub, (hub) => hub.testStats());
    hooks.agentStarts = stats.agentStarts;
    hooks.agentStops = stats.agentStops;
    hooks.pushes = stats.pushes;
  };
  const connect = async (sim: Sim): Promise<void> => {
    const req = await sim.build('GET', '/v1/ws', undefined, { headers: { Upgrade: 'websocket' } });
    const res = await SELF.fetch(req);
    const ws = res.webSocket;
    if (res.status !== 101 || !ws) throw new Error(`ws upgrade failed: ${res.status} ${await res.text()}`);
    ws.accept();
    ws.addEventListener('message', (e) => {
      const l = log.get(sim.deviceId) ?? [];
      l.push(JSON.parse(e.data as string) as ServerMessage);
      log.set(sim.deviceId, l);
    });
    sockets.push(ws);
    await tick();
  };
  return {
    fetch: async (req) => {
      const res = await SELF.fetch(req);
      await tick();
      await sync();
      return res;
    },
    now: () => now,
    advance: async (ms) => {
      now += ms;
      await runInDurableObject(stub, (hub) => hub.setClockForTest(now));
      await runDurableObjectAlarm(stub);
      await tick();
      await sync();
    },
    messages: (id) => log.get(id) ?? [],
    connect,
    hooks,
    restart: async () => {
      await evictDurableObject(stub, { webSockets: 'hibernate' });
      await runInDurableObject(stub, (hub) => hub.setClockForTest(now));
    },
    close: async () => {
      for (const ws of sockets.splice(0)) {
        try {
          ws.close(1000, 'test done');
        } catch {
          // already closed
        }
      }
      await runInDurableObject(stub, (hub) => hub.setClockForTest(null));
    },
  };
}
