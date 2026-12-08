import { readFileSync } from 'node:fs';
import { mkdirSync } from 'node:fs';
import type { Server as HttpServer, IncomingMessage } from 'node:http';
import type { Duplex } from 'node:stream';
import { serve } from '@hono/node-server';
import { WebSocketServer } from 'ws';
import { WS_MAX_PAYLOAD } from '../core/constants';
import { RelayError } from '../core/errors';
import { ApnsSender } from '../core/apns';
import { Http2Transport } from './apns-http2';
import { DEFAULT_CONFIG, INLINE_BACKGROUND, NOOP_AGENT, NOOP_PUSH } from '../core/ports';
import type { AgentControl, Clock, Ports, PushSender, RelayConfig } from '../core/ports';
import { RelayCore } from '../core/relay';
import { setupSecretProblem } from '../core/secret';
import { createApp, errorBody } from '../http/app';
import { canonicalTarget } from '../http/canonical-path';
import { rateLimitKey, socketOnly, trustedProxyResolver } from '../http/client-ip';
import { WsFanout } from './fanout';
import { TimerScheduler } from './scheduler';
import { openSqlite } from './sqlite';

export interface NodeRelayOptions {
  config?: Partial<RelayConfig>;
  /** SQLite file path; ":memory:" for tests */
  dbPath?: string;
  clock?: Clock;
  push?: PushSender;
  agent?: AgentControl;
  /** addresses or IPv4 CIDRs of proxies whose x-forwarded-for may be believed (TRUST_PROXY) */
  trustProxy?: string[];
}

export interface NodeRelay {
  core: RelayCore;
  app: ReturnType<typeof createApp>;
  fanout: WsFanout;
  scheduler: TimerScheduler;
  attach(server: HttpServer): void;
  close(): void;
}

export function createNodeRelay(opts: NodeRelayOptions = {}): NodeRelay {
  const db = openSqlite(opts.dbPath ?? ':memory:');
  const fanout = new WsFanout();
  const clock: Clock = opts.clock ?? { now: () => Date.now() };
  let core: RelayCore | null = null;
  const scheduler = new TimerScheduler(
    () => core?.onWake(),
    () => clock.now(),
  );
  const config: RelayConfig = { ...DEFAULT_CONFIG, ...opts.config };
  const http2 = !opts.push && config.apns ? new Http2Transport() : null;
  const ports: Ports = {
    sql: db.sql,
    clock,
    scheduler,
    fanout,
    push: opts.push ?? (http2 && config.apns ? new ApnsSender(config.apns, http2) : NOOP_PUSH),
    agent: opts.agent ?? NOOP_AGENT,
    background: INLINE_BACKGROUND,
    config,
  };
  core = new RelayCore(ports);
  core.init();
  const relay = core;
  const resolveIp = opts.trustProxy?.length ? trustedProxyResolver(opts.trustProxy) : socketOnly;
  const app = createApp(relay, { resolveIp });
  const wss = new WebSocketServer({ noServer: true, maxPayload: WS_MAX_PAYLOAD });

  const reject = (socket: Duplex, e: RelayError): void => {
    const body = JSON.stringify(errorBody(e, clock.now()));
    socket.write(
      `HTTP/1.1 ${e.status} ${e.code}\r\ncontent-type: application/json\r\nconnection: close\r\ncontent-length: ${Buffer.byteLength(body)}\r\n\r\n${body}`,
    );
    socket.destroy();
  };

  const onUpgrade = (req: IncomingMessage, socket: Duplex, head: Buffer): void => {
    // the signed path is the canonical form, exactly as for plain HTTP requests (DESIGN 2.4)
    const target = canonicalTarget(req.url ?? '');
    if (target === null || (target !== '/v1/ws' && !target.startsWith('/v1/ws?'))) {
      reject(socket, new RelayError('not_found', 'no such endpoint'));
      return;
    }
    relay
      .authenticateEmpty({
        method: 'GET',
        path: target,
        header: (name) => {
          const v = req.headers[name.toLowerCase()];
          return Array.isArray(v) ? (v[0] ?? null) : (v ?? null);
        },
        ip: rateLimitKey(
          resolveIp({
            header: (n) => {
              const v = req.headers[n.toLowerCase()];
              return Array.isArray(v) ? v[0] : v;
            },
            socketIp: req.socket.remoteAddress ?? null,
          }),
        ),
      })
      .then((device) => {
        wss.handleUpgrade(req, socket, head, (ws) => {
          // the device may have been revoked while the upgrade was in flight; its close would already have passed
          if (!relay.isActive(device.device_id)) {
            ws.close(4401, 'revoked');
            return;
          }
          fanout.add(device.device_id, ws);
          ws.on('message', (data, isBinary) => {
            if (!isBinary && data.toString() === '{"t":"ping"}') ws.send('{"t":"pong"}');
            else ws.close(4400, 'only ping is accepted');
          });
          ws.on('close', () => fanout.remove(device.device_id, ws));
          ws.on('error', () => fanout.remove(device.device_id, ws));
          ws.send(JSON.stringify(relay.hello()));
        });
      })
      .catch((e: unknown) =>
        reject(socket, e instanceof RelayError ? e : new RelayError('internal', 'internal error')),
      );
  };

  return {
    core: relay,
    app,
    fanout,
    scheduler,
    attach: (server) => server.on('upgrade', onUpgrade),
    close: () => {
      scheduler.stop();
      http2?.close();
      fanout.closeAll(1001);
      wss.close();
      db.close();
    },
  };
}

