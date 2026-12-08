import { createServer } from 'node:http2';
import type { Http2Server, Http2ServerRequest, Http2ServerResponse, ServerHttp2Session } from 'node:http2';
import type { AddressInfo } from 'node:net';
import { afterEach, beforeEach, describe, expect, it } from 'vitest';
import { ApnsSender, apnsPayload } from '../../src/core/apns';
import type { ApnsPush } from '../../src/core/ports';
import { Http2Transport } from '../../src/node/apns-http2';
import { testP8, verifyJwt } from '../support/apns-key';

interface Seen {
  path: string;
  headers: Record<string, string | string[] | undefined>;
  body: string;
}

const push: ApnsPush = {
  token: 'cd'.repeat(32),
  environment: 'production',
  collapseId: 'row-9',
  eventId: 'ev9',
  envelope: 'ZW52ZWxvcGU',
};

/** A fake APNs speaking cleartext HTTP/2 (h2c), so the test needs no certificate. */
let server: Http2Server;
let origin = '';
let seen: Seen[] = [];
let sessions = 0;
let live: ServerHttp2Session[] = [];
let answer: (n: number) => { status: number; body: string } = () => ({ status: 200, body: '' });

beforeEach(async () => {
  seen = [];
  sessions = 0;
  live = [];
  answer = () => ({ status: 200, body: '' });
  server = createServer();
  server.on('session', (s) => {
    sessions++;
    live.push(s);
  });
  server.on('request', (req: Http2ServerRequest, res: Http2ServerResponse) => {
    const chunks: Buffer[] = [];
    req.on('data', (c: Buffer) => chunks.push(c));
    req.on('end', () => {
      seen.push({ path: req.url, headers: req.headers, body: Buffer.concat(chunks).toString() });
      const a = answer(seen.length);
      res.writeHead(a.status, { 'content-type': 'application/json' });
      res.end(a.body);
    });
  });
  await new Promise<void>((r) => server.listen(0, '127.0.0.1', r));
  origin = `http://127.0.0.1:${(server.address() as AddressInfo).port}`;
});

afterEach(async () => {
  for (const s of live) s.destroy();
  await new Promise<void>((r) => server.close(() => r()));
});

