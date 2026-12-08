/**
 * Relay conformance suite. The same scenarios run against every adapter:
 * Node + better-sqlite3, Node + node:sqlite (contract tests) and the Durable Object in workerd.
 * Scenario names carry the DESIGN.md 4.12 id (L1 ... L20) where one applies.
 */
import { afterEach, beforeEach, describe, expect, it } from 'vitest';
import { b64urlEncode, canonicalJson, hex, sha256, utf8 } from '../../src/core/encoding';
import type { Harness } from './types';
import { SETUP_SECRET } from './types';
import { Sim, envelope, errCode, readReply, wrapBytes } from './sim';
import type { Reply } from './sim';

export interface SuiteCaps {
  /** the harness exposes hooks for push and cloud agent assertions, and honours config overrides */
  configurable: boolean;
}

export type MakeHarness = (config?: Record<string, unknown>) => Promise<Harness>;

const S = 1000;

interface World {
  h: Harness;
  mac: Sim;
  relayId: string;
}

async function boot(h: Harness): Promise<World> {
  const mac = await Sim.create(h, 'mac');
  const r = await mac.setup(SETUP_SECRET);
  expect(r.status).toBe(201);
  return { h, mac, relayId: r.body.relayId as string };
}

async function join(w: World, kind: Sim['kind']): Promise<Sim> {
  const d = await Sim.create(w.h, kind);
  await w.mac.pair(d, w.relayId);
  return d;
}

const epochOf = (r: Reply): number => r.body.epoch as number;

const CLOUD_CONFIG = {
  cloudAgent: true,
  agentSealKey: btoa(String.fromCharCode(...new Uint8Array(32).fill(7))),
};

/** Owner enrolls the cloud agent device through POST /v1/agent/cloud (8.3). */
async function enableCloudAgent(w: World, vaultEpoch = 1): Promise<{ cf: Sim; enable: Reply }> {
  const cf = await Sim.create(w.h, 'agent-cf');
  const approval = {
    v: 1,
    pairingId: 'cloud',
    relayId: w.relayId,
    approverDeviceId: w.mac.deviceId,
    device: { deviceId: cf.deviceId, signPub: cf.signPubB64, kxPub: cf.kxPubB64, kind: 'agent-cf' },
    role: 'agent',
    vaultEpoch,
    wraps: [{ deviceId: cf.deviceId, wrap: wrapBytes() }],
  };
  const enable = await w.mac.post('/v1/agent/cloud', {
    device: {
      deviceId: cf.deviceId,
      signPub: cf.signPubB64,
      kxPub: cf.kxPubB64,
      approval,
      approvalSig: await w.mac.sign(utf8(canonicalJson(approval))),
    },
    vaultWrap: approval.wraps[0]?.wrap,
    bundle: { deviceId: cf.deviceId, signPriv: 'c2lnbg', kxPriv: 'a3g', githubToken: 'github_pat_test' },
  });
  return { cf, enable };
}

async function hold(d: Sim, s: Parameters<Sim['status']>[0] = {}): Promise<number> {
  const r = await d.becomeHolder(s);
  expect(r.status, JSON.stringify(r.body)).toBe(200);
  return epochOf(r);
}

function eventEnv(d: Sim, leaseEpoch: number): string {
  return b64urlEncode(envelope({ type: 3, sender: d.deviceId, leaseEpoch }));
}

