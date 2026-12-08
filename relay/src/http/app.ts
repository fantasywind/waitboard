import type { Context } from 'hono';
import { Hono } from 'hono';
import { ZodError } from 'zod';
import type { ZodType, z } from 'zod';
import { MAX_BODY } from '../core/constants';
import { toBuffer } from '../core/encoding';
import { RelayError } from '../core/errors';
import type { AuthHead } from '../core/relay';
import { RelayCore } from '../core/relay';
import type { DeviceRow } from '../core/types';
import { idParam, schemas } from '../core/types';
import { canonicalPath } from './canonical-path';
import { InfoCache } from './info-cache';
import type { IpResolver } from './client-ip';
import { rateLimitKey, socketOnly } from './client-ip';

export interface HttpEnv {
  incoming?: { socket?: { remoteAddress?: string } };
}

type C = Context<{ Bindings: HttpEnv }>;

interface Authed {
  device: DeviceRow;
  raw: Uint8Array;
}

function pathWithQuery(c: C): string {
  return canonicalPath(new URL(c.req.url));
}

/** Reads the body while counting streamed bytes, so a missing or lying content-length cannot admit a huge body. */
async function readBody(c: C): Promise<Uint8Array> {
  const tooLarge = (): RelayError => new RelayError('payload_too_large', 'request body exceeds 1.5 MiB');
  const declared = Number(c.req.header('content-length') ?? 0);
  if (declared > MAX_BODY) throw tooLarge();
  const stream = c.req.raw.body;
  if (!stream) return new Uint8Array();
  const reader = stream.getReader();
  const parts: Uint8Array[] = [];
  let total = 0;
  for (;;) {
    const { done, value } = await reader.read();
    if (done) break;
    total += value.length;
    if (total > MAX_BODY) {
      await reader.cancel().catch(() => undefined);
      throw tooLarge();
    }
    parts.push(value);
  }
  const out = new Uint8Array(total);
  let off = 0;
  for (const p of parts) {
    out.set(p, off);
    off += p.length;
  }
  return out;
}

function parseJson<S extends ZodType>(raw: Uint8Array, schema: S): z.infer<S> {
  let value: unknown;
  try {
    value = raw.length === 0 ? {} : JSON.parse(new TextDecoder().decode(raw));
  } catch {
    throw new RelayError('bad_request', 'body is not valid JSON');
  }
  return schema.parse(value);
}

function checkId(re: RegExp, id: string | undefined, what: string): string {
  if (!id || !re.test(id)) throw new RelayError('bad_request', `invalid ${what}`);
  return id;
}

const intParam = (v: string | undefined, def: number, min: number, max: number): number => {
  if (v === undefined) return def;
  const n = Number(v);
  if (!Number.isInteger(n) || n < min || n > max)
    throw new RelayError('bad_request', 'invalid numeric parameter');
  return n;
};

const octet = (bytes: Uint8Array): Response =>
  new Response(toBuffer(bytes), { headers: { 'content-type': 'application/octet-stream' } });

export function errorBody(e: RelayError, serverTime: number): Record<string, unknown> {
  const { retryAfterMs, serverTime: st, ...rest } = e.extra;
  return {
    error: {
      code: e.code,
      message: e.message,
      retryAfterMs: retryAfterMs ?? null,
      serverTime: st ?? serverTime,
      ...rest,
    },
  };
}

/** How long `GET /v1/info` is answered from the last body. */
const INFO_CACHE_MS = 5000;

export interface AppOptions {
  /** how rate limits identify a client; default is the TCP peer only */
  resolveIp?: IpResolver;
}

