// Host ports (DESIGN 2.2). Every port is required; tests use the in-memory fakes in test/support/fakes.ts.
import type { GitHubFailure, UsageCategory } from './github';

export interface HostPorts {
  readonly http: HttpPort;
  readonly clock: ClockPort;
  readonly scheduler: SchedulerPort;
  readonly kv: KvPort;
  readonly series: SeriesPort;
  readonly log: LogPort;
  readonly emit: EmitPort;
  readonly tokens: TokenPort;
  readonly zones: ZonePort;
}

/** GitHub only. The host attaches Authorization for auth:'github'; the token never enters the engine. */
export interface HttpRequest {
  readonly method: 'GET' | 'POST';
  /** Absolute, built from EngineInit.githubAPI + a URLSafety-checked path. */
  readonly url: string;
  /** Accept, User-Agent, If-None-Match, Content-Type. */
  readonly headers: Readonly<Record<string, string>>;
  /** GraphQL JSON. */
  readonly body?: string;
  readonly auth: 'github';
  /** 10_000, as URLSessionTransport today. */
  readonly timeoutMs: number;
  /** For host-side logging only. */
  readonly category: UsageCategory;
}

export interface HttpResponse {
  /** 304 must be passed through, never replaced by a cached 200. */
  readonly status: number;
  /** Names lowercased; must include x-ratelimit-* and etag when present. */
  readonly headers: Readonly<Record<string, string>>;
  /** UTF-8 text; empty for 304. */
  readonly body: string;
}

export interface HttpFailure {
  readonly kind: 'offline' | 'timeout' | 'tls' | 'cancelled';
}

export interface HttpPort {
  /** Rejects only with HttpFailure. Requirements: no HTTP cache, no cookie store; at most 6 in flight is enforced by the engine. */
  send(req: HttpRequest): Promise<HttpResponse>;
}

export interface TokenPort {
  /** False: there is no token (engine reports notLoggedIn without sending). */
  available(): Promise<boolean>;
  /** After a 401: drop the cached token and read the source again (gh, Keychain, env). */
  refresh(): Promise<boolean>;
}

export interface ClockPort {
  /** Wall clock, epoch ms. Used for data timestamps and windows. */
  now(): number;
  /** Monotonic ms, arbitrary origin, counts sleep. Used for pacing deltas only. */
  monotonic(): number;
}

export interface SchedulerPort {
  /** Call engine.tick() at or after atMs (wall clock), or never (null). Replaces any earlier request. */
  wakeAt(atMs: number | null): void;
}

/** Small mutable state. Values are JSON strings of at most 128 KiB (engine chunks larger ones). */
export interface KvPort {
  get(key: string): Promise<string | null>;
  put(key: string, value: string): Promise<void>;
  delete(key: string): Promise<void>;
  list(prefix: string): Promise<readonly string[]>;
}

/** Append-only time series; the host maps tables to SQLite (Swift History schema is reused unchanged). */
export type SeriesTable = 'jobs' | 'runs' | 'runnerCounts' | 'usage' | 'notified' | 'backfilled';

export interface SeriesRow {
  readonly key: string;
  readonly at: number;
  readonly data: string;
}

export interface SeriesQuery {
  readonly from: number;
  readonly to?: number;
  readonly keyPrefix?: string;
  readonly limit?: number;
}

export interface SeriesPort {
  append(table: SeriesTable, rows: readonly SeriesRow[]): Promise<void>;
  /** Rows with from <= at < to, optional key prefix, ascending by at, at most limit. */
  query(table: SeriesTable, q: SeriesQuery): Promise<readonly SeriesRow[]>;
  has(table: SeriesTable, keys: readonly string[]): Promise<ReadonlySet<string>>;
  purge(table: SeriesTable, before: number): Promise<void>;
}

export type LogLevel = 'debug' | 'info' | 'warn' | 'error';

export interface LogPort {
  /** fields may hold GitHub-controlled strings; the host sanitizes (LogSafe) before writing. Never a token or a body. */
  log(
    level: LogLevel,
    event: string,
    fields?: Readonly<Record<string, string | number | boolean | null>>,
  ): void;
}

/**
 * What the engine pushes to hosts that do not poll the getters.
 * `result` is the TickResult of DESIGN 2.3; it is typed `unknown` here until the engine module that owns TickResult exists.
 */
export type EngineOutput =
  | { readonly type: 'tick'; readonly result: unknown }
  | { readonly type: 'failure'; readonly failure: GitHubFailure | null };

export interface EmitPort {
  /** Push-style notification for hosts that do not poll the getters (Node agent, DO). Synchronous, must not re-enter the engine. */
  emit(out: EngineOutput): void;
}

export interface ZonePort {
  /** UTC offset in minutes of IANA zone at atMs, or null if the zone is unknown. Lets the engine judge quiet hours without Intl. */
  offsetMinutes(zone: string, atMs: number): number | null;
}
