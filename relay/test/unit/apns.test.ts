import { describe, expect, it } from 'vitest';
import {
  APNS_MAX_PAYLOAD,
  ApnsSender,
  apnsHeaders,
  apnsHost,
  apnsPayload,
  classifyResponse,
} from '../../src/core/apns';
import type { ApnsRequest, ApnsResponse, ApnsTransport } from '../../src/core/apns';
import type { ApnsPush } from '../../src/core/ports';
import { testP8, verifyJwt } from '../support/apns-key';

const push: ApnsPush = {
  token: 'ab'.repeat(32),
  environment: 'sandbox',
  collapseId: 'row-1',
  eventId: 'e1',
  envelope: 'AAAA',
};

describe('APNs alert push (7.5)', () => {
  it('carries only the placeholder text and the opaque envelope', () => {
    const p = apnsPayload(push);
    expect(p.aps).toEqual({
      alert: { title: 'WaitBoard', body: 'CI update' },
      'mutable-content': 1,
      'thread-id': 'wb',
    });
    expect(p.wb).toEqual({ v: 1, id: 'e1', e: 'AAAA' });
    expect(JSON.stringify(p).length).toBeLessThan(APNS_MAX_PAYLOAD);
  });
  it('uses the sandbox host and the documented headers', () => {
    expect(apnsHost(push)).toBe('api.sandbox.push.apple.com');
    expect(apnsHost({ ...push, environment: 'production' })).toBe('api.push.apple.com');
    expect(apnsHeaders(push, 'app.test', 1000)).toEqual({
      'apns-push-type': 'alert',
      'apns-priority': '10',
      'apns-topic': 'app.test',
      'apns-collapse-id': 'row-1',
      'apns-expiration': '4600',
    });
  });
  it('cuts the collapse id to 64 bytes on a character boundary', () => {
    expect(apnsHeaders({ ...push, collapseId: 'x'.repeat(100) }, 't', 0)['apns-collapse-id']).toHaveLength(
      64,
    );
    const cut = apnsHeaders({ ...push, collapseId: '字'.repeat(30) }, 't', 0)['apns-collapse-id'] ?? '';
    expect(new TextEncoder().encode(cut).length).toBeLessThanOrEqual(64);
    expect(cut).toBe('字'.repeat(21));
  });
});

describe('APNs Live Activity push', () => {
  const WIDGET = 'Aq-_'.repeat(20);
  const live = (stage: 'start' | 'update' | 'end'): ApnsPush => ({
    ...push,
    live: stage,
    liveWidget: WIDGET,
  });
  it('uses the liveactivity topic and push type, and a lower priority for updates', () => {
    expect(apnsHeaders(live('update'), 'app.test', 0)).toMatchObject({
      'apns-push-type': 'liveactivity',
      'apns-topic': 'app.test.push-type.liveactivity',
      'apns-priority': '5',
    });
    expect(apnsHeaders(live('start'), 'app.test', 0)['apns-priority']).toBe('10');
    expect(apnsHeaders(live('end'), 'app.test', 0)['apns-priority']).toBe('10');
  });
  it('the content state is {v: 2, id, c, s, w}: the card sealed for the phone, never the vault-sealed envelope', () => {
    for (const stage of ['start', 'update', 'end'] as const) {
      const aps = apnsPayload(live(stage), 1000).aps;
      expect(aps['content-state']).toEqual({ v: 2, id: 'e1', c: 'row-1', s: stage, w: WIDGET });
      expect(aps['event']).toBe(stage);
      expect(aps['timestamp']).toBe(1000);
    }
  });
  it('start names the attributes type and carries the placeholder alert; end sets a dismissal date', () => {
    const start = apnsPayload(live('start'), 1000).aps;
    expect(start['attributes-type']).toBe('WaitBoardActivityAttributes');
    expect(start['alert']).toEqual({ title: 'WaitBoard', body: 'CI update' });
    expect(apnsPayload(live('update'), 1000).aps['alert']).toBeUndefined();
    const end = apnsPayload(live('end'), 1000).aps;
    expect(end['dismissal-date']).toBe(1300);
    expect(end['stale-date']).toBeUndefined();
  });
});

