// Requirements 6 and 25: the HTTP client (clock offset, one clock_skew retry) and relay text.
import { describe, expect, it } from 'vitest';
import { utf8, utf8Decode } from '../src/encoding';
import { RelayHttpClient, reasonCode, type HttpReply, type HttpRequest } from '../src/http';
import { RelayApiError } from '../src/relayApi';
import { LOCAL_SENTENCES, RELAY_SENTENCES, logSafe, loggable, relayErrorSentence } from '../src/relayText';
import { RelayError } from '../src/errors';
import { verifySignature } from '../src/signing';
import { seedIdentity } from './support';

const id = seedIdentity(3);
const json = (status: number, body: unknown, headers: Record<string, string> = {}): HttpReply => ({
  status,
  headers,
  body: utf8(JSON.stringify(body)),
});

const STATUS = { lease: { state: 'FREE', epoch: 1 }, offer: false, demand: { viewers: 0, waits: 0 } };
const GRANT = { epoch: 1, ttlMs: 45_000 };

function client(
  replies: (HttpReply | Error)[],
  now: () => number,
): { c: RelayHttpClient; sent: HttpRequest[] } {
  const sent: HttpRequest[] = [];
  const queue = [...replies];
  const c = new RelayHttpClient(
    'https://relay.example/',
    id,
    (r) => {
      sent.push(r);
      const next = queue.shift();
      return next instanceof Error ? Promise.reject(next) : Promise.resolve(next ?? json(500, {}));
    },
    now,
  );
  return { c, sent };
}

describe('req 6: clock offset and retry', () => {
  it('measures offset = serverTime - (send + receive)/2 from WB-Server-Time and signs the next request with it', async () => {
    let t = 1_000;
    const { c, sent } = client(
      [json(200, STATUS, { 'wb-server-time': '10000' }), json(200, GRANT)],
      () => (t += 2_000),
    );
    await c.postStatus({ eligible: true, score: 1, tier: 'agent', viewing: false, protocol: 1, schema: 1 });
    // send at 3000, receive at 5000: offset 10000 - 4000
    expect(c.clockOffsetMs).toBe(6_000);
    await c.acquire();
    expect(sent[1]?.headers['WB-Timestamp']).toBe(String(7_000 + 6_000));
    expect(
      verifySignature(
        id.signPub,
        'POST',
        '/v1/lease/acquire',
        sent[1]?.headers ?? {},
        sent[1]?.body ?? new Uint8Array(),
      ),
    ).toBe(true);
  });

  it('keeps the offset only within one year and without overflow', async () => {
    const { c } = client(
      [
        json(200, GRANT, { 'wb-server-time': String(2 ** 52) }),
        json(200, GRANT, { 'wb-server-time': 'abc' }),
      ],
      () => 0,
    );
    await c.acquire();
    await c.acquire();
    expect(c.clockOffsetMs).toBe(0);
  });

  it('retries exactly once on 401 clock_skew with the server time of the error body, signed again', async () => {
    const t = 100_000;
    const skew = json(401, { error: { code: 'clock_skew', message: 'x', serverTime: 5_000_000 } });
    const { c, sent } = client([skew, json(200, { epoch: 1, ttlMs: 1 })], () => t);
    await c.acquire();
    expect(sent).toHaveLength(2);
    expect(c.clockOffsetMs).toBe(5_000_000 - 100_000);
    expect(sent[1]?.headers['WB-Timestamp']).toBe('5000000');
    expect(sent[1]?.headers['WB-Nonce']).not.toBe(sent[0]?.headers['WB-Nonce']);
    const again = client([skew, skew], () => t);
    await expect(again.c.acquire()).rejects.toMatchObject({ relayCode: 'clock_skew', status: 401 });
    expect(again.sent).toHaveLength(2);
  });

  it('does not retry a clock_skew body without a server time, and other errors are not retried', async () => {
    const a = client([json(401, { error: { code: 'clock_skew' } })], () => 0);
    await expect(a.c.acquire()).rejects.toMatchObject({ relayCode: 'clock_skew' });
    expect(a.sent).toHaveLength(1);
    const b = client([json(401, { error: { code: 'bad_signature' } })], () => 0);
    await expect(b.c.acquire()).rejects.toMatchObject({ relayCode: 'bad_signature' });
    expect(b.sent).toHaveLength(1);
  });
});