const readSecret = (name: string): string | null => {
  const file = process.env[`${name}_FILE`];
  if (file) return readFileSync(file, 'utf8').trim();
  return process.env[name]?.trim() || null;
};

export function configFromEnv(): Partial<RelayConfig> {
  const apnsOn = process.env.APNS_ENABLED === 'true';
  const keyId = process.env.APNS_KEY_ID;
  const teamId = process.env.APNS_TEAM_ID;
  const topic = process.env.APNS_TOPIC;
  const keyP8 = readSecret('APNS_KEY_P8');
  return {
    setupSecret: readSecret('WB_SETUP_SECRET'),
    allowReset: process.env.WB_ALLOW_RESET !== 'false',
    cloudAgent: process.env.WB_CLOUD_AGENT === 'on',
    agentSealKey: readSecret('AGENT_SEAL_KEY'),
    apns: apnsOn && keyId && teamId && topic && keyP8 ? { keyId, teamId, topic, keyP8 } : null,
  };
}

export function main(): void {
  const dataDir = process.env.WB_DATA_DIR ?? '/data';
  mkdirSync(dataDir, { recursive: true });
  const port = Number(process.env.PORT ?? 8080);
  const config = configFromEnv();
  if (!config.setupSecret)
    console.warn('WB_SETUP_SECRET is not set: /v1/setup will answer 503 until it is configured');
  const weak = config.setupSecret ? setupSecretProblem(config.setupSecret) : null;
  if (weak) {
    console.error(`WB_SETUP_SECRET refused: ${weak}`);
    process.exit(1);
  }
  const trustProxy = (process.env.TRUST_PROXY ?? '')
    .split(',')
    .map((s) => s.trim())
    .filter(Boolean);
  const relay = createNodeRelay({ config, dbPath: `${dataDir}/relay.sqlite`, trustProxy });
  const server = serve({ fetch: relay.app.fetch, port, hostname: process.env.HOST ?? '0.0.0.0' }, (info) => {
    console.log(`waitboard-relay listening on ${info.address}:${info.port}`);
  });
  relay.attach(server as HttpServer);
  const stop = (): void => {
    relay.close();
    server.close(() => process.exit(0));
    setTimeout(() => process.exit(0), 2000).unref();
  };
  process.on('SIGTERM', stop);
  process.on('SIGINT', stop);
}

if (process.argv[1] && import.meta.url === new URL(`file://${process.argv[1]}`).href) main();
