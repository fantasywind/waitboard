import { Hono } from 'hono';
import { InfoCache } from '../http/info-cache';
import type { Env } from './env';

export { CloudAgent } from './cloud-agent';
export { RelayHub } from './relay-hub';

/** One cache per Worker isolate. Another isolate may serve a body up to the TTL older, which info tolerates. */
let infoCache: InfoCache | null = null;

const infoTtlMs = (env: Env): number => {
  const seconds = Number(env.WB_INFO_CACHE_SECONDS ?? 5);
  return Number.isFinite(seconds) && seconds >= 0 ? seconds * 1000 : 5000;
};

/** Stateless front door: everything under /v1 goes to the single RelayHub (DESIGN 1.1, 10.2). */
const app = new Hono<{ Bindings: Env }>();

/** Anonymous and free to call, so it is answered here for a few seconds instead of waking the Durable Object each time. */
app.get('/v1/info', async (c) => {
  infoCache ??= new InfoCache(infoTtlMs(c.env));
  const now = Date.now();
  let body = infoCache.get(now);
  let status = 200;
  if (body === null) {
    const res = await c.env.RELAY.getByName('relay-v1').fetch(c.req.raw);
    body = await res.text();
    status = res.status;
    if (res.ok) infoCache.set(body, now);
  }
  return c.body(body, status as 200, {
    'content-type': 'application/json',
    'WB-Server-Time': String(now),
  });
});

app.all('/v1/*', async (c) => {
  const res = await c.env.RELAY.getByName('relay-v1').fetch(c.req.raw);
  // setup and reset change what info reports; this isolate stops serving the old answer at once
  if (c.req.method === 'POST' && (c.req.path === '/v1/setup' || c.req.path === '/v1/admin/reset'))
    infoCache?.clear();
  return res;
});

app.notFound((c) =>
  c.json(
    { error: { code: 'not_found', message: 'no such endpoint', retryAfterMs: null, serverTime: Date.now() } },
    404,
  ),
);

export default app;