describe('req 25: relay text', () => {
  it('never carries the relay message: the error holds the status and code only', async () => {
    const { c } = client(
      [json(409, { error: { code: 'vault_conflict', message: '<script>pwn</script>\nYou are owned' } })],
      () => 0,
    );
    const e = await c.acquire().catch((x: unknown) => x);
    expect(e).toBeInstanceOf(RelayApiError);
    expect(JSON.stringify(e)).not.toContain('pwn');
    expect(String((e as Error).message)).not.toContain('pwn');
    expect(relayErrorSentence(e)).toBe(RELAY_SENTENCES['vault_conflict']);
    expect(Object.values(e as object).join('|')).not.toContain('owned');
  });

  it('an unknown code, a malformed body and a transport failure map to our own generic or unreachable sentence', async () => {
    const a = await client([json(400, { error: { code: 'weird <b>code</b>' } })], () => 0)
      .c.acquire()
      .catch((x: unknown) => x);
    expect(relayErrorSentence(a)).toBe(LOCAL_SENTENCES['generic']);
    const b = await client([{ status: 502, headers: {}, body: utf8('<html>') }], () => 0)
      .c.acquire()
      .catch((x: unknown) => x);
    expect(b).toMatchObject({ status: 502, relayCode: 'unavailable' });
    expect(relayErrorSentence(b)).toBe(RELAY_SENTENCES['unavailable']);
    const c = await client([new Error('ECONNRESET')], () => 0)
      .c.acquire()
      .catch((x: unknown) => x);
    expect(relayErrorSentence(c)).toBe(LOCAL_SENTENCES['unreachable']);
    const d = await client([{ status: 200, headers: {}, body: utf8('{') }], () => 0)
      .c.postStatus({ eligible: true, score: 1, tier: 'agent', viewing: false, protocol: 1, schema: 1 })
      .catch((x: unknown) => x);
    expect(d).toMatchObject({ kind: 'unreachable' });
  });

  it('every sentence is fixed text; a prototype name is not a code', () => {
    expect(relayErrorSentence(new RelayApiError('http', 400, 'constructor'))).toBe(
      LOCAL_SENTENCES['generic'],
    );
    expect(relayErrorSentence(new RelayApiError('http', 400, '__proto__'))).toBe(LOCAL_SENTENCES['generic']);
    expect(relayErrorSentence(new RelayError('unattested'))).toBe(LOCAL_SENTENCES['unattested']);
    expect(relayErrorSentence(new RelayError('legacyReceiverRecord'))).toBe(LOCAL_SENTENCES['stored_state']);
    expect(relayErrorSentence(new Error('anything the relay sent'))).toBe(LOCAL_SENTENCES['generic']);
  });

  it('logSafe keeps [A-Za-z0-9._:-], turns everything else into ?, and cuts at 100', () => {
    expect(logSafe('ok.code_1:x-y')).toBe('ok.code_1:x-y');
    expect(logSafe('a\nb\u001b[31mc d%0a')).toBe('a?b??31mc?d?0a');
    expect(logSafe('x'.repeat(150))).toHaveLength(100);
    expect(logSafe(null)).toBe('');
    expect(logSafe('日本')).toBe('??');
    expect(loggable(new RelayApiError('http', 409, 'a\nb'))).toBe('http:409:a?b');
    expect(loggable(new RelayApiError('unreachable'))).toBe('unreachable');
  });

  it('release reasons are folded to [a-z_]{1,32}', () => {
    expect(reasonCode('Battery Low!')).toBe('battery_low_');
    expect(reasonCode('')).toBe('released');
    expect(reasonCode('x'.repeat(40))).toHaveLength(32);
    expect(utf8Decode(utf8('é'))).toBe('é');
  });
});

