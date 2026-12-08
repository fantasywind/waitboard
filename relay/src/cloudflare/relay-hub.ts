import { DurableObject } from 'cloudflare:workers';
import { WS_MAX_PAYLOAD } from '../core/constants';
import { RelayError } from '../core/errors';
import { DEFAULT_CONFIG, NOOP_AGENT, NOOP_PUSH } from '../core/ports';
import type { AgentControl, ApnsPush, Clock, PushSender, RelayConfig, Scheduler } from '../core/ports';
import { RelayCore } from '../core/relay';
import { createApp, errorBody } from '../http/app';
import { canonicalPath } from '../http/canonical-path';
import { cloudflareIp, rateLimitKey } from '../http/client-ip';
import { createFetchApnsSender } from './apns-fetch';
import { cloudAgentControl } from './cloud-agent';
import { doSql } from './do-sql';
import { DoFanout } from './do-fanout';
import type { SocketAttachment } from './do-fanout';
import type { Env } from './env';

/** Test-only frozen clock; lives at module level so it survives a simulated eviction of the instance. */
let fixedNowMs: number | null = null;
const clock: Clock = { now: () => fixedNowMs ?? Date.now() };

/** Test-only: config overrides plus recording push and agent ports. Module level so they survive a simulated eviction. */
let testOverrides: Partial<RelayConfig> | null = null;
/** Test-only: drive the real CloudAgent Durable Object instead of the recording agent port. */
let liveAgentForTest = false;
/** Test-only: how many of the next recorded stop calls are lost (they reject). */
let lostStopsForTest = 0;
const testHooks: { agentStarts: number; agentStops: number; pushes: ApnsPush[] } = {
  agentStarts: 0,
  agentStops: 0,
  pushes: [],
};

export function configFromEnv(env: Env): RelayConfig {
  const apnsOn = env.APNS_ENABLED === 'true';
  return {
    ...DEFAULT_CONFIG,
    setupSecret: env.WB_SETUP_SECRET?.trim() || null,
    allowReset: env.WB_ALLOW_RESET !== 'false',
    cloudAgent: env.WB_CLOUD_AGENT === 'on',
    agentSealKey: env.AGENT_SEAL_KEY?.trim() || null,
    apns:
      apnsOn && env.APNS_KEY_P8 && env.APNS_KEY_ID && env.APNS_TEAM_ID && env.APNS_TOPIC
        ? { keyId: env.APNS_KEY_ID, teamId: env.APNS_TEAM_ID, topic: env.APNS_TOPIC, keyP8: env.APNS_KEY_P8 }
        : null,
  };
}

/** One instance per deployment (DESIGN 10.2). All relay state lives in its SQLite storage. */
export class RelayHub extends DurableObject<Env> {
  private core!: RelayCore;
  private app!: ReturnType<typeof createApp>;
  private lastWake: number | null | undefined;

  constructor(ctx: DurableObjectState, env: Env) {
    super(ctx, env);
    ctx.setWebSocketAutoResponse(new WebSocketRequestResponsePair('{"t":"ping"}', '{"t":"pong"}'));
    void ctx.blockConcurrencyWhile(() => {
      this.build();
      return Promise.resolve();
    });
  }

  private build(): void {
    const scheduler: Scheduler = {
      setNextWake: (at) => {
        // setAlarm is a billed storage write; skip it when the value did not change since this instance last set it
        if (at === this.lastWake) return;
        this.lastWake = at;
        const p = at === null ? this.ctx.storage.deleteAlarm() : this.ctx.storage.setAlarm(at);
        p.catch((e: unknown) => console.error('alarm update failed', e));
      },
    };
    const config: RelayConfig = { ...configFromEnv(this.env), ...testOverrides };
    const recording = testOverrides !== null;
    const push: PushSender = recording
      ? {
          send: (p) => {
            testHooks.pushes.push(p);
            return Promise.resolve('ok');
          },
        }
      : config.apns
        ? createFetchApnsSender(config.apns)
        : NOOP_PUSH;
    const live = this.env.AGENT === undefined ? NOOP_AGENT : cloudAgentControl(this.env.AGENT);
    const agent: AgentControl =
      recording && !liveAgentForTest
        ? {
            ...NOOP_AGENT,
            start: () => {
              testHooks.agentStarts++;
              return Promise.resolve();
            },
            stop: () => {
              testHooks.agentStops++;
              if (lostStopsForTest > 0) {
                lostStopsForTest--;
                return Promise.reject(new Error('stop call lost (test)'));
              }
              return Promise.resolve();
            },
          }
        : live;
    this.lastWake = undefined;
    this.core = new RelayCore({
      sql: doSql(this.ctx.storage),
      clock,
      scheduler,
      fanout: new DoFanout(this.ctx),
      push,
      agent,
      background: {
        run: (p) => this.ctx.waitUntil(p.catch((e: unknown) => console.error('background task failed', e))),
      },
      config,
    });
    this.core.init();
    this.app = createApp(this.core, { resolveIp: cloudflareIp });
  }

