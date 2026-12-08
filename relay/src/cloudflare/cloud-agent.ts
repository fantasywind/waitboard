// The cloud agent (DESIGN engine 6, relay 8.3): the shared `AgentRuntime` in its own Durable Object, one alarm per step. It replaces the
// Containers design. `RelayHub` starts and stops it through `AgentControl`; it talks back to the hub as an ordinary device, with the same signed
// requests, over the hub's stub.
//
// Storage (the DO's SQLite): `ca_sealed` holds the bundle and every key-store item AES-256-GCM sealed under the Worker secret `AGENT_SEAL_KEY`
// (nothing secret is ever written in the clear); `ca_state` holds the schedule; the history tables and the engine checkpoint are the portable
// `SqlHistory`. The GitHub token is in the bundle only. The engine never sees it: the `http` port attaches it.
//
// Lifecycle: `start(bundle)` stores the bundle and sets the alarm. Each alarm runs one `AgentRuntime.tick()` and sets the next one (10 s while
// holding the lease, 15 s otherwise). When another device holds the lease for LINGER_MS, or the holder has had nothing to watch for IDLE_MS,
// the agent releases with a handoff, deletes its alarm and goes OFF with its keys kept (`idle stop`). `stop()` is the destructive one
// (disable, revoke, reset): release best-effort, delete the alarm, `deleteAll()`.
import { DurableObject } from 'cloudflare:workers';
import { AgentRuntime, SqlHistory, githubHttp, wireCodec, zoneOffsetMinutes } from '@waitboard/agent';
import type { HistoryDb, Row, RuntimeSnapshot, SqlValue as HistorySqlValue } from '@waitboard/agent';
import { createEngine } from '@waitboard/engine';
import type { Engine, HostPorts } from '@waitboard/engine';
import {
  base64urlDecode,
  identityFrom,
  loadIdentity,
  loggable,
  logSafe,
  saveIdentity,
} from '@waitboard/relay-crypto';
import type { HttpReply, HttpRequest, HttpTransport, KeyStore } from '@waitboard/relay-crypto';
import type { AgentControl, AgentRunState, Sql } from '../core/ports';
import { enrollFromRelay, restoreEnrollment } from './cloud-enroll';
import { doSql } from './do-sql';
import { githubApiOf } from './github-api';
import type { Env } from './env';
import type { RelayHub } from './relay-hub';
import { SEALED_TABLE_SQL, SealedKeyStore, open, seal, sealKeyOf } from './sealed-store';

export const LINGER_MS = 60_000;
export const IDLE_MS = 30 * 60_000;
export const ALARM_HOLDER_MS = 10_000;
export const ALARM_FOLLOWER_MS = 15_000;
/** Retries of a failed start: 1, 5 and 15 minutes, then the agent stays off until the relay starts it again (relay 8.3). */
export const START_RETRY_MS: readonly number[] = [60_000, 300_000, 900_000];
const IDLE_INTERVAL_MS = 60_000;
const SHUTDOWN_BUDGET_MS = 3_000;

/** Test-only frozen clock; module level so it survives a simulated eviction. */
let fixedNowMs: number | null = null;
const wallNow = (): number => fixedNowMs ?? Date.now();

interface Bundle {
  readonly deviceId: string;
  readonly signPriv: string;
  readonly kxPriv: string;
  readonly githubToken: string;
}

const isBundle = (v: unknown): v is Bundle => {
  if (typeof v !== 'object' || v === null) return false;
  const o = v as Record<string, unknown>;
  return ['deviceId', 'signPriv', 'kxPriv', 'githubToken'].every(
    (k) => typeof o[k] === 'string' && o[k] !== '',
  );
};

/** What a running agent holds in memory; rebuilt after an eviction from storage. */
interface Host {
  /** Built by this step (the instance was evicted or never ran): the lease client has not connected yet. */
  cold: boolean;
  readonly runtime: AgentRuntime;
  readonly engine: Engine;
  readonly deviceId: string;
}

const lowerHeaders = (h: Headers): Readonly<Record<string, string>> =>
  Object.fromEntries([...h].map(([k, v]) => [k.toLowerCase(), v]));