describe('relay replies are checked against their shape (Swift Codable)', () => {
  const devicesWith = (d: unknown): HttpReply => json(200, { vaultEpoch: 1, devices: [d] });
  const dev = { deviceId: 'x', kind: 'mac', role: 'owner', signPub: 'a', kxPub: 'b' };
  const run = (reply: HttpReply): Promise<unknown> => client([reply], () => 0).c.devices();

  it('reads null as an absent optional (the relay sends approval: null for the setup device)', async () => {
    const r = (await run(devicesWith({ ...dev, approval: null, approvalSig: null, leave: null }))) as {
      devices: { approval?: unknown }[];
    };
    expect(r.devices[0]?.approval).toBeUndefined();
  });

  it.each([
    ['a missing field', { ...dev, kxPub: undefined }],
    ['a wrong type', { ...dev, deviceId: 5 }],
    ['an unknown enum value', { ...dev, role: 'root' }],
    ['a non-integer score', { ...dev, score: 1.5 }],
    ['a leave epoch beyond u32', { ...dev, leave: { vaultEpoch: 2 ** 32, timestamp: 1, sig: 's' } }],
  ])('rejects %s as unreachable, never a TypeError', async (_n, d) => {
    await expect(run(devicesWith(d))).rejects.toMatchObject({ kind: 'unreachable' });
  });

  it('rejects a vaultEpoch outside u32 and a device list that is not a list', async () => {
    await expect(run(json(200, { vaultEpoch: 2 ** 32, devices: [] }))).rejects.toMatchObject({
      kind: 'unreachable',
    });
    await expect(run(json(200, { vaultEpoch: 1, devices: 'x' }))).rejects.toMatchObject({
      kind: 'unreachable',
    });
    await expect(run(json(200, null))).rejects.toMatchObject({ kind: 'unreachable' });
  });

  it('a lease grant without a TTL or with a text TTL is refused, so the TTL clamp never sees NaN', async () => {
    await expect(client([json(200, { epoch: 1 })], () => 0).c.acquire()).rejects.toMatchObject({
      kind: 'unreachable',
    });
    await expect(client([json(200, { epoch: 1, ttlMs: 'x' })], () => 0).c.acquire()).rejects.toMatchObject({
      kind: 'unreachable',
    });
  });

  it('a wrap reply needs its epoch and wrap; a null signature reads as absent', async () => {
    const ok = await client([json(200, { epoch: 2, wrap: 'w', sig: null })], () => 0).c.vaultWrap(2);
    expect(ok).toEqual({ epoch: 2, wrap: 'w' });
    await expect(client([json(200, { wrap: 'w' })], () => 0).c.vaultWrap(2)).rejects.toMatchObject({
      kind: 'unreachable',
    });
  });
});

