/**
 * Live end-to-end check against a running relay (wrangler dev, Docker, or the Node server):
 *   tsx scripts/e2e.ts <baseUrl> <setupSecret> [--fast]
 * Two simulated devices run setup, pairing, lease, renewal, hand-over and revocation; a stale-epoch upload must be
 * refused. Without --fast it also lets a lease expire in real time (about 46 s). The relay is reset first.
 */
import WebSocket from 'ws';
import { b64urlEncode, hex, sha256 } from '../src/core/encoding';
import type { ServerMessage } from '../src/core/ports';
import { Sim, errCode } from '../test/support/sim';

const [base, setupSecret, ...flags] = process.argv.slice(2);
if (!base || !setupSecret) {
  console.error('usage: tsx scripts/e2e.ts <baseUrl> <setupSecret> [--fast]');
  process.exit(2);
}
const secret: string = setupSecret;
const fast = flags.includes('--fast');
const root = base.replace(/\/$/, '');
const target = {
  now: (): number => Date.now(),
  fetch: (req: Request): Promise<Response> =>
    fetch(new Request(req.url.replace('https://relay.test', root), req)),
};

let failures = 0;
const check = (name: string, ok: boolean, detail?: unknown): void => {
  console.log(`${ok ? 'PASS' : 'FAIL'}  ${name}${ok ? '' : `  ${JSON.stringify(detail)}`}`);
  if (!ok) failures++;
};
const sleep = (ms: number): Promise<void> => new Promise((r) => setTimeout(r, ms));

async function openSocket(sim: Sim): Promise<{ ws: WebSocket; msgs: ServerMessage[] }> {
  const req = await sim.build('GET', '/v1/ws');
  const ws = new WebSocket(`${root.replace(/^http/, 'ws')}/v1/ws`, {
    headers: Object.fromEntries(req.headers.entries()),
  });
  const msgs: ServerMessage[] = [];
  ws.on('message', (d) => msgs.push(JSON.parse(d.toString()) as ServerMessage));
  await new Promise<void>((resolve, reject) => {
    ws.once('open', () => resolve());
    ws.once('unexpected-response', (_q, res) => reject(new Error(`upgrade refused: ${res.statusCode}`)));
    ws.once('error', reject);
  });
  return { ws, msgs };
}

const waitFor = async (cond: () => boolean, ms = 3000): Promise<boolean> => {
  for (let t = 0; t < ms && !cond(); t += 25) await sleep(25);
  return cond();
};