/** The `RelayHub` stub as the transport of the signed relay client: same requests as any device, no public hop. */
const hubTransport =
  (hub: () => DurableObjectStub<RelayHub>, alive: () => boolean, onRevoked: () => void): HttpTransport =>
  async (req: HttpRequest): Promise<HttpReply> => {
    if (!alive()) throw new Error('stopped');
    const res = await hub().fetch(
      new Request(req.url, {
        method: req.method,
        headers: { ...req.headers },
        ...(req.body === null ? {} : { body: req.body }),
      }),
    );
    const body = new Uint8Array(await res.arrayBuffer());
    if (res.status === 401 || res.status === 403) {
      // the relay says this device was revoked or no longer exists (a reset deletes the rows): whoever did it also asked us to stop, but a lost
      // call must not leave an agent running with its keys
      try {
        const parsed: unknown = JSON.parse(new TextDecoder().decode(body));
        const code = (parsed as { error?: { code?: unknown } }).error?.code;
        if (code === 'revoked' || code === 'unknown_device') onRevoked();
      } catch {
        // not an error body
      }
    }
    return { status: res.status, headers: lowerHeaders(res.headers), body };
  };

const historyDb = (sql: Sql): HistoryDb => ({
  exec: (text) => {
    sql.run(text);
  },
  all: (text, ...binds: HistorySqlValue[]) => sql.all<Row>(text, ...binds),
  run: (text, ...binds: HistorySqlValue[]) => {
    sql.run(text, ...binds);
  },
  tx: (fn) => sql.tx(fn),
});

export class CloudAgent extends DurableObject<Env> {
  private readonly sql: Sql;
  private schemaReady = false;
  private host: Host | null = null;
  private inflight: Promise<void> | null = null;
  /** Bumped by every stop: an alarm that began earlier neither writes nor reschedules. */
  private generation = 0;
  private dying = false;
  /** The relay answered `revoked` to this device during the step in flight. */
  private revoked = false;
  private lastMono = 0;
  /** The wall and performance readings of the last `monotonic()` call (null: none yet in this instance). */
  private last: { readonly wall: number; readonly perf: number } | null = null;
  /** Test-only: throw once after the next step, as a crash between the step and the next alarm would. */
  private crashAfterStep = false;

  constructor(ctx: DurableObjectState, env: Env) {
    super(ctx, env);
    this.sql = doSql(ctx.storage);
  }

  // ---- AgentControl (called by RelayHub) -------------------------------------------------------------------

  /** `bundle` is the unsealed `{deviceId, signPriv, kxPriv, githubToken}` JSON; it is sealed again here before anything is written. */
  async start(bundle: string): Promise<void> {
    const key = this.sealKey();
    let parsed: unknown;
    try {
      parsed = JSON.parse(bundle);
    } catch {
      throw new Error('the agent bundle is not JSON');
    }
    if (!isBundle(parsed)) throw new Error('the agent bundle is incomplete');
    this.ensureSchema();
    const store = new SealedKeyStore(this.sql, key);
    const stored = this.readBundle(key);
    if (stored !== null && stored.deviceId !== parsed.deviceId) await this.wipe(false);
    this.ensureSchema();
    const sign = base64urlDecode(parsed.signPriv);
    const kx = base64urlDecode(parsed.kxPriv);
    if (sign === null || kx === null || sign.length !== 32 || kx.length !== 32)
      throw new Error('the agent bundle has unreadable keys');
    const identity = identityFrom(sign, kx);
    if (identity.deviceId !== parsed.deviceId) throw new Error('the bundle id does not match its keys');
    if (loadIdentity(store) === null) saveIdentity(store, identity);
    this.sql.run(
      'INSERT OR REPLACE INTO ca_sealed (name, sealed) VALUES (?, ?)',
      'bundle',
      seal(key, 'bundle', new TextEncoder().encode(bundle)),
    );
    this.revoked = false;
    this.crashAfterStep = false;
    this.setState('phase', 'on');
    this.setState('failures', '0');
    this.setState('linger_since', null);
    this.setState('idle_since', null);
    this.setState('last_error', null);
    const next = await this.ctx.storage.getAlarm();
    if (next === null) await this.ctx.storage.setAlarm(wallNow());
  }

  /** Disable, revoke or reset: release if it still can, then no alarm and no data left. */
  async stop(): Promise<void> {
    await this.wipe(true);
  }

  state(): Promise<AgentRunState> {
    this.ensureSchema();
    if (this.sql.all('SELECT 1 FROM ca_sealed WHERE name = ?', 'bundle').length === 0)
      return Promise.resolve('off');
    const phase = this.getState('phase');
    if (phase === 'failed') return Promise.resolve('failed');
    if (phase !== 'on') return Promise.resolve('off');
    if (this.getState('config_ready') !== '1') return Promise.resolve('starting');
    return Promise.resolve(this.getState('linger_since') === null ? 'running' : 'linger');
  }

  // ---- alarm ---------------------------------------------------------------------------------------------------

