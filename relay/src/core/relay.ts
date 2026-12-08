import {
  CLAIM_PER_MINUTE_PER_IP,
  CLOCK_SKEW_MAX,
  NONCE_PURGE_EVERY,
  NONCE_TTL,
  OFFER_SKIP,
  PENDING_HANDOFF_TTL,
  PROTOCOLS,
  SECURITY_GLOBAL_FAILURES_PER_MINUTE,
  SETUP_PER_MINUTE_PER_IP,
  STATUS_FRESH,
} from './constants';
import * as blobs from './blobs';
import * as cloud from './cloud';
import type { Ctx } from './ctx';
import {
  Outbox,
  activeAgentBundle,
  activeDevices,
  broadcastLease,
  demandOf,
  eventsCursor,
  getDevice,
  getLease,
  getMeta,
  leaseView,
  setMeta,
  updateLease,
  vaultEpoch,
  viewSeq,
  waitsCursor,
} from './ctx';
import * as devices from './devices';
import { electionTick, freeLease } from './election';
import {
  b64urlDecode,
  canonicalJson as canonicalJsonOf,
  constantTimeEqual,
  sha256Hex,
  utf8,
} from './encoding';
import { RelayError, fail } from './errors';
import * as events from './events';
import * as leaseOps from './leaseOps';
import * as manifests from './manifests';
import * as pairing from './pairing';
import type { AgentRunState, LiveStage, Ports, ServerMessage } from './ports';
import * as prefs from './prefs';
import { FailureBudget, RateLimiter } from './ratelimit';
import { wipe } from './schema';
import { setupSecretProblem } from './secret';
import { migrate } from './schema';
import { verifyEd25519 } from './sig';
import type { DeviceRow, StatusBody } from './types';
import type { schemas } from './types';
import * as waits from './waits';
import { pushTarget } from './events';
import type { z } from 'zod';

/** What the cheap pre-checks need: no body yet. */
export interface AuthHead {
  method: string;
  /** path with query, exactly as sent */
  path: string;
  header(name: string): string | null;
  /** rate-limit key of the client address; null when the runtime cannot tell */
  ip: string | null;
}

/** A request that passed the cheap checks and still owes its signature verification (2.4). */
interface Preflight {
  head: AuthHead;
  deviceId: string;
  signPub: string;
  /** an enrolled device: its row is looked up again when the signature has been verified */
  enrolled: boolean;
  ts: string;
  nonce: string;
  sig: Uint8Array;
}

/** Reads the request body; only called after the cheap checks passed. */
export type BodyReader = () => Promise<Uint8Array>;

type Maybe<T> = T | RelayError;

/** How long after an unanswered stop call the relay calls the cloud agent again. */
const AGENT_STOP_RETRY = 30_000;

export class RelayCore {
  private readonly limiter = new RateLimiter();
  /** Own table for the per-client budgets of setup, reset and claim so other traffic can never evict their records. */
  private readonly securityLimiter = new RateLimiter();
  /** The all-clients budgets of those endpoints count failed attempts only and are never evicted. */
  private readonly failureBudget = new FailureBudget();

  constructor(readonly ports: Ports) {}

  private get sql(): Ports['sql'] {
    return this.ports.sql;
  }

  /** Runs migrations and arms the wake-up timer. Call once on start (DO: inside blockConcurrencyWhile). */
  init(): void {
    migrate(this.sql);
    this.reschedule();
  }

  /** A context for read-only lookups outside a transaction. */
  private readCtx(): Ctx {
    return { sql: this.sql, now: this.ports.clock.now(), cfg: this.ports.config, out: new Outbox() };
  }

  // ---- transaction runner -------------------------------------------------------------------------------

  /** One request = one transaction: settle due timers, run the handler, tick the election, flush side effects. */
  private run<T>(handler: (ctx: Ctx) => Maybe<T>): T {
    const ctx: Ctx = {
      sql: this.sql,
      now: this.ports.clock.now(),
      cfg: this.ports.config,
      out: new Outbox(),
    };
    const result = this.sql.tx(() => {
      this.settle(ctx);
      const r = handler(ctx);
      electionTick(ctx);
      this.syncDemand(ctx);
      return r;
    });
    this.flush(ctx);
    this.reschedule();
    if (result instanceof RelayError) throw result;
    return result;
  }

