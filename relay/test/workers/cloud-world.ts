// A relay with the cloud agent enabled, an owner ("Mac") and a second device ("iPhone"), all with real crypto (relay-crypto), in workerd.
// The cloud agent polls the fake GitHub of vitest.workers.config.ts (a golden scenario); the test chooses the round.
import { env } from 'cloudflare:workers';
import { SELF, runDurableObjectAlarm, runInDurableObject } from 'cloudflare:test';
import type { HttpReply, HttpRequest } from '@waitboard/relay-crypto';
import type { CloudAgent } from '../../src/cloudflare/cloud-agent';
import type { Env } from '../../src/cloudflare/env';
import type { RelayHub } from '../../src/cloudflare/relay-hub';
import { AGENT_SEAL_KEY } from '../support/cloud-constants';
import { SCENARIO_T0, ownerWorld } from '../support/cloud-owner';
import type { Member, OwnerWorld } from '../support/cloud-owner';
import { SETUP_SECRET } from '../support/types';

export type { Member };
export const T0 = SCENARIO_T0;
export const S = 1000;
const GITHUB = 'http://127.0.0.1:9912';

const e = env as unknown as Env;
export const hubStub = (): DurableObjectStub<RelayHub> => e.RELAY.getByName('relay-v1');
export const agentStub = (): DurableObjectStub<CloudAgent> => e.AGENT.getByName('agent');

export const sleep = (ms: number): Promise<void> => new Promise((r) => setTimeout(r, ms));

/** The fake GitHub's control and log endpoints (they go through the same outbound service as the agent's requests). */
export const github = {
  round: async (n: number): Promise<void> => {
    await fetch(`${GITHUB}/__round/${n}`, { method: 'POST' });
  },
  log: async (): Promise<string[]> => {
    const t = await (await fetch(`${GITHUB}/__log`)).text();
    return t === '' ? [] : t.split('\n');
  },
};

export interface CloudWorld extends OwnerWorld {
  now(): number;
  /** Moves the relay, the agent and every device's clock together, then lets the relay's alarm and its background work run. */
  advance(ms: number): Promise<void>;
  /** One alarm of the cloud agent (the clock first moves `ms`). Returns whether an alarm was due. */
  agentStep(ms?: number): Promise<boolean>;
}

const transport = async (req: HttpRequest): Promise<HttpReply> => {
  const res = await SELF.fetch(
    new Request(req.url, {
      method: req.method,
      headers: { ...req.headers },
      ...(req.body === null ? {} : { body: req.body }),
    }),
  );
  return {
    status: res.status,
    headers: Object.fromEntries([...res.headers].map(([k, v]) => [k.toLowerCase(), v])),
    body: new Uint8Array(await res.arrayBuffer()),
  };
};

export async function cloudWorld(): Promise<CloudWorld> {
  let now = T0;
  await runInDurableObject(agentStub(), (a) => {
    a.setClockForTest(now);
  });
  await agentStub().stop();
  await runInDurableObject(agentStub(), (a) => {
    a.setClockForTest(now);
  });
  await runInDurableObject(hubStub(), async (hub) => {
    hub.setClockForTest(now);
    await hub.resetForTest(
      {
        setupSecret: SETUP_SECRET,
        rateLimitPerMinute: 100_000,
        cloudAgent: true,
        agentSealKey: AGENT_SEAL_KEY,
      },
      true,
    );
  });
  await github.round(0);
  const owner = await ownerWorld({
    base: 'https://relay.test',
    transport,
    now: () => now,
    setupSecret: SETUP_SECRET,
  });
  const world: CloudWorld = {
    ...owner,
    now: () => now,
    advance: async (ms) => {
      now += ms;
      await runInDurableObject(agentStub(), (a) => {
        a.setClockForTest(now);
      });
      await runInDurableObject(hubStub(), (hub) => {
        hub.setClockForTest(now);
      });
      await runDurableObjectAlarm(hubStub());
      await sleep(20);
    },
    agentStep: async (ms = 0) => {
      if (ms > 0) await world.advance(ms);
      const ran = await runDurableObjectAlarm(agentStub());
      await sleep(10);
      return ran;
    },
  };
  return world;
}