  override async alarm(): Promise<void> {
    const key = this.sealKeyOrNull();
    if (key === null) return;
    this.ensureSchema();
    // a revoked or disabled agent has no bundle (wiped) and no phase: nothing runs and nothing is rescheduled
    if (this.getState('phase') !== 'on' || this.readBundle(key) === null) return;
    const gen = this.generation;
    const step = this.step(key, gen);
    this.inflight = step.then(
      () => undefined,
      () => undefined,
    );
    try {
      await step;
    } finally {
      this.inflight = null;
    }
  }

  private async step(key: Uint8Array, gen: number): Promise<void> {
    const bundle = this.readBundle(key);
    if (bundle === null) return;
    let delay: number;
    try {
      const host = this.host ?? (await this.open(key, bundle));
      if (gen !== this.generation) return;
      this.host = host;
      await host.runtime.tick();
      // a lease client that has just connected acquires on its next tick: do it now, the next alarm may be a fresh instance again
      if (host.cold && host.runtime.status.state === 'follower' && !this.revoked) await host.runtime.tick();
      host.cold = false;
      if (gen !== this.generation) return;
      // a lease client that the relay refused stops in `standalone` and never leaves it: the same as being told it is revoked
      if (host.runtime.status.state === 'standalone') this.revoked = true;
      if (this.revoked) {
        // revoked at the relay but never told to stop (or told and the call was lost): no further request, no data, no alarm
        this.revoked = false;
        await this.wipe(false, true);
        return;
      }
      delay = await this.afterTick(host);
      // after afterTick, which may release the lease: a snapshot is never written for a lease that was just given up
      if (delay >= 0 && gen === this.generation)
        this.setState('runtime', JSON.stringify(host.runtime.snapshot()));
      this.setState('failures', '0');
    } catch (e) {
      if (gen !== this.generation) return;
      delay = this.failed(e);
    }
    if (this.crashAfterStep) {
      this.crashAfterStep = false;
      throw new Error('crash after step (test)');
    }
    if (gen !== this.generation || delay < 0) return;
    await this.ctx.storage.setAlarm(wallNow() + delay);
  }

  /** Records a failed start or step and returns the delay before the next try, or -1 when the agent gives up (stays off until started again). */
  private failed(e: unknown): number {
    this.host = null;
    const n = Number(this.getState('failures') ?? '0');
    const text = logSafe(loggable(e) === '' ? String(e) : loggable(e));
    this.setState('last_error', text);
    console.error(`cloud agent step failed (${n + 1}): ${text}`);
    if (n >= START_RETRY_MS.length) {
      this.setState('phase', 'failed');
      return -1;
    }
    this.setState('failures', String(n + 1));
    return START_RETRY_MS[n] ?? 900_000;
  }

  /** The idle stop, and the next alarm's delay (-1: stopped, no alarm). */
  private async afterTick(host: Host): Promise<number> {
    const status = host.runtime.status;
    const now = wallNow();
    const own = status.state === 'holder' || status.state === 'yielding';
    // another device holds the lease: stay LINGER_MS (a glance at the phone should not cost a restart), then go off
    const other = !own && status.holder !== null && status.holder !== host.deviceId;
    const since = this.numState('linger_since');
    if (other) {
      this.setState('linger_since', String(since ?? now));
      if (since !== null && now - since >= LINGER_MS) return this.idleStop(host);
    } else this.setState('linger_since', null);
    // the holder has nothing to watch for: the engine is on its idle interval and nobody looks (a viewer or a wait makes it active)
    const idle = status.state === 'holder' && host.engine.nextIntervalMs() >= IDLE_INTERVAL_MS;
    const idleSince = this.numState('idle_since');
    if (idle) {
      this.setState('idle_since', String(idleSince ?? now));
      if (idleSince !== null && now - idleSince >= IDLE_MS) return this.idleStop(host);
    } else this.setState('idle_since', null);
    return own ? ALARM_HOLDER_MS : ALARM_FOLLOWER_MS;
  }

  /** Release with a handoff, drop the alarm and the in-memory host; keys and history stay (a warm start next time). */
  private async idleStop(host: Host): Promise<number> {
    // forget the held lease before giving it up: a kill in between must not leave a snapshot that resumes it
    this.setState('runtime', null);
    await this.release(host);
    this.host = null;
    this.setState('phase', 'idle');
    this.setState('linger_since', null);
    this.setState('idle_since', null);
    await this.ctx.storage.deleteAlarm();
    return -1;
  }

  private async release(host: Host): Promise<void> {
    await Promise.race([
      host.runtime.lease.releaseNow('idle').catch(() => undefined),
      new Promise<void>((resolve) => setTimeout(resolve, SHUTDOWN_BUDGET_MS)),
    ]);
  }

