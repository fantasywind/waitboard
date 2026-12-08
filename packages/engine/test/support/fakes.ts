// In-memory HostPorts for every engine test.
import type {
  ClockPort,
  EmitPort,
  EngineOutput,
  HostPorts,
  HttpFailure,
  HttpPort,
  HttpRequest,
  HttpResponse,
  KvPort,
  LogLevel,
  LogPort,
  SchedulerPort,
  SeriesPort,
  SeriesQuery,
  SeriesRow,
  SeriesTable,
  TokenPort,
  ZonePort,
} from '../../src/ports';

/** 2027-01-15T08:00:00Z, the Swift test reference time (`t0`), in epoch ms. */
export const t0 = 1_800_000_000_000;

// MARK: http

/** A scripted answer: a response, or a transport failure. */
export type Scripted =
  | { readonly status: number; readonly headers?: Readonly<Record<string, string>>; readonly body?: string }
  | { readonly fail: HttpFailure['kind'] };

export const reply = (
  status: number,
  body: string = '',
  headers: Readonly<Record<string, string>> = {},
): Scripted => ({ status, headers, body });
export const failWith = (kind: HttpFailure['kind']): Scripted => ({ fail: kind });

export interface RouteMatch {
  readonly method?: 'GET' | 'POST';
  /** String: substring of the url. RegExp: tested against the url. */
  readonly url?: string | RegExp;
  /** String: substring of the body. RegExp: tested against the body. */
  readonly body?: string | RegExp;
}

const matches = (pattern: string | RegExp | undefined, text: string): boolean =>
  pattern === undefined || (typeof pattern === 'string' ? text.includes(pattern) : pattern.test(text));

interface Route {
  readonly match: RouteMatch;
  readonly responses: Scripted[];
  used: number;
  /** Answers every matching request with the first response, forever. */
  readonly persistent?: boolean;
}

export class FakeHttp implements HttpPort {
  /** Every request that arrived, in order. */
  readonly requests: HttpRequest[] = [];
  /** The most requests that were in flight at once. */
  peak = 0;
  /** Each request waits this long before it is answered (to measure concurrency). */
  delayMs = 0;
  /** Answer for requests that match no script (a 500, like the Swift MockTransport when its queue ran dry). */
  fallback: (req: HttpRequest) => Scripted = () => reply(500);
  /** A transport that answers unknown urls with a 404 and `{}`, as Swift `URLRouteTransport`. */
  static routed(): FakeHttp {
    const h = new FakeHttp();
    h.fallback = () => reply(404, '{}');
    return h;
  }
  private readonly routes: Route[] = [];
  private inFlight = 0;

  /** Answers requests matching `match` with `responses` in order; once they run out the route stops matching. */
  script(match: RouteMatch, ...responses: Scripted[]): this {
    this.routes.push({ match, responses, used: 0 });
    return this;
  }

  /** Answers every request that matches, however often (Swift `URLRouteTransport.json`); the first matching route wins. */
  route(match: RouteMatch, response: Scripted): this {
    this.routes.push({ match, responses: [response], used: 0, persistent: true });
    return this;
  }

  /** JSON body for urls containing `url` (status 200 unless given). */
  json(url: string, body: string, status: number = 200): this {
    return this.route({ url }, reply(status, body));
  }

  /** Answers every request, in order, regardless of what it asks (Swift `MockTransport.replies`). */
  queue(...responses: Scripted[]): this {
    return this.script({}, ...responses);
  }

  /** The path and query of each request url, in order. */
  get paths(): readonly string[] {
    return this.requests.map((r) => {
      const rest = r.url.replace(/^[a-z]+:\/\/[^/]+/, '');
      return rest;
    });
  }

  header(index: number, name: string): string | undefined {
    const wanted = name.toLowerCase();
    const found = Object.entries(this.requests[index]?.headers ?? {}).find(
      ([k]) => k.toLowerCase() === wanted,
    );
    return found?.[1];
  }

  async send(req: HttpRequest): Promise<HttpResponse> {
    this.requests.push(req);
    this.inFlight += 1;
    this.peak = Math.max(this.peak, this.inFlight);
    try {
      if (this.delayMs > 0) await new Promise<void>((resolve) => setTimeout(resolve, this.delayMs));
      const route = this.routes.find(
        (r) =>
          (r.persistent === true || r.used < r.responses.length) &&
          (r.match.method === undefined || r.match.method === req.method) &&
          matches(r.match.url, req.url) &&
          matches(r.match.body, req.body ?? ''),
      );
      const scripted =
        route === undefined
          ? this.fallback(req)
          : ((route.persistent === true ? route.responses[0] : route.responses[route.used++]) as Scripted);
      if ('fail' in scripted) throw { kind: scripted.fail } satisfies HttpFailure;
      return {
        status: scripted.status,
        headers: Object.fromEntries(
          Object.entries(scripted.headers ?? {}).map(([k, v]) => [k.toLowerCase(), v]),
        ),
        body: scripted.body ?? '',
      };
    } finally {
      this.inFlight -= 1;
    }
  }
}

// MARK: kv

