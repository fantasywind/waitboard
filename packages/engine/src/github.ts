// Minimal GitHub client: GraphQL, REST with ETag, rate-limit tracking and an hourly usage meter.
// Transport is the injected HttpPort; the host adds Authorization, the engine only marks requests `auth: 'github'`.
import type { ClockPort, HttpPort, HttpRequest, HttpResponse, SeriesPort, TokenPort } from './ports';

export type GitHubFailure =
  | { readonly kind: 'notLoggedIn' }
  | { readonly kind: 'rateLimited'; readonly resetAt?: number }
  | { readonly kind: 'offline' }
  | { readonly kind: 'forbidden' }
  | { readonly kind: 'notFound' }
  | { readonly kind: 'http'; readonly status: number }
  | { readonly kind: 'malformed' };

/** What the client throws; `attempt` turns it back into a value. */
export class GitHubError extends Error {
  readonly failure: GitHubFailure;
  constructor(failure: GitHubFailure) {
    super(`GitHubFailure.${failure.kind}`);
    this.name = 'GitHubError';
    this.failure = failure;
  }
}

export interface RateInfo {
  readonly limit: number;
  readonly remaining: number;
  /** Epoch ms. */
  readonly resetAt?: number;
}

export function rateFractionOf(r: RateInfo): number {
  return r.limit > 0 ? r.remaining / r.limit : 1;
}

/**
 * The account quota as one line for a screen (Swift `QuotaInfo`): the tighter of the REST and GraphQL limits plus what this app spent in the current hour.
 * The holder computes it and sends it in the view; a follower shows it as it came.
 */
export interface QuotaInfo {
  readonly limit: number;
  readonly remaining: number;
  /** Epoch ms. */
  readonly resetAt?: number;
  readonly usedThisHour: number;
}

/** Null when GitHub has not answered yet. The lower fraction wins; a tie takes GraphQL. */
export function quotaOf(
  rest: RateInfo | null,
  graphql: RateInfo | null,
  usedThisHour: number,
): QuotaInfo | null {
  const pick: RateInfo | null =
    rest === null
      ? graphql
      : graphql === null
        ? rest
        : rateFractionOf(rest) < rateFractionOf(graphql)
          ? rest
          : graphql;
  if (pick === null) return null;
  return {
    limit: pick.limit,
    remaining: pick.remaining,
    ...(pick.resetAt === undefined ? {} : { resetAt: pick.resetAt }),
    usedThisHour,
  };
}

/** "Quota left N%", rounded down so 0 only appears when nothing is left. */
export const quotaPercentLeft = (q: QuotaInfo): number =>
  Math.floor(q.limit > 0 ? (q.remaining / q.limit) * 100 : 100);

/** What a request was for, so the hourly spend can be traced to a part of the app. Values are the Swift raw values. */
export type UsageCategory =
  | 'runs-list'
  | 'run'
  | 'jobs'
  | 'queue-runs'
  | 'queue-jobs'
  | 'runners'
  | 'pr-graphql'
  | 'train'
  | 'reconcile'
  | 'backfill'
  | 'discovery'
  | 'wait-target'
  | 'other';

export const USAGE_CATEGORIES: readonly UsageCategory[] = [
  'runs-list',
  'run',
  'jobs',
  'queue-runs',
  'queue-jobs',
  'runners',
  'pr-graphql',
  'train',
  'reconcile',
  'backfill',
  'discovery',
  'wait-target',
  'other',
];

// MARK: usage meter

export type UsageKind = 'rest' | 'graphql';

export interface UsageEvent {
  /** Epoch ms. */
  readonly at: number;
  readonly kind: UsageKind;
  /** REST: 1 charged, 0 for a 304. GraphQL: points. */
  readonly points: number;
  readonly category: string;
}

export interface CategoryUsage {
  readonly category: string;
  /** Charged REST requests. */
  readonly rest: number;
  /** 304 answers. */
  readonly cached: number;
  readonly graphqlPoints: number;
  readonly graphqlCalls: number;
}

export interface UsageTotals {
  readonly graphqlPoints: number;
  readonly restCalls: number;
}