  /** Applies everything whose time has come: lease expiry, yield deadline, offer timeout, purges. */
  private settle(ctx: Ctx): void {
    this.retryAgentStop(ctx);
    const lease = getLease(ctx.sql);
    if (lease.state !== 'FREE' && lease.expires_at !== null && ctx.now >= lease.expires_at) {
      freeLease(ctx, 'expired');
    } else if (
      lease.state === 'HANDOFF' &&
      lease.handoff_deadline !== null &&
      ctx.now >= lease.handoff_deadline
    ) {
      updateLease(ctx.sql, {
        state: 'HELD',
        successor: null,
        handoff_deadline: null,
        yield_blocked_epoch: lease.epoch,
      });
      broadcastLease(ctx);
    }
    const fresh = getLease(ctx.sql);
    if (
      fresh.state === 'FREE' &&
      fresh.offered_to &&
      fresh.offer_expires_at !== null &&
      ctx.now >= fresh.offer_expires_at
    ) {
      ctx.sql.run(
        'UPDATE devices SET skip_until = ? WHERE device_id = ?',
        ctx.now + OFFER_SKIP,
        fresh.offered_to,
      );
      updateLease(ctx.sql, { offered_to: null, offer_expires_at: null });
    }
    this.purge(ctx);
  }

  /**
   * The stop call to the cloud agent is one RPC from a background task; if it is lost the agent would keep its keys and its alarm. The relay
   * remembers that a stop is owed (`cloud_stop_due`: when to try again) and repeats it from every wake until the agent has acknowledged it.
   */
  private retryAgentStop(ctx: Ctx): void {
    const due = getMeta(ctx.sql, 'cloud_stop_due');
    if (due === null || due === '') return;
    if (activeAgentBundle(ctx.sql) !== null) {
      setMeta(ctx.sql, 'cloud_stop_due', '');
      return;
    }
    if (ctx.now >= Number(due)) ctx.out.add({ k: 'agentStop' });
  }

  private async stopAgent(): Promise<void> {
    setMeta(this.sql, 'cloud_stop_due', String(this.ports.clock.now() + AGENT_STOP_RETRY));
    try {
      await this.ports.agent.stop();
      setMeta(this.sql, 'cloud_stop_due', '');
    } catch {
      // stays due: the next wake tries again
    }
    this.reschedule();
  }

  private purge(ctx: Ctx): void {
    const lastPurge = Number(getMeta(ctx.sql, 'purged_at') ?? 0);
    if (ctx.now - lastPurge >= NONCE_PURGE_EVERY) {
      ctx.sql.run('DELETE FROM nonces WHERE expires_at <= ?', ctx.now);
      ctx.sql.run('DELETE FROM pairings WHERE expires_at < ?', ctx.now - 3600_000);
      setMeta(ctx.sql, 'purged_at', String(ctx.now));
    }
    ctx.sql.run('DELETE FROM waits WHERE expires_at <= ?', ctx.now);
    const stale = ctx.sql.all<{ blob_id: string }>(
      "SELECT blob_id FROM handoffs WHERE state = 'pending' AND created_at <= ?",
      ctx.now - PENDING_HANDOFF_TTL,
    );
    for (const s of stale) blobs.dropHandoff(ctx, s.blob_id);
    events.pruneEvents(ctx);
  }

  /** Pushes `demand` to the holder whenever the aggregate changes, including through status going stale. */
  private syncDemand(ctx: Ctx): void {
    const d = demandOf(ctx.sql, ctx.now);
    const json = JSON.stringify(d);
    if (getMeta(ctx.sql, 'demand') === json) return;
    setMeta(ctx.sql, 'demand', json);
    const lease = getLease(ctx.sql);
    if (lease.state !== 'FREE' && lease.holder) ctx.out.send(lease.holder, { t: 'demand', ...d });
  }