export class FakeKv implements KvPort {
  readonly store = new Map<string, string>();
  get(key: string): Promise<string | null> {
    return Promise.resolve(this.store.get(key) ?? null);
  }
  put(key: string, value: string): Promise<void> {
    this.store.set(key, value);
    return Promise.resolve();
  }
  delete(key: string): Promise<void> {
    this.store.delete(key);
    return Promise.resolve();
  }
  list(prefix: string): Promise<readonly string[]> {
    return Promise.resolve([...this.store.keys()].filter((k) => k.startsWith(prefix)).sort());
  }
}

// MARK: series

export class FakeSeries implements SeriesPort {
  private readonly tables = new Map<SeriesTable, readonly SeriesRow[]>();

  rows(table: SeriesTable): readonly SeriesRow[] {
    return this.tables.get(table) ?? [];
  }
  append(table: SeriesTable, rows: readonly SeriesRow[]): Promise<void> {
    this.tables.set(table, [...this.rows(table), ...rows]);
    return Promise.resolve();
  }
  query(table: SeriesTable, q: SeriesQuery): Promise<readonly SeriesRow[]> {
    const hits = this.rows(table)
      .filter(
        (r) =>
          r.at >= q.from &&
          (q.to === undefined || r.at < q.to) &&
          (q.keyPrefix === undefined || r.key.startsWith(q.keyPrefix)),
      )
      .map((r, order) => ({ r, order }))
      .sort((a, b) => a.r.at - b.r.at || a.order - b.order)
      .map((x) => x.r);
    return Promise.resolve(q.limit === undefined ? hits : hits.slice(0, q.limit));
  }
  has(table: SeriesTable, keys: readonly string[]): Promise<ReadonlySet<string>> {
    const present = new Set(this.rows(table).map((r) => r.key));
    return Promise.resolve(new Set(keys.filter((k) => present.has(k))));
  }
  purge(table: SeriesTable, before: number): Promise<void> {
    this.tables.set(
      table,
      this.rows(table).filter((r) => r.at >= before),
    );
    return Promise.resolve();
  }
}

// MARK: clock, scheduler, log, emit, tokens, zones

export class FakeClock implements ClockPort {
  constructor(
    public wall: number = t0,
    public mono: number = 0,
  ) {}
  now(): number {
    return this.wall;
  }
  monotonic(): number {
    return this.mono;
  }
  /** Moves both clocks forward. */
  advance(ms: number): void {
    this.wall += ms;
    this.mono += ms;
  }
}

export class FakeScheduler implements SchedulerPort {
  readonly requests: Array<number | null> = [];
  wakeAt(atMs: number | null): void {
    this.requests.push(atMs);
  }
  /** The latest request (it replaces earlier ones); undefined before the first call. */
  get current(): number | null | undefined {
    return this.requests[this.requests.length - 1];
  }
}

export interface LogEntry {
  readonly level: LogLevel;
  readonly event: string;
  readonly fields?: Readonly<Record<string, string | number | boolean | null>>;
}

export class FakeLog implements LogPort {
  readonly entries: LogEntry[] = [];
  log(
    level: LogLevel,
    event: string,
    fields?: Readonly<Record<string, string | number | boolean | null>>,
  ): void {
    this.entries.push(fields === undefined ? { level, event } : { level, event, fields });
  }
}

export class FakeEmit implements EmitPort {
  readonly outputs: EngineOutput[] = [];
  emit(out: EngineOutput): void {
    this.outputs.push(out);
  }
}

export class FakeTokens implements TokenPort {
  availableCalls = 0;
  refreshCalls = 0;
  /** `has`: whether a token exists. `afterRefresh`: what `refresh()` answers (default: same as `has`). */
  constructor(
    public has: boolean = true,
    public afterRefresh?: boolean,
  ) {}
  available(): Promise<boolean> {
    this.availableCalls += 1;
    return Promise.resolve(this.has);
  }
  refresh(): Promise<boolean> {
    this.refreshCalls += 1;
    return Promise.resolve(this.afterRefresh ?? this.has);
  }
}

/** Fixed offsets per zone id (minutes); unknown zones answer null. */
export class FakeZones implements ZonePort {
  constructor(private readonly offsets: Readonly<Record<string, number>> = { UTC: 0 }) {}
  offsetMinutes(zone: string, _atMs: number): number | null {
    return this.offsets[zone] ?? null;
  }
}

// MARK: bundle

export interface FakePorts extends HostPorts {
  readonly http: FakeHttp;
  readonly clock: FakeClock;
  readonly scheduler: FakeScheduler;
  readonly kv: FakeKv;
  readonly series: FakeSeries;
  readonly log: FakeLog;
  readonly emit: FakeEmit;
  readonly tokens: FakeTokens;
  readonly zones: FakeZones;
}

export function fakePorts(overrides: Partial<FakePorts> = {}): FakePorts {
  return {
    http: new FakeHttp(),
    clock: new FakeClock(),
    scheduler: new FakeScheduler(),
    kv: new FakeKv(),
    series: new FakeSeries(),
    log: new FakeLog(),
    emit: new FakeEmit(),
    tokens: new FakeTokens(),
    zones: new FakeZones(),
    ...overrides,
  };
}