export function createApp(core: RelayCore, opts: AppOptions = {}): Hono<{ Bindings: HttpEnv }> {
  const resolve = opts.resolveIp ?? socketOnly;
  const clientIp = (c: C): string | null =>
    rateLimitKey(
      resolve({ header: (n) => c.req.header(n), socketIp: c.env?.incoming?.socket?.remoteAddress ?? null }),
    );
  const app = new Hono<{ Bindings: HttpEnv }>();
  const now = (): number => core.ports.clock.now();
  const headOf = (c: C): AuthHead => ({
    method: c.req.method,
    path: pathWithQuery(c),
    header: (name) => c.req.header(name) ?? null,
    ip: clientIp(c),
  });

  app.use('*', async (c, next) => {
    await next();
    c.res.headers.set('WB-Server-Time', String(now()));
  });

  app.onError((err, c) => {
    if (err instanceof RelayError) {
      return c.json(errorBody(err, now()), err.status as 400, {
        'WB-Server-Time': String(now()),
      });
    }
    if (err instanceof ZodError) {
      const first = err.issues[0];
      const msg = first ? `${first.path.join('.') || 'body'}: ${first.message}` : 'invalid request body';
      return c.json(errorBody(new RelayError('bad_request', msg), now()), 400);
    }
    console.error('unhandled error', err);
    return c.json(errorBody(new RelayError('internal', 'internal error'), now()), 500);
  });

  app.notFound((c) => c.json(errorBody(new RelayError('not_found', 'no such endpoint'), now()), 404));

  /** Wraps a route that needs an authenticated device. */
  const authed =
    (fn: (c: C, a: Authed) => Promise<Response> | Response) =>
    async (c: C): Promise<Response> => {
      // cheap checks and the client rate limit run inside authenticate before the body is read
      const { device, raw } = await core.authenticate(headOf(c), () => readBody(c));
      return fn(c, { device, raw });
    };

  const owner = (fn: (c: C, a: Authed) => Promise<Response> | Response): ((c: C) => Promise<Response>) =>
    authed((c, a) => {
      RelayCore.requireOwner(a.device);
      return fn(c, a);
    });

  const noContent = (c: C): Response => c.body(null, 204);

  // ---- bootstrap -----------------------------------------------------------------------------------------

  // anonymous, so it is answered from a body kept for a few seconds (the Worker keeps its own in front of the Durable Object); setup and reset drop it
  const infoCache = new InfoCache(INFO_CACHE_MS);
  app.get('/v1/info', (c) => {
    let body = infoCache.get(now());
    if (body === null) {
      body = JSON.stringify(core.info());
      infoCache.set(body, now());
    }
    return c.body(body, 200, { 'content-type': 'application/json' });
  });

  // setup, reset and claim pass the rate limits first; only then is the body read and parsed
  app.post('/v1/setup', (c) =>
    core.guarded('setup', clientIp(c), async () => {
      const raw = await readBody(c);
      const body = parseJson(raw, schemas.setup);
      const created = await core.setup(headOf(c), raw, body);
      infoCache.clear();
      return c.json(created, 201);
    }),
  );

  app.post('/v1/admin/reset', (c) =>
    core.guarded('reset', clientIp(c), async () => {
      core.reset(parseJson(await readBody(c), schemas.reset));
      infoCache.clear();
      return noContent(c);
    }),
  );

  // ---- pairing -------------------------------------------------------------------------------------------

  app.post(
    '/v1/pairings',
    owner((c, a) => c.json(core.createPairing(a.device, parseJson(a.raw, schemas.pairingCreate)), 201)),
  );

  app.post('/v1/pairings/:id/claim', (c) =>
    core.guarded('claim', clientIp(c), async () => {
      const id = checkId(idParam.pairing, c.req.param('id'), 'pairing id');
      const body = parseJson(await readBody(c), schemas.claim);
      return c.json(await core.claimPairing(id, body), 202);
    }),
  );

  app.get(
    '/v1/pairings/:id',
    owner((c, a) =>
      c.json(core.getPairing(a.device, checkId(idParam.pairing, c.req.param('id'), 'pairing id'))),
    ),
  );

  app.post(
    '/v1/pairings/:id/approve',
    owner(async (c, a) => {
      await core.approvePairing(
        a.device,
        checkId(idParam.pairing, c.req.param('id'), 'pairing id'),
        parseJson(a.raw, schemas.approve),
      );
      return c.json({});
    }),
  );

  app.post(
    '/v1/pairings/:id/cancel',
    owner((c, a) => {
      core.cancelPairing(a.device, checkId(idParam.pairing, c.req.param('id'), 'pairing id'));
      return noContent(c);
    }),
  );

  app.get('/v1/pairings/:id/result', async (c) => {
    const id = checkId(idParam.pairing, c.req.param('id'), 'pairing id');
    const r = await core.pairingResult(headOf(c), id, () => readBody(c));
    return c.json(r.body, r.status);
  });

  // ---- devices and vault ---------------------------------------------------------------------------------

  app.get(
    '/v1/devices',
    authed((c) => c.json(core.listDevices())),
  );

  app.post(
    '/v1/devices/:id/revoke',
    authed((c, a) => {
      core.revoke(
        a.device,
        checkId(idParam.device, c.req.param('id'), 'device id'),
        parseJson(a.raw, schemas.revoke),
      );
      return c.json({});
    }),
  );

  app.put(
    '/v1/devices/self/meta',
    authed((c, a) => {
      core.setMeta(a.device, parseJson(a.raw, schemas.meta).metaEnv);
      return noContent(c);
    }),
  );

  app.put(
    '/v1/devices/self/push',
    authed((c, a) => {
      core.setPush(a.device, parseJson(a.raw, schemas.push));
      return noContent(c);
    }),
  );

  app.post(
    '/v1/vault/rotate',
    owner((c, a) => {
      core.rotate(a.device, parseJson(a.raw, schemas.rotate));
      return c.json({});
    }),
  );

  app.get(
    '/v1/vault/wrap',
    authed((c, a) => {
      const e = c.req.query('epoch');
      if (e !== undefined && !/^[1-9]\d{0,9}$/.test(e))
        throw new RelayError('bad_request', 'epoch must be a positive integer');
      return c.json(core.vaultWrap(a.device, e === undefined ? undefined : Number(e)));
    }),
  );

  // ---- status and lease ----------------------------------------------------------------------------------

  app.post(
    '/v1/status',
    authed((c, a) => c.json(core.status(a.device, parseJson(a.raw, schemas.status)))),
  );
  app.post(
    '/v1/lease/acquire',
    authed((c, a) => c.json(core.acquire(a.device))),
  );
  app.post(
    '/v1/lease/renew',
    authed((c, a) => c.json(core.renew(a.device, parseJson(a.raw, schemas.renew)))),
  );
  app.post(
    '/v1/lease/release',
    authed((c, a) => {
      core.release(a.device, parseJson(a.raw, schemas.release));
      return noContent(c);
    }),
  );

  // ---- blobs ---------------------------------------------------------------------------------------------

  app.post(
    '/v1/blobs/view',
    authed((c, a) => {
      core.postView(a.device, parseJson(a.raw, schemas.viewPost));
      return noContent(c);
    }),
  );
  app.get(
    '/v1/blobs/view/latest',
    authed((c) => c.json(core.latestView())),
  );
  app.post(
    '/v1/blobs/handoff',
    authed((c, a) => c.json(core.createHandoff(a.device, parseJson(a.raw, schemas.handoffCreate)), 201)),
  );
  app.put(
    '/v1/blobs/handoff/:blobId/chunks/:n',
    authed((c, a) => {
      core.putChunk(
        a.device,
        checkId(idParam.blob, c.req.param('blobId'), 'blob id'),
        intParam(c.req.param('n'), -1, 0, 15),
        a.raw,
      );
      return noContent(c);
    }),
  );
  app.post(
    '/v1/blobs/handoff/:blobId/commit',
    authed(async (c, a) => {
      await core.commitHandoff(
        a.device,
        checkId(idParam.blob, c.req.param('blobId'), 'blob id'),
        parseJson(a.raw, schemas.commit),
      );
      return noContent(c);
    }),
  );
  app.get(
    '/v1/blobs/handoff/:blobId',
    authed((c) => octet(core.readHandoff(checkId(idParam.blob, c.req.param('blobId'), 'blob id')))),
  );

  // ---- events, manifests, waits, prefs -------------------------------------------------------------------

  app.post(
    '/v1/events',
    authed((c, a) => c.json(core.postEvents(a.device, parseJson(a.raw, schemas.eventsPost)))),
  );
  app.get(
    '/v1/events',
    authed((c, a) =>
      c.json(
        core.listEvents(
          a.device,
          intParam(c.req.query('after'), 0, 0, Number.MAX_SAFE_INTEGER),
          intParam(c.req.query('limit'), 100, 1, 100),
        ),
      ),
    ),
  );

  app.put(
    '/v1/manifests/self',
    authed((c, a) => {
      core.putManifest(a.device, a.raw);
      return noContent(c);
    }),
  );
  app.get(
    '/v1/manifests',
    authed((c) => c.json(core.listManifests())),
  );

  app.post(
    '/v1/waits',
    authed((c, a) => c.json(core.postWait(a.device, parseJson(a.raw, schemas.waitPost)), 201)),
  );
  app.delete(
    '/v1/waits/:id',
    authed((c, a) => {
      core.deleteWait(a.device, checkId(idParam.wait, c.req.param('id'), 'wait id'));
      return noContent(c);
    }),
  );
  app.get(
    '/v1/waits',
    authed((c) => c.json(core.listWaits(intParam(c.req.query('after'), 0, 0, Number.MAX_SAFE_INTEGER)))),
  );

  app.get(
    '/v1/shared-prefs',
    authed((c) => c.json(core.getPrefs())),
  );
  app.put(
    '/v1/shared-prefs',
    authed((c, a) => c.json(core.putPrefs(a.device, c.req.header('if-match') ?? null, a.raw))),
  );

  // ---- cloud agent ---------------------------------------------------------------------------------------

  app.post(
    '/v1/agent/cloud',
    owner(async (c, a) => {
      await core.enableCloud(a.device, parseJson(a.raw, schemas.cloudEnable));
      return c.json({}, 201);
    }),
  );
  app.delete(
    '/v1/agent/cloud',
    owner((c, a) => {
      core.disableCloud(a.device, parseJson(a.raw, schemas.cloudDisable));
      return noContent(c);
    }),
  );
  app.get(
    '/v1/agent/cloud',
    authed(async (c) => c.json(await core.cloudStatus())),
  );

  // The socket upgrade is intercepted by the platform adapters before routing; reaching here means no upgrade.
  app.get('/v1/ws', (c) =>
    c.json(errorBody(new RelayError('bad_request', 'WebSocket upgrade required'), now()), 426),
  );

  return app;
}