  // ---- building the runtime --------------------------------------------------------------------------------------

  private async open(key: Uint8Array, bundle: Bundle): Promise<Host> {
    const store: KeyStore = new SealedKeyStore(this.sql, key);
    const gen = this.generation;
    const transport = hubTransport(
      () => this.env.RELAY.getByName('relay-v1'),
      () => !this.dying && gen === this.generation,
      () => {
        this.revoked = true;
      },
    );
    const sessionOptions = { codec: wireCodec, now: wallNow };
    const identity = loadIdentity(store);
    if (identity === null || identity.deviceId !== bundle.deviceId)
      throw new Error('the stored identity is missing');
    const restored = restoreEnrollment(store, transport, wallNow, sessionOptions);
    const session =
      restored !== null
        ? restored.session
        : (await enrollFromRelay(store, identity, transport, wallNow, sessionOptions)).session;
    this.setState('config_ready', '1');
    const history = new SqlHistory(historyDb(this.sql));
    const token = bundle.githubToken;
    const ports: HostPorts = {
      http: githubHttp(
        () => (this.dying ? null : token),
        (url, init) => {
          if (this.dying) return Promise.reject(new Error('stopped'));
          // workerd has no `cache` option and no HTTP cache of its own for a plain fetch; a 304 reaches the engine as it is
          const { cache: _cache, ...rest } = init;
          return fetch(url, rest);
        },
      ),
      clock: { now: wallNow, monotonic: () => this.monotonic() },
      scheduler: { wakeAt: () => undefined },
      kv: history,
      series: history,
      log: {
        log: (level, event, fields) => {
          if (level === 'debug') return;
          const rest = Object.entries(fields ?? {}).map(
            ([k, v]) => ` ${k}=${typeof v === 'string' ? logSafe(v) : String(v)}`,
          );
          console.log(`engine ${level} ${event}${rest.join('')}`);
        },
      },
      emit: { emit: () => undefined },
      tokens: { available: () => Promise.resolve(true), refresh: () => Promise.resolve(false) },
      zones: { offsetMinutes: zoneOffsetMinutes },
    };
    const engine = await createEngine(ports, {
      githubAPI: githubApiOf(this.env),
      mode: 'follower',
      checkpoint: 'everyRound',
    });
    const runtime = new AgentRuntime({
      session,
      engine,
      kind: 'agent-cf',
      clock: ports.clock,
      delay: (ms) => new Promise<void>((resolve) => setTimeout(resolve, ms)),
      log: (line) => console.log(line),
      // the number of the view about to go out is written first: a kill between the publish and the end of the step must not reuse it
      beforePublish: (next) => {
        if (!this.dying && gen === this.generation) this.setState('runtime', JSON.stringify(next));
      },
    });
    runtime.start();
    // an evicted instance carries on where the last one stopped: cursors, timers and a lease that can still be renewed
    const saved = this.getState('runtime');
    if (saved !== null) {
      try {
        await runtime.restore(JSON.parse(saved) as RuntimeSnapshot);
      } catch {
        // an unreadable snapshot is a cold start
      }
    }
    return { runtime, engine, deviceId: bundle.deviceId, cold: true };
  }

  /**
   * The lease runs on this clock (requirement 16). workerd's wall clock only moves when the isolate does I/O, and an alarm starts with a fresh
   * reading, so the wall clock is what keeps counting between alarms; it is never allowed to go backwards.
   */
  private monotonic(): number {
    const wall = wallNow();
    const perf = performance.now();
    const last = this.last;
    this.last = { wall, perf };
    if (last === null) this.lastMono = Math.max(this.lastMono, wall);
    // the wall clock moving forward is what keeps counting between alarms; a step back (NTP, a bad clock) must not stall the fence, so the
    // time this instance has been alive (performance.now) stands in for it
    else this.lastMono += wall >= last.wall ? wall - last.wall : Math.max(0, perf - last.perf);
    return this.lastMono;
  }

  // ---- storage -----------------------------------------------------------------------------------------------------

  private sealKeyOrNull(): Uint8Array | null {
    return sealKeyOf(this.env.AGENT_SEAL_KEY);
  }

  private sealKey(): Uint8Array {
    const key = this.sealKeyOrNull();
    if (key === null) throw new Error('AGENT_SEAL_KEY is missing or is not 32 bytes of base64');
    return key;
  }

  private ensureSchema(): void {
    if (this.schemaReady) return;
    this.sql.run(SEALED_TABLE_SQL);
    this.sql.run('CREATE TABLE IF NOT EXISTS ca_state (k TEXT PRIMARY KEY, v TEXT)');
    this.schemaReady = true;
  }

