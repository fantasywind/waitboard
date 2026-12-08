// The Node host of `AgentRuntime`: opens the data directory, pairs or restores the enrollment, wires the engine to `fetch`, `node:sqlite` and the
// token file, and runs the loop until SIGTERM or SIGINT. The four commands (`run`, `pair`, `leave`, `status`) live here; `cli.ts` only picks one.
import { join } from 'node:path';
import { mkdirSync } from 'node:fs';
import {
  identityOf,
  join as joinRelay,
  logSafe,
  loggable,
  parsePairingLink,
  restore,
  RelayHttpClient,
  type RelaySession,
  type DeviceIdentity,
  type EnrolledDevice,
  type KeyStore,
} from '@waitboard/relay-crypto';
import { createEngine, type Engine, type HostPorts, type LogPort } from '@waitboard/engine';
import { AgentRuntime, type RuntimeStatus } from '../runtime/runtime';
import { wireCodec } from '../runtime/wire';
import { sleepAwareMonotonic, zoneOffsetMinutes } from './clock';
import type { AgentConfig } from './config';
import { FileKeyStore } from './fileKeyStore';
import { githubHttp, relayTransport } from './fetchTransport';
import { SqliteHistory } from './history';
import { leaveRelay } from './leave';
import { describeStatus, statusFile, writeStatus } from './status';
import { patTokens, tokenConditions, type Env } from './tokens';

export const EXIT = { ok: 0, failure: 1, notPaired: 2, usage: 64 } as const;

/** The loop stops within this long of SIGTERM even when the relay does not answer (the handoff itself has 3 s). */
export const SHUTDOWN_CAP_MS = 5_000;

export type Logger = (line: string) => void;

/** `2026-12-06T08:00:00Z message` on stderr, as the Swift agent logs. */
export const stderrLogger: Logger = (line) => {
  process.stderr.write(`${new Date().toISOString().replace(/\.\d{3}Z$/, 'Z')} ${line}\n`);
};

export const errorText = (e: unknown): string => {
  const t = loggable(e);
  return t === '' ? logSafe(String(e)) : t;
};

export function openStore(c: AgentConfig): FileKeyStore {
  mkdirSync(c.dataDir, { recursive: true, mode: 0o700 });
  const store = new FileKeyStore(join(c.dataDir, 'identity.json'));
  store.secureDirectory(); // an existing directory keeps whatever mode it had otherwise
  return store;
}

const client = (url: string, identity: DeviceIdentity): RelayHttpClient =>
  new RelayHttpClient(url, identity, relayTransport());

/** The session of a stored enrollment (a trust or receiver record that cannot be used throws: the agent must not start). */
export function sessionOf(
  store: KeyStore,
): { readonly session: RelaySession; readonly client: RelayHttpClient } | null {
  const made: { client?: RelayHttpClient } = {};
  const r = restore(store, {
    connect: (url, identity) => (made.client = client(url, identity)),
    sessionOptions: { codec: wireCodec },
  });
  if (r === null || made.client === undefined) return null;
  return { session: r.session, client: made.client };
}

export async function pair(
  c: AgentConfig,
  linkText: string,
  store: KeyStore,
  log: Logger,
): Promise<EnrolledDevice> {
  const link = parsePairingLink(linkText, c.allowHttpHosts);
  log(
    `pairing with ${link.relayURL} (approve this agent on an owner device within 5 minutes; fingerprint ${identityOf(store).fingerprint})`,
  );
  return joinRelay({
    link,
    kind: c.kind,
    meta: { name: c.name, model: c.kind === 'agent-vm' ? 'waitboard-agent' : 'simulated' },
    store,
    connect: client,
    allowHttpHosts: c.allowHttpHosts,
    sessionOptions: { codec: wireCodec },
    sleep: (ms) => new Promise<void>((resolve) => setTimeout(resolve, ms)),
  });
}

function logPort(c: AgentConfig, log: Logger): LogPort {
  return {
    log: (level, event, fields) => {
      if (level === 'debug' && !c.debug) return;
      const rest = Object.entries(fields ?? {}).map(
        ([k, v]) => ` ${k}=${typeof v === 'string' ? logSafe(v) : String(v)}`,
      );
      log(`engine ${level} ${event}${rest.join('')}`);
    },
  };
}