  private flush(ctx: Ctx): void {
    const { fanout, background, config } = this.ports;
    for (const item of ctx.out.items) {
      switch (item.k) {
        case 'send':
          fanout.send(item.to, item.msg);
          break;
        case 'broadcast':
          fanout.broadcast(item.msg, item.filter);
          break;
        case 'close':
          fanout.close(item.id, item.code);
          break;
        case 'event': {
          if (fanout.send(item.to, item.msg)) break;
          // a live stage without its sealed card has nothing the widget could draw: no push (the old `{v, id, e}` body needed the keychain the widget cannot read)
          if (item.live && !item.liveWidget) break;
          const target = pushTarget(getDevice(this.sql, item.to), item.live);
          if (config.apns && target) {
            background.run(this.sendPush(item.to, target, item.msg, item.live, item.liveWidget));
          }
          break;
        }
        case 'agentStart':
          background.run(this.startAgent());
          break;
        case 'agentStop':
          background.run(this.stopAgent());
          break;
      }
    }
  }

  private async sendPush(
    deviceId: string,
    target: { token: string; env: 'sandbox' | 'production' },
    msg: Extract<ServerMessage, { t: 'event' }>,
    live?: LiveStage,
    liveWidget?: string,
  ): Promise<void> {
    const payload = {
      token: target.token,
      environment: target.env,
      collapseId: msg.collapseId,
      eventId: msg.id,
      envelope: msg.eventEnv,
      ...(live ? { live } : {}),
      ...(live && liveWidget ? { liveWidget } : {}),
    };
    let result = await this.ports.push.send(payload);
    if (result === 'retry') {
      await new Promise((r) => setTimeout(r, 1000));
      result = await this.ports.push.send(payload);
    }
    if (result === 'unregistered' || (result === 'ok' && live === 'end')) {
      // a dead device token drops the whole registration; a dead (or finished) activity token only that token.
      // Matching the token keeps a newer registration that replaced it meanwhile.
      const column = live === 'start' ? 'la_start_token' : live ? 'la_token' : 'push_token';
      const clear = live
        ? `${column} = NULL`
        : 'push_token = NULL, push_env = NULL, la_start_token = NULL, la_token = NULL';
      this.sql.run(
        `UPDATE devices SET ${clear} WHERE device_id = ? AND ${column} = ?`,
        deviceId,
        target.token,
      );
    }
  }

  private async startAgent(): Promise<void> {
    const row = activeAgentBundle(this.sql);
    const key = this.ports.config.agentSealKey;
    if (!row || !key) return;
    const bundle = await cloud.unsealBundle(key, row.sealed);
    if (!bundle) {
      setMeta(this.sql, 'cloud_last_error', 'bundle could not be unsealed');
      return;
    }
    // unsealing is asynchronous: the agent may have been revoked or disabled meanwhile, and then must not start
    if (activeAgentBundle(this.sql)?.device_id !== row.device_id) return;
    try {
      await this.ports.agent.start(bundle);
    } catch (e) {
      setMeta(this.sql, 'cloud_last_error', e instanceof Error ? e.message : 'agent start failed');
    }
  }

  // ---- wake-up scheduling -------------------------------------------------------------------------------

  /** The earliest moment something needs attention; null when nothing does. */
  nextWake(now: number = this.ports.clock.now()): number | null {
    const times: number[] = [];
    const add = (t: number | null | undefined): void => {
      if (t !== null && t !== undefined && t > now) times.push(t);
    };
    const stopDue = getMeta(this.sql, 'cloud_stop_due');
    if (stopDue !== null && stopDue !== '') add(Number(stopDue));
    const lease = getLease(this.sql);
    if (lease.state === 'FREE') {
      add(lease.offer_expires_at);
      const hasBundle = activeAgentBundle(this.sql) !== null;
      if (this.ports.config.cloudAgent && hasBundle && lease.freed_at !== null) add(lease.freed_at + 5_000);
      for (const d of activeDevices(this.sql)) {
        add(d.skip_until);
        if (d.debounce === 1 && d.eligible === 1 && d.eligible_since !== null) add(d.eligible_since + 10_000);
      }
    } else {
      add(lease.expires_at);
      add(lease.handoff_deadline);
    }
    for (const d of activeDevices(this.sql))
      if (d.viewing === 1 && d.status_at !== null) add(d.status_at + STATUS_FRESH + 1);
    if ((this.sql.all<{ n: number }>('SELECT COUNT(*) AS n FROM nonces')[0]?.n ?? 0) > 0) {
      add(Number(getMeta(this.sql, 'purged_at') ?? 0) + NONCE_PURGE_EVERY);
    }
    add(this.sql.all<{ t: number | null }>('SELECT MIN(expires_at) AS t FROM waits')[0]?.t);
    const pending = this.sql.all<{ t: number | null }>(
      "SELECT MIN(created_at) AS t FROM handoffs WHERE state = 'pending'",
    )[0]?.t;
    if (pending !== null && pending !== undefined) add(pending + PENDING_HANDOFF_TTL);
    return times.length === 0 ? null : Math.min(...times);
  }