describe('classifyResponse', () => {
  const r = (status: number, reason?: string): ApnsResponse => ({
    status,
    body: reason ? JSON.stringify({ reason }) : '',
  });
  it.each([
    [r(200), 'ok'],
    [r(410, 'Unregistered'), 'unregistered'],
    [r(410), 'unregistered'],
    [r(400, 'BadDeviceToken'), 'unregistered'],
    [r(403, 'ExpiredProviderToken'), 'expiredToken'],
    [r(403, 'InvalidProviderToken'), 'error'],
    [r(400, 'BadTopic'), 'error'],
    [r(413, 'PayloadTooLarge'), 'error'],
    [r(429, 'TooManyRequests'), 'retry'],
    [r(500), 'retry'],
    [r(503, 'ServiceUnavailable'), 'retry'],
  ])('%j -> %s', (res, want) => {
    expect(classifyResponse(res)).toBe(want);
  });
});

class FakeTransport implements ApnsTransport {
  readonly requests: ApnsRequest[] = [];
  constructor(private readonly answers: (n: number, req: ApnsRequest) => ApnsResponse | Error) {}
  post(req: ApnsRequest): Promise<ApnsResponse> {
    this.requests.push(req);
    const a = this.answers(this.requests.length, req);
    return a instanceof Error ? Promise.reject(a) : Promise.resolve(a);
  }
}

describe('ApnsSender', () => {
  const key = testP8();
  const config = { keyId: 'KEY1', teamId: 'TEAM1', topic: 'app.test', keyP8: key.pem };
  const ok: ApnsResponse = { status: 200, body: '' };

  it('does not send a live push without the sealed card, and sends one with it', async () => {
    const t = new FakeTransport(() => ok);
    const s = new ApnsSender(config, t, () => 5_000_000);
    expect(await s.send({ ...push, live: 'update' })).toBe('error');
    expect(t.requests).toEqual([]);
    expect(await s.send({ ...push, live: 'update', liveWidget: 'W'.repeat(60) })).toBe('ok');
    expect(t.requests).toHaveLength(1);
  });

  it('signs an ES256 provider token with kid, iss and iat, and posts the payload', async () => {
    const t = new FakeTransport(() => ok);
    const s = new ApnsSender(config, t, () => 5_000_000);
    expect(await s.send(push)).toBe('ok');
    const req = t.requests[0];
    expect(req?.host).toBe('api.sandbox.push.apple.com');
    expect(req?.path).toBe(`/3/device/${push.token}`);
    const jwt = (req?.headers['authorization'] ?? '').replace(/^bearer /, '');
    const v = await verifyJwt(jwt, await key.publicKey);
    expect(v?.header).toEqual({ alg: 'ES256', kid: 'KEY1' });
    expect(v?.claims).toEqual({ iss: 'TEAM1', iat: 5000 });
    expect(req?.headers['apns-topic']).toBe('app.test');
    expect(JSON.parse(req?.body ?? '{}')).toEqual(apnsPayload(push, 5000));
  });

  it('reuses the token for 50 minutes and then signs a new one', async () => {
    let now = 1_000_000;
    const t = new FakeTransport(() => ok);
    const s = new ApnsSender(config, t, () => now);
    await Promise.all([s.send(push), s.send(push), s.send(push)]);
    now += 49 * 60_000;
    await s.send(push);
    const tokens = new Set(t.requests.map((r) => r.headers['authorization']));
    expect(tokens.size).toBe(1);
    now += 2 * 60_000;
    await s.send(push);
    expect(new Set(t.requests.map((r) => r.headers['authorization'])).size).toBe(2);
  });

  it('signs a new token once on ExpiredProviderToken and then succeeds', async () => {
    const t = new FakeTransport((n) =>
      n === 1 ? { status: 403, body: '{"reason":"ExpiredProviderToken"}' } : ok,
    );
    const s = new ApnsSender(config, t, () => 9_000_000);
    expect(await s.send(push)).toBe('ok');
    expect(t.requests).toHaveLength(2);
  });

  it('gives up with error when the token is still expired on the second try', async () => {
    const t = new FakeTransport(() => ({ status: 403, body: '{"reason":"ExpiredProviderToken"}' }));
    expect(await new ApnsSender(config, t).send(push)).toBe('error');
    expect(t.requests).toHaveLength(2);
  });

  it('maps 410, 429, 5xx and network failures', async () => {
    const run = async (a: ApnsResponse | Error): Promise<string> =>
      new ApnsSender(config, new FakeTransport(() => a)).send(push);
    expect(await run({ status: 410, body: '{"reason":"Unregistered"}' })).toBe('unregistered');
    expect(await run({ status: 400, body: '{"reason":"BadDeviceToken"}' })).toBe('unregistered');
    expect(await run({ status: 429, body: '' })).toBe('retry');
    expect(await run({ status: 502, body: '' })).toBe('retry');
    expect(await run(new Error('socket hang up'))).toBe('retry');
    expect(await run({ status: 400, body: '{"reason":"BadTopic"}' })).toBe('error');
  });

  it('drops a payload over 4 KB without a request', async () => {
    const t = new FakeTransport(() => ok);
    expect(await new ApnsSender(config, t).send({ ...push, envelope: 'A'.repeat(5000) })).toBe('error');
    expect(t.requests).toHaveLength(0);
  });

  it('accepts a key whose newlines arrived as literal backslash-n', async () => {
    const t = new FakeTransport(() => ok);
    const s = new ApnsSender({ ...config, keyP8: key.pem.trim().replace(/\n/g, '\\n') }, t);
    expect(await s.send(push)).toBe('ok');
  });

  it('answers error (not a crash) for an unusable key and tries again on the next push', async () => {
    const t = new FakeTransport(() => ok);
    const s = new ApnsSender({ ...config, keyP8: 'not a key' }, t);
    expect(await s.send(push)).toBe('retry');
    expect(t.requests).toHaveLength(0);
  });
});