async function main(): Promise<void> {
  const reset = await fetch(`${root}/v1/admin/reset`, {
    method: 'POST',
    headers: { 'content-type': 'application/json' },
    body: JSON.stringify({ setupSecret: secret, confirm: 'erase-everything' }),
  });
  check('reset to a clean relay', reset.status === 204, reset.status);

  const info = (await (await fetch(`${root}/v1/info`)).json()) as Record<string, unknown>;
  check(
    'info: protocol 1, not initialized',
    JSON.stringify(info.protocols) === '[1]' && info.initialized === false,
    info,
  );

  const mac = await Sim.create(target, 'mac');
  const setup = await mac.setup(secret);
  check('setup creates the owner device', setup.status === 201, setup.body);
  const relayId = setup.body.relayId as string;
  check('second setup is refused', (await (await Sim.create(target, 'mac')).setup(secret)).status === 409);

  const phone = await Sim.create(target, 'ios');
  const { id, code } = await mac.openPairing();
  const claim = await phone.claim(id, code);
  check('pairing claim accepted', claim.status === 202, claim.body);
  const seen = await mac.get(`/v1/pairings/${id}`);
  const key = await crypto.subtle.importKey(
    'raw',
    new Uint8Array(code),
    { name: 'HMAC', hash: 'SHA-256' },
    false,
    ['sign'],
  );
  const mac2 = b64urlEncode(
    new Uint8Array(await crypto.subtle.sign('HMAC', key, new Uint8Array(phone.transcript(id)))),
  );
  check('approver HMAC check passes', seen.body.claim?.mac === mac2);
  check('approve', (await mac.approve(id, phone, relayId)).status === 200);
  const result = await phone.get(`/v1/pairings/${id}/result`);
  check(
    'claimant receives the approval signed by the approver',
    result.status === 200 && result.body.approverSignPub === mac.signPubB64,
    result.body,
  );

  const { ws, msgs } = await openSocket(phone);
  check('websocket hello', await waitFor(() => msgs.some((m) => m.t === 'hello')));

  await phone.status({ score: 85 });
  await mac.status({ score: 155 });
  const acq = await mac.acquire();
  const e1 = acq.body.epoch as number;
  check('mac acquires epoch 1', acq.status === 200 && e1 === 1, acq.body);
  check(
    'websocket receives the lease broadcast',
    await waitFor(() => msgs.some((m) => m.t === 'lease' && m.lease.state === 'HELD')),
  );
  const ren = await mac.renew(e1, { score: 155 });
  check('renew extends the lease', ren.status === 200 && ren.body.ttlMs === 45000, ren.body);
  check('view published', (await mac.post('/v1/blobs/view', mac.viewBody(e1, 1))).status === 204);
  check('follower receives the view over websocket', await waitFor(() => msgs.some((m) => m.t === 'view')));
  const latest = await phone.get('/v1/blobs/view/latest');
  check('latest view readable by the follower', latest.status === 200 && latest.body.seq === 1, latest.body);

  const big = await mac.uploadHandoff(e1, 2.5 * 1024 * 1024);
  const dl = await phone.target.fetch(await phone.build('GET', `/v1/blobs/handoff/${big.blobId}`));
  check(
    '2.5 MiB handoff round trips through 3 chunks',
    hex(await sha256(new Uint8Array(await dl.arrayBuffer()))) === big.sha,
  );

  check('mac releases with its handoff', (await mac.release(e1, 'shutdown', big.blobId)).status === 204);
  check('phone is offered the lease', await waitFor(() => msgs.some((m) => m.t === 'offer')));
  await phone.status({ score: 85 });
  const acq2 = await phone.acquire();
  const e2 = acq2.body.epoch as number;
  check(
    'phone acquires epoch 2 and gets the handoff reference',
    acq2.status === 200 && e2 === 2 && acq2.body.handoff?.blobId === big.blobId,
    acq2.body,
  );

  const stale = await mac.post('/v1/blobs/view', mac.viewBody(e1, 2));
  check(
    'upload with the old epoch is refused (stale_epoch)',
    stale.status === 409 && errCode(stale) === 'stale_epoch',
    stale.body,
  );
  check('old holder renewal is refused (lease_lost)', errCode(await mac.renew(e1)) === 'lease_lost');

  if (!fast) {
    console.log('...letting the lease expire in real time (62 s: lease TTL plus the 60 s offer skip)');
    const stopAt = Date.now() + 62_000;
    while (Date.now() < stopAt) {
      await sleep(10_000);
      await mac.status({ score: 155 }); // keeps the mac status fresh; the phone says nothing
    }
    // an ignored offer puts a device on a 60 s skip list, so give the election time to reach the mac
    let acq3 = await mac.acquire();
    for (let i = 0; i < 18 && acq3.status !== 200; i++) {
      await sleep(5_000);
      await mac.status({ score: 155 });
      acq3 = await mac.acquire();
    }
    check('lease expired and mac acquires epoch 3', acq3.status === 200 && acq3.body.epoch === 3, acq3.body);
    const late = await phone.post('/v1/blobs/view', phone.viewBody(e2, 1));
    check('phone upload after expiry is refused (stale_epoch)', errCode(late) === 'stale_epoch', late.body);
  }

  const devices = await mac.get('/v1/devices');
  const ids = (devices.body.devices as { deviceId: string }[]).map((d) => d.deviceId).sort();
  const rev = await mac.post(`/v1/devices/${phone.deviceId}/revoke`, {
    vault: { epoch: 2, wraps: [{ deviceId: mac.deviceId, wrap: b64urlEncode(new Uint8Array(93).fill(1)) }] },
  });
  check('mac revokes the phone with a vault rotation', rev.status === 200 && ids.length === 2, rev.body);
  const after = await phone.get('/v1/devices');
  check('revoked phone gets 401 revoked', after.status === 401 && errCode(after) === 'revoked', after.body);
  check('revoked phone websocket is closed', await waitFor(() => ws.readyState >= ws.CLOSING, 5000));
  check('vault epoch is 2', (await mac.get('/v1/vault/wrap')).body.epoch === 2);

  const wipe = await fetch(`${root}/v1/admin/reset`, {
    method: 'POST',
    headers: { 'content-type': 'application/json' },
    body: JSON.stringify({ setupSecret: secret, confirm: 'erase-everything' }),
  });
  check('cleanup reset', wipe.status === 204);
  console.log(failures === 0 ? '\nALL PASSED' : `\n${failures} FAILED`);
  process.exit(failures === 0 ? 0 : 1);
}

main().catch((e: unknown) => {
  console.error(e);
  process.exit(1);
});