/**
 * Rolling one-hour count of what we spent: GraphQL points and REST requests that were not 304.
 * With a `SeriesPort` the events are kept in the `usage` table for two hours, so a restart does not hand out a fresh budget.
 * Series row: `key` = category, `at` = epoch ms, `data` = `{"kind":"rest"|"graphql","points":n}`.
 */
export class UsageMeter {
  /** Seconds (as Swift `UsageMeter.retention`). */
  static readonly retention = 2 * 3600;
  private events: readonly UsageEvent[] = [];
  private readonly series: SeriesPort | null;

  constructor(series: SeriesPort | null = null) {
    this.series = series;
  }

  /** A meter that starts from what the series holds for the last two hours. */
  static async create(series: SeriesPort | null, nowMs: number): Promise<UsageMeter> {
    const meter = new UsageMeter(series);
    if (series === null) return meter;
    const rows = await series.query('usage', { from: nowMs - UsageMeter.retention * 1000 });
    meter.events = rows.flatMap((row): readonly UsageEvent[] => {
      const decoded = decodeUsageData(row.data);
      return decoded === null
        ? []
        : [{ at: row.at, kind: decoded.kind, points: decoded.points, category: row.key }];
    });
    return meter;
  }

  recordGraphQL(points: number, category: UsageCategory, atMs: number): Promise<void> {
    return this.record({ at: atMs, kind: 'graphql', points, category });
  }

  recordREST(category: UsageCategory, atMs: number): Promise<void> {
    return this.record({ at: atMs, kind: 'rest', points: 1, category });
  }

  /** A 304 answer: GitHub does not charge it, so it is kept for the report but never counts toward the hourly total. */
  recordCached(category: UsageCategory, atMs: number): Promise<void> {
    return this.record({ at: atMs, kind: 'rest', points: 0, category });
  }

  hourly(nowMs: number): UsageTotals {
    return this.window(nowMs - 3_600_000, null, nowMs);
  }

  /** Spend inside `[from, to)`; events older than the retention are forgotten. */
  window(fromMs: number, toMs: number | null, nowMs: number): UsageTotals {
    const cutoff = nowMs - UsageMeter.retention * 1000;
    this.events = this.events.filter((e) => e.at >= cutoff);
    const inside = this.events.filter((e) => e.at >= fromMs && (toMs === null || e.at < toMs));
    return {
      graphqlPoints: inside.filter((e) => e.kind === 'graphql').reduce((sum, e) => sum + e.points, 0),
      restCalls: inside.filter((e) => e.kind === 'rest' && e.points > 0).length,
    };
  }

  /** Spend per request category inside `[from, to)`, busiest first (as `History.usageByCategory`). */
  byCategory(fromMs: number, toMs: number): readonly CategoryUsage[] {
    const table = this.events
      .filter((e) => e.at >= fromMs && e.at < toMs)
      .reduce((acc, e) => {
        const row = acc.get(e.category) ?? {
          category: e.category,
          rest: 0,
          cached: 0,
          graphqlPoints: 0,
          graphqlCalls: 0,
        };
        acc.set(
          e.category,
          e.kind === 'graphql'
            ? { ...row, graphqlCalls: row.graphqlCalls + 1, graphqlPoints: row.graphqlPoints + e.points }
            : e.points > 0
              ? { ...row, rest: row.rest + 1 }
              : { ...row, cached: row.cached + 1 },
        );
        return acc;
      }, new Map<string, CategoryUsage>());
    const spent = (r: CategoryUsage): number => r.rest + r.graphqlPoints;
    return [...table.values()].sort(
      (a, b) =>
        spent(b) - spent(a) ||
        b.cached - a.cached ||
        (a.category < b.category ? -1 : a.category > b.category ? 1 : 0),
    );
  }

  /** Drops rows past the retention from the series. */
  async purge(nowMs: number): Promise<void> {
    await this.series?.purge('usage', nowMs - UsageMeter.retention * 1000);
  }

  private async record(event: UsageEvent): Promise<void> {
    this.events = [...this.events, event];
    await this.series?.append('usage', [
      { key: event.category, at: event.at, data: JSON.stringify({ kind: event.kind, points: event.points }) },
    ]);
  }
}

