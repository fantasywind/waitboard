import http from 'node:http';
import type { Server as HttpServer } from 'node:http';
import type { AddressInfo } from 'node:net';
import { serve } from '@hono/node-server';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import WebSocket from 'ws';
import type { ServerMessage } from '../../src/core/ports';
import { createNodeRelay } from '../../src/node/server';
import type { NodeRelay } from '../../src/node/server';
import { Sim, errCode } from '../support/sim';
import { SETUP_SECRET } from '../support/types';

/** The real Node server: Hono over HTTP, the ws upgrade and the setTimeout scheduler, on an ephemeral port. */
describe('node server (real HTTP and WebSocket)', () => {
  let relay: NodeRelay;
  let server: HttpServer;
  let base = '';
  const target = {
    now: (): number => Date.now(),
    fetch: (req: Request): Promise<Response> =>
      fetch(new Request(req.url.replace('https://relay.test', base), req)),
  };

  beforeAll(async () => {
    relay = createNodeRelay({ config: { setupSecret: SETUP_SECRET, rateLimitPerMinute: 10_000 } });
    server = serve({ fetch: relay.app.fetch, port: 0, hostname: '127.0.0.1' }) as HttpServer;
    relay.attach(server);
    await new Promise<void>((r) => server.once('listening', () => r()));
    base = `http://127.0.0.1:${(server.address() as AddressInfo).port}`;
  });
  afterAll(async () => {
    relay.close();
    await new Promise<void>((r) => server.close(() => r()));
  });

  const open = async (
    sim: Sim,
    headers: Record<string, string> = {},
  ): Promise<{ ws: WebSocket; msgs: ServerMessage[] }> => {
    const req = await sim.build('GET', '/v1/ws');
    const h = Object.fromEntries(req.headers.entries());
    const ws = new WebSocket(`${base.replace('http', 'ws')}/v1/ws`, { headers: { ...h, ...headers } });
    const msgs: ServerMessage[] = [];
    ws.on('message', (d) => msgs.push(JSON.parse(d.toString()) as ServerMessage));
    await new Promise<void>((resolve, reject) => {
      ws.once('open', () => resolve());
      ws.once('unexpected-response', (_q, res) => reject(new Error(`upgrade refused ${res.statusCode}`)));
      ws.once('error', reject);
    });
    return { ws, msgs };
  };
  const until = async (cond: () => boolean): Promise<void> => {
    for (let i = 0; i < 100 && !cond(); i++) await new Promise((r) => setTimeout(r, 10));
    expect(cond()).toBe(true);
  };

  it('serves setup, pairing, lease and WebSocket fan-out over the network', async () => {
    const mac = await Sim.create(target, 'mac');
    const setup = await mac.setup(SETUP_SECRET);
    expect(setup.status).toBe(201);
    const phone = await Sim.create(target, 'ios');
    await mac.pair(phone, setup.body.relayId);

    const { ws, msgs } = await open(phone);
    await until(() => msgs.some((m) => m.t === 'hello'));
    expect(msgs[0]).toMatchObject({ t: 'hello', protocol: 1, vaultEpoch: 1 });

    await mac.status({ score: 155 });
    const e = (await mac.acquire()).body.epoch as number;
    await until(() => msgs.some((m) => m.t === 'lease' && m.lease.state === 'HELD'));
    expect((await mac.post('/v1/blobs/view', mac.viewBody(e, 1))).status).toBe(204);
    await until(() => msgs.some((m) => m.t === 'view'));

    ws.send('{"t":"ping"}');
    await until(() => msgs.some((m) => m.t === 'pong'));
    const closed = new Promise<number>((r) => ws.once('close', (code) => r(code)));
    ws.send('{"t":"other"}');
    expect(await closed).toBe(4400);
  });

  it('refuses an unsigned or revoked WebSocket upgrade with the JSON error', async () => {
    const stranger = await Sim.create(target, 'mac');
    await expect(open(stranger)).rejects.toThrow('upgrade refused 401');
  });

  it('answers unknown routes with the JSON error shape', async () => {
    const res = await fetch(`${base}/v1/nope`);
    expect(res.status).toBe(404);
    const mac = await Sim.create(target, 'mac');
    expect(errCode(await mac.get('/v1/devices'))).toBe('unknown_device');
  });

  it('revoking a device closes every socket it has open (4401) and refuses a new upgrade', async () => {
    const wipe = await fetch(`${base}/v1/admin/reset`, {
      method: 'POST',
      headers: { 'content-type': 'application/json' },
      body: JSON.stringify({ setupSecret: SETUP_SECRET, confirm: 'erase-everything' }),
    });
    expect(wipe.status).toBe(204);
    const mac = await Sim.create(target, 'mac');
    const setup = await mac.setup(SETUP_SECRET);
    const phone = await Sim.create(target, 'ios');
    await mac.pair(phone, setup.body.relayId);
    const one = await open(phone);
    const two = await open(phone);
    await until(() => one.msgs.length > 0 && two.msgs.length > 0);
    const closes = [one.ws, two.ws].map(
      (ws) => new Promise<number>((r) => ws.once('close', (code) => r(code))),
    );
    const revoked = await mac.post(`/v1/devices/${phone.deviceId}/revoke`, {
      vault: {
        epoch: 2,
        wraps: [{ deviceId: mac.deviceId, wrap: Buffer.alloc(93, 1).toString('base64url') }],
      },
    });
    expect(revoked.status, JSON.stringify(revoked.body)).toBe(200);
    expect(await Promise.all(closes)).toEqual([4401, 4401]);
    await expect(open(phone)).rejects.toThrow('upgrade refused 401');
  });

  it('closes a socket that sends a message over 256 KiB with 1009 before buffering it', async () => {
    const wipe = await fetch(`${base}/v1/admin/reset`, {
      method: 'POST',
      headers: { 'content-type': 'application/json' },
      body: JSON.stringify({ setupSecret: SETUP_SECRET, confirm: 'erase-everything' }),
    });
    expect(wipe.status).toBe(204);
    const mac = await Sim.create(target, 'mac');
    expect((await mac.setup(SETUP_SECRET)).status).toBe(201);
    const { ws, msgs } = await open(mac);
    await until(() => msgs.length > 0);
    const closed = new Promise<number>((r) => ws.once('close', (code) => r(code)));
    ws.send('x'.repeat(256 * 1024 + 1));
    expect(await closed).toBe(1009);
  });

  it('signs and checks the upgrade path in its canonical form, whatever spelling the request line uses', async () => {
    const wipe = await fetch(`${base}/v1/admin/reset`, {
      method: 'POST',
      headers: { 'content-type': 'application/json' },
      body: JSON.stringify({ setupSecret: SETUP_SECRET, confirm: 'erase-everything' }),
    });
    expect(wipe.status).toBe(204);
    const mac = await Sim.create(target, 'mac');
    expect((await mac.setup(SETUP_SECRET)).status).toBe(201);
    const upgrade = async (path: string, signed = '/v1/ws'): Promise<number> => {
      const req = await mac.build('GET', signed);
      const headers = Object.fromEntries(req.headers.entries());
      return new Promise<number>((resolve, reject) => {
        const r = http.request({
          host: '127.0.0.1',
          port: Number(new URL(base).port),
          path,
          headers: {
            ...headers,
            connection: 'Upgrade',
            upgrade: 'websocket',
            'sec-websocket-version': '13',
            'sec-websocket-key': 'dGhlIHNhbXBsZSBub25jZQ==',
          },
        });
        r.once('upgrade', (_res, socket) => {
          socket.destroy();
          resolve(101);
        });
        r.once('response', (res) => {
          res.resume();
          resolve(res.statusCode ?? 0);
        });
        r.once('error', reject);
        r.end();
      });
    };
    expect(await upgrade('/v1/x/../ws')).toBe(101); // dot segments resolve to the signed canonical path
    expect(await upgrade('//v1/ws')).toBe(404);
    expect(await upgrade('/v1/wsx')).toBe(404);
    // a signature over the raw spelling no longer matches
    expect(await upgrade('/v1/x/../ws', '/v1/x/../ws')).toBe(401);
  });
});
