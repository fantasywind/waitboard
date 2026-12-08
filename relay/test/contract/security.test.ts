import { describe, expect, it } from 'vitest';
import { DEFAULT_CONFIG } from '../../src/core/ports';
import { RelayCore } from '../../src/core/relay';
import { createApp } from '../../src/http/app';
import { Sim } from '../support/sim';
import { SETUP_SECRET } from '../support/types';
import { openSqlite } from '../../src/node/sqlite';
import { INLINE_BACKGROUND, NOOP_AGENT, NOOP_PUSH } from '../../src/core/ports';

function app(): ReturnType<typeof createApp> {
  const core = new RelayCore({
    sql: openSqlite(':memory:').sql,
    clock: { now: () => 1_800_000_000_000 },
    scheduler: { setNextWake: () => undefined },
    fanout: { send: () => false, broadcast: () => undefined, close: () => undefined },
    push: NOOP_PUSH,
    agent: NOOP_AGENT,
    background: INLINE_BACKGROUND,
    config: { ...DEFAULT_CONFIG, setupSecret: SETUP_SECRET },
  });
  core.init();
  return createApp(core);
}

/** The i-th distinct client address. */
const peer = (i: number): { incoming: { socket: { remoteAddress: string } } } => ({
  incoming: { socket: { remoteAddress: `198.51.${i >> 8}.${i & 255}` } },
});

const resetReq = (headers: Record<string, string>): Request =>
  new Request('https://relay.test/v1/admin/reset', {
    method: 'POST',
    headers: { 'content-type': 'application/json', ...headers },
    body: JSON.stringify({ setupSecret: 'wrong', confirm: 'no' }),
  });