  private reschedule(): void {
    this.ports.scheduler.setNextWake(this.nextWake());
  }

  /** Alarm entry point (DO alarm, Node timer). */
  onWake(): void {
    this.run(() => null);
  }

  // ---- authentication -----------------------------------------------------------------------------------

  private serverTime(): number {
    return this.ports.clock.now();
  }

  /** Cheap checks of 2.4, in order, none of which reads the body: protocol, device, clock, nonce format and replay, signature shape, client rate limit. */
  private preflight(
    head: AuthHead,
    identity: { enrolled: true } | { enrolled: false; deviceId: string; signPub: string },
  ): Preflight {
    this.checkProtocol(head);
    let deviceId: string;
    let signPub: string;
    if (identity.enrolled) {
      deviceId = head.header('wb-device') ?? '';
      const row = getDevice(this.sql, deviceId);
      if (!row) return fail('unknown_device', 'unknown device', { serverTime: this.serverTime() });
      if (row.revoked_at !== null)
        return fail('revoked', 'device was revoked', { serverTime: this.serverTime() });
      signPub = row.sign_pub;
    } else {
      ({ deviceId, signPub } = identity);
      if (head.header('wb-device') !== deviceId) {
        return fail('unknown_device', 'WB-Device does not match the supplied key', {
          serverTime: this.serverTime(),
        });
      }
    }
    const now = this.ports.clock.now();
    const ts = head.header('wb-timestamp');
    const nonce = head.header('wb-nonce');
    const sigText = head.header('wb-signature');
    if (!ts || !/^\d{1,16}$/.test(ts))
      return fail('bad_signature', 'missing or malformed WB-Timestamp', { serverTime: now });
    if (Math.abs(now - Number(ts)) > CLOCK_SKEW_MAX) {
      return fail('clock_skew', 'request timestamp is outside the 120 s window', { serverTime: now });
    }
    if (!nonce || !/^[A-Za-z0-9_-]{8,64}$/.test(nonce)) {
      return fail('bad_signature', 'missing or malformed WB-Nonce', { serverTime: now });
    }
    if (this.nonceSeen(deviceId, nonce, now))
      return fail('replay', 'nonce was already used', { serverTime: now });
    const sig = sigText ? b64urlDecode(sigText) : null;
    if (!sig || sig.length !== 64)
      return fail('bad_signature', 'missing or malformed WB-Signature', { serverTime: now });
    if (head.ip !== null) this.rateLimit(`ip:${head.ip}`, this.ports.config.rateLimitPerIpPerMinute);
    return { head, deviceId, signPub, enrolled: identity.enrolled, ts, nonce, sig };
  }

  private nonceSeen(deviceId: string, nonce: string, now: number): boolean {
    return (
      (this.sql.all<{ n: number }>(
        'SELECT COUNT(*) AS n FROM nonces WHERE device_id = ? AND nonce = ? AND expires_at > ?',
        deviceId,
        nonce,
        now,
      )[0]?.n ?? 0) > 0
    );
  }

  /** Verifies the signature over the body hash, then, with no await in between, records the nonce. */
  private async complete(pre: Preflight, bodyHash: string): Promise<void> {
    const signed = utf8(`WB1\n${pre.head.method}\n${pre.head.path}\n${pre.ts}\n${pre.nonce}\n${bodyHash}`);
    const pub = b64urlDecode(pre.signPub);
    const sigOk = !!(pub && (await verifyEd25519(pub, signed, pre.sig)));
    const now = this.ports.clock.now();
    if (!sigOk) return fail('bad_signature', 'signature does not verify', { serverTime: now });
    // everything below is synchronous, so nothing can interleave: a revocation or a request with the same nonce that
    // ran while this one awaited the signature check wins
    if (pre.enrolled) {
      const row = getDevice(this.sql, pre.deviceId);
      if (!row) return fail('unknown_device', 'unknown device', { serverTime: now });
      if (row.revoked_at !== null) return fail('revoked', 'device was revoked', { serverTime: now });
    }
    if (this.nonceSeen(pre.deviceId, pre.nonce, now))
      return fail('replay', 'nonce was already used', { serverTime: now });
    this.rateLimit(`dev:${pre.deviceId}`, this.ports.config.rateLimitPerMinute);
    this.sql.run(
      'INSERT OR REPLACE INTO nonces (device_id, nonce, expires_at) VALUES (?, ?, ?)',
      pre.deviceId,
      pre.nonce,
      now + NONCE_TTL,
    );
    this.reschedule();
  }