/** The engine's ports over the Node adapters. The token stays here: the HTTP port adds the header, the engine never sees it. */
export function enginePorts(
  c: AgentConfig,
  env: Env,
  history: SqliteHistory,
  log: Logger,
  mono: () => number,
): HostPorts {
  const tokens = patTokens(env);
  return {
    http: githubHttp(tokens.current),
    clock: { now: () => Date.now(), monotonic: mono },
    // the runtime ticks every second: the engine needs no wake-up of its own
    scheduler: { wakeAt: () => undefined },
    kv: history,
    series: history,
    log: logPort(c, log),
    emit: { emit: () => undefined },
    tokens: tokens.port,
    zones: { offsetMinutes: zoneOffsetMinutes },
  };
}

export interface RunHandle {
  readonly runtime: AgentRuntime;
  readonly engine: Engine;
  readonly session: RelaySession;
  readonly history: SqliteHistory;
}

export async function run(
  c: AgentConfig,
  env: Env,
  stop: Promise<void>,
  log: Logger = stderrLogger,
): Promise<number> {
  const store = openStore(c);
  let session: RelaySession;
  const restored = sessionOf(store);
  if (restored !== null) session = restored.session;
  else {
    if (c.pairingLink === null) {
      log('not paired: set WB_PAIRING_LINK or run `waitboard-agent pair <link>`');
      return EXIT.notPaired;
    }
    const enrolled = await pair(c, c.pairingLink, store, log);
    session = enrolled.session;
    log(`paired as ${enrolled.config.deviceId}`);
  }
  const tokens = patTokens(env);
  if (tokens.current() === null) log('warning: no GH_TOKEN or GH_TOKEN_FILE; GitHub requests will fail');
  const history = new SqliteHistory(join(c.dataDir, 'history.sqlite'));
  try {
    const mono = sleepAwareMonotonic();
    const ports = enginePorts(c, env, history, log, mono);
    const engine = await createEngine(ports, {
      githubAPI: c.githubAPI,
      mode: 'follower',
      checkpoint: 'everyRound',
    });
    const runtime = new AgentRuntime({
      session,
      engine,
      kind: session.config.kind,
      clock: ports.clock,
      delay: (ms) => new Promise<void>((resolve) => setTimeout(resolve, ms)),
      log,
      debug: c.debug,
      // without a token this agent cannot poll: it stays a follower (`github_auth`) and is picked up as soon as a token file appears
      conditions: () => tokenConditions(tokens.current),
    });
    runtime.start();
    log(`agent ${session.deviceId} (${session.config.kind}) running against ${session.config.relayURL}`);
    const statusPath = join(c.dataDir, 'agent-status.json');
    const write = (s: RuntimeStatus): void => {
      try {
        writeStatus(statusPath, statusFile(session.deviceId, session.config.kind, s, Date.now()));
      } catch {
        // a status file that cannot be written must not stop the agent (Swift `try?`)
      }
    };
    await runtime.run(stop, write);
    log('stopping: releasing the lease');
    await Promise.race([
      runtime.shutdown(),
      new Promise<void>((resolve) => setTimeout(resolve, SHUTDOWN_CAP_MS)),
    ]);
    write(runtime.status);
    return EXIT.ok;
  } finally {
    history.close();
  }
}

export async function pairCommand(c: AgentConfig, link: string, log: Logger = stderrLogger): Promise<number> {
  const store = openStore(c);
  const existing = restore(store, { connect: client });
  if (existing !== null) {
    log(`already paired as ${existing.config.deviceId}`);
    return EXIT.ok;
  }
  const device = await pair(c, link, store, log);
  log(`paired as ${device.config.deviceId}`);
  return EXIT.ok;
}

export async function leaveCommand(c: AgentConfig, log: Logger = stderrLogger): Promise<number> {
  const store = openStore(c);
  const r = sessionOf(store);
  if (r === null) {
    log('not paired');
    return EXIT.ok;
  }
  const id = r.session.deviceId;
  const failure = await leaveRelay(r.session, r.client, store);
  if (failure !== null) {
    log(
      `could not sign out at the relay (${errorText(failure)}); the local identity of ${id} is removed anyway. An owner device revokes it by hand`,
    );
    return EXIT.failure;
  }
  log(`revoked ${id} and removed the local identity; an owner device rotates the vault key`);
  return EXIT.ok;
}

export function statusCommand(
  c: AgentConfig,
  print: (text: string) => void = (t) => process.stdout.write(`${t}\n`),
): number {
  print(describeStatus(join(c.dataDir, 'agent-status.json')) ?? 'no status yet (the agent has not run)');
  return EXIT.ok;
}
