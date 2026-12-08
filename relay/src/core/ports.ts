import { AUTH_PER_MINUTE_PER_IP } from './constants';

export type SqlValue = string | number | null | Uint8Array;

export interface Sql {
  all<T>(sql: string, ...params: SqlValue[]): T[];
  run(sql: string, ...params: SqlValue[]): { changes: number };
  /** Runs fn atomically. DO: ctx.storage.transactionSync. Node: better-sqlite3 transaction. Nestable. */
  tx<T>(fn: () => T): T;
}

export interface Clock {
  now(): number;
}

export interface Scheduler {
  /** Wake RelayCore.onWake() at atMs (server ms), or cancel with null. */
  setNextWake(atMs: number | null): void;
}

export type LeaseState = 'FREE' | 'HELD' | 'HANDOFF';

export interface LeaseView {
  state: LeaseState;
  holder: string | null;
  epoch: number;
  heldForMs: number;
}

export interface Demand {
  viewers: number;
  waits: number;
}

export type ServerMessage =
  | {
      t: 'hello';
      serverTime: number;
      protocol: number;
      lease: LeaseView;
      demand: Demand;
      viewSeq: number;
      eventsCursor: number;
      vaultEpoch: number;
      pendingRotation: boolean;
    }
  | { t: 'lease'; lease: LeaseView }
  | { t: 'offer'; epochAfter: number }
  | { t: 'yield'; successor: string | null }
  | { t: 'demand'; viewers: number; waits: number }
  | { t: 'wait'; id: string; cursor: number }
  | { t: 'view'; leaseEpoch: number; seq: number; receivedAt: number; viewEnv?: string; size?: number }
  | { t: 'viewAlive'; seq: number; receivedAt: number }
  | { t: 'event'; cursor: number; id: string; collapseId: string; eventEnv: string }
  | { t: 'devices' }
  | { t: 'vault'; epoch: number }
  | { t: 'prefs'; version: number }
  | { t: 'rotationPending' }
  | { t: 'pairing'; id: string; state: string }
  | { t: 'pong' };

export interface Fanout {
  /** false: the device has no open socket. */
  send(deviceId: string, msg: ServerMessage): boolean;
  /** Sends to every open socket whose device passes the filter (all when omitted). */
  broadcast(msg: ServerMessage, filter?: (deviceId: string) => boolean): void;
  close(deviceId: string, code: number): void;
}

export type LiveStage = 'start' | 'update' | 'end';

export interface ApnsPush {
  /** Device token; for `live` pushes the Live Activity token (push-to-start token for `start`, the activity's update token otherwise). */
  token: string;
  environment: 'sandbox' | 'production';
  collapseId: string;
  eventId: string;
  /** base64url event envelope, forwarded untouched. */
  envelope: string;
  /** Set: a `liveactivity` push of this stage. Unset: a regular alert push. */
  live?: LiveStage;
  /** A `liveactivity` push: the card the holder sealed for this phone, base64url, forwarded untouched as `w`. A live push without it is not sent. */
  liveWidget?: string;
}

export type PushResult = 'ok' | 'unregistered' | 'retry' | 'error';

export interface PushSender {
  send(p: ApnsPush): Promise<PushResult>;
}

export type AgentRunState = 'off' | 'starting' | 'running' | 'linger' | 'stopping' | 'failed';

/** Hook for the cloud agent (the CloudAgent Durable Object). The relay only decides when to start or stop it. */
export interface AgentControl {
  start(bundle: string): Promise<void>;
  stop(): Promise<void>;
  state(): Promise<AgentRunState>;
}

/** Runs a promise that outlives the request (DO: ctx.waitUntil). Failures must not crash the relay. */
export interface Background {
  run(p: Promise<unknown>): void;
}

export interface ApnsConfig {
  keyId: string;
  teamId: string;
  topic: string;
  /** Contents of the .p8 key (PKCS#8 PEM). A secret: never stored in SQLite. */
  keyP8: string;
}

export interface RelayConfig {
  setupSecret: string | null;
  allowReset: boolean;
  cloudAgent: boolean;
  /** Base64, 32 bytes. Seals the cloud agent bundle at rest. */
  agentSealKey: string | null;
  /** null: APNs disabled (default). */
  apns: ApnsConfig | null;
  relayVersion: string;
  rateLimitPerMinute: number;
  /** signed requests per client address per minute, applied before the body is read */
  rateLimitPerIpPerMinute: number;
}

export interface Ports {
  sql: Sql;
  clock: Clock;
  scheduler: Scheduler;
  fanout: Fanout;
  push: PushSender;
  agent: AgentControl;
  background: Background;
  config: RelayConfig;
}

export const DEFAULT_CONFIG: RelayConfig = {
  setupSecret: null,
  allowReset: true,
  cloudAgent: false,
  agentSealKey: null,
  apns: null,
  relayVersion: '0.1.0',
  rateLimitPerMinute: 120,
  rateLimitPerIpPerMinute: AUTH_PER_MINUTE_PER_IP,
};

export const NOOP_PUSH: PushSender = { send: () => Promise.resolve('error') };

export const NOOP_AGENT: AgentControl = {
  start: () => Promise.resolve(),
  stop: () => Promise.resolve(),
  state: () => Promise.resolve('off'),
};

export const INLINE_BACKGROUND: Background = {
  run: (p) => {
    p.catch((e: unknown) => console.error('background task failed', e));
  },
};