  private checkProtocol(head: AuthHead): void {
    const p = Number(head.header('wb-protocol'));
    if (!PROTOCOLS.includes(p))
      fail('protocol_unsupported', 'unsupported protocol', { supported: PROTOCOLS });
  }

  /** Setup, reset and claim: runs `fn` (which reads and parses the body) only when the client is within its limits. */
  async guarded<T>(kind: 'setup' | 'reset' | 'claim', ip: string | null, fn: () => Promise<T>): Promise<T> {
    this.securityEnter(kind, ip);
    try {
      return await fn();
    } catch (e) {
      this.failureBudget.add(`global:${kind}`, this.ports.clock.now());
      throw e;
    }
  }

  /**
   * Security-critical endpoints: a per-client budget for every attempt, and an all-clients budget for failed ones.
   * Counting only failures means a few addresses cannot lock everybody out with attempts that succeed or are
   * rejected by their own limit, and the global bucket lives outside the evictable table.
   */
  private securityEnter(kind: string, ip: string | null): void {
    const now = this.ports.clock.now();
    const perIp = kind === 'claim' ? CLAIM_PER_MINUTE_PER_IP : SETUP_PER_MINUTE_PER_IP;
    const retry =
      this.securityLimiter.hit(`${kind}:${ip ?? '-'}`, now, perIp) ??
      this.failureBudget.exceeded(`global:${kind}`, now, SECURITY_GLOBAL_FAILURES_PER_MINUTE);
    if (retry !== null) fail('rate_limited', 'too many requests', { retryAfterMs: retry });
  }

  private rateLimit(key: string, limit: number): void {
    const retry = this.limiter.hit(key, this.ports.clock.now(), limit);
    if (retry !== null) fail('rate_limited', 'too many requests', { retryAfterMs: retry });
  }

  /**
   * Authentication for enrolled devices (2.4). The cheap checks run first; only then is the body read (by `body`),
   * hashed and the signature verified.
   */
  async authenticate(head: AuthHead, body: BodyReader): Promise<{ device: DeviceRow; raw: Uint8Array }> {
    const pre = this.preflight(head, { enrolled: true });
    const raw = await body();
    await this.complete(pre, await sha256Hex(raw));
    const now = this.ports.clock.now();
    const row = getDevice(this.sql, pre.deviceId);
    if (!row) return fail('unknown_device', 'unknown device', { serverTime: now });
    if (row.revoked_at !== null) return fail('revoked', 'device was revoked', { serverTime: now });
    if (row.last_seen === null || now - row.last_seen > 10_000) {
      this.sql.run('UPDATE devices SET last_seen = ? WHERE device_id = ?', now, pre.deviceId);
    }
    return { device: getDevice(this.sql, pre.deviceId) ?? row, raw };
  }

  /** True while the device exists and is not revoked; adapters ask it again right before they attach a socket. */
  isActive(deviceId: string): boolean {
    const row = getDevice(this.sql, deviceId);
    return row !== null && row.revoked_at === null;
  }

  /** Authentication of a request with no body (the WebSocket upgrade). */
  async authenticateEmpty(head: AuthHead): Promise<DeviceRow> {
    return (await this.authenticate(head, () => Promise.resolve(new Uint8Array()))).device;
  }

  static requireOwner(d: DeviceRow): void {
    if (d.role !== 'owner') fail('not_owner', 'this endpoint is for owner devices');
  }

  // ---- unauthenticated and bootstrap endpoints ----------------------------------------------------------

  /** Anonymous and answered from the stored meta only: no transaction, no timers settled, nothing written (DESIGN 9.2). */
  info(): Record<string, unknown> {
    return devices.relayInfo(this.readCtx());
  }

