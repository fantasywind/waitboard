import { SELF } from 'cloudflare:test';
import { describe, expect, it } from 'vitest';
import { Sim, errCode } from '../support/sim';
import type { Sim as SimType } from '../support/sim';
import { SETUP_SECRET } from '../support/types';
import { doHarness } from './harness';

interface Socket {
  ws: WebSocket;
  closed: Promise<number>;
}

async function open(sim: SimType): Promise<Socket> {
  const req = await sim.build('GET', '/v1/ws', undefined, { headers: { Upgrade: 'websocket' } });
  const res = await SELF.fetch(req);
  const ws = res.webSocket;
  if (res.status !== 101 || !ws) throw new Error(`upgrade refused ${res.status}`);
  ws.accept();
  const closed = new Promise<number>((resolve) => ws.addEventListener('close', (e) => resolve(e.code)));
  return { ws, closed };
}

describe('WebSockets of the Durable Object', () => {
  it('revoking a device closes every socket it has open (4401) and refuses a new upgrade', async () => {
    const h = await doHarness();
    const mac = await Sim.create(h, 'mac');
    const setup = await mac.setup(SETUP_SECRET);
    const phone = await Sim.create(h, 'ios');
    await mac.pair(phone, setup.body.relayId as string);
    const [one, two] = [await open(phone), await open(phone)];
    const revoked = await mac.post(`/v1/devices/${phone.deviceId}/revoke`, {
      vault: {
        epoch: 2,
        wraps: [{ deviceId: mac.deviceId, wrap: Buffer.alloc(93, 1).toString('base64url') }],
      },
    });
    expect(revoked.status, JSON.stringify(revoked.body)).toBe(200);
    expect(await Promise.all([one.closed, two.closed])).toEqual([4401, 4401]);
    const again = await SELF.fetch(
      await phone.build('GET', '/v1/ws', undefined, { headers: { Upgrade: 'websocket' } }),
    );
    expect(again.status).toBe(401);
    expect(
      errCode({
        status: again.status,
        body: (await again.json()) as Record<string, unknown>,
        headers: again.headers,
      }),
    ).toBe('revoked');
    await h.close();
  });

  it('closes a socket that sends a message over 256 KiB (1009), and any other message (4400)', async () => {
    const h = await doHarness();
    const mac = await Sim.create(h, 'mac');
    expect((await mac.setup(SETUP_SECRET)).status).toBe(201);
    const big = await open(mac);
    big.ws.send('x'.repeat(256 * 1024 + 1));
    expect(await big.closed).toBe(1009);
    const other = await open(mac);
    other.ws.send('{"t":"other"}');
    expect(await other.closed).toBe(4400);
    await h.close();
  });
});