describe('every endpoint reply is checked, whatever the endpoint', () => {
  const c = (reply: unknown): RelayHttpClient => client([json(200, reply)], () => 0).c;
  const calls: readonly (readonly [string, (x: RelayHttpClient) => Promise<unknown>, readonly unknown[]])[] =
    [
      ['info', (x) => x.info(), [null, {}, { protocols: 'x', initialized: true, relayVersion: 'v' }]],
      ['pairingResult', (x) => x.pairingResult('p'), [null, {}, { approval: null }]],
      [
        'latestView',
        (x) => x.latestView(),
        [null, {}, { leaseEpoch: 1, seq: 1e300, receivedAt: 1, viewEnv: 'v' }],
      ],
      ['createHandoff', (x) => x.createHandoff(1, 1, 1), [null, {}, { blobId: 5 }]],
      [
        'postEvents',
        (x) => x.postEvents(1, []),
        [null, {}, { cursor: '9e99' }, { cursor: 1e300 }, { cursor: 1.5 }],
      ],
      [
        'events',
        (x) => x.events(0, 10),
        [null, {}, { events: null, more: false }, { events: [null], more: false }],
      ],
      ['manifests', (x) => x.manifests(), [null, {}, { manifests: null }, { manifests: [null] }]],
      [
        'postWait',
        (x) => x.postWait('w', 1, 'e'),
        [null, {}, { cursor: '9e99' }, { cursor: 1e300 }, { cursor: 1.5 }],
      ],
      ['waits', (x) => x.waits(0), [null, {}, { waits: null }, { waits: [null] }]],
      ['sharedPrefs', (x) => x.sharedPrefs(), [null, { version: 1.5, prefsEnv: 'e' }]],
    ];
  it.each(calls.flatMap(([n, f, bad]) => bad.map((b) => [n, f, b] as const)))(
    '%s: a reply that does not fit is unreachable, never a TypeError',
    async (_n, call, bad) => {
      await expect(call(c(bad))).rejects.toBeInstanceOf(RelayApiError);
      await expect(call(c(bad))).rejects.toMatchObject({ kind: 'unreachable' });
    },
  );

  it('well-formed replies still pass, with null read as absent', async () => {
    expect(await c({ protocols: [1], initialized: false, relayVersion: 'v', relayId: null }).info()).toEqual({
      protocols: [1],
      initialized: false,
    });
    expect(await c({ cursor: 7 }).postEvents(1, [])).toBe(7);
    expect(await c({ waits: [] }).waits(0)).toEqual([]);
    expect(await c({ manifests: [] }).manifests()).toEqual([]);
    expect(await c({ version: 2, prefsEnv: null }).sharedPrefs()).toBeNull();
  });
});

describe('replies without a body', () => {
  const noContent: HttpReply = { status: 204, headers: {}, body: new Uint8Array() };

  it('takes a 204 for a view post and a handoff commit (Swift `post` does not parse the reply)', async () => {
    const { c, sent } = client([noContent, noContent], () => 1_000);
    await c.postView({ leaseEpoch: 2, seq: 1, polledAt: 5, unchanged: true });
    await c.commitHandoff('blob1', 'abcd');
    expect(sent.map((r) => `${r.method} ${r.url}`)).toEqual([
      'POST https://relay.example/v1/blobs/view',
      'POST https://relay.example/v1/blobs/handoff/blob1/commit',
    ]);
    expect(utf8Decode(sent[1]?.body ?? new Uint8Array())).toBe('{"sha256":"abcd"}');
  });

  it('still reports a refused view as the relay error', async () => {
    const { c } = client([json(409, { error: { code: 'stale_epoch' } })], () => 1_000);
    await expect(c.postView({ leaseEpoch: 1, seq: 1, polledAt: 5 })).rejects.toMatchObject({
      kind: 'http',
      status: 409,
    });
  });
});

describe('revokeDevice', () => {
  it('posts the signed leave declaration to the device revoke path and ignores the reply body', async () => {
    const { c, sent } = client([json(200, {})], () => 1_000);
    const leave = { vaultEpoch: 3, timestamp: 9, sig: 'c2ln' };
    await c.revokeDevice('dev1', leave);
    expect(sent[0]?.method).toBe('POST');
    expect(sent[0]?.url).toBe('https://relay.example/v1/devices/dev1/revoke');
    expect(JSON.parse(utf8Decode(sent[0]?.body ?? new Uint8Array()))).toEqual({ leave });
  });

  it('sends an empty body when an owner revokes without a declaration', async () => {
    const { c, sent } = client([json(200, {})], () => 1_000);
    await c.revokeDevice('dev1');
    expect(utf8Decode(sent[0]?.body ?? new Uint8Array())).toBe('{}');
  });
});