  /** The caller has passed `guarded('setup')` and parsed the body; `head` and `raw` are the request that carried it. */
  async setup(
    head: AuthHead,
    raw: Uint8Array,
    body: z.infer<typeof schemas.setup>,
  ): Promise<{ relayId: string; deviceId: string }> {
    const expected = this.ports.config.setupSecret;
    if (!expected) return fail('unavailable', 'setup secret is not configured on this relay');
    const weak = setupSecretProblem(expected);
    if (weak) return fail('unavailable', weak);
    // the secret before any hashing or signature work
    if (!constantTimeEqual(utf8(body.setupSecret), utf8(expected)))
      return fail('bad_setup_secret', 'setup secret does not match');
    const derived = await devices.deriveDeviceId(body.device.signPub, body.device.kxPub);
    if (derived !== body.device.deviceId)
      return fail('bad_request', 'deviceId does not derive from the supplied keys');
    const pre = this.preflight(head, {
      enrolled: false,
      deviceId: body.device.deviceId,
      signPub: body.device.signPub,
    });
    await this.complete(pre, await sha256Hex(raw));
    return this.run((ctx) => devices.setup(ctx, body));
  }

  reset(body: z.infer<typeof schemas.reset>): void {
    if (!this.ports.config.allowReset) return fail('not_owner', 'reset is disabled on this relay');
    this.run((ctx) => {
      const expected = ctx.cfg.setupSecret;
      if (!expected) return new RelayError('unavailable', 'setup secret is not configured on this relay');
      const weak = setupSecretProblem(expected);
      if (weak) return new RelayError('unavailable', weak);
      if (!constantTimeEqual(utf8(body.setupSecret), utf8(expected))) {
        return new RelayError('bad_setup_secret', 'setup secret does not match');
      }
      if (body.confirm !== 'erase-everything')
        return new RelayError('bad_request', 'confirm must be "erase-everything"');
      for (const d of ctx.sql.all<{ device_id: string }>('SELECT device_id FROM devices')) {
        ctx.out.add({ k: 'close', id: d.device_id, code: 4401 });
      }
      if (ctx.sql.all<{ n: number }>('SELECT COUNT(*) AS n FROM agent_bundle')[0]?.n)
        ctx.out.add({ k: 'agentStop' });
      wipe(ctx.sql);
      return null;
    });
  }

  // ---- pairing ------------------------------------------------------------------------------------------

  createPairing(caller: DeviceRow, body: z.infer<typeof schemas.pairingCreate>): { expiresInSec: number } {
    RelayCore.requireOwner(caller);
    return this.run((ctx) => pairing.createPairing(ctx, caller, body));
  }

  /** The caller has passed `guarded('claim')` and parsed the body. */
  async claimPairing(id: string, body: z.infer<typeof schemas.claim>): Promise<{ pollAfterMs: number }> {
    // a pairing that does not exist or cannot take a claim is refused before any hashing or signature work
    const precheck = pairing.claimPrecheck(this.readCtx(), id);
    if (precheck) throw precheck;
    const deviceId = await devices.deriveDeviceId(body.signPub, body.kxPub);
    const pub = b64urlDecode(body.signPub);
    const sig = b64urlDecode(body.selfSig);
    const selfSigValid = !!(
      pub &&
      sig &&
      (await verifyEd25519(pub, pairing.pairingTranscript(id, body.signPub, body.kxPub, body.kind), sig))
    );
    return this.run((ctx) => pairing.claimPairing(ctx, id, body, { deviceId, selfSigValid }));
  }

  getPairing(caller: DeviceRow, id: string): Record<string, unknown> {
    RelayCore.requireOwner(caller);
    return this.run((ctx) => pairing.getPairing(ctx, id));
  }

  async approvePairing(caller: DeviceRow, id: string, body: z.infer<typeof schemas.approve>): Promise<void> {
    RelayCore.requireOwner(caller);
    const pub = b64urlDecode(caller.sign_pub);
    const sig = b64urlDecode(body.approvalSig);
    const sigValid = !!(pub && sig && (await verifyEd25519(pub, utf8(canonicalJsonOf(body.approval)), sig)));
    this.run((ctx) => pairing.approvePairing(ctx, caller, id, body, sigValid));
  }

  cancelPairing(caller: DeviceRow, id: string): void {
    RelayCore.requireOwner(caller);
    this.run((ctx) => pairing.cancelPairing(ctx, id));
  }