  override async fetch(request: Request): Promise<Response> {
    const url = new URL(request.url);
    if (url.pathname === '/v1/ws' && request.headers.get('upgrade')?.toLowerCase() === 'websocket') {
      return this.upgrade(request, url);
    }
    return this.app.fetch(request, {});
  }

  private async upgrade(request: Request, url: URL): Promise<Response> {
    try {
      const device = await this.core.authenticateEmpty({
        method: 'GET',
        path: canonicalPath(url),
        header: (name) => request.headers.get(name),
        ip: rateLimitKey(
          cloudflareIp({ header: (n) => request.headers.get(n) ?? undefined, socketIp: null }),
        ),
      });
      if (!this.core.isActive(device.device_id)) throw new RelayError('revoked', 'device was revoked');
      const pair = new WebSocketPair();
      const [client, server] = [pair[0], pair[1]];
      this.ctx.acceptWebSocket(server, [device.device_id]);
      const attachment: SocketAttachment = {
        deviceId: device.device_id,
        kind: device.kind,
        connectedAt: clock.now(),
      };
      server.serializeAttachment(attachment);
      server.send(JSON.stringify(this.core.hello()));
      return new Response(null, { status: 101, webSocket: client });
    } catch (e) {
      const err = e instanceof RelayError ? e : new RelayError('internal', 'internal error');
      return Response.json(errorBody(err, clock.now()), { status: err.status });
    }
  }

  override alarm(): void {
    this.lastWake = undefined;
    this.core.onWake();
  }

  override webSocketMessage(ws: WebSocket, message: string | ArrayBuffer): void {
    // pings are answered by the auto-response without waking the object; everything else is a protocol error
    if (message === '{"t":"ping"}') return;
    // workerd delivers up to 1 MiB; the Node adapter refuses larger frames before they are buffered
    const size = typeof message === 'string' ? message.length : message.byteLength;
    if (size > WS_MAX_PAYLOAD) ws.close(1009, 'message too big');
    else ws.close(4400, 'only ping is accepted');
  }

  override webSocketClose(ws: WebSocket, code: number): void {
    try {
      ws.close(code >= 1000 && code < 5000 && code !== 1005 && code !== 1006 ? code : 1000, 'closed');
    } catch {
      // already closed
    }
  }

  override webSocketError(ws: WebSocket): void {
    try {
      ws.close(1011, 'error');
    } catch {
      // already closed
    }
  }

  // ---- test hooks (used by test/workers only) ------------------------------------------------------------

  /** Freezes the relay clock at `ms` (server time), or restores the real clock with null. */
  setClockForTest(ms: number | null): void {
    fixedNowMs = ms;
  }

  /**
   * Erases all storage (including the alarm) and rebuilds from scratch, giving each test a clean relay. `overrides`
   * replace configuration values and switch push and agent control to recorders (see testStats).
   */
  async resetForTest(overrides: Partial<RelayConfig> = {}, liveAgent = false): Promise<void> {
    testOverrides = overrides;
    liveAgentForTest = liveAgent;
    testHooks.agentStarts = 0;
    testHooks.agentStops = 0;
    lostStopsForTest = 0;
    testHooks.pushes = [];
    await this.ctx.storage.deleteAll();
    this.build();
  }

  /** Switches between the real CloudAgent and the recording agent port without touching storage (a lost stop call, for instance). */
  setLiveAgentForTest(live: boolean): void {
    liveAgentForTest = live;
    this.build();
  }

  /** The next `n` recorded stop calls are lost. */
  loseStopsForTest(n: number): void {
    lostStopsForTest = n;
  }

  /** Deletes every device row, as a reset does, without telling the cloud agent. */
  forgetDevicesForTest(): void {
    this.ctx.storage.sql.exec('DELETE FROM devices');
  }

  /** Cloud agent starts and pushes recorded since resetForTest. */
  testStats(): { agentStarts: number; agentStops: number; pushes: ApnsPush[] } {
    return {
      agentStarts: testHooks.agentStarts,
      agentStops: testHooks.agentStops,
      pushes: [...testHooks.pushes],
    };
  }
}