export function defineRelaySuite(label: string, make: MakeHarness, caps: SuiteCaps): void {
  describe(`relay conformance: ${label}`, () => {
    let h: Harness;
    let w: World;
    const fresh = async (config?: Record<string, unknown>): Promise<World> => {
      h = await make(config);
      w = await boot(h);
      return w;
    };

    beforeEach(async () => {
      await fresh();
    });
    afterEach(async () => {
      await h.close();
    });

    // ---------------------------------------------------------------------------------------------------
    describe('info, setup and request authentication (2.2, 2.4, 9.1)', () => {
      it('info reports protocols, initialized and relayId after setup', async () => {
        const res = await h.fetch(new Request('https://relay.test/v1/info'));
        const body = (await res.json()) as Record<string, any>;
        expect(res.status).toBe(200);
        expect(res.headers.get('WB-Server-Time')).toMatch(/^\d+$/);
        expect(body.protocols).toEqual([1]);
        expect(body.initialized).toBe(true);
        expect(body.relayId).toBe(w.relayId);
        expect(body.features).toEqual({ apns: false, cloudAgent: false });
      });

      it('setup rejects a wrong secret and a second setup', async () => {
        const other = await Sim.create(h, 'mac');
        const wrong = await other.setup('definitely-not-the-secret-0000000000000000');
        expect(wrong.status).toBe(401);
        expect(errCode(wrong)).toBe('bad_setup_secret');
        const again = await other.setup(SETUP_SECRET);
        expect(again.status).toBe(409);
        expect(errCode(again)).toBe('already_initialized');
      });

      it('unknown device, unsupported protocol and bad signature are refused', async () => {
        const stranger = await Sim.create(h, 'mac');
        expect(errCode(await stranger.get('/v1/devices'))).toBe('unknown_device');
        const proto = await w.mac.call('GET', '/v1/devices', undefined, { headers: { 'WB-Protocol': '2' } });
        expect(proto.status).toBe(426);
        expect(errCode(proto)).toBe('protocol_unsupported');
        const bad = await w.mac.call('GET', '/v1/devices', undefined, {
          headers: { 'WB-Signature': b64urlEncode(new Uint8Array(64)) },
        });
        expect(errCode(bad)).toBe('bad_signature');
        const body = await w.mac.call('POST', '/v1/status', w.mac.statusBody(), {
          headers: {
            'WB-Signature':
              (await w.mac.signedHeaders('POST', '/v1/status', utf8('{}'))).get('WB-Signature') ?? '',
          },
        });
        expect(errCode(body)).toBe('bad_signature');
      });

      it('L14: a device clock 10 minutes fast gets clock_skew with serverTime, then succeeds with the offset', async () => {
        w.mac.skewMs = 10 * 60 * S;
        const first = await w.mac.get('/v1/devices');
        expect(first.status).toBe(401);
        expect(errCode(first)).toBe('clock_skew');
        const serverTime = (first.body.error as { serverTime: number }).serverTime;
        expect(Math.abs(serverTime - h.now())).toBeLessThan(5 * S);
        w.mac.skewMs = serverTime - h.now();
        expect((await w.mac.get('/v1/devices')).status).toBe(200);
        // lease behaviour is unaffected by the skew
        w.mac.skewMs = 0;
        expect(await hold(w.mac)).toBe(1);
      });

      it('L15: a replayed signed request is refused with replay', async () => {
        const opts = { ts: h.now(), nonce: 'AAAAAAAAAAAAAAAAAAAAAA' };
        const first = await w.mac.call('GET', '/v1/devices', undefined, opts);
        expect(first.status).toBe(200);
        const second = await w.mac.call('GET', '/v1/devices', undefined, opts);
        expect(second.status).toBe(401);
        expect(errCode(second)).toBe('replay');
      });

      it('nonces expire after 300 s and are purged without breaking later requests', async () => {
        const opts = { ts: h.now(), nonce: 'BBBBBBBBBBBBBBBBBBBBBB' };
        expect((await w.mac.call('GET', '/v1/devices', undefined, opts)).status).toBe(200);
        await h.advance(301 * S);
        const stale = await w.mac.call('GET', '/v1/devices', undefined, opts);
        // the timestamp is now outside the window, which is checked before the nonce
        expect(errCode(stale)).toBe('clock_skew');
        expect((await w.mac.get('/v1/devices')).status).toBe(200);
      });

      it('cheap checks (unknown or revoked device, clock, replay) refuse a request before its body is read', async () => {
        const big = new Uint8Array(2 * 1024 * 1024);
        const stranger = await Sim.create(h, 'mac');
        const unknown = await stranger.call('POST', '/v1/events', big);
        expect([unknown.status, errCode(unknown)]).toEqual([401, 'unknown_device']);

        const skewed = await w.mac.call('POST', '/v1/events', big, { ts: h.now() - 10 * 60 * S });
        expect([skewed.status, errCode(skewed)]).toEqual([401, 'clock_skew']);

        expect(
          (await w.mac.call('GET', '/v1/devices', undefined, { nonce: 'fixed-nonce-0001' })).status,
        ).toBe(200);
        const replayed = await w.mac.call('POST', '/v1/events', big, { nonce: 'fixed-nonce-0001' });
        expect([replayed.status, errCode(replayed)]).toEqual([401, 'replay']);

        // the signature is the last check, so a forged signature on a valid device still reads the body first
        const forged = await w.mac.build('POST', '/v1/events', big);
        forged.headers.set('WB-Signature', 'A'.repeat(86));
        const forgedReply = await readReply(await h.fetch(forged));
        expect([forgedReply.status, errCode(forgedReply)]).toEqual([413, 'payload_too_large']);

        const phone = await join(w, 'ios');
        await w.mac.post(`/v1/devices/${phone.deviceId}/revoke`, {
          vault: { epoch: 2, wraps: [{ deviceId: w.mac.deviceId, wrap: wrapBytes() }] },
        });
        const revoked = await phone.call('POST', '/v1/events', big);
        expect([revoked.status, errCode(revoked)]).toEqual([401, 'revoked']);
      });

      it('a malformed signature header is refused as bad_signature without verification work', async () => {
        for (const sig of ['', 'not base64url!', 'AAAA', 'A'.repeat(100)]) {
          const req = await w.mac.build('GET', '/v1/devices');
          if (sig === '') req.headers.delete('WB-Signature');
          else req.headers.set('WB-Signature', sig);
          const r = await readReply(await h.fetch(req));
          expect([r.status, errCode(r)]).toEqual([401, 'bad_signature']);
        }
      });

      it('rejects malformed JSON and unknown routes with the documented error shape', async () => {
        const r = await w.mac.call('POST', '/v1/status', utf8('not json'));
        expect(r.status).toBe(400);
        expect(errCode(r)).toBe('bad_request');
        expect(r.body.error).toMatchObject({ code: 'bad_request', retryAfterMs: null });
        const nf = await h.fetch(new Request('https://relay.test/v1/nope'));
        expect(nf.status).toBe(404);
      });

      it('rejects bodies over 1.5 MiB with payload_too_large', async () => {
        const big = new Uint8Array(1.5 * 1024 * 1024 + 1);
        const r = await w.mac.call('PUT', '/v1/manifests/self', big);
        expect(r.status).toBe(413);
        expect(errCode(r)).toBe('payload_too_large');
      });
    });

    // ---------------------------------------------------------------------------------------------------
    describe('pairing and device trust (2.5)', () => {
      it('walks claim, approve and result and registers the device with its wrap', async () => {
        const phone = await Sim.create(h, 'ios');
        const { id, code, reply } = await w.mac.openPairing();
        expect(reply.status).toBe(201);
        const claim = await phone.claim(id, code);
        expect(claim.status).toBe(202);
        expect(claim.body.pollAfterMs).toBe(2000);
        const seen = await w.mac.get(`/v1/pairings/${id}`);
        expect(seen.body.state).toBe('claimed');
        expect(seen.body.claim).toMatchObject({ deviceId: phone.deviceId, kind: 'ios' });

        // the approver checks mac = HMAC(c, transcript); the relay never sees c
        const key = await crypto.subtle.importKey(
          'raw',
          new Uint8Array(code),
          { name: 'HMAC', hash: 'SHA-256' },
          false,
          ['sign'],
        );
        const expected = b64urlEncode(
          new Uint8Array(await crypto.subtle.sign('HMAC', key, new Uint8Array(phone.transcript(id)))),
        );
        expect(seen.body.claim.mac).toBe(expected);

        const pending = await phone.get(`/v1/pairings/${id}/result`);
        expect(pending.status).toBe(202);
        expect((await w.mac.approve(id, phone, w.relayId)).status).toBe(200);
        const result = await phone.get(`/v1/pairings/${id}/result`);
        expect(result.status).toBe(200);
        expect(result.body.approverSignPub).toBe(w.mac.signPubB64);
        expect(result.body.approval.device.deviceId).toBe(phone.deviceId);

        const devs = await phone.get('/v1/devices');
        expect(devs.status).toBe(200);
        const row = (devs.body.devices as Record<string, any>[]).find((d) => d.deviceId === phone.deviceId);
        expect(row).toMatchObject({ kind: 'ios', role: 'owner', approvedBy: w.mac.deviceId, revoked: false });
        expect(row?.approval.pairingId).toBe(id);
        const wrap = await phone.get('/v1/vault/wrap');
        expect(wrap.body.epoch).toBe(1);
      });

      it('approving a device that was enrolled meanwhile through another pairing answers 409, not 500', async () => {
        const phone = await Sim.create(h, 'ios');
        const first = await w.mac.openPairing();
        const second = await w.mac.openPairing();
        expect((await phone.claim(first.id, first.code)).status).toBe(202);
        expect((await phone.claim(second.id, second.code)).status).toBe(202);
        expect((await w.mac.approve(first.id, phone, w.relayId)).status).toBe(200);
        const dup = await w.mac.approve(second.id, phone, w.relayId);
        expect(dup.status).toBe(409);
        expect(errCode(dup)).toBe('pairing_state');
        expect(((await w.mac.get('/v1/devices')).body.devices as unknown[]).length).toBe(2);
      });

      it('a tampered claim cannot pass: swapped keys fail selfSig, forged mac fails the approver check', async () => {
        const phone = await Sim.create(h, 'ios');
        const attacker = await Sim.create(h, 'ios');
        const { id, code } = await w.mac.openPairing();
        // attacker replays the phone's claim body under its own keys: selfSig no longer matches the transcript
        const good = await phone.claim(id, code, { tamperMac: true });
        expect(good.status).toBe(202); // the relay cannot verify mac, only the approver can
        const claim = (await w.mac.get(`/v1/pairings/${id}`)).body.claim as { mac: string };
        const key = await crypto.subtle.importKey(
          'raw',
          new Uint8Array(code),
          { name: 'HMAC', hash: 'SHA-256' },
          false,
          ['sign'],
        );
        const expected = b64urlEncode(
          new Uint8Array(await crypto.subtle.sign('HMAC', key, new Uint8Array(phone.transcript(id)))),
        );
        expect(claim.mac).not.toBe(expected);
        expect((await w.mac.post(`/v1/pairings/${id}/cancel`)).status).toBe(204);

        const p2 = await w.mac.openPairing();
        const forged = await attacker.claim(p2.id, p2.code);
        expect(forged.status).toBe(202);
        const swapped = Object.assign(Object.create(Object.getPrototypeOf(phone)) as Sim, phone);
        void swapped;
        const p3 = await w.mac.openPairing();
        const res = await h.fetch(
          new Request(`https://relay.test/v1/pairings/${p3.id}/claim`, {
            method: 'POST',
            headers: { 'content-type': 'application/json' },
            body: JSON.stringify({
              signPub: attacker.signPubB64,
              kxPub: attacker.kxPubB64,
              kind: 'ios',
              encMetaForApprover: b64urlEncode(new Uint8Array(40)),
              mac: b64urlEncode(new Uint8Array(32)),
              selfSig: await phone.sign(attacker.transcript(p3.id)), // signed by a key that is not signPub
            }),
          }),
        );
        expect(res.status).toBe(401);
      });

      it('limits claims to 3 attempts, one claim per pairing, expiry at 300 s and 10 pairings per hour', async () => {
        const phone = await Sim.create(h, 'ios');
        const p = await w.mac.openPairing();
        const bad = (await phone.claim(p.id, p.code)).status;
        expect(bad).toBe(202);
        expect((await (await Sim.create(h, 'ios')).claim(p.id, p.code)).status).toBe(409);

        const q = await w.mac.openPairing();
        for (let i = 0; i < 3; i++) {
          const dev = await Sim.create(h, 'ios');
          const res = await h.fetch(
            new Request(`https://relay.test/v1/pairings/${q.id}/claim`, {
              method: 'POST',
              headers: { 'content-type': 'application/json' },
              body: JSON.stringify({
                signPub: dev.signPubB64,
                kxPub: dev.kxPubB64,
                kind: 'ios',
                encMetaForApprover: 'AAAA',
                mac: b64urlEncode(new Uint8Array(32)),
                selfSig: b64urlEncode(new Uint8Array(64)),
              }),
            }),
          );
          expect(res.status).toBe(401);
        }
        const fourth = await (await Sim.create(h, 'ios')).claim(q.id, q.code);
        expect(fourth.status).toBe(409);
        expect(errCode(fourth)).toBe('pairing_state');

        const r = await w.mac.openPairing(60);
        await h.advance(61 * S);
        const late = await (await Sim.create(h, 'ios')).claim(r.id, r.code);
        expect(late.status).toBe(410);
        expect(errCode(late)).toBe('pairing_expired');

        // 3 pairings so far in this hour; 7 more are allowed, the 11th is refused
        for (let i = 0; i < 7; i++) expect((await w.mac.openPairing()).reply.status).toBe(201);
        const over = await w.mac.openPairing();
        expect(over.reply.status).toBe(429);
        expect(errCode(over.reply)).toBe('rate_limited');
      });

      it('rejects an approval that does not match the relay or has a bad signature', async () => {
        const phone = await Sim.create(h, 'ios');
        const { id, code } = await w.mac.openPairing();
        await phone.claim(id, code);
        const wrongRelay = await w.mac.approve(id, phone, 'zzzzzzzzzzzzzzzzzzzzzzzzzz');
        expect(wrongRelay.status).toBe(400);
        const body = {
          approval: {
            v: 1,
            pairingId: id,
            relayId: w.relayId,
            approverDeviceId: w.mac.deviceId,
            device: {
              deviceId: phone.deviceId,
              signPub: phone.signPubB64,
              kxPub: phone.kxPubB64,
              kind: 'ios',
            },
            role: 'owner',
            vaultEpoch: 1,
            wraps: [{ deviceId: phone.deviceId, wrap: wrapBytes() }],
          },
          approvalSig: b64urlEncode(new Uint8Array(64)),
        };
        const badSig = await w.mac.post(`/v1/pairings/${id}/approve`, body);
        expect(badSig.status).toBe(401);
        expect(errCode(badSig)).toBe('bad_signature');
      });

      it('rejects an approval whose wrap entry names an epoch other than the current vault epoch', async () => {
        const phone = await Sim.create(h, 'ios');
        const { id, code } = await w.mac.openPairing();
        await phone.claim(id, code);
        const approval = {
          v: 1,
          pairingId: id,
          relayId: w.relayId,
          approverDeviceId: w.mac.deviceId,
          device: { deviceId: phone.deviceId, signPub: phone.signPubB64, kxPub: phone.kxPubB64, kind: 'ios' },
          role: 'owner',
          vaultEpoch: 1,
        };
        const send = async (epoch: number): Promise<Reply> => {
          const full = { ...approval, wraps: [{ deviceId: phone.deviceId, epoch, wrap: wrapBytes() }] };
          return w.mac.post(`/v1/pairings/${id}/approve`, {
            approval: full,
            approvalSig: await w.mac.sign(utf8(canonicalJson(full))),
          });
        };
        const stale = await send(2);
        expect(stale.status).toBe(400);
        expect(errCode(stale)).toBe('bad_request');
        expect((await send(1)).status).toBe(200);
      });

      it('agents cannot open pairings, and agent kinds get the agent role', async () => {
        const vm = await join(w, 'agent-vm');
        const denied = await vm.post('/v1/pairings', { pairingId: 'a'.repeat(26), expiresInSec: 60 });
        expect(denied.status).toBe(403);
        expect(errCode(denied)).toBe('not_owner');
        const devs = await w.mac.get('/v1/devices');
        const row = (devs.body.devices as Record<string, any>[]).find((d) => d.deviceId === vm.deviceId);
        expect(row).toMatchObject({ kind: 'agent-vm', role: 'agent', tier: 'agent' });
      });
    });

    // ---------------------------------------------------------------------------------------------------
    describe('lease state machine (4.3 to 4.7)', () => {
      it('acquire, renew and release move the epoch and extend the ttl', async () => {
        const e = await hold(w.mac);
        expect(e).toBe(1);
        await h.advance(15 * S);
        const renewed = await w.mac.renew(e);
        expect(renewed.status).toBe(200);
        expect(renewed.body).toMatchObject({ ttlMs: 45_000, yield: false });
        expect((await w.mac.release(e, 'shutdown')).status).toBe(204);
        const st = await w.mac.status();
        expect(st.body.lease).toMatchObject({ state: 'FREE', epoch: 1 });
      });

      it('L3: two devices acquiring in the same millisecond produce exactly one holder', async () => {
        const phone = await join(w, 'ios');
        await w.mac.status();
        await phone.status();
        const [a, b] = await Promise.all([w.mac.acquire(), phone.acquire()]);
        const statuses = [a.status, b.status].sort();
        expect(statuses).toEqual([200, 409]);
        const loser = a.status === 409 ? a : b;
        expect(['not_best', 'lease_held']).toContain(errCode(loser));
        const winner = a.status === 200 ? w.mac : phone;
        expect(winner).toBe(w.mac); // best by (tier, score, id)
      });

      it('acquire by a device that is not the best candidate is refused with the best id', async () => {
        const phone = await join(w, 'ios');
        await w.mac.status({ score: 155 });
        await phone.status({ score: 85 });
        const r = await phone.acquire();
        expect(r.status).toBe(409);
        expect(errCode(r)).toBe('not_best');
        expect((r.body.error as { best: string }).best).toBe(w.mac.deviceId);
      });

      it('L4 (relay side): the lease is granted to nobody earlier than 45 s after the last renewal', async () => {
        const phone = await join(w, 'ios');
        const e = await hold(w.mac);
        await phone.status();
        await h.advance(15 * S);
        expect((await w.mac.renew(e)).status).toBe(200);
        await h.advance(44_900);
        await phone.status();
        const early = await phone.acquire();
        expect(early.status).toBe(409);
        expect(errCode(early)).toBe('lease_held');
        await h.advance(100);
        await phone.status();
        const late = await phone.acquire();
        expect(late.status).toBe(200);
        expect(epochOf(late)).toBe(e + 1);
        expect(errCode(await w.mac.renew(e))).toBe('lease_lost');
      });

      it('L5: an upload with an old epoch after takeover is refused and followers never see it', async () => {
        const phone = await join(w, 'ios');
        const e1 = await hold(w.mac);
        expect((await w.mac.post('/v1/blobs/view', w.mac.viewBody(e1, 1))).status).toBe(204);
        await h.advance(46 * S);
        const e2 = await hold(phone);
        expect(e2).toBe(e1 + 1);
        const stale = await w.mac.post('/v1/blobs/view', w.mac.viewBody(e1, 2));
        expect(stale.status).toBe(409);
        expect(errCode(stale)).toBe('stale_epoch');
        const events = await w.mac.post('/v1/events', {
          leaseEpoch: e1,
          events: [{ id: 'e1', collapseId: 'c1', targets: [phone.deviceId], eventEnv: eventEnv(w.mac, e1) }],
        });
        expect(errCode(events)).toBe('stale_epoch');
        const latest = await phone.get('/v1/blobs/view/latest');
        expect(latest.body.leaseEpoch).toBe(e1); // only the legitimate earlier view exists
        expect(latest.body.seq).toBe(1);
      });

      it('L1 (relay side): a holder releasing with a handoff makes the next device get an offer immediately', async () => {
        const phone = await join(w, 'ios');
        await h.connect(phone);
        const e = await hold(w.mac, { score: 155 });
        await phone.status({ score: 85 });
        const up = await w.mac.uploadHandoff(e);
        expect((await w.mac.release(e, 'ineligible', up.blobId)).status).toBe(204);
        await w.mac.status({ eligible: false, ineligibleReason: 'asleep' });
        expect(h.messages(phone.deviceId).some((m) => m.t === 'offer')).toBe(true);
        const acq = await phone.acquire();
        expect(acq.status).toBe(200);
        expect(acq.body.handoff).toMatchObject({ blobId: up.blobId, leaseEpoch: e });
      });

      it('L2 (relay side): when the iPhone releases in the background the VM agent is offered', async () => {
        const phone = await join(w, 'ios');
        const vm = await join(w, 'agent-vm');
        await w.mac.status({ eligible: false, ineligibleReason: 'asleep' });
        await vm.status();
        const e = await hold(phone, { score: 85 });
        await h.connect(vm);
        expect((await phone.release(e, 'ineligible')).status).toBe(204);
        await phone.status({ eligible: false, ineligibleReason: 'background' });
        expect(h.messages(vm.deviceId).some((m) => m.t === 'offer')).toBe(true);
        expect((await vm.acquire()).status).toBe(200);
      });

      it('L6: a better challenger waits for the 120 s minimum hold, then the holder hands over with warm state', async () => {
        const phone = await join(w, 'ios');
        await h.connect(phone);
        await h.connect(w.mac);
        const e = await hold(phone, { score: 85 });
        let yielded = false;
        let handoffBlob: string | undefined;
        for (let t = 15; t <= 150; t += 15) {
          await h.advance(15 * S);
          await w.mac.status({ score: 155 });
          const r = await phone.renew(e, { score: 85 });
          expect(r.status).toBe(200);
          if (t < 120) expect(r.body.yield, `t=${t}`).toBe(false);
          if (r.body.yield === true && !yielded) {
            yielded = true;
            expect(t).toBeGreaterThanOrEqual(120);
            handoffBlob = (await phone.uploadHandoff(e)).blobId;
            expect((await phone.release(e, 'yield', handoffBlob)).status).toBe(204);
            break;
          }
        }
        expect(yielded).toBe(true);
        expect(h.messages(phone.deviceId).some((m) => m.t === 'yield')).toBe(true);
        const acq = await w.mac.acquire();
        expect(acq.status).toBe(200);
        expect(epochOf(acq)).toBe(e + 1);
        expect(acq.body.handoff.blobId).toBe(handoffBlob);
      });

      it('a challenger inside the score margin never triggers a handoff', async () => {
        const phone = await join(w, 'ios');
        const e = await hold(phone, { score: 85 });
        for (let i = 0; i < 12; i++) {
          await h.advance(15 * S);
          await w.mac.status({ score: 109 }); // 24 points ahead, margin is 25
          const r = await phone.renew(e, { score: 85 });
          expect(r.body.yield).toBe(false);
        }
      });

      it('L7: an agent holder yields at once when a human device becomes eligible', async () => {
        const cf = await join(w, 'agent-vm');
        await w.mac.status({ eligible: false, ineligibleReason: 'asleep' });
        const e = await hold(cf, { score: 10 });
        expect((await cf.renew(e, { score: 10 })).body.yield).toBe(false);
        await h.advance(5 * S);
        await w.mac.status({ score: 100 }); // wakes
        const r = await cf.renew(e, { score: 10 });
        expect(r.body.yield).toBe(true);
        expect((await cf.release(e, 'yield')).status).toBe(204);
        const acq = await w.mac.acquire();
        expect(acq.status).toBe(200);
        expect(epochOf(acq)).toBe(e + 1);
      });

      it('L11: a holder that crashes loses the lease 45 s after its last renewal and the next device imports the periodic handoff', async () => {
        const phone = await join(w, 'ios');
        const e = await hold(w.mac, { score: 155 });
        const periodic = await w.mac.uploadHandoff(e);
        await phone.status({ score: 85 });
        for (let i = 0; i < 3; i++) {
          await h.advance(15 * S);
          await phone.status({ score: 85 });
          if (i < 2) expect((await phone.acquire()).status).toBe(409);
        }
        const acq = await phone.acquire();
        expect(acq.status, JSON.stringify(acq.body)).toBe(200);
        expect(epochOf(acq)).toBe(e + 1);
        expect(acq.body.handoff.blobId).toBe(periodic.blobId);
      });

      it('L12: a yield whose holder dies returns to HELD at the deadline and the successor waits for expiry', async () => {
        const phone = await join(w, 'ios');
        const e = await hold(phone, { score: 85 });
        let renewedAtMs = 0;
        let yielded = false;
        for (let i = 0; i < 12 && !yielded; i++) {
          await h.advance(15 * S);
          await w.mac.status({ score: 155 });
          const r = await phone.renew(e, { score: 85 });
          renewedAtMs = h.now();
          yielded = r.body.yield === true;
        }
        expect(yielded).toBe(true);
        // holder goes silent; yield deadline (20 s) passes
        await h.advance(20 * S);
        await w.mac.status({ score: 155 });
        const mid = await w.mac.status({ score: 155 });
        expect(mid.body.lease.state).toBe('HELD');
        expect((await w.mac.acquire()).status).toBe(409);
        await h.advance(renewedAtMs + 45 * S - h.now());
        await w.mac.status({ score: 155 });
        const acq = await w.mac.acquire();
        expect(acq.status, JSON.stringify(acq.body)).toBe(200);
        expect(epochOf(acq)).toBe(e + 1);
      });

      it('L13: revoking the holder frees the lease with epoch+1, refuses its next request and rotates the vault', async () => {
        const phone = await join(w, 'ios');
        const vm = await join(w, 'agent-vm');
        const e = await hold(w.mac, { score: 155 });
        await phone.status();
        const bad = await phone.post(`/v1/devices/${w.mac.deviceId}/revoke`, {
          vault: { epoch: 3, wraps: [phone, vm].map((d) => ({ deviceId: d.deviceId, wrap: wrapBytes() })) },
        });
        expect(errCode(bad)).toBe('vault_conflict');
        const partial = await phone.post(`/v1/devices/${w.mac.deviceId}/revoke`, {
          vault: { epoch: 2, wraps: [{ deviceId: phone.deviceId, wrap: wrapBytes() }] },
        });
        expect(errCode(partial)).toBe('vault_conflict');
        const ok = await phone.post(`/v1/devices/${w.mac.deviceId}/revoke`, {
          vault: { epoch: 2, wraps: [phone, vm].map((d) => ({ deviceId: d.deviceId, wrap: wrapBytes() })) },
        });
        expect(ok.status).toBe(200);
        const st = await phone.status();
        expect(st.body.lease).toMatchObject({ state: 'FREE', epoch: e + 1 });
        expect(st.body.vaultEpoch).toBe(2);
        const denied = await w.mac.post('/v1/blobs/view', w.mac.viewBody(e, 1));
        expect(denied.status).toBe(401);
        expect(errCode(denied)).toBe('revoked');
        expect((await phone.get('/v1/vault/wrap')).body.epoch).toBe(2);
        const list = await phone.get('/v1/devices');
        expect(
          (list.body.devices as Record<string, any>[]).find((d) => d.deviceId === w.mac.deviceId)?.revoked,
        ).toBe(true);
        // an agent may not revoke somebody else
        const agentRevoke = await vm.post(`/v1/devices/${phone.deviceId}/revoke`, {
          vault: { epoch: 3, wraps: [{ deviceId: vm.deviceId, wrap: wrapBytes() }] },
        });
        expect(errCode(agentRevoke)).toBe('not_owner');
      });

      it('L16: after releasing for ineligibility a device cannot be elected again until it has been eligible for 10 s', async () => {
        const phone = await join(w, 'ios');
        await w.mac.status({ eligible: false, ineligibleReason: 'asleep' });
        const first = await hold(phone, { score: 85 });
        expect((await phone.release(first, 'ineligible')).status).toBe(204);
        await phone.status({ eligible: false, ineligibleReason: 'background' });
        for (let flap = 0; flap < 2; flap++) {
          await h.advance(3 * S);
          await phone.status({ eligible: true, score: 85 });
          const early = await phone.acquire();
          expect(errCode(early), `flap ${flap}`).toBe('not_best');
          await h.advance(3 * S);
          await phone.status({ eligible: false, ineligibleReason: 'background' });
        }
        await h.advance(70 * S); // also outlasts the release skip window
        await phone.status({ eligible: true, score: 85 });
        await h.advance(10 * S);
        await phone.status({ eligible: true, score: 85 });
        const stable = await phone.acquire();
        expect(stable.status, JSON.stringify(stable.body)).toBe(200);
        expect(epochOf(stable)).toBeGreaterThan(first);
      });

      it('L16: a holder elsewhere keeps the lease while another device flaps', async () => {
        const phone = await join(w, 'ios');
        const e = await hold(w.mac, { score: 155 });
        for (let i = 0; i < 6; i++) {
          await phone.status({ eligible: i % 2 === 0, ineligibleReason: 'background', score: 85 });
          await h.advance(3 * S);
          await w.mac.status({ score: 155 });
          if (i % 5 === 4) expect((await w.mac.renew(e, { score: 155 })).status).toBe(200);
        }
        expect((await w.mac.renew(e, { score: 155 })).status).toBe(200);
      });

      it('L17: an offer that is not taken moves to the next candidate after 10 s (20 s for agents) and the skipped device is ignored for 60 s', async () => {
        const phone = await join(w, 'ios');
        await h.connect(phone);
        await h.connect(w.mac);
        await w.mac.status({ score: 155 });
        await phone.status({ score: 85 });
        expect(h.messages(w.mac.deviceId).filter((m) => m.t === 'offer')).toHaveLength(1);
        await h.advance(9 * S);
        await phone.status({ score: 85 });
        expect(h.messages(phone.deviceId).some((m) => m.t === 'offer')).toBe(false);
        await h.advance(1 * S);
        expect(h.messages(phone.deviceId).filter((m) => m.t === 'offer')).toHaveLength(1);
        // the skipped Mac cannot grab the lease out of turn, even though it is the best candidate
        await w.mac.status({ score: 155 });
        const out = await w.mac.acquire();
        expect(errCode(out)).toBe('not_best');
        expect((out.body.error as { best: string }).best).toBe(phone.deviceId);
        // after 60 s it is eligible for offers again
        await h.advance(30 * S);
        await w.mac.status({ score: 155 });
        await phone.status({ score: 85 });
        await h.advance(31 * S);
        await w.mac.status({ score: 155 });
        await phone.status({ score: 85 });
        const offers = h.messages(w.mac.deviceId).filter((m) => m.t === 'offer');
        expect(offers.length).toBeGreaterThanOrEqual(2);
      });

      it('L17: a heartbeat-only agent gets 20 s to take its offer', async () => {
        const vm = await join(w, 'agent-vm');
        const phone = await join(w, 'ios');
        await w.mac.status({ eligible: false, ineligibleReason: 'asleep' });
        await vm.status({ score: 20 });
        await phone.status({ eligible: false, ineligibleReason: 'background', score: 85 });
        await h.advance(15 * S);
        await vm.status({ score: 20 });
        await phone.status({ eligible: true, score: 85 }); // human wins the next election only after the vm offer fails
        expect((await vm.acquire()).status).toBe(200);
      });

      it('L19: a device reporting account_mismatch is never elected', async () => {
        const phone = await join(w, 'ios');
        await w.mac.status({ eligible: false, ineligibleReason: 'account_mismatch' });
        await phone.status({ eligible: true, score: 20 });
        const r = await w.mac.acquire();
        expect(errCode(r)).toBe('not_best');
        expect((r.body.error as { best: string }).best).toBe(phone.deviceId);
        expect(
          ((await w.mac.get('/v1/devices')).body.devices as Record<string, any>[]).find(
            (d) => d.deviceId === w.mac.deviceId,
          )?.eligible,
        ).toBe(false);
      });

      it('a holder that reports itself ineligible on renew loses the lease', async () => {
        const e = await hold(w.mac);
        const r = await w.mac.renew(e, { eligible: false, ineligibleReason: 'thermal' });
        expect(errCode(r)).toBe('lease_lost');
        expect((await w.mac.status({ eligible: false, ineligibleReason: 'thermal' })).body.lease.state).toBe(
          'FREE',
        );
      });

      it('a stale status makes a device ineligible for election (STATUS_FRESH 40 s)', async () => {
        const phone = await join(w, 'ios');
        await w.mac.status();
        await h.advance(41 * S);
        await phone.status({ score: 10 });
        const r = await w.mac.acquire();
        expect(errCode(r)).toBe('not_best');
      });

      it('L9: after a 10 minute outage exactly one holder emerges and the old one is told lease_lost', async () => {
        const phone = await join(w, 'ios');
        const e = await hold(w.mac, { score: 155 });
        await h.advance(10 * 60 * S);
        await w.mac.status({ score: 155 });
        await phone.status({ score: 85 });
        const [a, b] = await Promise.all([w.mac.acquire(), phone.acquire()]);
        expect([a.status, b.status].sort()).toEqual([200, 409]);
        expect(errCode(await w.mac.renew(e))).toBe('lease_lost'); // the old epoch is never valid again
      });

      it('L10: the lease survives a relay restart without a new grant or epoch change', async () => {
        const e = await hold(w.mac);
        await h.advance(15 * S);
        await h.restart();
        const r = await w.mac.renew(e);
        expect(r.status, JSON.stringify(r.body)).toBe(200);
        const st = await w.mac.status();
        expect(st.body.lease).toMatchObject({ state: 'HELD', holder: w.mac.deviceId, epoch: e });
        const view = await w.mac.post('/v1/blobs/view', w.mac.viewBody(e, 1));
        expect(view.status).toBe(204);
        // timers armed before the restart still fire: the lease expires 45 s after the last renewal
        await h.advance(45 * S);
        const after = await w.mac.status();
        expect(after.body.lease.state).toBe('FREE');
      });
    });

    // ---------------------------------------------------------------------------------------------------
    describe('views, handoffs and chunking (4.7, 5.4, 6.3)', () => {
      it('publishes a view, enforces seq, and an unchanged view only refreshes receivedAt', async () => {
        const phone = await join(w, 'ios');
        await h.connect(phone);
        const e = await hold(w.mac);
        expect((await w.mac.post('/v1/blobs/view', w.mac.viewBody(e, 1))).status).toBe(204);
        const msg = h.messages(phone.deviceId).find((m) => m.t === 'view');
        expect(msg).toMatchObject({ t: 'view', leaseEpoch: e, seq: 1 });
        const stale = await w.mac.post('/v1/blobs/view', w.mac.viewBody(e, 1));
        expect(errCode(stale)).toBe('stale_seq');
        await h.advance(10 * S);
        const same = await w.mac.post('/v1/blobs/view', {
          leaseEpoch: e,
          seq: 2,
          polledAt: h.now(),
          unchanged: true,
        });
        expect(same.status).toBe(204);
        expect(h.messages(phone.deviceId).some((m) => m.t === 'viewAlive' && m.seq === 2)).toBe(true);
        const latest = await phone.get('/v1/blobs/view/latest');
        expect(latest.body).toMatchObject({ leaseEpoch: e, seq: 2, envSeq: 1 });
        expect(latest.body.receivedAt).toBe(h.now());
        expect(typeof latest.body.viewEnv).toBe('string');
      });

      it('rejects a view whose envelope sender, type or epoch does not match', async () => {
        const e = await hold(w.mac);
        const phone = await join(w, 'ios');
        const wrongSender = w.mac.viewBody(e, 1, {
          viewEnv: b64urlEncode(envelope({ type: 1, sender: phone.deviceId, leaseEpoch: e, seq: 1 })),
        });
        expect(errCode(await w.mac.post('/v1/blobs/view', wrongSender))).toBe('bad_envelope');
        const wrongType = w.mac.viewBody(e, 1, {
          viewEnv: b64urlEncode(envelope({ type: 3, sender: w.mac.deviceId, leaseEpoch: e, seq: 1 })),
        });
        expect(errCode(await w.mac.post('/v1/blobs/view', wrongType))).toBe('bad_envelope');
        const wrongEpoch = w.mac.viewBody(e, 1, {
          viewEnv: b64urlEncode(envelope({ type: 1, sender: w.mac.deviceId, leaseEpoch: e + 5, seq: 1 })),
        });
        expect(errCode(await w.mac.post('/v1/blobs/view', wrongEpoch))).toBe('bad_envelope');
        expect(errCode(await w.mac.post('/v1/blobs/view', w.mac.viewBody(e, 1, { viewEnv: 'AAAA' })))).toBe(
          'bad_envelope',
        );
      });

      it('refuses a view over 1 MiB with 413, and large views are announced by size only', async () => {
        const e = await hold(w.mac);
        const tooBig = w.mac.viewBody(e, 1, {
          viewEnv: b64urlEncode(
            envelope({ type: 1, sender: w.mac.deviceId, leaseEpoch: e, seq: 1, size: 1048576 + 1 }),
          ),
        });
        const r = await w.mac.call(
          'POST',
          '/v1/blobs/view',
          new TextEncoder().encode(JSON.stringify(tooBig)),
        );
        expect(r.status).toBe(413);
        const phone = await join(w, 'ios');
        await h.connect(phone);
        const big = w.mac.viewBody(e, 1, {
          viewEnv: b64urlEncode(
            envelope({ type: 1, sender: w.mac.deviceId, leaseEpoch: e, seq: 1, size: 100_000 }),
          ),
        });
        expect((await w.mac.post('/v1/blobs/view', big)).status).toBe(204);
        const msg = h.messages(phone.deviceId).find((m) => m.t === 'view');
        expect(msg).toMatchObject({ size: 100_000 });
        expect(msg && 'viewEnv' in msg).toBe(false);
      });

      it('stores a 2.5 MiB handoff in three 1 MiB chunks, verifies sha256 and returns identical bytes', async () => {
        const e = await hold(w.mac);
        const up = await w.mac.uploadHandoff(e, 2.5 * 1024 * 1024);
        const phone = await join(w, 'ios');
        const res = await phone.target.fetch(await phone.build('GET', `/v1/blobs/handoff/${up.blobId}`));
        expect(res.status).toBe(200);
        expect(res.headers.get('content-type')).toBe('application/octet-stream');
        const got = new Uint8Array(await res.arrayBuffer());
        expect(got.length).toBe(up.whole.length);
        expect(hex(await sha256(got))).toBe(up.sha);
      });

      it('validates chunk sizes, indexes, commit digest and the 16 MiB cap', async () => {
        const e = await hold(w.mac);
        const size = 1.5 * 1024 * 1024;
        const whole = envelope({ type: 2, sender: w.mac.deviceId, leaseEpoch: e, size });
        const created = await w.mac.post('/v1/blobs/handoff', { leaseEpoch: e, size, chunks: 2 });
        const id = created.body.blobId as string;
        expect((await w.mac.post('/v1/blobs/handoff', { leaseEpoch: e, size, chunks: 3 })).status).toBe(400);
        expect(
          errCode(
            await w.mac.post('/v1/blobs/handoff', { leaseEpoch: e, size: 17 * 1024 * 1024, chunks: 16 }),
          ),
        ).toBe('payload_too_large');
        expect((await w.mac.call('PUT', `/v1/blobs/handoff/${id}/chunks/2`, new Uint8Array(10))).status).toBe(
          400,
        );
        expect(
          (await w.mac.call('PUT', `/v1/blobs/handoff/${id}/chunks/0`, whole.subarray(0, 1000))).status,
        ).toBe(400);
        expect((await w.mac.post(`/v1/blobs/handoff/${id}/commit`, { sha256: 'a'.repeat(64) })).status).toBe(
          400,
        ); // chunks missing
        expect(
          (await w.mac.call('PUT', `/v1/blobs/handoff/${id}/chunks/0`, whole.subarray(0, 1048576))).status,
        ).toBe(204);
        expect(
          (await w.mac.call('PUT', `/v1/blobs/handoff/${id}/chunks/1`, whole.subarray(1048576))).status,
        ).toBe(204);
        const bad = await w.mac.post(`/v1/blobs/handoff/${id}/commit`, { sha256: 'a'.repeat(64) });
        expect(bad.status).toBe(400);
        const good = await w.mac.post(`/v1/blobs/handoff/${id}/commit`, { sha256: hex(await sha256(whole)) });
        expect(good.status).toBe(204);
        // an uncommitted handoff is not readable and does not replace the committed one
        const pending = await w.mac.post('/v1/blobs/handoff', { leaseEpoch: e, size: 200, chunks: 1 });
        expect((await w.mac.get(`/v1/blobs/handoff/${pending.body.blobId}`)).status).toBe(404);
      });

      it('keeps only the latest 2 committed handoffs', async () => {
        const e = await hold(w.mac);
        const a = await w.mac.uploadHandoff(e);
        const b = await w.mac.uploadHandoff(e);
        const c = await w.mac.uploadHandoff(e);
        expect((await w.mac.get(`/v1/blobs/handoff/${a.blobId}`)).status).toBe(404);
        expect((await w.mac.get(`/v1/blobs/handoff/${b.blobId}`)).status).toBe(200);
        expect((await w.mac.get(`/v1/blobs/handoff/${c.blobId}`)).status).toBe(200);
      });

      it('handoff uploads are fenced: only the current holder with the current epoch', async () => {
        const phone = await join(w, 'ios');
        const e = await hold(w.mac);
        const other = await phone.post('/v1/blobs/handoff', { leaseEpoch: e, size: 200, chunks: 1 });
        expect(errCode(other)).toBe('stale_epoch');
        const created = await w.mac.post('/v1/blobs/handoff', { leaseEpoch: e, size: 200, chunks: 1 });
        const chunk = await phone.call(
          'PUT',
          `/v1/blobs/handoff/${created.body.blobId}/chunks/0`,
          new Uint8Array(200),
        );
        expect(errCode(chunk)).toBe('not_holder');
      });
    });

    // ---------------------------------------------------------------------------------------------------
    describe('events, waits, manifests, prefs and demand (5, 7, 8.5)', () => {
      it('fans events out to targets over WebSocket, supports catch-up and dedupes by id', async () => {
        const phone = await join(w, 'ios');
        const other = await join(w, 'mac');
        await h.connect(phone);
        const e = await hold(w.mac);
        const ev = {
          id: 'evt-1',
          collapseId: 'row-1',
          targets: [phone.deviceId],
          eventEnv: eventEnv(w.mac, e),
        };
        const r1 = await w.mac.post('/v1/events', { leaseEpoch: e, events: [ev] });
        expect(r1.status).toBe(200);
        expect(h.messages(phone.deviceId).filter((m) => m.t === 'event')).toHaveLength(1);
        const r2 = await w.mac.post('/v1/events', { leaseEpoch: e, events: [ev] });
        expect(r2.body.cursor).toBe(r1.body.cursor);
        expect(h.messages(phone.deviceId).filter((m) => m.t === 'event')).toHaveLength(1);
        const catchUp = await phone.get('/v1/events?after=0&limit=100');
        expect(catchUp.body.events).toHaveLength(1);
        expect(catchUp.body.events[0]).toMatchObject({ id: 'evt-1', collapseId: 'row-1' });
        expect(catchUp.body.more).toBe(false);
        expect((await other.get('/v1/events?after=0')).body.events).toHaveLength(0);
        expect((await phone.get(`/v1/events?after=${r1.body.cursor}`)).body.events).toHaveLength(0);
      });

      it('refuses events that target an agent or an unknown device and pages with more', async () => {
        const vm = await join(w, 'agent-vm');
        const phone = await join(w, 'ios');
        const e = await hold(w.mac);
        const toAgent = await w.mac.post('/v1/events', {
          leaseEpoch: e,
          events: [{ id: 'a', collapseId: 'a', targets: [vm.deviceId], eventEnv: eventEnv(w.mac, e) }],
        });
        expect(toAgent.status).toBe(400);
        const unknown = await w.mac.post('/v1/events', {
          leaseEpoch: e,
          events: [{ id: 'a', collapseId: 'a', targets: ['a'.repeat(26)], eventEnv: eventEnv(w.mac, e) }],
        });
        expect(unknown.status).toBe(400);
        const many = Array.from({ length: 3 }, (_, i) => ({
          id: `m${i}`,
          collapseId: `m${i}`,
          targets: [phone.deviceId],
          eventEnv: eventEnv(w.mac, e),
        }));
        expect((await w.mac.post('/v1/events', { leaseEpoch: e, events: many })).status).toBe(200);
        const page = await phone.get('/v1/events?after=0&limit=2');
        expect(page.body.events).toHaveLength(2);
        expect(page.body.more).toBe(true);
      });

      it('wait requests reach the holder, list with a cursor, expire and can be deleted by creator or holder', async () => {
        const phone = await join(w, 'ios');
        await h.connect(w.mac);
        const e = await hold(w.mac);
        void e;
        const expiresAt = h.now() + 600 * S;
        const env = b64urlEncode(envelope({ type: 5, sender: phone.deviceId }));
        const created = await phone.post('/v1/waits', { id: 'w1', expiresAt, waitEnv: env });
        expect(created.status).toBe(201);
        expect(h.messages(w.mac.deviceId).some((m) => m.t === 'wait' && m.id === 'w1')).toBe(true);
        expect(h.messages(w.mac.deviceId).some((m) => m.t === 'demand' && m.waits === 1)).toBe(true);
        const list = await w.mac.get('/v1/waits?after=0');
        expect(list.body.waits).toHaveLength(1);
        expect(list.body.waits[0]).toMatchObject({ id: 'w1', creator: phone.deviceId, expiresAt });
        const st = await w.mac.renew(1);
        expect(st.body.demand).toMatchObject({ waits: 1 });
        expect(st.body.waitsCursor).toBe(created.body.cursor);
        const second = await phone.post('/v1/waits', {
          id: 'w2',
          expiresAt: h.now() + 5 * S,
          waitEnv: b64urlEncode(envelope({ type: 5, sender: phone.deviceId })),
        });
        expect(second.status).toBe(201);
        await h.advance(6 * S);
        expect(((await w.mac.get('/v1/waits?after=0')).body.waits as unknown[]).length).toBe(1);
        const stranger = await join(w, 'ios');
        expect(errCode(await stranger.call('DELETE', '/v1/waits/w1'))).toBe('not_holder');
        expect((await w.mac.call('DELETE', '/v1/waits/w1')).status).toBe(204); // holder may delete
        expect((await phone.call('DELETE', '/v1/waits/w1')).status).toBe(404);
        expect(
          (await phone.post('/v1/waits', { id: 'late', expiresAt: h.now() - 1, waitEnv: env })).status,
        ).toBe(400);
      });

      it('revoking a device deletes its waits, handoff blobs and event queue, and the demand count drops', async () => {
        const vm = await join(w, 'agent-vm');
        const e = await hold(vm, { score: 200 });
        const env = b64urlEncode(envelope({ type: 5, sender: vm.deviceId }));
        for (const id of ['vm-w1', 'vm-w2'])
          expect(
            (await vm.post('/v1/waits', { id, expiresAt: h.now() + 600 * S, waitEnv: env })).status,
          ).toBe(201);
        const other = await w.mac.post('/v1/waits', {
          id: 'mac-w1',
          expiresAt: h.now() + 600 * S,
          waitEnv: b64urlEncode(envelope({ type: 5, sender: w.mac.deviceId })),
        });
        expect(other.status).toBe(201);
        const { blobId } = await vm.uploadHandoff(e);
        expect((await w.mac.get(`/v1/blobs/handoff/${blobId}`)).status).toBe(200);
        expect((await w.mac.status()).body.demand).toMatchObject({ waits: 3 });

        const done = await w.mac.post(`/v1/devices/${vm.deviceId}/revoke`, {
          vault: { epoch: 2, wraps: [{ deviceId: w.mac.deviceId, wrap: wrapBytes() }] },
        });
        expect(done.status).toBe(200);
        const left = (await w.mac.get('/v1/waits?after=0')).body.waits as { id: string }[];
        expect(left.map((x) => x.id)).toEqual(['mac-w1']);
        expect((await w.mac.status()).body.demand).toMatchObject({ waits: 1 });
        expect(errCode(await w.mac.get(`/v1/blobs/handoff/${blobId}`))).toBe('not_found');
      });

      it('a device holds at most 100 live wait requests and 1 MiB of them; others and expiry free the room', async () => {
        const phone = await join(w, 'ios');
        const wait = (d: Sim, id: string, size?: number): Promise<Reply> =>
          d.post('/v1/waits', {
            id,
            expiresAt: h.now() + 600 * S,
            waitEnv: b64urlEncode(envelope({ type: 5, sender: d.deviceId, ...(size ? { size } : {}) })),
          });
        for (let i = 0; i < 100; i++) expect((await wait(phone, `n${i}`)).status).toBe(201);
        const over = await wait(phone, 'n100');
        expect([over.status, errCode(over)]).toEqual([429, 'rate_limited']);
        expect(over.body.error.retryAfterMs).toBeGreaterThanOrEqual(1000);
        // an existing wait can still be refreshed, another device is unaffected, deleting frees a slot
        expect(
          (
            await phone.post('/v1/waits', {
              id: 'n0',
              expiresAt: h.now() + 700 * S,
              waitEnv: b64urlEncode(envelope({ type: 5, sender: phone.deviceId })),
            })
          ).status,
        ).toBe(201);
        expect((await wait(w.mac, 'mac1')).status).toBe(201);
        expect((await phone.call('DELETE', '/v1/waits/n1')).status).toBe(204);
        expect((await wait(phone, 'n100')).status).toBe(201);
        await h.advance(601 * S); // all expire and are purged
        expect((await wait(phone, 'after-expiry')).status).toBe(201);

        const big = await join(w, 'ios');
        for (let i = 0; i < 16; i++) expect((await wait(big, `b${i}`, 64 * 1024)).status).toBe(201);
        const full = await wait(big, 'b16', 64 * 1024);
        expect([full.status, errCode(full)]).toEqual([413, 'payload_too_large']);
        expect((await wait(big, 'small')).status).toBe(413); // the byte budget is exactly used
        expect((await big.call('DELETE', '/v1/waits/b0')).status).toBe(204);
        expect((await wait(big, 'small')).status).toBe(201);
      });

      it('manifests are stored per device and listed; shared prefs use If-Match versions', async () => {
        const phone = await join(w, 'ios');
        const mEnv = envelope({ type: 4, sender: w.mac.deviceId });
        expect((await w.mac.call('PUT', '/v1/manifests/self', mEnv)).status).toBe(204);
        expect(errCode(await phone.call('PUT', '/v1/manifests/self', mEnv))).toBe('bad_envelope'); // not its own sender
        const list = await phone.get('/v1/manifests');
        expect(list.body.manifests).toHaveLength(1);
        expect(list.body.manifests[0].deviceId).toBe(w.mac.deviceId);

        const empty = await w.mac.get('/v1/shared-prefs');
        expect(empty.body).toEqual({ version: 0, prefsEnv: null });
        const p1 = envelope({ type: 6, sender: w.mac.deviceId });
        const noMatch = await w.mac.call('PUT', '/v1/shared-prefs', p1);
        expect(noMatch.status).toBe(400);
        const ok = await w.mac.call('PUT', '/v1/shared-prefs', p1, { headers: { 'If-Match': '0' } });
        expect(ok.body.version).toBe(1);
        const conflict = await phone.call(
          'PUT',
          '/v1/shared-prefs',
          envelope({ type: 6, sender: phone.deviceId }),
          { headers: { 'If-Match': '0' } },
        );
        expect(errCode(conflict)).toBe('version_conflict');
        const got = await phone.get('/v1/shared-prefs');
        expect(got.body.version).toBe(1);
      });

      it('announces a new shared preferences version to every device, and only owners may write them', async () => {
        const phone = await join(w, 'ios');
        const agent = await join(w, 'agent-vm');
        await h.connect(w.mac);
        await h.connect(phone);
        const put = await phone.call(
          'PUT',
          '/v1/shared-prefs',
          envelope({ type: 6, sender: phone.deviceId }),
          {
            headers: { 'If-Match': '0' },
          },
        );
        expect(put.body.version).toBe(1);
        expect(h.messages(w.mac.deviceId).filter((m) => m.t === 'prefs')).toEqual([
          { t: 'prefs', version: 1 },
        ]);
        // a refused write announces nothing
        const stale = await w.mac.call(
          'PUT',
          '/v1/shared-prefs',
          envelope({ type: 6, sender: w.mac.deviceId }),
          {
            headers: { 'If-Match': '0' },
          },
        );
        expect(errCode(stale)).toBe('version_conflict');
        expect(h.messages(w.mac.deviceId).filter((m) => m.t === 'prefs')).toHaveLength(1);
        const asAgent = await agent.call(
          'PUT',
          '/v1/shared-prefs',
          envelope({ type: 6, sender: agent.deviceId }),
          {
            headers: { 'If-Match': '1' },
          },
        );
        expect([asAgent.status, errCode(asAgent)]).toEqual([403, 'not_owner']);
        expect((await agent.get('/v1/shared-prefs')).body.version).toBe(1);
      });

      it('demand: viewers are pushed to the holder and drop when status goes stale', async () => {
        const phone = await join(w, 'ios');
        await h.connect(w.mac);
        const e = await hold(w.mac);
        await phone.status({ viewing: true, score: 85 });
        expect(h.messages(w.mac.deviceId).some((m) => m.t === 'demand' && m.viewers === 1)).toBe(true);
        expect((await w.mac.renew(e)).body.demand).toMatchObject({ viewers: 1 });
        await h.advance(30 * S);
        expect((await w.mac.renew(e)).body.demand).toMatchObject({ viewers: 1 });
        await h.advance(15 * S);
        expect((await w.mac.renew(e)).body.demand).toMatchObject({ viewers: 0 });
        expect(h.messages(w.mac.deviceId).some((m) => m.t === 'demand' && m.viewers === 0)).toBe(true);
      });

      it('device meta and push registration validate their inputs', async () => {
        const phone = await join(w, 'ios');
        expect(
          (await phone.call('PUT', '/v1/devices/self/meta', { metaEnv: phone.deviceMetaEnv() })).status,
        ).toBe(204);
        expect(
          errCode(await phone.call('PUT', '/v1/devices/self/meta', { metaEnv: w.mac.deviceMetaEnv() })),
        ).toBe('bad_envelope');
        expect(
          (
            await phone.call('PUT', '/v1/devices/self/push', {
              token: 'ab'.repeat(32),
              environment: 'sandbox',
            })
          ).status,
        ).toBe(204);
        expect(
          (
            await w.mac.call('PUT', '/v1/devices/self/push', {
              token: 'ab'.repeat(32),
              environment: 'sandbox',
            })
          ).status,
        ).toBe(400);
        expect(
          (await phone.call('PUT', '/v1/devices/self/push', { token: 'xyz', environment: 'sandbox' })).status,
        ).toBe(400);
      });
    });

    describe('vault rotation authority', () => {
      it('a device revoking itself cannot choose the new vault: it is only marked revoked and a rotation is requested', async () => {
        const vm = await join(w, 'agent-vm');
        await h.connect(w.mac);
        const attacker = await Sim.create(h, 'mac'); // key material the revoked device would like to receive the vault
        const self = await vm.post(`/v1/devices/${vm.deviceId}/revoke`, {
          vault: { epoch: 2, wraps: [{ deviceId: attacker.deviceId, wrap: wrapBytes() }] },
        });
        expect(self.status).toBe(200);
        expect(errCode(await vm.get('/v1/devices'))).toBe('revoked');
        expect(h.messages(w.mac.deviceId).some((m) => m.t === 'rotationPending')).toBe(true);
        const st = await w.mac.status();
        expect(st.body).toMatchObject({ vaultEpoch: 1, pendingRotation: true });
        expect((await w.mac.get('/v1/vault/wrap')).body.epoch).toBe(1);
      });

      it('a leave declaration of the device signing itself out is stored and listed verbatim, never verified; others cannot attach one', async () => {
        const phone = await join(w, 'ios');
        const vm = await join(w, 'agent-vm');
        const leave = {
          vaultEpoch: 1,
          timestamp: 1_800_000_000_000,
          sig: b64urlEncode(new Uint8Array(64).fill(5)),
        };
        // a malformed declaration is a bad request; the device is still active
        expect(
          errCode(await vm.post(`/v1/devices/${vm.deviceId}/revoke`, { leave: { ...leave, sig: 'x' } })),
        ).toBe('bad_request');
        // an owner revoking someone else cannot plant a declaration for that device
        const wraps = [w.mac, vm].map((d) => ({ deviceId: d.deviceId, epoch: 2, wrap: wrapBytes() }));
        expect(
          (await w.mac.post(`/v1/devices/${phone.deviceId}/revoke`, { leave, vault: { epoch: 2, wraps } }))
            .status,
        ).toBe(200);
        const afterOwner = (await w.mac.get('/v1/devices')).body.devices as {
          deviceId: string;
          leave?: unknown;
        }[];
        expect(afterOwner.find((d) => d.deviceId === phone.deviceId)?.leave).toBeUndefined();
        // the device that leaves keeps its declaration exactly as sent (the relay does not look at the signature)
        expect((await vm.post(`/v1/devices/${vm.deviceId}/revoke`, { leave })).status).toBe(200);
        const list = (await w.mac.get('/v1/devices')).body.devices as {
          deviceId: string;
          revoked: boolean;
          leave?: unknown;
        }[];
        expect(list.find((d) => d.deviceId === vm.deviceId)).toMatchObject({ revoked: true, leave });
        expect(list.find((d) => d.deviceId === w.mac.deviceId)?.leave).toBeUndefined();
      });

      it('a pending rotation blocks approvals, can be finished through revoke, and the last owner cannot leave', async () => {
        // the last owner may not sign itself out: nobody could rotate afterwards
        expect(errCode(await w.mac.post(`/v1/devices/${w.mac.deviceId}/revoke`, {}))).toBe('bad_request');
        const phone = await join(w, 'ios');
        const vm = await join(w, 'agent-vm');
        await vm.post(`/v1/devices/${vm.deviceId}/revoke`, {});
        const late = await Sim.create(h, 'mac');
        const { id, code } = await w.mac.openPairing();
        expect((await late.claim(id, code)).status).toBe(202);
        expect(errCode(await w.mac.approve(id, late, w.relayId))).toBe('vault_conflict');
        const wraps = [w.mac, phone].map((d) => ({ deviceId: d.deviceId, epoch: 2, wrap: wrapBytes() }));
        const done = await w.mac.post(`/v1/devices/${vm.deviceId}/revoke`, { vault: { epoch: 2, wraps } });
        expect(done.status).toBe(200);
        expect((await w.mac.status()).body).toMatchObject({ vaultEpoch: 2, pendingRotation: false });
      });

      it('a pending rotation also blocks enabling the cloud agent (it would get the epoch the device that left still holds)', async () => {
        await h.close();
        await fresh(CLOUD_CONFIG);
        const phone = await join(w, 'ios');
        const vm = await join(w, 'agent-vm');
        await vm.post(`/v1/devices/${vm.deviceId}/revoke`, {});
        const blocked = await enableCloudAgent(w);
        expect(errCode(blocked.enable)).toBe('vault_conflict');
        expect((await w.mac.get('/v1/agent/cloud')).body.enabled).toBe(false);
        const wraps = [w.mac, phone].map((d) => ({ deviceId: d.deviceId, epoch: 2, wrap: wrapBytes() }));
        expect(
          (await w.mac.post(`/v1/devices/${vm.deviceId}/revoke`, { vault: { epoch: 2, wraps } })).status,
        ).toBe(200);
        const ok = await enableCloudAgent(w, 2);
        expect(ok.enable.status, JSON.stringify(ok.enable.body)).toBe(201);
      });

      it('only another owner completes the rotation, with rotationSig stored and returned verbatim', async () => {
        const phone = await join(w, 'ios');
        const vm = await join(w, 'agent-vm');
        expect(errCode(await w.mac.post('/v1/vault/rotate', { vault: { epoch: 2, wraps: [] } }))).toBe(
          'vault_conflict',
        ); // nothing pending
        await vm.post(`/v1/devices/${vm.deviceId}/revoke`, {});
        expect(errCode(await vm.post('/v1/vault/rotate', { vault: { epoch: 2, wraps: [] } }))).toBe(
          'revoked',
        );
        const sig = b64urlEncode(new Uint8Array(64).fill(9));
        const wrongSet = await w.mac.post('/v1/vault/rotate', {
          vault: { epoch: 2, wraps: [{ deviceId: w.mac.deviceId, wrap: wrapBytes() }] },
        });
        expect(errCode(wrongSet)).toBe('vault_conflict');
        const ok = await w.mac.post('/v1/vault/rotate', {
          vault: {
            epoch: 2,
            wraps: [w.mac, phone].map((d) => ({
              deviceId: d.deviceId,
              epoch: 2,
              wrap: wrapBytes(),
              signer: w.mac.deviceId,
              sig,
              revoked: vm.deviceId,
            })),
          },
        });
        expect(ok.status, JSON.stringify(ok.body)).toBe(200);
        const wrap = await phone.get('/v1/vault/wrap');
        expect(wrap.body).toMatchObject({ epoch: 2, signer: w.mac.deviceId, sig, revoked: vm.deviceId });
        expect((await phone.status()).body.pendingRotation).toBe(false);
      });

      it('a wrap entry whose epoch differs from the target epoch is refused (rotation and setup)', async () => {
        const phone = await join(w, 'ios');
        const vm = await join(w, 'agent-vm');
        const wraps = (epoch: number): Record<string, unknown>[] =>
          [w.mac, phone].map((d) => ({ deviceId: d.deviceId, epoch, wrap: wrapBytes() }));
        const bad = await w.mac.post(`/v1/devices/${vm.deviceId}/revoke`, {
          vault: { epoch: 2, wraps: wraps(3) },
        });
        expect(bad.status).toBe(400);
        expect(errCode(bad)).toBe('bad_request');
        expect((await w.mac.get('/v1/devices')).body.vaultEpoch).toBe(1);
        const ok = await w.mac.post(`/v1/devices/${vm.deviceId}/revoke`, {
          vault: { epoch: 2, wraps: wraps(2) },
        });
        expect(ok.status).toBe(200);

        await h.close();
        h = await make();
        const fresh1 = await Sim.create(h, 'mac');
        const wrongSetup = await fresh1.call('POST', '/v1/setup', {
          setupSecret: SETUP_SECRET,
          device: {
            deviceId: fresh1.deviceId,
            signPub: fresh1.signPubB64,
            kxPub: fresh1.kxPubB64,
            kind: 'mac',
            role: 'owner',
            encMeta: fresh1.deviceMetaEnv(),
          },
          vault: { epoch: 1, wraps: [{ deviceId: fresh1.deviceId, epoch: 2, wrap: wrapBytes() }] },
        });
        expect(wrongSetup.status).toBe(400);
        expect((await fresh1.setup(SETUP_SECRET)).status).toBe(201);
      });

      it('keeps every epoch: GET /v1/vault/wrap?epoch=n returns the caller wrap of that generation, verbatim', async () => {
        const phone = await join(w, 'ios');
        const vm = await join(w, 'agent-vm');
        const first = (await phone.get('/v1/vault/wrap')).body;
        const sig = 'abc';
        const chain = { prev: b64urlEncode(new Uint8Array(32).fill(4)), revokedSet: [vm.deviceId] };
        const w2 = wrapBytes();
        const r = await w.mac.post(`/v1/devices/${vm.deviceId}/revoke`, {
          vault: {
            epoch: 2,
            wraps: [
              {
                deviceId: w.mac.deviceId,
                wrap: wrapBytes(),
                signer: w.mac.deviceId,
                sig,
                revoked: vm.deviceId,
                chain,
              },
              {
                deviceId: phone.deviceId,
                wrap: w2,
                signer: w.mac.deviceId,
                sig,
                revoked: vm.deviceId,
                chain,
              },
            ],
          },
        });
        expect(r.status).toBe(200);
        expect((await phone.get('/v1/vault/wrap')).body).toEqual({
          epoch: 2,
          wrap: w2,
          signer: w.mac.deviceId,
          sig,
          revoked: vm.deviceId,
          chain,
        });
        expect((await phone.get('/v1/vault/wrap?epoch=1')).body).toEqual(first);
        expect(errCode(await phone.get('/v1/vault/wrap?epoch=3'))).toBe('not_found');
        expect((await phone.get('/v1/vault/wrap?epoch=x')).status).toBe(400);
        // agents cannot rotate
        expect(errCode(await vm.post('/v1/vault/rotate', { vault: { epoch: 3, wraps: [] } }))).toBeTruthy();
      });

      it('device ids must be canonical lowercase base32 in every position (no second spelling)', async () => {
        const phone = await join(w, 'ios');
        const upper = phone.deviceId.toUpperCase();
        const r = await w.mac.post(`/v1/devices/${upper}/revoke`, {});
        expect([400, 404]).toContain(r.status);
        const bad = await w.mac.post('/v1/vault/rotate', {
          vault: { epoch: 2, wraps: [{ deviceId: upper, wrap: wrapBytes() }] },
        });
        expect(bad.status).toBe(400);
        expect((await w.mac.get('/v1/devices')).body.devices.filter((d: any) => !d.revoked)).toHaveLength(2);
      });
    });

    // ---------------------------------------------------------------------------------------------------
    describe('admin reset (2.2)', () => {
      const reset = (body: unknown): Promise<Response> =>
        h.fetch(
          new Request('https://relay.test/v1/admin/reset', {
            method: 'POST',
            headers: { 'content-type': 'application/json' },
            body: JSON.stringify(body),
          }),
        );

      it('needs the setup secret and the confirmation phrase, then wipes everything', async () => {
        expect(
          (
            await reset({
              setupSecret: 'wrong-wrong-wrong-wrong-wrong-wrong-wrong',
              confirm: 'erase-everything',
            })
          ).status,
        ).toBe(401);
        expect((await reset({ setupSecret: SETUP_SECRET, confirm: 'yes' })).status).toBe(400);
        expect((await reset({ setupSecret: SETUP_SECRET, confirm: 'erase-everything' })).status).toBe(204);
        const info = (await (await h.fetch(new Request('https://relay.test/v1/info'))).json()) as Record<
          string,
          unknown
        >;
        expect(info.initialized).toBe(false);
        expect(errCode(await w.mac.get('/v1/devices'))).toBe('unknown_device');
        const again = await Sim.create(h, 'mac');
        expect((await again.setup(SETUP_SECRET)).status).toBe(201);
      });
    });

    // ---------------------------------------------------------------------------------------------------
    if (caps.configurable) {
      describe('configurable behaviour', () => {
        it('reset can be disabled with WB_ALLOW_RESET=false', async () => {
          await h.close();
          await fresh({ allowReset: false });
          const r = await h.fetch(
            new Request('https://relay.test/v1/admin/reset', {
              method: 'POST',
              headers: { 'content-type': 'application/json' },
              body: JSON.stringify({ setupSecret: SETUP_SECRET, confirm: 'erase-everything' }),
            }),
          );
          expect(r.status).toBe(403);
        });

        it('rate limits a device to the configured requests per minute', async () => {
          await h.close();
          await fresh({ rateLimitPerMinute: 5 });
          let limited: Reply | null = null;
          for (let i = 0; i < 8 && !limited; i++) {
            const r = await w.mac.get('/v1/devices');
            if (r.status === 429) limited = r;
          }
          expect(limited).not.toBeNull();
          expect(errCode(limited as Reply)).toBe('rate_limited');
          expect((limited as Reply).body.error.retryAfterMs).toBeGreaterThan(0);
          await h.advance(61 * S);
          expect((await w.mac.get('/v1/devices')).status).toBe(200);
        });

        it('a setup secret under 32 bytes or with almost no variety is refused by setup and reset (503)', async () => {
          for (const weak of ['short-secret', 'ab'.repeat(30)]) {
            await h.close();
            h = await make({ setupSecret: weak });
            const mac = await Sim.create(h, 'mac');
            const setup = await mac.setup(weak);
            expect(setup.status).toBe(503);
            expect(errCode(setup)).toBe('unavailable');
            const reset = await h.fetch(
              new Request('https://relay.test/v1/admin/reset', {
                method: 'POST',
                headers: { 'content-type': 'application/json' },
                body: JSON.stringify({ setupSecret: weak, confirm: 'erase-everything' }),
              }),
            );
            expect(reset.status).toBe(503);
          }
        });

        it('limits signed requests per client address before the body is read, without touching other addresses', async () => {
          await h.close();
          await fresh({ rateLimitPerIpPerMinute: 20 });
          const from = (ip: string): Record<string, string> => ({
            'x-test-peer': ip,
            'cf-connecting-ip': ip,
          });
          let first429 = -1;
          for (let i = 0; i < 30; i++) {
            const r = await w.mac.call('GET', '/v1/devices', undefined, { headers: from('203.0.113.9') });
            if (r.status === 429 && first429 < 0) first429 = i;
            if (r.status === 429) expect(errCode(r)).toBe('rate_limited');
          }
          expect(first429).toBeGreaterThanOrEqual(1);
          expect(first429).toBeLessThanOrEqual(20);
          // over the limit, an oversized body is not read: 429, not 413
          const big = await w.mac.call('POST', '/v1/events', new Uint8Array(2 * 1024 * 1024), {
            headers: from('203.0.113.9'),
          });
          expect(big.status).toBe(429);
          // another address, and the same device without an address header, are unaffected
          expect(
            (await w.mac.call('GET', '/v1/devices', undefined, { headers: from('203.0.113.10') })).status,
          ).toBe(200);
          await h.advance(61 * S);
          expect(
            (await w.mac.call('GET', '/v1/devices', undefined, { headers: from('203.0.113.9') })).status,
          ).toBe(200);
        });

        it('L8 (relay side): with the cloud agent enabled and nobody eligible the agent start hook fires after 5 s FREE', async () => {
          await h.close();
          await fresh(CLOUD_CONFIG);
          const { cf, enable } = await enableCloudAgent(w);
          expect(enable.status, JSON.stringify(enable.body)).toBe(201);
          expect((await w.mac.get('/v1/agent/cloud')).body).toMatchObject({ enabled: true, state: 'off' });
          await w.mac.status({ eligible: false, ineligibleReason: 'asleep' });
          expect(h.hooks?.agentStarts).toBe(0);
          await h.advance(4 * S);
          expect(h.hooks?.agentStarts).toBe(0);
          await h.advance(2 * S);
          expect(h.hooks?.agentStarts).toBe(1);
          await h.advance(30 * S);
          expect(h.hooks?.agentStarts).toBe(1); // cooldown
          // the cloud agent heartbeats, is the only candidate and is offered the lease
          await h.connect(cf);
          await cf.status({ score: 10 });
          expect((await cf.acquire()).status).toBe(200);
          // disabling rotates the vault and deletes the bundle
          const disable = await w.mac.call('DELETE', '/v1/agent/cloud', {
            vault: { epoch: 2, wraps: [{ deviceId: w.mac.deviceId, wrap: wrapBytes() }] },
          });
          expect(disable.status).toBe(204);
          expect((await w.mac.get('/v1/agent/cloud')).body.enabled).toBe(false);
          expect(errCode(await cf.status())).toBe('revoked');
        });

        it('revoking the cloud agent device by any route deletes its sealed bundle, stops the container and never starts it', async () => {
          // owner revokes the agent through the ordinary revoke route instead of DELETE /v1/agent/cloud
          await h.close();
          await fresh(CLOUD_CONFIG);
          const first = await enableCloudAgent(w);
          expect(first.enable.status, JSON.stringify(first.enable.body)).toBe(201);
          expect((await w.mac.get('/v1/agent/cloud')).body.enabled).toBe(true);
          await w.mac.status({ eligible: false, ineligibleReason: 'asleep' });
          const revoked = await w.mac.post(`/v1/devices/${first.cf.deviceId}/revoke`, {
            vault: { epoch: 2, wraps: [{ deviceId: w.mac.deviceId, wrap: wrapBytes() }] },
          });
          expect(revoked.status, JSON.stringify(revoked.body)).toBe(200);
          expect((await w.mac.get('/v1/agent/cloud')).body.enabled).toBe(false);
          expect(h.hooks?.agentStops).toBe(1);
          await h.advance(120 * S); // the 5 s FREE timer and later alarms must not start a revoked agent
          expect(h.hooks?.agentStarts).toBe(0);

          // the agent signing itself out leaves a pending rotation but must not leave its keys behind either
          await h.close();
          await fresh(CLOUD_CONFIG);
          const second = await enableCloudAgent(w);
          expect(second.enable.status).toBe(201);
          await w.mac.status({ eligible: false, ineligibleReason: 'asleep' });
          expect((await second.cf.post(`/v1/devices/${second.cf.deviceId}/revoke`, {})).status).toBe(200);
          expect((await w.mac.get('/v1/agent/cloud')).body.enabled).toBe(false);
          expect(h.hooks?.agentStops).toBe(1);
          await h.advance(120 * S);
          expect(h.hooks?.agentStarts).toBe(0);
        });

        it('reset stops a running cloud agent and forgets the bundle', async () => {
          await h.close();
          await fresh(CLOUD_CONFIG);
          expect((await enableCloudAgent(w)).enable.status).toBe(201);
          const res = await h.fetch(
            new Request('https://relay.test/v1/admin/reset', {
              method: 'POST',
              headers: { 'content-type': 'application/json' },
              body: JSON.stringify({ setupSecret: SETUP_SECRET, confirm: 'erase-everything' }),
            }),
          );
          expect(res.status).toBe(204);
          expect(h.hooks?.agentStops).toBe(1);
        });

        it('a cloud agent holder yields to the VM agent after the 120 s hold', async () => {
          await h.close();
          await fresh(CLOUD_CONFIG);
          const { cf } = await enableCloudAgent(w);
          const vm = await join(w, 'agent-vm');
          await w.mac.status({ eligible: false, ineligibleReason: 'asleep' });
          const e = await hold(cf, { score: 10 });
          for (let t = 15; t <= 135; t += 15) {
            await h.advance(15 * S);
            await vm.status({ score: 20 });
            const r = await cf.renew(e, { score: 10 });
            expect(r.status).toBe(200);
            expect(r.body.yield, `t=${t}`).toBe(t >= 120);
          }
        });

        it('pushes to an iOS target without an open socket only when APNs is configured', async () => {
          await h.close();
          await fresh({ apns: { keyId: 'K', teamId: 'T', topic: 'app.test', keyP8: 'unused' } });
          const phone = await join(w, 'ios');
          const e = await hold(w.mac);
          await phone.call('PUT', '/v1/devices/self/push', {
            token: 'cd'.repeat(32),
            environment: 'sandbox',
          });
          const ev = { id: 'p1', collapseId: 'row', targets: [phone.deviceId], eventEnv: eventEnv(w.mac, e) };
          expect((await w.mac.post('/v1/events', { leaseEpoch: e, events: [ev] })).status).toBe(200);
          expect(h.hooks?.pushes).toHaveLength(1);
          expect(h.hooks?.pushes[0]).toMatchObject({
            collapseId: 'row',
            eventId: 'p1',
            environment: 'sandbox',
          });
          await h.connect(phone);
          await w.mac.post('/v1/events', { leaseEpoch: e, events: [{ ...ev, id: 'p2' }] });
          expect(h.hooks?.pushes).toHaveLength(1); // delivered over the socket instead
        });

        it('pushes Live Activity stages to the activity tokens and never mixes them with the alert token', async () => {
          await h.close();
          await fresh({ apns: { keyId: 'K', teamId: 'T', topic: 'app.test', keyP8: 'unused' } });
          const phone = await join(w, 'ios');
          const e = await hold(w.mac);
          const startTok = '11'.repeat(32);
          const actTok = '22'.repeat(32);
          const CARD = 'Aq-_'.repeat(20);
          const put = (body: Record<string, unknown>): Promise<{ status: number }> =>
            phone.call('PUT', '/v1/devices/self/push', {
              token: 'cd'.repeat(32),
              environment: 'production',
              ...body,
            });
          const ev = (id: string, live?: 'start' | 'update' | 'end'): Record<string, unknown> => ({
            id,
            collapseId: 'row',
            targets: [phone.deviceId],
            eventEnv: eventEnv(w.mac, e),
            ...(live ? { live, liveWidget: CARD } : {}),
          });
          const post = async (...events: Record<string, unknown>[]): Promise<void> => {
            expect((await w.mac.post('/v1/events', { leaseEpoch: e, events })).status).toBe(200);
          };
          expect((await put({ liveActivityStartToken: startTok })).status).toBe(204);
          // no update token yet: an update has nowhere to go, a start goes to the push-to-start token
          await post(ev('u0', 'update'));
          expect(h.hooks?.pushes).toHaveLength(0);
          await post(ev('s1', 'start'));
          expect(h.hooks?.pushes).toHaveLength(1);
          expect(h.hooks?.pushes[0]).toMatchObject({
            live: 'start',
            token: startTok,
            environment: 'production',
            liveWidget: CARD,
          });
          expect((await put({ liveActivityStartToken: startTok, liveActivityToken: actTok })).status).toBe(
            204,
          );
          await post(ev('u1', 'update'), ev('a1'));
          expect(h.hooks?.pushes[1]).toMatchObject({ live: 'update', token: actTok, eventId: 'u1' });
          expect(h.hooks?.pushes[2]?.live).toBeUndefined(); // the alert uses the device token
          expect(h.hooks?.pushes[2]?.token).toBe('cd'.repeat(32));
          await post(ev('e1', 'end'));
          expect(h.hooks?.pushes[3]).toMatchObject({ live: 'end', token: actTok });
          await post(ev('u2', 'update')); // the ended activity's token is forgotten
          expect(h.hooks?.pushes).toHaveLength(4);
          // a PUT without Live Activity tokens clears them
          await put({});
          await post(ev('s2', 'start'));
          expect(h.hooks?.pushes).toHaveLength(4);
          // an open socket gets the event itself, no push
          expect((await put({ liveActivityStartToken: startTok })).status).toBe(204);
          await h.connect(phone);
          await post(ev('s3', 'start'));
          expect(h.hooks?.pushes).toHaveLength(4);
        });

        it('a live stage without its sealed card is stored and delivered but never pushed (an older holder)', async () => {
          await h.close();
          await fresh({ apns: { keyId: 'K', teamId: 'T', topic: 'app.test', keyP8: 'unused' } });
          const phone = await join(w, 'ios');
          const e = await hold(w.mac);
          await phone.call('PUT', '/v1/devices/self/push', {
            token: 'cd'.repeat(32),
            environment: 'production',
            liveActivityStartToken: '11'.repeat(32),
          });
          const old = {
            id: 'o1',
            collapseId: 'row',
            targets: [phone.deviceId],
            eventEnv: eventEnv(w.mac, e),
            live: 'start',
          };
          expect((await w.mac.post('/v1/events', { leaseEpoch: e, events: [old] })).status).toBe(200);
          expect(h.hooks?.pushes).toHaveLength(0);
          const sent = { ...old, id: 'o2', liveWidget: 'Aq-_'.repeat(20) };
          expect((await w.mac.post('/v1/events', { leaseEpoch: e, events: [sent] })).status).toBe(200);
          expect(h.hooks?.pushes).toHaveLength(1);
        });

        it('checks the sealed live card strictly: characters, size, a live stage and exactly one target', async () => {
          const phone = await join(w, 'ios');
          const other = await join(w, 'ios');
          const e = await hold(w.mac);
          const base = {
            id: 'v1',
            collapseId: 'row',
            targets: [phone.deviceId],
            eventEnv: eventEnv(w.mac, e),
            live: 'update',
          };
          const post = (over: Record<string, unknown>): Promise<{ status: number }> =>
            w.mac.post('/v1/events', { leaseEpoch: e, events: [{ ...base, ...over }] });
          expect((await post({ liveWidget: 'Aq-_'.repeat(20) })).status).toBe(200);
          const rejected: [string, Record<string, unknown>][] = [
            ['padding', { id: 'v2', liveWidget: `${'Aq-_'.repeat(20)}==` }],
            ['space', { id: 'v3', liveWidget: `${'Aq-_'.repeat(20)} ` }],
            ['standard alphabet', { id: 'v4', liveWidget: `${'Aq-_'.repeat(19)}+/+/` }],
            ['empty', { id: 'v5', liveWidget: '' }],
            ['shorter than a nonce and a tag', { id: 'v6', liveWidget: 'A'.repeat(37) }],
            ['over 3 KB', { id: 'v7', liveWidget: 'A'.repeat(3073) }],
            ['not text', { id: 'v8', liveWidget: 5 }],
            ['without a live stage', { id: 'v9', live: undefined, liveWidget: 'Aq-_'.repeat(20) }],
            [
              'two targets',
              { id: 'v10', targets: [phone.deviceId, other.deviceId], liveWidget: 'Aq-_'.repeat(20) },
            ],
            ['no target', { id: 'v11', targets: [], liveWidget: 'Aq-_'.repeat(20) }],
          ];
          for (const [name, over] of rejected) expect((await post(over)).status, name).toBe(400);
          expect((await post({ id: 'v12', liveWidget: 'A'.repeat(3072) })).status).toBe(200);
        });

        it('rejects malformed Live Activity tokens', async () => {
          const phone = await join(w, 'ios');
          const res = await phone.call('PUT', '/v1/devices/self/push', {
            token: 'cd'.repeat(32),
            environment: 'sandbox',
            liveActivityToken: 'not-hex',
          });
          expect(res.status).toBe(400);
        });

        it('never pushes when APNs is disabled (default)', async () => {
          const phone = await join(w, 'ios');
          const e = await hold(w.mac);
          await phone.call('PUT', '/v1/devices/self/push', {
            token: 'cd'.repeat(32),
            environment: 'sandbox',
          });
          const ev = { id: 'p1', collapseId: 'row', targets: [phone.deviceId], eventEnv: eventEnv(w.mac, e) };
          await w.mac.post('/v1/events', { leaseEpoch: e, events: [ev] });
          expect(h.hooks?.pushes).toHaveLength(0);
        });
      });
    }
  });
}