describe('Cloudflare FetchTransport', () => {
  const key = testP8();
  const config = { keyId: 'KEY1', teamId: 'TEAM1', topic: 'app.test', keyP8: key.pem };
  const run = async (
    answer: (n: number) => Response | Error,
    p: ApnsPush = push,
  ): Promise<{ result: string; calls: { url: string; init: RequestInit }[] }> => {
    const calls: { url: string; init: RequestInit }[] = [];
    const fetchFn = ((url: string, init: RequestInit): Promise<Response> => {
      calls.push({ url, init });
      const a = answer(calls.length);
      return a instanceof Error ? Promise.reject(a) : Promise.resolve(a);
    }) as unknown as typeof fetch;
    const { createFetchApnsSender } = await import('../../src/cloudflare/apns-fetch');
    return { result: await createFetchApnsSender(config, fetchFn).send(p), calls };
  };
  const json = (status: number, reason?: string): Response =>
    new Response(reason ? JSON.stringify({ reason }) : null, { status });

  it('posts to the right URL with the documented headers, token and payload', async () => {
    const { result, calls } = await run(() => json(200));
    expect(result).toBe('ok');
    expect(calls[0]?.url).toBe(`https://api.sandbox.push.apple.com/3/device/${push.token}`);
    const h = calls[0]?.init.headers as Record<string, string>;
    expect(h['apns-push-type']).toBe('alert');
    expect(h['apns-topic']).toBe('app.test');
    expect(h['apns-collapse-id']).toBe('row-1');
    const v = await verifyJwt(h['authorization']?.replace(/^bearer /, '') ?? '', await key.publicKey);
    expect(v?.header).toEqual({ alg: 'ES256', kid: 'KEY1' });
    expect(v?.claims['iss']).toBe('TEAM1');
    const body = JSON.parse(String(calls[0]?.init.body)) as { wb: unknown };
    expect(body.wb).toEqual({ v: 1, id: 'e1', e: 'AAAA' });
  });

  it('uses the liveactivity topic for a Live Activity push on the production host', async () => {
    const { calls } = await run(() => json(200), {
      ...push,
      environment: 'production',
      live: 'start',
      liveWidget: 'W'.repeat(60),
    });
    expect(calls[0]?.url.startsWith('https://api.push.apple.com/3/device/')).toBe(true);
    const h = calls[0]?.init.headers as Record<string, string>;
    expect(h['apns-push-type']).toBe('liveactivity');
    expect(h['apns-topic']).toBe('app.test.push-type.liveactivity');
  });

  it('maps the response codes', async () => {
    expect((await run(() => json(410, 'Unregistered'))).result).toBe('unregistered');
    expect((await run(() => json(400, 'BadDeviceToken'))).result).toBe('unregistered');
    expect((await run(() => json(429, 'TooManyRequests'))).result).toBe('retry');
    expect((await run(() => json(503))).result).toBe('retry');
    expect((await run(() => json(400, 'BadTopic'))).result).toBe('error');
    expect((await run(() => new Error('network'))).result).toBe('retry');
    const expired = await run((n) => (n === 1 ? json(403, 'ExpiredProviderToken') : json(200)));
    expect(expired.result).toBe('ok');
    expect(expired.calls).toHaveLength(2);
  });
});