function decodeUsageData(data: string): { readonly kind: UsageKind; readonly points: number } | null {
  try {
    const parsed: unknown = JSON.parse(data);
    if (!isRecord(parsed)) return null;
    const { kind, points } = parsed;
    return (kind === 'rest' || kind === 'graphql') && typeof points === 'number' ? { kind, points } : null;
  } catch {
    return null;
  }
}

// MARK: client

export interface RequestRecord {
  readonly kind: 'rest' | 'graphql';
  /** REST path (as given to `rest`) or `graphql`. */
  readonly path: string;
  readonly category: UsageCategory;
  readonly status: number;
  readonly notModified: boolean;
}

export interface RESTResult {
  readonly json: unknown;
  readonly notModified: boolean;
}

/** One ETag cache entry; `body` is the JSON text of the cached response. Used for handoff (DESIGN 3.3 `etagCache`). */
export interface EtagEntry {
  readonly path: string;
  readonly etag: string;
  readonly body: string;
}

export interface GitHubClientDeps {
  readonly http: HttpPort;
  readonly tokens: TokenPort;
  readonly clock: ClockPort;
  readonly usage?: UsageMeter;
  /** Without a trailing slash. Tests and the end-to-end harness point this at a fake GitHub. */
  readonly baseURL?: string;
  /** Called once per answered request (for `TickResult.requests`). */
  readonly onRequest?: (record: RequestRecord) => void;
}

/** Requests allowed in flight at once, however many callers ask. */
const MAX_IN_FLIGHT = 6;
const REQUEST_TIMEOUT_MS = 10_000;

class Semaphore {
  private free: number;
  private readonly waiters: Array<() => void> = [];
  constructor(count: number) {
    this.free = count;
  }
  acquire(): Promise<void> {
    if (this.free > 0) {
      this.free -= 1;
      return Promise.resolve();
    }
    return new Promise<void>((resolve) => {
      this.waiters.push(resolve);
    });
  }
  release(): void {
    const next = this.waiters.shift();
    if (next === undefined) this.free += 1;
    else next();
  }
}

/** Limits of the ETag cache: entries, and bytes (UTF-8 length of path, ETag and body). */
export const ETAG_MAX_ENTRIES = 200;
export const ETAG_MAX_BYTES = 256 * 1024;
/** What one handoff carries of the cache: the most recently used within this many bytes. */
export const ETAG_EXPORT_MAX_BYTES = 128 * 1024;

interface CachedEntry {
  readonly etag: string;
  readonly json: unknown;
  /** The response text as received (what `exportCache` hands over). */
  readonly body: string;
  readonly size: number;
}

/** UTF-8 length of a string (the engine has no TextEncoder in every host). */
function utf8Length(s: string): number {
  let n = 0;
  for (let i = 0; i < s.length; i++) {
    const c = s.charCodeAt(i);
    if (c < 0x80) n += 1;
    else if (c < 0x800) n += 2;
    else if (c >= 0xd800 && c <= 0xdbff) {
      n += 4; // a surrogate pair is one 4-byte character
      i += 1;
    } else n += 3;
  }
  return n;
}

export class GitHubClient {
  readonly baseURL: string;
  readonly usage: UsageMeter;
  private readonly http: HttpPort;
  private readonly tokens: TokenPort;
  private readonly clock: ClockPort;
  private readonly onRequest: ((record: RequestRecord) => void) | undefined;
  private readonly inFlight = new Semaphore(MAX_IN_FLIGHT);
  /** Insertion order is recency order (oldest first): a hit or a store moves the entry to the end. */
  private readonly etags = new Map<string, CachedEntry>();
  private etagBytes = 0;
  private graphqlRateInfo: RateInfo | null = null;
  private restRateInfo: RateInfo | null = null;

  constructor(deps: GitHubClientDeps) {
    this.http = deps.http;
    this.tokens = deps.tokens;
    this.clock = deps.clock;
    this.usage = deps.usage ?? new UsageMeter();
    this.baseURL = deps.baseURL ?? 'https://api.github.com';
    this.onRequest = deps.onRequest;
  }

  get graphqlRate(): RateInfo | null {
    return this.graphqlRateInfo;
  }

  get restRate(): RateInfo | null {
    return this.restRateInfo;
  }