  /** The claimant has no device row yet, so its request is verified against the key it claimed with. */
  async pairingResult(
    head: AuthHead,
    id: string,
    body: BodyReader,
  ): Promise<
    { status: 200; body: Record<string, unknown> } | { status: 202; body: { pollAfterMs: number } }
  > {
    const key = pairing.pairingClaimKey(this.readCtx(), id);
    if (!key) return fail('not_found', 'pairing not found or not claimed yet');
    const pre = this.preflight(head, { enrolled: false, deviceId: key.deviceId, signPub: key.signPub });
    await this.complete(pre, await sha256Hex(await body()));
    return this.run((ctx) => pairing.pairingResult(ctx, id));
  }

  // ---- devices and vault --------------------------------------------------------------------------------

  listDevices(): { vaultEpoch: number; devices: Record<string, unknown>[] } {
    return this.run((ctx) => devices.listDevices(ctx));
  }

  revoke(caller: DeviceRow, targetId: string, body: z.infer<typeof schemas.revoke>): void {
    this.run((ctx) => devices.revoke(ctx, caller, targetId, body));
  }

  rotate(caller: DeviceRow, body: z.infer<typeof schemas.rotate>): void {
    this.run((ctx) => devices.rotate(ctx, caller, body));
  }

  setMeta(caller: DeviceRow, metaEnv: string): void {
    this.run((ctx) => {
      devices.setMetaEnv(ctx, caller, metaEnv);
      return null;
    });
  }

  setPush(caller: DeviceRow, body: z.infer<typeof schemas.push>): void {
    this.run((ctx) => {
      devices.setPush(ctx, caller, body);
      return null;
    });
  }

  vaultWrap(caller: DeviceRow, epoch?: number): devices.WrapReply {
    return this.run((ctx) => devices.getWrap(ctx, caller.device_id, epoch));
  }

  // ---- status and lease ---------------------------------------------------------------------------------

  status(caller: DeviceRow, body: StatusBody): Record<string, unknown> {
    return this.run((ctx) => {
      devices.applyStatus(ctx, caller, body);
      electionTick(ctx);
      const lease = getLease(ctx.sql);
      return {
        lease: leaseView(lease, ctx.now),
        offer: lease.state === 'FREE' && lease.offered_to === caller.device_id,
        demand: demandOf(ctx.sql, ctx.now),
        waitsCursor: waitsCursor(ctx.sql),
        eventsCursor: eventsCursor(ctx.sql),
        viewSeq: viewSeq(ctx.sql),
        vaultEpoch: vaultEpoch(ctx.sql),
        pendingRotation: devices.pendingRotation(ctx),
      };
    });
  }

  acquire(caller: DeviceRow): { epoch: number; ttlMs: number; handoff?: leaseOps.HandoffRef } {
    return this.run((ctx) => leaseOps.acquire(ctx, caller.device_id));
  }

  renew(caller: DeviceRow, body: z.infer<typeof schemas.renew>): Record<string, unknown> {
    return this.run((ctx) => leaseOps.renew(ctx, caller.device_id, body));
  }

  release(caller: DeviceRow, body: z.infer<typeof schemas.release>): void {
    this.run((ctx) => leaseOps.release(ctx, caller.device_id, body));
  }

  // ---- blobs, events, waits, manifests, prefs -----------------------------------------------------------

  postView(caller: DeviceRow, body: z.infer<typeof schemas.viewPost>): void {
    this.run((ctx) => blobs.postView(ctx, caller.device_id, body));
  }

  latestView(): Record<string, unknown> {
    return this.run((ctx) => blobs.latestView(ctx));
  }

  createHandoff(caller: DeviceRow, body: z.infer<typeof schemas.handoffCreate>): { blobId: string } {
    return this.run((ctx) => blobs.createHandoff(ctx, caller.device_id, body));
  }

  putChunk(caller: DeviceRow, blobId: string, n: number, data: Uint8Array): void {
    this.run((ctx) => blobs.putChunk(ctx, caller.device_id, blobId, n, data));
  }

