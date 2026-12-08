import { SELF, runInDurableObject } from 'cloudflare:test';
import { describe, expect, it } from 'vitest';
import { Sim } from '../support/sim';
import { SETUP_SECRET } from '../support/types';
import { doHarness, relayStub } from './harness';

const info = async (): Promise<Record<string, unknown>> =>
  (await (await SELF.fetch('https://relay.test/v1/info')).json()) as Record<string, unknown>;

describe('GET /v1/info in the Worker', () => {
  it('is answered from the Worker cache without reaching the Durable Object, and setup refreshes it', async () => {
    const h = await doHarness();
    const first = await info();
    expect(first.initialized).toBe(false);
    const stub = relayStub();
    const direct = await stub.fetch('https://relay.test/v1/info');
    expect(((await direct.json()) as Record<string, unknown>).initialized).toBe(false);
    const mac = await Sim.create(h, 'mac');
    expect((await mac.setup(SETUP_SECRET)).status).toBe(201);
    // a setup through the Worker clears this isolate's cache at once
    expect((await info()).initialized).toBe(true);
    // the DO is wiped without going through the Worker: the cache still serves the old answer
    await runInDurableObject(stub, (hub) => hub.resetForTest({ setupSecret: SETUP_SECRET }));
    expect((await info()).initialized).toBe(true);
    const res = await SELF.fetch('https://relay.test/v1/info');
    expect(res.headers.get('WB-Server-Time')).toMatch(/^\d+$/);
    expect(res.headers.get('content-type')).toContain('application/json');
    await h.close();
  });
});