  /** Lowest remaining fraction across both quotas. */
  get rateFraction(): number | null {
    const fractions = [this.graphqlRateInfo, this.restRateInfo].flatMap((r) =>
      r === null ? [] : [rateFractionOf(r)],
    );
    return fractions.length === 0 ? null : Math.min(...fractions);
  }

  /** A new holder starts from the quota the previous one last saw instead of assuming a full one. */
  seedRates(rates: { readonly rest?: RateInfo | null; readonly graphql?: RateInfo | null }): void {
    this.restRateInfo = rates.rest ?? this.restRateInfo;
    this.graphqlRateInfo = rates.graphql ?? this.graphqlRateInfo;
  }

  /**
   * The ETag cache for handoff, least recently used first (the same history always serializes the same way; `importCache` relies on the order). (Swift has no `exportCache` yet.)
   * `keep` drops paths nobody will ask for again; of the rest the most recently used are kept within `maxBytes`.
   */
  exportCache(
    keep: (path: string) => boolean = () => true,
    maxBytes: number = ETAG_EXPORT_MAX_BYTES,
  ): readonly EtagEntry[] {
    const picked = [...this.etags.entries()].filter(([path]) => keep(path)).reverse();
    const { chosen } = picked.reduce(
      (acc, [path, v]) =>
        acc.used + v.size > maxBytes
          ? acc
          : { used: acc.used + v.size, chosen: [...acc.chosen, [path, v] as const] },
      { used: 0, chosen: [] as ReadonlyArray<readonly [string, CachedEntry]> },
    );
    return chosen.map(([path, v]): EtagEntry => ({ path, etag: v.etag, body: v.body })).reverse();
  }

  /**
   * Replaces the ETag cache (oldest first); entries whose path is unsafe or whose body is not valid JSON are skipped.
   * The same limits as at run time apply, so an oversized or corrupt handoff cannot inflate the cache.
   */
  importCache(entries: readonly EtagEntry[]): void {
    this.etags.clear();
    this.etagBytes = 0;
    // the list runs from least to most recently used: when there are too many, the tail is what is worth keeping
    for (const e of entries.slice(-ETAG_MAX_ENTRIES)) {
      if (typeof e.path !== 'string' || typeof e.etag !== 'string' || typeof e.body !== 'string') continue;
      if (!URLSafety.isSafeAPIPath(e.path)) continue;
      const parsed = tryParse(e.body);
      if (parsed === null) continue;
      this.storeEtag(e.path, e.etag, parsed.value, e.body);
    }
  }

  /** Cache an entry and evict the least recently used until both limits hold; an entry that alone exceeds the byte limit is not cached. */
  private storeEtag(path: string, etag: string, json: unknown, body: string): void {
    const size = utf8Length(path) + utf8Length(etag) + utf8Length(body);
    const old = this.etags.get(path);
    if (old !== undefined) {
      this.etagBytes -= old.size;
      this.etags.delete(path);
    }
    if (size > ETAG_MAX_BYTES) return;
    this.etags.set(path, { etag, json, body, size });
    this.etagBytes += size;
    for (const [k, v] of this.etags) {
      if (this.etags.size <= ETAG_MAX_ENTRIES && this.etagBytes <= ETAG_MAX_BYTES) break;
      this.etags.delete(k);
      this.etagBytes -= v.size;
    }
  }

  // MARK: requests

  private async perform(build: () => HttpRequest): Promise<HttpResponse> {
    let retried = false;
    for (;;) {
      const haveToken = retried ? await this.tokens.refresh() : await this.tokens.available();
      if (!haveToken) throw new GitHubError({ kind: 'notLoggedIn' });
      await this.inFlight.acquire();
      let response: HttpResponse;
      try {
        response = await this.http.send(build());
      } catch {
        throw new GitHubError({ kind: 'offline' });
      } finally {
        this.inFlight.release();
      }
      this.track(response);
      if (response.status === 401) {
        if (retried) throw new GitHubError({ kind: 'notLoggedIn' });
        retried = true;
        continue;
      }
      return response;
    }
  }