describe('security: client IP and body limits', () => {
  it('spoofed cf-connecting-ip and x-forwarded-for do not bypass the per-IP rate limit', async () => {
    const a = app();
    const env = { incoming: { socket: { remoteAddress: '9.9.9.9' } } };
    let limited = 0;
    for (let i = 0; i < 15; i++) {
      const res = await a.fetch(
        resetReq({ 'cf-connecting-ip': `1.1.1.${i}`, 'x-forwarded-for': `2.2.2.${i}` }),
        env,
      );
      if (res.status === 429) limited++;
    }
    expect(limited).toBe(5); // 10 per minute per peer, whatever the headers say
  });

  it('addresses inside one IPv6 /64 share a rate limit', async () => {
    const a = app();
    let limited = 0;
    for (let i = 0; i < 15; i++) {
      const env = { incoming: { socket: { remoteAddress: `2001:db8:1:2:${i}:${i}:${i}:${i}` } } };
      if ((await a.fetch(resetReq({}), env)).status === 429) limited++;
    }
    expect(limited).toBe(5);
  });

  it('a global budget caps failed setup, reset and claim attempts spread over many addresses', async () => {
    const a = app();
    let ok = 0;
    let limited = 0;
    for (let i = 0; i < 320; i++) {
      const res = await a.fetch(resetReq({}), peer(i));
      if (res.status === 429) limited++;
      else ok++;
    }
    expect(ok).toBe(300);
    expect(limited).toBe(20);
    // the budget is per endpoint: setup still has its own
    const setup = await a.fetch(new Request('https://relay.test/v1/setup', { method: 'POST', body: '{}' }), {
      incoming: { socket: { remoteAddress: '203.0.113.50' } },
    });
    expect(setup.status).not.toBe(429);
  });

  it('a chunked body without content-length is cut off at 1.5 MiB (413) without reading it all', async () => {
    const a = app();
    let pulled = 0;
    const chunk = new Uint8Array(256 * 1024);
    const body = new ReadableStream<Uint8Array>({
      pull(controller) {
        pulled += chunk.length;
        controller.enqueue(chunk);
        if (pulled > 100 * 1024 * 1024) controller.close();
      },
    });
    const res = await a.fetch(
      new Request('https://relay.test/v1/admin/reset', {
        method: 'POST',
        body,
        duplex: 'half',
      } as RequestInit),
      {},
    );
    expect(res.status).toBe(413);
    expect(pulled).toBeLessThan(4 * 1024 * 1024);
  });

  it('requests rejected by their own per-IP limit do not drain the global budget', async () => {
    const a = app();
    const noisy = { incoming: { socket: { remoteAddress: '192.0.2.1' } } };
    for (let i = 0; i < 200; i++) await a.fetch(resetReq({}), noisy);
    for (let i = 0; i < 30; i++) {
      const env = { incoming: { socket: { remoteAddress: `198.18.0.${i + 1}` } } };
      expect((await a.fetch(resetReq({}), env)).status).not.toBe(429);
    }
  });

  it('signed owner operations keep working after anonymous traffic exhausts every global budget', async () => {
    const a = app();
    const target = {
      now: (): number => 1_800_000_000_000,
      fetch: (req: Request): Promise<Response> =>
        Promise.resolve(a.fetch(req, { incoming: { socket: { remoteAddress: '203.0.113.7' } } })),
    };
    const mac = await Sim.create(target, 'mac');
    expect((await mac.setup(SETUP_SECRET)).status).toBe(201);
    for (let i = 0; i < 320; i++) await a.fetch(resetReq({}), peer(i));
    expect(
      (await a.fetch(resetReq({}), { incoming: { socket: { remoteAddress: '198.18.9.9' } } })).status,
    ).toBe(429);
    expect((await mac.get('/v1/devices')).status).toBe(200);
    expect((await mac.openPairing()).id).toBeTruthy();
  });

  it('a few addresses cannot lock the claim endpoint for everybody (only failures count, and only globally)', async () => {
    const a = app();
    const claim = (i: number): Promise<Response> =>
      Promise.resolve(
        a.fetch(
          new Request(`https://relay.test/v1/pairings/${'a'.repeat(26)}/claim`, {
            method: 'POST',
            headers: { 'content-type': 'application/json' },
            body: '{}',
          }),
          peer(i),
        ),
      );
    for (let ip = 0; ip < 3; ip++) for (let n = 0; n < 20; n++) expect((await claim(ip)).status).toBe(400);
    expect((await claim(0)).status).toBe(429); // each address has its own 20 per minute
    expect((await claim(3)).status).toBe(400); // 60 failures used to exhaust the shared budget; now a fourth address is served
  });

  it('the global failure budget survives any amount of per-address churn (it is not in the evictable table)', async () => {
    const a = app();
    for (let i = 0; i < 300; i++) await a.fetch(resetReq({}), peer(i));
    expect((await a.fetch(resetReq({}), peer(300))).status).toBe(429);
    // 6000 other addresses push every per-address bucket out of the 5000-entry table
    for (let i = 1000; i < 7000; i++) await a.fetch(resetReq({}), peer(i));
    expect((await a.fetch(resetReq({}), peer(7001))).status).toBe(429);
  });

  it('a client over its limit is refused before its body is read or parsed', async () => {
    const a = app();
    const noisy = peer(900);
    for (let i = 0; i < 10; i++) await a.fetch(resetReq({}), noisy);
    const garbage = await a.fetch(
      new Request('https://relay.test/v1/admin/reset', { method: 'POST', body: '{ not json' }),
      noisy,
    );
    expect(garbage.status).toBe(429); // not 400: the JSON is never parsed
    let pulled = 0;
    const body = new ReadableStream<Uint8Array>({
      pull(controller) {
        pulled += 1;
        controller.enqueue(new Uint8Array(1024));
        if (pulled > 5000) controller.close();
      },
    });
    const big = await a.fetch(
      new Request('https://relay.test/v1/admin/reset', {
        method: 'POST',
        body,
        duplex: 'half',
      } as RequestInit),
      noisy,
    );
    expect(big.status).toBe(429);
    expect(pulled).toBeLessThanOrEqual(1); // at most the stream's first pull for backpressure, never drained
  });
});