  private readBundle(key: Uint8Array): Bundle | null {
    const row = this.sql.all<{ sealed: Uint8Array }>(
      'SELECT sealed FROM ca_sealed WHERE name = ?',
      'bundle',
    )[0];
    if (row === undefined) return null;
    const plain = open(key, 'bundle', row.sealed);
    if (plain === null) return null;
    try {
      const v: unknown = JSON.parse(new TextDecoder().decode(plain));
      return isBundle(v) ? v : null;
    } catch {
      return null;
    }
  }

  private getState(k: string): string | null {
    return this.sql.all<{ v: string | null }>('SELECT v FROM ca_state WHERE k = ?', k)[0]?.v ?? null;
  }

  private numState(k: string): number | null {
    const v = this.getState(k);
    return v === null ? null : Number(v);
  }

  private setState(k: string, v: string | null): void {
    this.sql.run('INSERT OR REPLACE INTO ca_state (k, v) VALUES (?, ?)', k, v);
  }

  /** The destructive stop. `release`: try to hand the lease over first (not for a changed bundle, which belongs to another device). */
  private async wipe(release: boolean, fromStep = false): Promise<void> {
    this.generation++;
    this.dying = true;
    try {
      const host = this.host;
      this.host = null;
      // the step in flight sees the new generation and the closed ports and ends quickly; nothing writes after the wipe below
      // (a wipe that comes from the step itself must not wait for itself)
      if (!fromStep) await this.inflight;
      if (release && host !== null) {
        // the relay may refuse a revoked device; whatever it answers, the wipe goes on
        await Promise.race([
          host.runtime.shutdown().catch(() => undefined),
          new Promise<void>((resolve) => setTimeout(resolve, SHUTDOWN_BUDGET_MS)),
        ]);
      }
      await this.ctx.storage.deleteAlarm();
      await this.ctx.storage.deleteAll();
      this.schemaReady = false;
    } finally {
      this.dying = false;
    }
  }

  // ---- test hooks (used by test/workers only) ------------------------------------------------------------------------

  setClockForTest(ms: number | null): void {
    fixedNowMs = ms;
    this.lastMono = 0;
    this.last = null;
  }

  /** Drops the in-memory host as an eviction would; storage is untouched. */
  forgetHostForTest(): void {
    this.host = null;
    this.schemaReady = false;
    this.lastMono = 0;
    this.last = null;
  }

  /** Moves the frozen wall clock to `ms` without resetting the monotonic clock (a clock that steps back inside one instance). */
  stepClockForTest(ms: number): void {
    fixedNowMs = ms;
  }

  monotonicForTest(): number {
    return this.monotonic();
  }

  crashAfterNextStepForTest(): void {
    this.crashAfterStep = true;
  }

  /** The raw rows of `ca_sealed`, the way they sit on disk. */
  sealedRowsForTest(): { name: string; sealed: Uint8Array }[] {
    this.ensureSchema();
    return this.sql.all<{ name: string; sealed: Uint8Array }>(
      'SELECT name, sealed FROM ca_sealed ORDER BY name',
    );
  }

  /** Every table's rows as text, to look for plaintext in. */
  async dumpForTest(): Promise<string> {
    const tables = this.sql.all<{ name: string }>(
      "SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE '_cf_%'",
    );
    const out: string[] = [];
    for (const t of tables) {
      for (const row of this.sql.all<Record<string, unknown>>(`SELECT * FROM ${t.name}`)) {
        out.push(
          JSON.stringify(row, (_k, v: unknown) =>
            v instanceof Uint8Array ? `bytes:${[...v].map((b) => String.fromCharCode(b)).join('')}` : v,
          ),
        );
      }
    }
    return out.join('\n');
  }

  /** The schedule: alarm time, phase, step counters. */
  async scheduleForTest(): Promise<{
    alarm: number | null;
    phase: string | null;
    lingerSince: number | null;
    failures: number;
  }> {
    this.ensureSchema();
    return {
      alarm: await this.ctx.storage.getAlarm(),
      phase: this.getState('phase'),
      lingerSince: this.numState('linger_since'),
      failures: Number(this.getState('failures') ?? '0'),
    };
  }
}

/** `AgentControl` over the `CloudAgent` Durable Object (the instance is `getByName("agent")`). */
export function cloudAgentControl(ns: DurableObjectNamespace<CloudAgent>): AgentControl {
  const stub = (): DurableObjectStub<CloudAgent> => ns.getByName('agent');
  return {
    start: (bundle) => stub().start(bundle),
    stop: () => stub().stop(),
    state: () => stub().state(),
  };
}