  private track(r: HttpResponse): void {
    const limit = parseInteger(r.headers['x-ratelimit-limit']);
    const remaining = parseInteger(r.headers['x-ratelimit-remaining']);
    if (limit === null || remaining === null) return;
    const reset = parseNumber(r.headers['x-ratelimit-reset']);
    const info: RateInfo =
      reset === null ? { limit, remaining } : { limit, remaining, resetAt: reset * 1000 };
    if (r.headers['x-ratelimit-resource'] === 'graphql') this.graphqlRateInfo = info;
    else this.restRateInfo = info;
  }

  private check(r: HttpResponse): void {
    if ((r.status >= 200 && r.status < 300) || r.status === 304) return;
    if (r.status === 403 || r.status === 429) {
      if (r.headers['x-ratelimit-remaining'] === '0' || r.status === 429) {
        const reset = parseNumber(r.headers['x-ratelimit-reset']);
        throw new GitHubError(
          reset === null ? { kind: 'rateLimited' } : { kind: 'rateLimited', resetAt: reset * 1000 },
        );
      }
      throw new GitHubError({ kind: 'forbidden' });
    }
    if (r.status === 404) throw new GitHubError({ kind: 'notFound' });
    throw new GitHubError({ kind: 'http', status: r.status });
  }

  async graphql(
    query: string,
    category: UsageCategory = 'other',
  ): Promise<Readonly<Record<string, unknown>>> {
    const reply = await this.perform(() => ({
      method: 'POST',
      url: `${this.baseURL}/graphql`,
      headers: { 'User-Agent': 'WaitBoard', 'Content-Type': 'application/json' },
      body: JSON.stringify({ query }),
      auth: 'github',
      timeoutMs: REQUEST_TIMEOUT_MS,
      category,
    }));
    this.check(reply);
    this.onRequest?.({
      kind: 'graphql',
      path: 'graphql',
      category,
      status: reply.status,
      notModified: false,
    });
    const parsed = tryParse(reply.body);
    if (parsed === null || !isRecord(parsed.value)) throw new GitHubError({ kind: 'malformed' });
    const obj = parsed.value;
    const data = obj['data'];
    if (isRecord(data)) {
      const rateLimit = data['rateLimit'];
      const cost = isRecord(rateLimit) ? rateLimit['cost'] : undefined;
      await this.usage.recordGraphQL(
        typeof cost === 'number' && Number.isInteger(cost) ? cost : 1,
        category,
        this.clock.now(),
      );
      return data;
    }
    const errors = obj['errors'];
    if (Array.isArray(errors) && errors.some((e: unknown) => isRecord(e) && e['type'] === 'RATE_LIMITED')) {
      const resetAt = this.graphqlRateInfo?.resetAt;
      throw new GitHubError(
        resetAt === undefined ? { kind: 'rateLimited' } : { kind: 'rateLimited', resetAt },
      );
    }
    throw new GitHubError({ kind: 'malformed' });
  }

  /** GET with ETag: an unchanged resource answers 304, which costs no quota, and the cached body is returned. */
  async rest(path: string, category: UsageCategory = 'other'): Promise<RESTResult> {
    if (!URLSafety.isSafeAPIPath(path)) throw new GitHubError({ kind: 'malformed' });
    const cached = this.etags.get(path);
    if (cached !== undefined) {
      // a hit makes it the most recently used
      this.etags.delete(path);
      this.etags.set(path, cached);
    }
    const headers: Readonly<Record<string, string>> =
      cached === undefined
        ? { Accept: 'application/vnd.github+json', 'User-Agent': 'WaitBoard' }
        : { Accept: 'application/vnd.github+json', 'User-Agent': 'WaitBoard', 'If-None-Match': cached.etag };
    const reply = await this.perform(() => ({
      method: 'GET',
      url: `${this.baseURL}/${path}`,
      headers,
      auth: 'github',
      timeoutMs: REQUEST_TIMEOUT_MS,
      category,
    }));
    this.check(reply);
    if (reply.status === 304 && cached !== undefined) {
      await this.usage.recordCached(category, this.clock.now());
      this.onRequest?.({ kind: 'rest', path, category, status: 304, notModified: true });
      return { json: cached.json, notModified: true };
    }
    await this.usage.recordREST(category, this.clock.now());
    this.onRequest?.({ kind: 'rest', path, category, status: reply.status, notModified: false });
    const parsed = tryParse(reply.body);
    if (parsed === null) throw new GitHubError({ kind: 'malformed' });
    const etag = reply.headers['etag'];
    if (etag !== undefined) this.storeEtag(path, etag, parsed.value, JSON.stringify(parsed.value));
    return { json: parsed.value, notModified: false };
  }
}