describe('Http2ApnsSender against a local HTTP/2 server', () => {
  const key = testP8();
  const mk = (): { sender: ApnsSender; transport: Http2Transport } => {
    const transport = new Http2Transport({ origin: () => origin });
    const sender = new ApnsSender(
      { keyId: 'K9', teamId: 'T9', topic: 'io.example.app', keyP8: key.pem },
      transport,
      () => 7_000_000,
    );
    return { sender, transport };
  };

  it('sends the documented request: path, headers, ES256 token and sealed payload', async () => {
    const { sender, transport } = mk();
    expect(await sender.send(push)).toBe('ok');
    const r = seen[0];
    expect(r?.path).toBe(`/3/device/${push.token}`);
    expect(r?.headers['apns-push-type']).toBe('alert');
    expect(r?.headers['apns-topic']).toBe('io.example.app');
    expect(r?.headers['apns-priority']).toBe('10');
    expect(r?.headers['apns-collapse-id']).toBe('row-9');
    expect(r?.headers['apns-expiration']).toBe('10600');
    const auth = String(r?.headers['authorization']);
    expect(auth.startsWith('bearer ')).toBe(true);
    const v = await verifyJwt(auth.slice(7), await key.publicKey);
    expect(v?.header).toEqual({ alg: 'ES256', kid: 'K9' });
    expect(v?.claims).toEqual({ iss: 'T9', iat: 7000 });
    expect(JSON.parse(r?.body ?? '{}')).toEqual(apnsPayload(push, 7000));
    transport.close();
  });

  it.each([undefined, 'start', 'update', 'end'] as const)(
    'the captured payload holds only the placeholder, ids and the envelope (live: %s)',
    async (live) => {
      const { sender, transport } = mk();
      await sender.send({
        ...push,
        envelope: 'SECRETISH_ENVELOPE',
        ...(live ? { live, liveWidget: 'SECRETISH_WIDGET' } : {}),
      });
      const strings: string[] = [];
      const walk = (v: unknown): void => {
        if (typeof v === 'string') strings.push(v);
        else if (v && typeof v === 'object') Object.values(v).forEach(walk);
      };
      walk(JSON.parse(seen[0]?.body ?? '{}'));
      const allowed = new Set([
        'WaitBoard',
        'CI update',
        'wb',
        'ev9',
        'SECRETISH_ENVELOPE',
        'SECRETISH_WIDGET',
        push.collapseId,
        'WaitBoardActivityAttributes',
      ]);
      for (const str of strings) expect(allowed.has(str) || /^(start|update|end)$/.test(str), str).toBe(true);
      expect(strings).toContain(live ? 'SECRETISH_WIDGET' : 'SECRETISH_ENVELOPE');
      // a live push never carries the vault-sealed envelope: the widget cannot open it
      if (live) expect(strings).not.toContain('SECRETISH_ENVELOPE');
      transport.close();
    },
  );

  it('sends a liveactivity push with its own topic and push type', async () => {
    const { sender, transport } = mk();
    expect(await sender.send({ ...push, live: 'update', liveWidget: 'W'.repeat(60) })).toBe('ok');
    expect(seen[0]?.headers['apns-push-type']).toBe('liveactivity');
    expect(seen[0]?.headers['apns-topic']).toBe('io.example.app.push-type.liveactivity');
    expect(JSON.parse(seen[0]?.body ?? '{}').aps.event).toBe('update');
    transport.close();
  });

  it('reuses one HTTP/2 connection for several pushes', async () => {
    const { sender, transport } = mk();
    await Promise.all([sender.send(push), sender.send(push)]);
    await sender.send(push);
    expect(seen).toHaveLength(3);
    expect(sessions).toBe(1);
    transport.close();
  });

  it('reconnects after the server closed the connection', async () => {
    const { sender, transport } = mk();
    await sender.send(push);
    for (const s of live) s.close();
    await new Promise((r) => setTimeout(r, 50));
    expect(await sender.send(push)).toBe('ok');
    expect(sessions).toBe(2);
    transport.close();
  });

  it('maps the APNs error answers', async () => {
    const { sender, transport } = mk();
    answer = () => ({ status: 410, body: '{"reason":"Unregistered"}' });
    expect(await sender.send(push)).toBe('unregistered');
    answer = () => ({ status: 400, body: '{"reason":"BadDeviceToken"}' });
    expect(await sender.send(push)).toBe('unregistered');
    answer = () => ({ status: 429, body: '{"reason":"TooManyRequests"}' });
    expect(await sender.send(push)).toBe('retry');
    answer = () => ({ status: 503, body: '{"reason":"ServiceUnavailable"}' });
    expect(await sender.send(push)).toBe('retry');
    answer = () => ({ status: 400, body: '{"reason":"BadTopic"}' });
    expect(await sender.send(push)).toBe('error');
    transport.close();
  });

  it('signs a new provider token and retries once after ExpiredProviderToken', async () => {
    const { sender, transport } = mk();
    answer = (n) =>
      n === 1 ? { status: 403, body: '{"reason":"ExpiredProviderToken"}' } : { status: 200, body: '' };
    expect(await sender.send(push)).toBe('ok');
    expect(seen).toHaveLength(2);
    transport.close();
  });

  it('answers retry when nothing listens', async () => {
    const transport = new Http2Transport({ origin: () => 'http://127.0.0.1:1' });
    const sender = new ApnsSender({ keyId: 'K', teamId: 'T', topic: 't', keyP8: key.pem }, transport);
    expect(await sender.send(push)).toBe('retry');
    transport.close();
  });
});
