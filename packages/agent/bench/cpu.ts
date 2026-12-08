// Local CPU profile of the agent (engine DESIGN 6.4, step 2): replays rounds through the real `AgentRuntime` (real engine, real session crypto,
// in-memory relay) and records, per alarm-sized step, the CPU time of the process and where it went: JSON parsing, engine logic, session crypto.
//
//   npx tsx bench/cpu.ts [--iterations 30] [--tapes <dir>[:<dir>...]] [--json <file>]
//
// Sources: the golden scenarios of packages/engine (committed, anonymous). `--tapes` (or WB_BENCH_TAPES) adds recorded shadow tapes. Those hold real
// repository names: they are read here and never written anywhere, the report only carries counts and times, and they must not be committed.
// A step is one `runtime.tick()`, which is what one alarm of the Cloudflare CloudAgent runs. A "poll step" is a tick in which the engine polled GitHub;
// an "idle step" is any other tick. The engine of a tape is cold on every iteration (no ETag cache, no history): the worst case after an eviction.
import { readdirSync, readFileSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { performance } from 'node:perf_hooks';
import { pathToFileURL } from 'node:url';
import {
  createEngine,
  defaultDevicePrefs,
  encodeBody,
  splitLegacyPrefs,
  type Engine,
  type HostPorts,
  type HttpRequest,
  type HttpResponse,
  type SessionManifest,
} from '@waitboard/engine';
import type { DeviceIdentity, RelaySession } from '@waitboard/relay-crypto';
import { AgentRuntime } from '../src/runtime/runtime';
import { WireJson } from '../src/runtime/wire';
import { parseISO } from '../../engine/src/util';
import { fakePorts } from '../../engine/test/support/fakes';
import { FakeRelay } from '../test/support/fakeRelay';
import { seedIdentity, sessionFor } from '../test/support/world';

// ---- profiler ----------------------------------------------------------------------------------------------------------------------------------

type Span = 'engine' | 'session';

/**
 * Time per category. Everything in a replay is microtasks (no real I/O), so the span of an outermost async call is CPU. JSON.parse and the replay's
 * own lookup are timed exactly (synchronous) and taken out of the span that was active when they ran; the engine and the session never overlap.
 */
class Profiler {
  active = false;
  spanTime: Record<Span, number> = { engine: 0, session: 0 };
  parseIn: Record<Span | 'none', number> = { engine: 0, session: 0, none: 0 };
  httpIn = 0;
  private depth: Record<Span, number> = { engine: 0, session: 0 };
  private started: Record<Span, number> = { engine: 0, session: 0 };

  reset(): void {
    this.spanTime = { engine: 0, session: 0 };
    this.parseIn = { engine: 0, session: 0, none: 0 };
    this.httpIn = 0;
  }

  private current(): Span | 'none' {
    return this.depth.engine > 0 ? 'engine' : this.depth.session > 0 ? 'session' : 'none';
  }

  enter(span: Span): void {
    if (!this.active) return;
    if (this.depth[span]++ === 0) this.started[span] = performance.now();
  }

  leave(span: Span): void {
    if (!this.active) return;
    if (--this.depth[span] === 0) this.spanTime[span] += performance.now() - this.started[span];
  }

  parsed(ms: number): void {
    if (this.active) this.parseIn[this.current()] += ms;
  }

  replayed(ms: number): void {
    if (this.active) this.httpIn += ms;
  }
}

const profiler = new Profiler();

const originalParse = JSON.parse.bind(JSON) as typeof JSON.parse;
JSON.parse = ((text: string, reviver?: Parameters<typeof JSON.parse>[1]): unknown => {
  if (!profiler.active) return originalParse(text, reviver);
  const t = performance.now();
  try {
    return originalParse(text, reviver);
  } finally {
    profiler.parsed(performance.now() - t);
  }
}) as typeof JSON.parse;

/** Wraps methods of `target` so that the whole (async) call is a span of `span`. */
const instrument = (target: object, span: Span, only?: readonly string[]): void => {
  const proto = Object.getPrototypeOf(target) as object;
  const names = new Set([...Object.getOwnPropertyNames(proto), ...Object.getOwnPropertyNames(target)]);
  for (const name of names) {
    if (name === 'constructor' || (only !== undefined && !only.includes(name))) continue;
    const desc =
      Object.getOwnPropertyDescriptor(proto, name) ?? Object.getOwnPropertyDescriptor(target, name);
    const fn: unknown = desc?.value;
    if (typeof fn !== 'function') continue;
    const original = fn as (...a: readonly unknown[]) => unknown;
    Object.defineProperty(target, name, {
      configurable: true,
      value: (...args: readonly unknown[]): unknown => {
        profiler.enter(span);
        let result: unknown;
        try {
          result = original.apply(target, [...args]);
        } catch (e) {
          profiler.leave(span);
          throw e;
        }
        if (!(result instanceof Promise)) {
          profiler.leave(span);
          return result;
        }
        return result.finally(() => profiler.leave(span));
      },
    });
  }
};

// ---- sources -----------------------------------------------------------------------------------------------------------------------------------

interface Answer {
  readonly status: number;
  readonly headers: Readonly<Record<string, string>>;
  readonly body: string;
  readonly failure?: string;
}

/** One request/answer source for a round. */
interface RoundSource {
  readonly at: number;
  readonly answer: (req: HttpRequest) => Answer | null;
}

/** A round as stored in a unit: `open()` gives a fresh source for one replay (a tape hands each recorded answer out once). */
interface RoundTemplate {
  readonly at: number;
  readonly open: () => RoundSource['answer'];
}

interface Unit {
  readonly label: string;
  readonly kind: 'golden' | 'tape';
  readonly manifest: SessionManifest;
  readonly prefs: Readonly<Record<string, unknown>>;
  /** Rounds in order; a golden scenario has several and keeps its engine, a tape has one. */
  readonly rounds: readonly RoundTemplate[];
  /** Tape coverage counters (filled in while replaying). */
  readonly stats: { asked: number; unmatched: number };
}

const GOLDEN_DIR = new URL('../../engine/test/golden/scenarios/', import.meta.url);

interface GoldenRoute {
  readonly url: string;
  readonly body?: string;
  readonly status?: number;
  readonly headers?: Readonly<Record<string, string>>;
  readonly json?: unknown;
}
interface GoldenScenario {
  readonly name: string;
  readonly prefs: Readonly<Record<string, unknown>>;
  readonly sessions: readonly {
    readonly id: string;
    readonly name: string;
    readonly phase: string;
    readonly repo: string;
    readonly branch?: string;
    readonly prs: readonly number[];
    readonly updatedAt: string;
  }[];
  readonly rounds: readonly { readonly at: string; readonly routes: readonly GoldenRoute[] }[];
}

const at = (s: string): number => {
  const v = parseISO(s);
  if (v === null || v === undefined) throw new Error(`bad date ${s}`);
  return v;
};

const manifestOf = (
  sessions: readonly {
    readonly id: string;
    readonly name: string;
    readonly repo: string;
    readonly branch?: string;
    readonly prs: readonly number[];
  }[],
  updatedAt: number,
): SessionManifest => ({
  sessions: sessions.map((x) => ({
    id: x.id,
    name: x.name,
    phase: 'working' as const,
    cwd: '',
    children: x.prs.map((n) => ({
      id: String(n),
      href: `https://github.com/${x.repo}/pull/${n}`,
      kind: 'pr' as const,
    })),
    updatedAt,
    cliVersion: '2.1.0',
  })),
  contexts: Object.fromEntries(
    sessions.map((x) => {
      const [owner = '', name = ''] = x.repo.split('/');
      return [
        x.id,
        { repo: { owner, name }, ...(x.branch === undefined ? {} : { branch: x.branch }), isWorktree: false },
      ] as const;
    }),
  ),
  formatUnreadable: false,
  total: sessions.length,
  timeZone: 'UTC',
  updatedAt,
});

const goldenUnits = (): readonly Unit[] =>
  readdirSync(GOLDEN_DIR)
    .filter((f) => f.endsWith('.json'))
    .sort()
    .map((f): Unit => {
      const s = JSON.parse(readFileSync(new URL(f, GOLDEN_DIR), 'utf8')) as GoldenScenario;
      return {
        label: s.name,
        kind: 'golden',
        manifest: manifestOf(s.sessions, at(s.rounds[0]?.at ?? '')),
        prefs: s.prefs,
        stats: { asked: 0, unmatched: 0 },
        rounds: s.rounds.map((r) => ({
          at: at(r.at),
          open:
            () =>
            (req): Answer | null => {
              const hit = r.routes.find(
                (x) => req.url.includes(x.url) && (x.body === undefined || (req.body ?? '').includes(x.body)),
              );
              if (hit === undefined) return null;
              return {
                status: hit.status ?? 200,
                headers: hit.headers ?? {},
                body: hit.json === undefined ? '' : JSON.stringify(hit.json),
              };
            },
        })),
      };
    });

interface TapeEntry {
  readonly seq?: number;
  readonly method: string;
  readonly path: string;
  readonly query?: string | null;
  readonly status: number;
  readonly headers: Readonly<Record<string, string>>;
  readonly body: string;
  readonly failure?: string | null;
}
interface Tape {
  readonly now: string;
  readonly round: number;
  readonly tape: readonly TapeEntry[];
}

const rawPath = (url: string): string => url.replace(/^[a-z]+:\/\/[^/]+/, '');

/** The key the Swift `TapeReplay` uses: method and raw path, with the GraphQL query text for POST /graphql. */
const requestKey = (req: HttpRequest): string => {
  if (req.method === 'POST' && req.body !== undefined) {
    const q = (originalParse(req.body) as { query?: string }).query;
    if (q !== undefined) return `POST /graphql\n${q}`;
  }
  return `${req.method} ${rawPath(req.url)}`;
};

/**
 * Sessions the tape's GraphQL queries stand for (the tape does not carry the manifest the Swift client had): one session per `pullRequest` alias in
 * the order of the aliases, then one per `ref` alias. The engine builds its query text from the session order, so the text matches the tape's.
 */
const sessionsOfTape = (
  tape: Tape,
): readonly { id: string; name: string; repo: string; branch?: string; prs: readonly number[] }[] => {
  const prs: { repo: string; pr: number }[] = [];
  const refs: { repo: string; branch: string }[] = [];
  const seen = new Set<string>();
  for (const e of tape.tape) {
    if (e.query === undefined || e.query === null) continue;
    for (const m of e.query.matchAll(
      /t\d+: repository\(owner: "([^"]+)", name: "([^"]+)"\) \{ (?:pullRequest\(number: (\d+)\)|ref\(qualifiedName: "refs\/heads\/([^"]+)"\))/g,
    )) {
      const repo = `${m[1] ?? ''}/${m[2] ?? ''}`;
      const key = `${repo}#${m[3] ?? ''}@${m[4] ?? ''}`;
      if (seen.has(key)) continue;
      seen.add(key);
      if (m[3] !== undefined) prs.push({ repo, pr: Number(m[3]) });
      else if (m[4] !== undefined) refs.push({ repo, branch: m[4] });
    }
  }
  return [
    ...prs.map((x, i) => ({ id: `p${i}`, name: `session ${i}`, repo: x.repo, branch: `b${i}`, prs: [x.pr] })),
    ...refs.map((x, i) => ({ id: `r${i}`, name: `branch ${i}`, repo: x.repo, branch: x.branch, prs: [] })),
  ];
};

const tapeUnit = (file: string, label: string): Unit => {
  const tape = JSON.parse(readFileSync(file, 'utf8')) as Tape;
  const when = at(tape.now);
  const stats = { asked: 0, unmatched: 0 };
  return {
    label,
    kind: 'tape',
    manifest: manifestOf(sessionsOfTape(tape), when),
    prefs: {},
    stats,
    rounds: [
      {
        at: when,
        // a fresh queue per replay, like TapeReplay: each recorded answer is handed out once
        open: (): RoundSource['answer'] => {
          const queues = new Map<string, TapeEntry[]>();
          for (const e of tape.tape) {
            const key = `${e.method} ${e.path}${e.query === undefined || e.query === null ? '' : `\n${e.query}`}`;
            queues.set(key, [...(queues.get(key) ?? []), e]);
          }
          return (req): Answer | null => {
            stats.asked += 1;
            const e = queues.get(requestKey(req))?.shift();
            if (e === undefined) {
              stats.unmatched += 1;
              return null;
            }
            // a recorded 304 carries the cached body: a cold engine has no ETag, so it gets the 200 it stands for
            return { status: e.status === 304 ? 200 : e.status, headers: e.headers, body: e.body };
          };
        },
      },
    ],
  };
};

// ---- measurement -------------------------------------------------------------------------------------------------------------------------------

interface Sample {
  readonly unit: string;
  readonly kind: Unit['kind'];
  readonly polled: boolean;
  readonly iteration: number;
  /** CPU of the process (user + system) over the step, ms. */
  readonly cpuMs: number;
  readonly parseMs: number;
  readonly logicMs: number;
  readonly cryptoMs: number;
  readonly otherMs: number;
  readonly httpBytes: number;
}

const cpuMs = (u: NodeJS.CpuUsage): number => (u.user + u.system) / 1000;

interface World {
  readonly runtime: AgentRuntime;
  readonly engine: Engine;
  readonly ports: ReturnType<typeof fakePorts>;
  readonly ownerSession: RelaySession;
  readonly relay: FakeRelay;
  readonly bytes: { value: number };
  readonly setRound: (r: RoundSource) => void;
  readonly polls: { value: number };
}

const buildWorld = async (unit: Unit): Promise<World> => {
  const base = fakePorts();
  // the clock is at the round's time before anything is published: a manifest from the future is not accepted
  base.clock.wall = unit.rounds[0]?.at ?? base.clock.wall;
  const relay = new FakeRelay();
  relay.now = (): number => base.clock.now();
  const now = (): number => base.clock.now();
  const owner: DeviceIdentity = seedIdentity(1);
  const agent: DeviceIdentity = seedIdentity(3);
  const ownerSession = sessionFor(relay, owner, 'mac', 'owner', new Map([[agent.deviceId, 'agent']]), now);
  const agentSession = sessionFor(
    relay,
    agent,
    'agent-vm',
    'agent',
    new Map([[owner.deviceId, 'owner']]),
    now,
  );
  let current: RoundSource | null = null;
  const bytes = { value: 0 };
  const http = {
    send: (req: HttpRequest): Promise<HttpResponse> => {
      const t = performance.now();
      try {
        const a = current?.answer(req) ?? null;
        if (a === null) return Promise.reject({ kind: 'offline' });
        bytes.value += a.body.length;
        return Promise.resolve({
          status: a.status,
          headers: Object.fromEntries(Object.entries(a.headers).map(([k, v]) => [k.toLowerCase(), v])),
          body: a.body,
        });
      } finally {
        profiler.replayed(performance.now() - t);
      }
    },
  };
  const ports: HostPorts = { ...base, http };
  const engine = await createEngine(ports, {
    githubAPI: 'https://api.github.com',
    mode: 'follower',
    checkpoint: 'none',
  });
  engine.setPrefs(splitLegacyPrefs(unit.prefs));
  const runtime = new AgentRuntime({
    session: agentSession,
    engine,
    kind: 'agent-vm',
    clock: base.clock,
    delay: () => new Promise<void>(() => undefined),
    log: () => undefined,
  });
  await ownerSession.publishManifest(
    new WireJson(
      encodeBody('manifest', {
        sessions: unit.manifest,
        prefs: defaultDevicePrefs('UTC'),
        timeZone: 'UTC',
        publishedAt: base.clock.now(),
      }),
    ),
  );
  const polls = { value: 0 };
  // the engine's polls and everything the session does (sign, seal, open, compress) are the two things worth telling apart from the rest
  instrument(engine, 'engine', [
    'pollNow',
    'tick',
    'view',
    'exportHandoff',
    'importHandoff',
    'planDeliveries',
    'setSources',
  ]);
  const pollNow = engine.pollNow.bind(engine);
  Object.defineProperty(engine, 'pollNow', {
    configurable: true,
    value: (...a: Parameters<Engine['pollNow']>): ReturnType<Engine['pollNow']> => {
      polls.value += 1;
      return pollNow(...a);
    },
  });
  instrument(agentSession, 'session');
  return {
    runtime,
    engine,
    ports: base,
    ownerSession,
    relay,
    bytes,
    polls,
    setRound: (r) => {
      current = r;
      base.clock.wall = r.at;
    },
  };
};

const measureStep = async (w: World): Promise<Omit<Sample, 'unit' | 'kind' | 'iteration'>> => {
  profiler.reset();
  profiler.active = true;
  const polls0 = w.polls.value;
  const bytes0 = w.bytes.value;
  const cpu0 = process.cpuUsage();
  const t0 = performance.now();
  await w.runtime.tick();
  const wall = performance.now() - t0;
  const cpu = cpuMs(process.cpuUsage(cpu0));
  profiler.active = false;
  const t = profiler;
  const parse = t.parseIn.engine + t.parseIn.session + t.parseIn.none;
  const covered = t.spanTime.engine + t.spanTime.session + t.parseIn.none;
  return {
    polled: w.polls.value > polls0,
    cpuMs: cpu,
    parseMs: parse,
    // the replay's own lookup is the host's, not the engine's
    logicMs: Math.max(0, t.spanTime.engine - t.httpIn - t.parseIn.engine),
    cryptoMs: Math.max(0, t.spanTime.session - t.parseIn.session),
    otherMs: Math.max(0, wall - covered),
    httpBytes: w.bytes.value - bytes0,
  };
};

/** Runs a unit once and returns one sample per tick that matters (ticks until the poll step, then one forced poll per further round). */
const runUnit = async (unit: Unit, iteration: number): Promise<readonly Sample[]> => {
  const w = await buildWorld(unit);
  const out: Sample[] = [];
  const push = (s: Omit<Sample, 'unit' | 'kind' | 'iteration'>): void => {
    out.push({ unit: unit.label, kind: unit.kind, iteration, ...s });
  };
  const first = unit.rounds[0];
  if (first === undefined) return out;
  // not measured: connect, take the lease, learn the sessions from the relay. GitHub is "offline" meanwhile, so no recorded answer is used up and
  // the engine starts the measured round without any cache.
  w.setRound({ at: first.at, answer: () => null });
  w.runtime.start();
  for (let i = 0; i < 4; i++) {
    await w.runtime.tick();
    w.ports.clock.advance(1000);
  }
  for (const t of unit.rounds) {
    w.setRound({ at: t.at, answer: t.open() });
    w.runtime.pokePoll();
    push(await measureStep(w));
  }
  // an idle alarm: nothing is due, the lease is renewed and the relay is looked at
  w.setRound({ at: first.at, answer: () => null });
  w.ports.clock.advance(10_000);
  push(await measureStep(w));
  return out;
};

// ---- statistics --------------------------------------------------------------------------------------------------------------------------------

const quantile = (sorted: readonly number[], q: number): number => {
  if (sorted.length === 0) return Number.NaN;
  const i = Math.min(sorted.length - 1, Math.max(0, Math.ceil(q * sorted.length) - 1));
  return sorted[i] ?? Number.NaN;
};

interface Row {
  readonly name: string;
  readonly n: number;
  readonly p50: number;
  readonly p95: number;
  readonly p99: number;
  readonly max: number;
  readonly meanParse: number;
  readonly meanLogic: number;
  readonly meanCrypto: number;
  readonly meanOther: number;
}

const rowOf = (name: string, xs: readonly Sample[]): Row => {
  const sorted = xs.map((x) => x.cpuMs).sort((a, b) => a - b);
  const mean = (f: (s: Sample) => number): number =>
    xs.length === 0 ? Number.NaN : xs.reduce((a, s) => a + f(s), 0) / xs.length;
  return {
    name,
    n: xs.length,
    p50: quantile(sorted, 0.5),
    p95: quantile(sorted, 0.95),
    p99: quantile(sorted, 0.99),
    max: sorted[sorted.length - 1] ?? Number.NaN,
    meanParse: mean((s) => s.parseMs),
    meanLogic: mean((s) => s.logicMs),
    meanCrypto: mean((s) => s.cryptoMs),
    meanOther: mean((s) => s.otherMs),
  };
};

const f = (n: number): string => (Number.isNaN(n) ? '-' : n.toFixed(2));

const table = (rows: readonly Row[]): string =>
  [
    '| population | n | p50 | p95 | p99 | max | parse | logic | crypto | other |',
    '|---|---|---|---|---|---|---|---|---|---|',
    ...rows.map(
      (r) =>
        `| ${r.name} | ${r.n} | ${f(r.p50)} | ${f(r.p95)} | ${f(r.p99)} | ${f(r.max)} | ${f(r.meanParse)} | ${f(r.meanLogic)} | ${f(r.meanCrypto)} | ${f(r.meanOther)} |`,
    ),
  ].join('\n');

/** The cost of the signed relay requests a step makes (the in-memory relay does not sign): Ed25519 sign + SHA-256 per request. */
const signingCost = async (): Promise<{ readonly perRequestMs: number }> => {
  const { RelayHttpClient, identityOf, MemoryKeyStore } = await import('@waitboard/relay-crypto');
  const identity = identityOf(new MemoryKeyStore());
  const transport = (): Promise<{ status: number; headers: Record<string, string>; body: Uint8Array }> =>
    Promise.resolve({
      status: 200,
      headers: { 'content-type': 'application/json' },
      body: new TextEncoder().encode(
        '{"lease":{"state":"FREE","epoch":1},"offer":false,"demand":{"viewers":0,"waits":0}}',
      ),
    });
  const client = new RelayHttpClient('https://relay.example', identity, transport, () => Date.now());
  const status = { eligible: true, score: 0, tier: 'agent', viewing: false, protocol: 1, schema: 1 } as const;
  for (let i = 0; i < 50; i++) await client.postStatus(status);
  const times: number[] = [];
  for (let i = 0; i < 400; i++) {
    const c0 = process.cpuUsage();
    await client.postStatus(status);
    times.push(cpuMs(process.cpuUsage(c0)));
  }
  times.sort((a, b) => a - b);
  return { perRequestMs: quantile(times, 0.5) };
};

// ---- main --------------------------------------------------------------------------------------------------------------------------------------

const argOf = (name: string): string | undefined => {
  const i = process.argv.indexOf(name);
  return i < 0 ? undefined : process.argv[i + 1];
};

const main = async (): Promise<void> => {
  const iterations = Number(argOf('--iterations') ?? '30');
  const tapeDirs = (argOf('--tapes') ?? process.env['WB_BENCH_TAPES'] ?? '')
    .split(':')
    .filter((d) => d !== '');
  const units: Unit[] = [...goldenUnits()];
  for (const dir of tapeDirs) {
    const files = readdirSync(dir)
      .filter((x) => x.endsWith('.json'))
      .sort();
    files.forEach((file, i) =>
      units.push(
        tapeUnit(join(dir, file), `real-${tapeDirs.indexOf(dir)}-${String(i + 1).padStart(3, '0')}`),
      ),
    );
  }
  const samples: Sample[] = [];
  for (let it = 0; it < iterations; it++) {
    for (const unit of units) {
      for (const s of await runUnit(unit, it)) samples.push(s);
    }
  }
  const warm = samples.filter((s) => s.iteration >= 3);
  const cold = samples.filter((s) => s.iteration === 0);
  const rows: Row[] = [];
  for (const kind of ['golden', 'tape'] as const) {
    const label = kind === 'golden' ? 'golden' : 'real tapes (local)';
    const ofKind = (xs: readonly Sample[]): readonly Sample[] => xs.filter((s) => s.kind === kind);
    if (ofKind(samples).length === 0) continue;
    rows.push(
      rowOf(
        `${label}: poll step, warm`,
        ofKind(warm).filter((s) => s.polled),
      ),
    );
    rows.push(
      rowOf(
        `${label}: poll step, first run (cold JIT)`,
        ofKind(cold).filter((s) => s.polled),
      ),
    );
    rows.push(
      rowOf(
        `${label}: idle step, warm`,
        ofKind(warm).filter((s) => !s.polled),
      ),
    );
  }
  const sign = await signingCost();
  const coverage = units
    .filter((u) => u.kind === 'tape')
    .reduce((a, u) => ({ asked: a.asked + u.stats.asked, unmatched: a.unmatched + u.stats.unmatched }), {
      asked: 0,
      unmatched: 0,
    });
  // the rule of engine DESIGN 6.4: p99 of a whole round (one step, plus the signed requests it makes) under 8 ms means the Free plan could work
  const REQUESTS_PER_STEP = 5;
  const withSigning = rows
    .filter((r) => r.name.includes('poll step'))
    .map(
      (r) =>
        `${r.name}: p99 ${f(r.p99)} + ${REQUESTS_PER_STEP} x ${f(sign.perRequestMs)} signing = ${f(r.p99 + REQUESTS_PER_STEP * sign.perRequestMs)} ms (${r.p99 + REQUESTS_PER_STEP * sign.perRequestMs < 8 ? 'under' : 'over'} 8 ms)`,
    );
  const heaviest = [...new Set(warm.filter((s) => s.kind === 'tape' && s.polled).map((s) => s.unit))]
    .map((unit) => {
      const xs = warm.filter((s) => s.unit === unit && s.polled);
      return {
        unit,
        p50: quantile(
          xs.map((x) => x.cpuMs).sort((a, b) => a - b),
          0.5,
        ),
        kb: (xs[0]?.httpBytes ?? 0) / 1024,
      };
    })
    .sort((a, b) => b.p50 - a.p50)
    .slice(0, 5);
  const report = [
    `iterations: ${iterations} (warm = iterations 3..${iterations - 1}), node ${process.version}, ${process.platform}/${process.arch}`,
    `units: ${units.filter((u) => u.kind === 'golden').length} golden scenarios, ${units.filter((u) => u.kind === 'tape').length} tapes`,
    `all times are ms of process CPU (user+system) per step; parse/logic/crypto/other are mean ms of the step`,
    '',
    table(rows),
    '',
    `relay request signing (Ed25519 + SHA-256, not in the in-memory relay): p50 ${f(sign.perRequestMs)} ms per signed request`,
    ...withSigning,
    ...(heaviest.length > 0
      ? [
          'heaviest tapes (anonymous labels): ' +
            heaviest
              .map((h) => `${h.unit} p50 ${f(h.p50)} ms for ${h.kb.toFixed(0)} KB of replies`)
              .join('; '),
        ]
      : []),
    ...(coverage.asked > 0
      ? [
          `tape coverage: the engine asked ${coverage.asked} requests, ${coverage.unmatched} (${((100 * coverage.unmatched) / coverage.asked).toFixed(1)}%) were not on the tape ` +
            '(a cold engine asks for repository discovery and backfill that the recorded warm client did not repeat: those are answered offline, so cold-start work is missing from these numbers)',
        ]
      : []),
  ].join('\n');
  console.log(report);
  const out = argOf('--json');
  if (out !== undefined) {
    // labels and numbers only: nothing from a tape's content
    writeFileSync(
      out,
      `${JSON.stringify({ rows, signMs: sign.perRequestMs, coverage, withSigning, heaviest }, null, 2)}\n`,
    );
  }
};

if (import.meta.url === pathToFileURL(process.argv[1] ?? '').href) await main();