// MARK: helpers

function isRecord(v: unknown): v is Readonly<Record<string, unknown>> {
  return typeof v === 'object' && v !== null && !Array.isArray(v);
}

function tryParse(text: string): { readonly value: unknown } | null {
  try {
    return { value: JSON.parse(text) as unknown };
  } catch {
    return null;
  }
}

function parseInteger(s: string | undefined): number | null {
  return s !== undefined && /^[+-]?\d+$/.test(s) ? Number(s) : null;
}

function parseNumber(s: string | undefined): number | null {
  return s !== undefined && /^[+-]?(\d+\.?\d*|\.\d+)([eE][+-]?\d+)?$/.test(s) ? Number(s) : null;
}

// MARK: URL safety

/**
 * Names that come from files in someone else's repo (branch names, prefixes) end up in request paths that carry the token.
 * They are encoded segment by segment and checked before any request goes out.
 */
export const URLSafety = {
  /** One path segment or query value: everything but letters, digits and `-._~` is percent-encoded. */
  component(s: string): string {
    try {
      return encodeURIComponent(s).replace(
        /[!'()*]/g,
        (c) => `%${c.charCodeAt(0).toString(16).toUpperCase()}`,
      );
    } catch {
      return '';
    }
  },

  /** A branch name as a path: each `/`-separated segment encoded on its own. */
  branchPath(name: string): string {
    return name
      .split('/')
      .map((segment) => URLSafety.component(segment))
      .join('/');
  },

  /** Letters, digits, `-._~`, `/` between non-empty segments, no `.` or `..` segment; the query (after `?`) has no whitespace, control character or `#`. */
  isSafeAPIPath(p: string): boolean {
    const q = p.indexOf('?');
    const path = q < 0 ? p : p.slice(0, q);
    const segments = path.split('/');
    const safe = segments.every((s) => s !== '' && s !== '.' && s !== '..' && /^[A-Za-z0-9\-._~%]+$/.test(s));
    if (!safe) return false;
    if (q < 0) return true;
    return Array.from(p.slice(q + 1)).every((c) => {
      const code = c.codePointAt(0) ?? 0;
      return code > 0x20 && code < 0x7f && c !== '#';
    });
  },

  /** Branch names and prefixes from a train config: `[A-Za-z0-9._/-]`, at most 100 characters, no `..`, no `//`, no leading `/` (a trailing `/` only for prefixes). */
  isSafeRefName(s: string, prefix: boolean = false): boolean {
    return (
      s !== '' &&
      Array.from(s).length <= 100 &&
      !s.includes('..') &&
      !s.includes('//') &&
      !s.startsWith('/') &&
      (prefix || !s.endsWith('/')) &&
      !s.startsWith('-') &&
      !s.endsWith('.lock') &&
      /^[A-Za-z0-9._/-]+$/.test(s)
    );
  },
} as const;

// MARK: poll policy

/**
 * Polling cadence in seconds: follows whether anything is running, and backs off when our own spending or the account's quota gets high.
 * `rateFraction` is the lower of the REST and GraphQL remaining/limit ratios of the account (shared with every other tool using the token).
 */
export function pollInterval(args: {
  readonly active: boolean;
  readonly rateFraction?: number | null;
  readonly usedThisHour: number;
  readonly activeSeconds?: number;
  readonly idleSeconds?: number;
}): number {
  const { active, rateFraction = null, usedThisHour, activeSeconds = 15, idleSeconds = 60 } = args;
  if (rateFraction !== null && rateFraction <= 0.1) return 300;
  if (usedThisHour > 650) return 300;
  if (rateFraction !== null && rateFraction < 0.4) return Math.max(active ? activeSeconds : idleSeconds, 60);
  return active ? activeSeconds : idleSeconds;
}

export const PollPolicy = { interval: pollInterval } as const;