  async commitHandoff(
    caller: DeviceRow,
    blobId: string,
    body: z.infer<typeof schemas.commit>,
  ): Promise<void> {
    const ctx0: Ctx = {
      sql: this.sql,
      now: this.ports.clock.now(),
      cfg: this.ports.config,
      out: new Outbox(),
    };
    const prepared = await blobs.prepareCommit(ctx0, caller.device_id, blobId);
    this.run((ctx) => blobs.finishCommit(ctx, caller.device_id, blobId, body.sha256, prepared));
  }

  readHandoff(blobId: string): Uint8Array {
    return this.run((ctx) => blobs.readHandoff(ctx, blobId));
  }

  postEvents(caller: DeviceRow, body: z.infer<typeof schemas.eventsPost>): { cursor: number } {
    return this.run((ctx) => events.postEvents(ctx, caller.device_id, body));
  }

  listEvents(
    caller: DeviceRow,
    after: number,
    limit: number,
  ): { events: Record<string, unknown>[]; more: boolean } {
    return this.run((ctx) => events.listEvents(ctx, caller.device_id, after, limit));
  }

  putManifest(caller: DeviceRow, body: Uint8Array): void {
    this.run((ctx) => manifests.putManifest(ctx, caller.device_id, body));
  }

  listManifests(): { manifests: Record<string, unknown>[] } {
    return this.run((ctx) => manifests.listManifests(ctx));
  }

  postWait(caller: DeviceRow, body: z.infer<typeof schemas.waitPost>): { cursor: number } {
    return this.run((ctx) => waits.postWait(ctx, caller.device_id, body));
  }

  deleteWait(caller: DeviceRow, id: string): void {
    this.run((ctx) => waits.deleteWait(ctx, caller.device_id, id));
  }

  listWaits(after: number): { waits: Record<string, unknown>[]; cursor: number } {
    return this.run((ctx) => waits.listWaits(ctx, after));
  }

  getPrefs(): { version: number; prefsEnv: string | null } {
    return this.run((ctx) => prefs.getPrefs(ctx));
  }

  putPrefs(caller: DeviceRow, ifMatch: string | null, body: Uint8Array): { version: number } {
    RelayCore.requireOwner(caller);
    return this.run((ctx) => prefs.putPrefs(ctx, caller.device_id, ifMatch, body));
  }

  // ---- cloud agent --------------------------------------------------------------------------------------

  async enableCloud(caller: DeviceRow, body: z.infer<typeof schemas.cloudEnable>): Promise<void> {
    RelayCore.requireOwner(caller);
    const key = this.ports.config.agentSealKey;
    if (!this.ports.config.cloudAgent || !key)
      return fail('unavailable', 'cloud agent is not enabled on this relay');
    const pub = b64urlDecode(caller.sign_pub);
    const sig = b64urlDecode(body.device.approvalSig);
    const sigValid = !!(
      pub &&
      sig &&
      (await verifyEd25519(pub, utf8(canonicalJsonOf(body.device.approval)), sig))
    );
    const deviceIdOk =
      (await devices.deriveDeviceId(body.device.signPub, body.device.kxPub)) === body.device.deviceId;
    const sealed = await cloud.sealBundle(key, JSON.stringify(body.bundle));
    this.run((ctx) => cloud.enableCloud(ctx, caller, body, { sigValid, deviceIdOk, sealed }));
  }

  disableCloud(caller: DeviceRow, body: z.infer<typeof schemas.cloudDisable>): void {
    RelayCore.requireOwner(caller);
    this.run((ctx) => cloud.disableCloud(ctx, body));
  }

  async cloudStatus(): Promise<Record<string, unknown>> {
    const base = this.run((ctx) => cloud.cloudStatus(ctx));
    // the agent's own word on its state; a failed call reports `failed` rather than failing the status
    const state = await this.ports.agent.state().catch((): AgentRunState => 'failed');
    return { ...base, state };
  }

  // ---- WebSocket ----------------------------------------------------------------------------------------

  hello(): ServerMessage {
    return this.run((ctx) => ({
      t: 'hello' as const,
      serverTime: ctx.now,
      protocol: 1,
      lease: leaseView(getLease(ctx.sql), ctx.now),
      demand: demandOf(ctx.sql, ctx.now),
      viewSeq: viewSeq(ctx.sql),
      eventsCursor: eventsCursor(ctx.sql),
      vaultEpoch: vaultEpoch(ctx.sql),
      pendingRotation: devices.pendingRotation(ctx),
    }));
  }
}
