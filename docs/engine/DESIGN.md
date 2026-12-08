# WaitBoard engine: one TypeScript business-logic engine for every platform

Status: design, not implemented. Branch `engine/ts` (from `d6d4c6f`). Companion to `docs/relay/DESIGN.md` (cited as "relay N.N").

The engine is the code that decides **what to ask GitHub, when, and what the answers mean**. Today it is Swift (`WaitBoardCore`) and runs on the Mac, the Linux agent and (planned) iOS. This document moves it to one TypeScript package that runs in JavaScriptCore (Mac, iOS), Node (VM agent) and a Cloudflare Durable Object (cloud agent), and leaves every platform's infrastructure native.

## 0. Scope

### Goals

- One implementation of: GitHub access (endpoints, ETag/304, rate-limit tracking), `PollPolicy` cadence and the active interval, `UsageMeter` and quota protection, `RunTracker`, wait targets and verdicts, merge-train status, notification event detection (`NotifyEngine` up to `NoticeEvent`), delivery planning, handoff export/import, view composition, board model.
- Requirement changes land in TS once and reach every platform with the next bundle.
- The relay protocol (`docs/relay/DESIGN.md`) is unchanged on the wire. A Swift-engine device and a TS-engine device interoperate on the same relay during the whole migration.
- Nothing in the engine assumes Apple: no Foundation semantics, no `Bundle`, no `Calendar`, no file paths (section 11.4).

### Non-goals

- Moving crypto or trust into the engine. Apple keeps `WaitBoardRelay` (Swift, reviewed). Agents get a TS twin of the client-side crypto (`relay-crypto`, section 5) that must pass the same conformance suite (section 11.3).
- Moving UI, localized text, notification delivery, persistence, Keychain, network transport, or power/sleep sensing.
- Changing the relay server (`relay/`) beyond hosting the cloud agent (section 6).

### Invariants

- **Standalone unchanged in behaviour.** A Mac with the TS engine makes the same GitHub request sequence as the Swift engine (shadow mode proves it, section 7).
- **The engine never holds a secret.** No GitHub token, vault key or private key enters the engine heap. The host adds the `Authorization` header (2.2).
- **The engine never touches the network itself.** All I/O goes through injected ports.
- **No JIT or `eval` requirement.** The bundle runs in JSC without JIT (iOS third-party apps), QuickJS and Hermes.

### Terms

| Term | Meaning |
|---|---|
| Engine | `@waitboard/engine`, the TS package; shipped as one IIFE bundle |
| Host | The native program that embeds the engine and implements its ports (Mac app, iOS app, Node agent, `CloudAgent` DO) |
| Port | An interface the host implements and injects (`HostPorts`, 2.2) |
| Board model | Locale-neutral board (rows, tones, numbers, message descriptors). The host renders it to text |
| Message descriptor | `{key, args}`: what to say, not how. The host turns it into a localized string |
| Tape | A recorded poll round: the requests the Swift engine made and the replies it got (shadow mode, golden tests, CPU benchmarks) |
| Wire v1 | The JSON shapes Swift `Codable` emits today for views, handoffs, events, waits, manifests |

## 1. Boundary list

Classification of every file in `Sources/WaitBoardCore/` (38 files). **Move**: the whole file becomes TS. **Stay**: remains Swift infrastructure. **Split**: logic moves, the platform part stays.

| File | Verdict | What goes where, and why |
|---|---|---|
| `Actions.swift` | Move | Job/runner parsers, `ActionsFetcher`, `QueuePacing`, `QueueEstimator`, `Reconcile`: GitHub semantics and pacing, no platform code |
| `BoardBuilder.swift` | Split | Row selection, ordering, tones, estimates, banners → engine `buildBoard()` emitting a board model; the 51 `L()`/`LF()` calls become message descriptors rendered by the host |
| `BoardModel.swift` | Split | Types move as locale-neutral model; computed text (`Copy.*` in `trainRunning`, `posText`) moves to the host renderer |
| `CheckQuery.swift` | Move | GraphQL query builder and parser, `CheckTarget`, `CheckSnapshot`: core GitHub logic |
| `Copy.swift` | Stay | The UI vocabulary; localized text is platform work |
| `Deflate.swift` | Stay | Envelope compression is part of sealing (host). TS hosts use `CompressionStream`/`zlib` |
| `DeliveryPlanner.swift` | Move | Per-device preference, quiet hours, mute, targeting: business rules that change with requirements |
| `Demo.swift` | Split | Synthetic data → engine `demo` fixtures (board model); rendering of the demo boards for view snapshots stays |
| `Engine.swift` | Move | The orchestration: plan, poll phases, hot repos, backfill, runner histories. `Parallel`/`DispatchGroup` become an async pool of 6 |
| `EngineState.swift` | Move | `EngineView`/`EngineState` composition, export/import/apply |
| `Gantt.swift` | Split | Lanes, gaps, utilization, capacity estimates → engine; `clockText`, tooltip strings, `DateFormatter` → host |
| `GitHub.swift` | Split | `GitHubClient` logic (ETag cache, 401 retry, rate headers, failure mapping), `URLSafety`, `PollPolicy`, `UsageMeter`, `UsageCategory` → engine. `URLSessionTransport` → host `http` port |
| `History.swift` | Split | SQLite file, schema, migrations → host (`series` port, 2.2). Medians, purge policy, gantt queries over rows, notified-key semantics → engine |
| `HookRewriter.swift` | Stay | Claude Code hook rewriting runs once per shell command on the Mac; a JS VM per hook call costs more than the logic is worth, and no other platform runs hooks |
| `Hover.swift` | Stay | Pointer interaction state |
| `Loc.swift` | Stay | Localization lookup |
| `LogSafe.swift` | Stay | Swift-side log sanitizing. The engine passes structured log fields; every host sanitizes (TS hosts get a TS twin) |
| `NotifyEngine.swift` | Split | `events()`, the trackers (`lastOutcome`, `recent`, `runnerAlerted`, `trainAlerted`), mute summary, local filtering → engine, emitting `NoticeEvent`. `Notice`, `NoticeRenderer` → host |
| `Paths.swift` | Stay | Filesystem layout per platform |
| `Prefs.swift` | Split | Types, `isRunnerArchHidden`, `isMuted`, `inQuietHours` (with a zone-offset port) → engine. `decodeTolerant` from UserDefaults → host |
| `RefreshGate.swift` | Stay | Panel refresh glyph timing |
| `RepoDiscovery.swift` | Split | Candidate parsing, filter, probe, `WatchedRepoList`, `TrainList` → engine; `pushedText` → host |
| `RepoResolver.swift` | Split | `RepoRef`, `GitContext`, `parseRemote` → engine; `resolve(cwd:)` reads `.git` files → host (Mac only) |
| `RunnerSummary.swift` | Split | `RunnerArch.normalize`, ordering, queued counts → engine; `archText`, `queueText`, `orgText` → host |
| `RunTracker.swift` | Move | Run listing, wait satisfaction, failed-job lookups: the core of `waitboard wait` |
| `SafeURL.swift` | Stay | Gate before `NSWorkspace.open`; each platform guards its own URL opener |
| `Session.swift` | Split | `Session` types and the lenient `state.json` parser → engine (the Claude Code format changes, so parsing belongs where requirements change); `SessionLoader` directory reading → host |
| `TokenProvider.swift` | Stay | Token sources (`gh`, PAT env, device flow) are host; the engine only sees `tokens` (2.2) |
| `Train.swift` | Move | `TrainConfig` parse, `effective` merge |
| `TrainFetcher.swift` | Move | Merge-train REST reads with ETag, `due` cadence |
| `TrainNote.swift` | Split | Comment classification (English and older Chinese wording, `isRemoval`, `dropReason`) → engine as `{kind, args}`; the one-line summaries → host |
| `TrainStatus.swift` | Split | `TrainData`, `TrainLogic` (phase, landed, stalled), `TrainStatusBuilder` rows → engine; `TrainText` → host |
| `UsageLog.swift` | Split | `HourlyUsageLogger` hour roll-over and the `usage.log` line format (not localized) → engine; file append → host |
| `Util.swift` | Split | `parseISO`, median → engine; `Fmt.*` → host; `Parallel` replaced by the async pool |
| `WaitBoardVersion.swift` | Stay | App version. The engine has its own `ENGINE_VERSION` |
| `WaitEvaluator.swift` | Split | `evaluate(_:state:)` verdict rules → engine (exported pure function); `WaitArgParser`, `short()`, CLI output → host. See decision 3 (section 13) |
| `WaitModel.swift` | Split | `WaitRequest`, `WaitState` (the `state.json` contract) → engine; `WaitFiles`, `WaitRequestStore`, `writeAtomically` → host |
| `WatchSource.swift` | Split | `EngineMode`, `SessionManifest`, `ManifestWatchSource`, `UnionWatchSource` merge rules → engine; `LocalWatchSource` → host feeds sessions and contexts through `setSources` |

**Totals: 8 move, 11 stay, 19 split.** Measured in lines, roughly 4,100 of Core's 5,710 lines end up in the engine.

`WaitBoardRelay` (Swift) is not part of the engine. It stays on Apple platforms. Its pure business parts that sit in `RelayRuntime.swift` move into the engine so that the Swift runtime and the TS agent runtime stay thin and identical in behaviour:

| `RelayRuntime` part | Engine function |
|---|---|
| `plan(now:)`: open prefs, events, planner | `engine.planDeliveries(devices, notifyOn)` |
| `mergedWaiters(local:now:)` | `engine.setWaiters(local, remote)` |
| `ManifestCache.merge`, manifest union | `engine.setSources({manifests})` |
| `deliverLocally` dedupe keys (`delivered:<id>`) | `engine.markDelivered(id)` over the `series` port |

## 2. Engine API

### 2.1 Shape

The engine is a state machine with pure helpers. The host drives it from one logical thread: every call into the engine is serialized (one JS context, one queue). Calls that need I/O return Promises; the engine never starts work on its own timer.

```
   host (Swift / Node / DO)                     engine (TS)
   ------------------------                     -----------
   tick(now) ---------------------------------> due? run poll phases
                     <------------- http.send()  (via ports)
                     <------------- series.append()
   <---------------------------------- TickResult {view?, events, waitState, nextWakeAt}
   seal + publish / deliver / write state.json
```

### 2.2 Host ports

```ts
// packages/engine/src/ports.ts. Every port is required; tests use in-memory fakes.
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
  readonly url: string;                        // absolute, built from EngineInit.githubAPI + a URLSafety-checked path
  readonly headers: Readonly<Record<string, string>>; // Accept, User-Agent, If-None-Match, Content-Type
  readonly body?: string;                      // GraphQL JSON
  readonly auth: 'github';
  readonly timeoutMs: number;                  // 10_000, as URLSessionTransport today
  readonly category: UsageCategory;            // for host-side logging only
}
export interface HttpResponse {
  readonly status: number;                     // 304 must be passed through, never replaced by a cached 200
  readonly headers: Readonly<Record<string, string>>; // names lowercased; must include x-ratelimit-* and etag when present
  readonly body: string;                       // UTF-8 text; empty for 304
}
export type HttpFailure = { readonly kind: 'offline' | 'timeout' | 'tls' | 'cancelled' };
export interface HttpPort {
  /** Rejects only with HttpFailure. Requirements: no HTTP cache, no cookie store, at most 6 in flight is enforced by the engine. */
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
  /** Monotonic ms, arbitrary origin, counts sleep (Darwin ContinuousClock, Linux CLOCK_BOOTTIME). Used for pacing deltas only. */
  monotonic(): number;
}

export interface SchedulerPort {
  /** Call engine.tick() at or after atMs (wall clock), or never (null). Replaces any earlier request. DO: setAlarm; Node: setTimeout; JSC: DispatchSourceTimer. */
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
export interface SeriesRow { readonly key: string; readonly at: number; readonly data: string }
export interface SeriesPort {
  append(table: SeriesTable, rows: readonly SeriesRow[]): Promise<void>;
  /** Rows with from <= at < to, optional key prefix, ascending by at, at most limit. */
  query(table: SeriesTable, q: { readonly from: number; readonly to?: number; readonly keyPrefix?: string; readonly limit?: number }): Promise<readonly SeriesRow[]>;
  has(table: SeriesTable, keys: readonly string[]): Promise<ReadonlySet<string>>;
  purge(table: SeriesTable, before: number): Promise<void>;
}

export type LogLevel = 'debug' | 'info' | 'warn' | 'error';
export interface LogPort {
  /** fields may hold GitHub-controlled strings; the host sanitizes (LogSafe) before writing. Never a token or a body. */
  log(level: LogLevel, event: string, fields?: Readonly<Record<string, string | number | boolean | null>>): void;
}

export interface EmitPort {
  /** Push-style notification for hosts that do not poll the getters (Node agent, DO). Synchronous, must not re-enter the engine. */
  emit(out: EngineOutput): void;
}

export interface ZonePort {
  /** UTC offset in minutes of IANA zone at atMs, or null if the zone is unknown. Lets the engine judge quiet hours without Intl. */
  offsetMinutes(zone: string, atMs: number): number | null;
}
```

Design notes:

- **Why `series` and not KV only.** Medians over the last 7 days of jobs, runner counts for 24 h and the 2 h usage window are range queries. On KV they would be full scans every poll. Every host already has SQLite (Swift `History`, `node:sqlite`, DO `ctx.storage.sql`).
- **Why the token stays in the host.** In JSC the token would otherwise sit in a garbage-collected heap that the Swift side cannot wipe, and every JS bug becomes a token-leak bug. The engine marks requests `auth: 'github'`; the host's `http` port adds `Authorization: bearer …` and nothing else. On 401 the engine calls `tokens.refresh()` and retries once, as `GitHubClient.perform` does today.
- **Why the engine owns no timers.** Workers bill CPU per invocation, JSC has no event loop, and determinism makes shadow comparison possible. `tick()` is idempotent: calling it early does nothing that is not due.

### 2.3 Engine surface

```ts
// packages/engine/src/index.ts
export const ENGINE_VERSION: string;            // semver of the bundle
export const WIRE_SCHEMAS: { readonly view: 1; readonly handoff: 1; readonly event: 1; readonly wait: 1; readonly manifest: 1 };

export interface EngineInit {
  readonly githubAPI: string;                   // 'https://api.github.com'
  readonly mode: EngineMode;                    // 'standalone' | 'holder' | 'follower' | 'degraded'
  readonly checkpoint: 'none' | 'everyRound';   // DO and Node agent: 'everyRound' (state survives eviction/restart)
}

export function createEngine(ports: HostPorts, init: EngineInit): Promise<Engine>;

export interface Engine {
  // configuration (cheap, synchronous)
  setMode(mode: EngineMode): void;
  setFence(fence: (() => boolean) | null): void;               // holder: false stops new requests (lease lost)
  setPrefs(p: { readonly shared: SharedPrefs; readonly device: DevicePrefs }): void;
  setSources(s: WatchInput): void;                             // local sessions+contexts (Mac) and manifests
  setWaiters(local: readonly WaitRequest[], remote: readonly WaitRequest[]): void;
  setDemand(external: boolean): void;                          // viewers or remote waits
  seenFailures(keys: readonly string[]): void;

  // work
  tick(): Promise<TickResult>;                                 // runs due phases: full poll or the wait fast lane
  pollNow(scope: 'board' | 'waitersOnly'): Promise<TickResult>;

  // observation (pure reads of engine state)
  board(): BoardModel;
  waitState(): WaitState;                                      // state.json body
  view(): Payload<'view'>;                                     // wire object, see 3
  usage(): UsageStats;
  nextIntervalMs(): number;
  runnerCatalog(): readonly { org: string; archs: readonly string[] }[];

  // relay
  applyView(p: Payload<'view'>): void;                         // follower; throws EngineSchemaError on invalid body
  exportHandoff(): Payload<'handoff'>;
  importHandoff(p: Payload<'handoff'>): void;
  localNotices(): readonly NoticeEvent[];                      // standalone/degraded: device prefs, quiet hours, mute applied
  planDeliveries(devices: readonly PlannerDevice[], notifyOn: NotifyOn): readonly PlannedEvent[];
  /** Holder: the Live Activity stage (start, update or end) the board calls for, at most one; relay DESIGN 7.5. `liveTrack`/`restoreLiveTrack` keep its memory across evictions. */
  planLive(devices: readonly LiveDevice[], holderId: string): readonly PlannedLive[];
  markDelivered(eventId: string): Promise<boolean>;            // false: already delivered
}

export interface TickResult {
  readonly polled: 'none' | 'board' | 'waitersOnly';
  readonly viewChanged: boolean;
  readonly events: readonly NoticeEvent[];                     // raw candidates (open prefs) for the holder
  readonly nextWakeAt: number;                                 // also passed to scheduler.wakeAt
  readonly requests: readonly RequestRecord[];                 // path, category, status, notModified; shadow diff + debug log
}

export type EngineOutput =
  | { readonly type: 'tick'; readonly result: TickResult }
  | { readonly type: 'failure'; readonly failure: GitHubFailure | null };

/** Pure exports: usable without an Engine (CLI, tests, other hosts). */
export { pollInterval, evaluateWait, parseSession, buildBoard, encodePayload, decodePayload };
```

`poll()` is split into the same phases as `Engine.poll` today: `checks → train → queue → backfill → runs → runnerHistories → discovery → trainStatus → purge`. Each phase checks the fence before its first request. A host with a per-invocation budget (the DO, 6.3) may call `tick({ phases: 'next' })` to run one phase per invocation; the default runs all due phases.

> Implementation note (step 1):
> - `view()`, `applyView()`, `exportHandoff()` and `importHandoff()` take and return decoded `Payload<T>` objects (`{schema, body}`); shape validation happens in `decodePayload`, and the engine only rejects an unknown `schema` number (`EngineSchemaError`). `encodePayload` writes the canonical bytes (3.2).
> - `tick({phases: 'next'})` is not implemented; `tick()` runs the whole cycle and `pollNow(scope)` takes the tracker scope (`board` or `waitersOnly`).
> - `TickResult.viewChanged` is true whenever a poll ran (no diffing of the view). `UsageStats.hourLine` is set only on the tick that finished an hour. `localNotices()` holds the notices evaluated by the last tick (standalone and degraded).
> - Quiet hours are evaluated inside the engine through the `zones` port, so a holder judges for each device in that device's zone.
> - `HistoryStore` is memory-first with write-through to `SeriesPort`; reads never wait on the port. Where Swift iterated dictionaries or sets, the engine sorts (ids, orgs, repos), so request order and event order are deterministic.

### 2.4 Outputs

| Output | Type | Consumer | Crosses the relay |
|---|---|---|---|
| View snapshot | `Payload<'view'>` (`EngineView` wire v1) | followers apply it; holder seals it as type 1 | yes |
| Handoff | `Payload<'handoff'>` (`EngineState` wire v1 + additions of relay 6.1) | next holder | yes, type 2 |
| Structured events | `NoticeEvent[]`, then `PlannedEvent[]` | host seals as type 3 / renders locally | yes |
| Board model | `BoardModel` | host renderer (panel, iOS view) | no |
| Wait state | `WaitState` | `state.json`, `waitboard wait`, `waitboard train` | inside the view |
| Quota line | `QuotaInfo {limit, remaining, resetAt?, usedThisHour}` (the tighter of REST and GraphQL, GraphQL on a tie; `usedThisHour` = GraphQL points + REST calls this app spent in the last hour) | iPhone home ("quota left N%") and Settings | holder computes it into `view.quota` and `BoardState.quota`; a follower returns the holder's |
| Usage | `UsageStats {graphqlPointsHour, restCallsHour, byCategory, rest, graphql, quotaLow, hourLine?}` | settings, `usage.log` (host appends `hourLine`), agent status | inside the view (`rate`, `quotaLow`) |

### 2.5 Who owns which state

| State | Owner | Persisted by | Notes |
|---|---|---|---|
| Snapshots, closed PRs, train data, queue, runner histories, failure, rates | engine (memory) | host via KV checkpoint when `checkpoint: 'everyRound'` | Mac today rebuilds cold on launch; keep that |
| ETag cache (pruned parsed bodies, relay 6.2) | engine | KV checkpoint, handoff | pruned per endpoint whitelist before it is stored |
| Pacing clocks (`queueAskedAt`, `runnersAskedAt`, `listedAt`, …) | engine | KV checkpoint, handoff | monotonic deltas, stored as wall ms in exports |
| RunTracker, waiters, acks | engine | KV checkpoint, handoff | |
| Notify trackers (`lastOutcome`, `recent`, alerted sets, suppressed counts) | engine | KV checkpoint, handoff | |
| Job/run durations, runner counts, usage events, notified/delivered keys, backfilled runs | engine decides | host `series` (SQLite) | Swift `history.sqlite` schema reused as-is, so shadow mode and rollback share one file layout |
| Prefs (shared + device) | host | host (UserDefaults, relay `sharedPrefs`, env) | given with `setPrefs` |
| Sessions, git contexts | host (Mac) | none | given with `setSources`; `cwd` never enters the engine |
| Token, keys, vault, trust, receiver record | host / crypto layer | Keychain, `KeyStore` | never in the engine |

## 3. Data formats

### 3.1 Principles

- The engine produces and consumes **plaintext objects** `{schema: number, body: …}` (relay 3.4 "Plaintext"). It never sees bytes of an envelope.
- `encodePayload(p)` returns the canonical JSON string: keys sorted recursively, no whitespace, `/` not escaped, dates in wire v1 form. Every host seals exactly this string, so all producers emit the same bytes for the same state (stable sizes for padding, stable hashes for "unchanged view", relay 5.4).
- `decodePayload(type, text)` validates against the schema (zod; 3.4) and rejects unknown `schema` values. Unknown fields are ignored (as Swift `Codable` does), so additive changes stay compatible.
- Numbers: integers only up to 2^53. Envelope counters (`seq`, `leaseEpoch`, capped at 2^40, relay 3.4) never enter the engine.

### 3.2 Wire v1: Swift-compatible shapes

During the migration a Swift Mac and a TS agent read each other's payloads, so wire v1 is **exactly what Swift `JSONEncoder` (`WaitJSON.encoder`) produces today**. The parts that are not obvious from the field list:

| Swift construct | Wire v1 form |
|---|---|
| `Date` | ISO 8601, seconds precision, UTC: `"2026-12-05T03:04:05Z"` (`.iso8601` drops milliseconds) |
| `TimeInterval` | JSON number, seconds |
| `enum` with associated values (`CheckTarget`, `GitHubFailure`) | synthesized `Codable`: `{"pr":{"_0":{"name":"api","owner":"acme"},"_1":12}}`, `{"branch":{"_0":{…},"_1":"main"}}`, `{"rateLimited":{"resetAt":"…"}}`, `{"offline":{}}`, `{"http":{"_0":502}}` |
| `[Int: T]` (`failedJobs`, `firstSeen`) | object with decimal string keys |
| `Set<T>` | array, order unspecified (engine sorts on encode) |
| Optional `nil` | key omitted |

The authoritative definition is a set of fixtures produced by the Swift encoder (`packages/engine/test/wire/v1/*.json`, generated by a Swift test, section 8.2); the TS codec must round-trip each byte-for-byte after canonicalization.

### 3.3 Payload bodies

Field lists are the current Swift types; TS types mirror them one to one in `packages/engine/src/wire/v1.ts`.

| Type id (relay 3.3) | Payload | Body (wire v1) | Producer → consumer |
|---|---|---|---|
| 1 `view` | `EngineView` | `snapshots[], closedPRs[], trainSnapshots[], trainData[], discoveredTrains[], queue, knownArchs{org:[arch]}, runnerHistories[], failure?, lastOK?, polledAt?, nextInterval, waitState, restRate?, graphqlRate?, quotaLow, quota?` (+ `historyDelta` once relay 6.1 is implemented) | holder engine → follower engines |
| 2 `handoff` | `EngineState` | `view` + `trainAskedAt, queueAskedAt, runnersAskedAt, listedAt, waiterPolledAt?, backfilledAt?, knownJobs[], deadRepos[], runnerOrgsGone[], waiters[], tracker{runs, failedJobs, prSnapshots, acks, listedAt, firstSeen}`; additions planned by relay 6.1 and implemented first in TS: `etagCache[{path, etag, body}]`, `usage[{minute, category, rest, graphql}]`, `notify{lastOutcome, recent, runnerAlerted, trainAlerted, suppressed}`, `notifiedKeys[]` (48 h), `historyTail` (24 h) | holder → next holder |
| 3 `event` | `{targets: [deviceId], event: NoticeEvent}` | `NoticeEvent`: `id, kind, rowKey?, passCount, failCount, entries[NoticeEntry]?, sessionKey?, dedupeKeys[], trainName?, stallText?, groupName?, queued?, oldestWait?, thresholdMinutes?` | holder → targets |
| 4 `manifest` | `DeviceManifest` | `sessions?: SessionManifest{sessions[], contexts{}, formatUnreadable, total, timeZone, updatedAt}, prefs: DevicePrefs, timeZone, publishedAt` | each device → holder |
| 5 `waitRequest` | `WaitRequest` | `id, kind (run|pr|sha), repo, run?, pr?, sha?, workflow?, createdAt, expiresAt` | Mac CLI → holder |
| 6 `sharedPrefs` | `SharedPrefs` | relay 8.5 list | owner → all |
| — local | `WaitState` | `state.json` contract, `currentVersion = 1`, unchanged | engine → CLI |
| — local | `BoardModel` | section 3.5 | engine → host renderer |

Types 7 (`deviceMeta`), 8 (`deviceStatus`) and 9 (`secret`) are not engine payloads; the host builds them.

`NoticeEvent.stallText` is a rendered string in today's Swift (a localization leak into the wire). Wire v1 keeps writing it for Swift readers; the TS engine adds `stall: {activityAgeSec, driver}` and renderers prefer it. Removing `stallText` is part of wire v2.

### 3.4 Schema source and validation

- TS types are the source of truth. Each payload has a zod schema next to it (the relay already depends on zod 4). `z.toJSONSchema()` writes `packages/engine/schema/<type>.v<n>.schema.json` at build; CI fails if the committed files differ.
- Inbound payloads (`applyView`, `importHandoff`, manifests, waits, events) are validated even though they are authenticated: a compromised or buggy device holds the vault key. Validation failures are dropped and logged (`schema_invalid`), the same as a failed envelope check.
- Hosts never decode `view`/`handoff`/`manifest` themselves; they move strings. Swift decodes only `BoardModel`, `WaitState` and `NoticeEvent` for rendering, from Codable mirrors generated from the JSON Schema (quicktype, committed, CI-checked).

> Implementation note (step 1):
> - Validation uses hand-written codec combinators (`src/wire/codec.ts`, `src/wire/v1.ts`) instead of zod; they decode with `DecodeFailure` paths, convert to `EngineSchemaError`, and keep the bundle small (the `zod` dependency in `package.json` is unused and can be dropped). The JSON Schema export of 3.4 is deferred.
> - `NoticeEvent` carries an optional structured `stall` next to the English `stallText`, which is still written for Swift. Swift ignores `stall`; the golden comparison drops it.
> - `EngineState` (handoff) has three TypeScript-only optional additions, `etagCache`, `notify` and `notifiedKeys`. Swift's `importState` carries none of them, so the golden handoff comparison runs on the Swift-parity part only.
> - `Prefs.trainRepos` is an array of normalized `TrainConfig` (custom decode with defaults, as Swift); `WaitState.trains` defaults to `[]` when absent.

### 3.5 Board model

The board model replaces `BoardState` text with descriptors. Example row:

```json
{
  "key": "acme/api#12", "tone": "fail", "sessionNames": ["fix-login"],
  "title": {"key": "row.pr", "args": {"repo": "acme/api", "number": 12}},
  "status": {"key": "status.failedOfTotal", "args": {"failed": 2, "total": 9}},
  "estimate": {"key": "fmt.about", "args": {"seconds": 420}},
  "checks": [{"name": "build", "status": "failure", "url": "https://github.com/…"}]
}
```

Descriptor keys are the current English source strings of `Localizable.strings` wherever one exists, so the Swift renderer is `LF(key, args…)` with argument order fixed per key in a generated table. Durations and clock times are passed as numbers; the host formats them (`Fmt.*`, `DateFormatter`, its own time zone). The rendered `BoardState` on the Mac equals today's text for every fixture (section 8.1).

> Implementation note (step 1): board text is never produced by the engine. Descriptor `args` are an ordered array whose items are scalars or nested `FmtArg`, `ListArg` and `Descriptor` values, so a renderer can fill any placeholder order; the descriptor types live in `src/descriptor.ts` and the board model field shapes in `src/board.ts` (the Swift `BoardState` rows with text replaced by descriptors).

### 3.6 Versioning

- Additive optional field: no bump.
- Removed field, changed meaning or shape: new schema number; readers accept the current and the previous number for one release.
- A writer writes the highest schema that every trusted device advertises. Devices already report "protocol and schema versions" in `deviceStatus` (relay 3.6); the engine gets that list from the host through `planDeliveries`/`setSources` input and picks the writer version.
- **Wire v2** (after phase 4, when no Swift engine is left on any device): tagged unions (`{"kind":"pr","repo":"acme/api","number":12}`), dates as epoch ms, `stallText` removed, handoff additions mandatory. Not before every Apple build in use runs the TS engine.

### 3.7 Alignment with the envelope (relay 3.4)

| Step | Who |
|---|---|
| Choose object type, `objectId`, lease epoch, `seq` | host runtime (Swift `RelaySession` or TS `relay-crypto`) |
| `encodePayload` → UTF-8 bytes | engine |
| Deflate above 1 KiB, pad to 1 KiB for types 1–3, seal, AAD | host crypto layer |
| Receiver checks (epoch, sender, holder, monotonicity, target) | host crypto layer, before the engine sees anything |
| `decodePayload` + schema validation + apply | engine |

The event id (`base32(SHA-256(collapseId || "|" || sorted dedupe keys))[0..16]`, relay 7.3) is computed by the crypto layer; the engine supplies `collapseId = event.id` and `dedupeKeys`.

## 4. JavaScriptCore bridge (Mac and iOS)

### 4.1 Components

```
  WaitBoard app / iOS app
        |
  EngineJS (Swift, new target)  ---- owns ---->  DispatchQueue "waitboard.engine.js" (serial)
        |                                         JSVirtualMachine + JSContext
        |  ports: URLSessionHTTP, SQLiteSeries,   |
        |  UserDefaultsKV, DispatchScheduler,     |  __wbHost (native functions, ids only)
        |  KeychainTokens, TimeZoneZones          |  waitboard-engine.js (IIFE)
        v
  WaitBoardRelay (Swift)  -- seals/opens payload strings, unchanged
```

### 4.2 Injecting the ports

- The context gets one object, `__wbHost`, with native functions created from `@convention(block)` closures. Arguments and results are **JSON strings and integers only**; no Swift object is exported, no `JSValue` is captured in a Swift closure (avoids retain cycles across the GC boundary and the cost of bridging large dictionaries).
- Async ports use a request id: JS calls `__wbHost.httpSend(id, requestJSON)`; Swift performs the request with an ephemeral `URLSession` (`urlCache = nil`, `requestCachePolicy = .reloadIgnoringLocalCacheData`, timeout 10 s, Authorization added from the token provider), then hops to the engine queue and calls `__wbResolve(id, responseJSON)` or `__wbReject(id, failureJSON)`. The JS shim keeps `Map<number, {resolve, reject}>`.
- Bodies: `String(decoding: data, as: UTF8.self)`. GitHub bodies are JSON text; `JSON.parse` runs inside JSC in native code.
- `kv`: UserDefaults suite `waitboard.engine` on the Mac, the app group suite on iOS (shared with the NSE only for `delivered` keys, which live in `series`). `series`: the existing `History` SQLite file through a new `HistorySeries` adapter (same tables).
- `scheduler.wakeAt`: one `DispatchSourceTimer` on the engine queue, replaced on every call. The app's existing poll scheduling (`Controller.schedulePoll`) is replaced by it.
- `zones.offsetMinutes`: `TimeZone(identifier:)?.secondsFromGMT(for:) / 60`.
- `clock.monotonic`: `ContinuousClock` (counts sleep, as the lease client uses).
- The shim also installs `console.log` → `log` port and nothing else. There is deliberately no `setTimeout`, `fetch` or `crypto` global, so engine code cannot depend on them.

> Implementation note (step 2): the ports are built in TypeScript (`packages/engine/src/hostShim.ts`, `installHost`, part of the bundle), so Swift only provides four native functions: `httpSend`, `log`, `zoneOffset` and `done`; `kv` and `series` live in JS memory (shadow mode seeds `series` from `History.seedRows`, which includes the `usage` rows so both meters report the same `usedThisHour`). A call is `__wbCall(callId, method, argsJSON)` with the methods `create`, `configure`, `importState`, `export` and `poll`; the Swift wrapper is `EngineJS.call(_:_:timeout:)`, not the typed API of 4.8 (that comes with step 3). `clock.now` and `monotonic` both return the `nowMs` Swift passes with `create` and `poll`. The 60 s wedge limit is a parameter of `call`; a wedged engine is never used again.

### 4.3 Promises and async

- JSC drains the microtask queue when the outermost API call into the VM returns. Every Swift → JS entry (`tick`, `__wbResolve`, setters) is one such call, so `await` continuations run before control returns to Swift. A bridge test asserts that a resolved fetch advances the engine to its next `await` within the same `__wbResolve` call.
- Swift API is `async`: `EngineJS.tick()` stores a continuation keyed by a call id; the JS shim calls `__wbHost.done(callId, resultJSON)` when the engine's Promise settles. Nothing blocks the engine queue while a request is in flight; up to 6 requests are outstanding (`GitHubClient.inFlight` today).

### 4.4 Threading

- `JSVirtualMachine` and its `JSContext` are created on, and only touched from, the engine queue. Every public `EngineJS` method does `queue.async` (or `withCheckedContinuation` around it). URLSession delegate callbacks and timers hop back to that queue before touching JS.
- The UI thread never calls into JS. The Controller already drives `Engine` from `work` (a serial queue); `EngineJS` takes that role.
- One VM per process. The iOS Notification Service Extension does not load the engine: it only opens events and renders `NoticeEvent` in Swift.

### 4.5 Errors

| Source | Path to Swift |
|---|---|
| JS exception thrown synchronously | `context.exceptionHandler` stores it; the entry function returns `{ok:false, error:{name, message, stack}}`; Swift throws `EngineJSError.script` |
| Engine-level failure (GitHub offline, rate limited) | Not an error: part of state (`failure`), as today |
| Port failure (URLSession error) | `__wbReject(id, {kind:'offline'})` → engine maps to `GitHubFailure.offline` |
| Schema failure on an inbound payload | `EngineJSError.schema(type)`; the runtime drops the object and logs |
| A call that does not settle within 60 s | Swift marks the engine `wedged`, logs, and (in shadow mode) disables the JS engine; in TS mode it recreates the VM and cold-starts. JSC offers no public way to interrupt running script on iOS (`JSContextGroupSetExecutionTimeLimit` is SPI), so engine code is written without unbounded loops and fuzzed in CI |

### 4.6 Bundle

- `esbuild packages/engine/src/bundle-entry.ts --bundle --format=iife --global-name=WaitBoardEngine --target=es2020 --minify-syntax --legal-comments=none --sourcemap=external`. No `--minify-identifiers`, so stack traces stay readable; size matters little.
- Output: `Sources/WaitBoardEngineJS/Resources/waitboard-engine.js` and `.js.map`, plus `waitboard-engine.sha256`. Expected size 150–300 KB (zod included).
- Built deterministically (pinned esbuild, sorted inputs). **Committed**, not built in a build phase: see 9.4.
- Language level: ES2020 syntax and built-ins only, enforced by `eslint-plugin-es-x` (`no-new-in-es2021` and later). No `BigInt` in the engine, no `Intl`, no `WeakRef`/`FinalizationRegistry`, no RegExp lookbehind, no `Date.parse` of anything but the engine's own ISO parser (engines differ on non-ISO input).

### 4.7 Memory and energy (estimates, to be measured in phase 2)

| Item | Estimate |
|---|---|
| JSC VM + context baseline | 3–5 MB |
| Bundle parsed + bytecode | 1–2 MB |
| Engine state: snapshots, queue, histories (24 h), tracker | 3–8 MB |
| ETag cache, pruned (relay 6.2: 300–600 KB of JSON) as parsed objects | 2–4 MB |
| Peak during a round (raw bodies of 200 replies before pruning, up to 12 × 240 KB) | +5–10 MB transient |
| **Total** | **~10–25 MB steady, < 40 MB peak** |

CPU per full round: the dominant cost is `JSON.parse` (native in JSC, unaffected by the missing JIT on iOS) plus engine logic. Mac (JIT): 5–15 ms per round at a 15 s cadence, < 0.1 % of one core. iOS (no JIT, foreground only): 15–50 ms per round. Network radio time dominates energy on iOS by two orders of magnitude, so the engine is not an energy concern; it is measured with Instruments (Time Profiler, Energy Log) in phase 2 and phase 4.

### 4.8 Swift wrapper API

```swift
// Sources/WaitBoardEngineJS/EngineJS.swift (macOS 13+, iOS 17+)
public struct EnginePorts {
    public var transport: HTTPTransport            // URLSession, adds Authorization from tokens
    public var tokens: GitHubTokenProvider
    public var series: SeriesStore                 // HistorySeries(history:)
    public var kv: KeyValueStore                   // UserDefaultsKV(suite:)
    public var log: (EngineLogLevel, String, [String: String]) -> Void
    public var emit: (EngineOutput) -> Void
}

public final class EngineJS {
    public init(bundle: URL = EngineJS.bundledScript, ports: EnginePorts, githubAPI: String, mode: EngineMode) async throws
    public func setMode(_ m: EngineMode) async
    public func setFence(_ fence: (@Sendable () -> Bool)?) async   // read on the engine queue before each phase
    public func setPrefs(shared: SharedPrefs, device: DevicePrefs) async
    public func setSources(_ s: WatchInput) async
    public func setWaiters(local: [WaitRequest], remote: [WaitRequest]) async
    public func setDemand(_ external: Bool) async
    public func tick() async throws -> TickResult
    public func pollNow(_ scope: PollScope) async throws -> TickResult
    public func board() async throws -> BoardModel           // decoded from JSON
    public func waitState() async throws -> WaitState
    public func viewPayload() async throws -> Data           // canonical JSON, sealed by RelaySession as-is
    public func applyView(_ payload: Data) async throws
    public func exportHandoff() async throws -> Data
    public func importHandoff(_ payload: Data) async throws
    public func localNotices() async throws -> [NoticeEvent]
    public func planDeliveries(_ devices: [PlannerDevice], notifyOn: NotifyOn) async throws -> [PlannedEvent]
    public var nextIntervalSeconds: TimeInterval { get async }
}
```

`RelaySession.publishView` gains overloads that take `Data` (already canonical JSON) instead of an `Encodable` value; everything else in `WaitBoardRelay` is untouched.

## 5. Node agent (replaces `waitboard-agent`)

### 5.1 Package and behaviour

`@waitboard/agent` (`packages/agent`), CLI `waitboard-agent run | pair '<link>' | leave | status`, the same environment as relay 8.1 (`GH_TOKEN`, `GH_TOKEN_FILE`, `WB_DATA_DIR`, `WB_PAIRING_LINK`, `WB_AGENT_NAME`, `WB_GITHUB_API`, `WB_LOG`, `WB_ALLOW_HTTP_HOSTS`, `--simulate`, `--github-api`). The runtime loop is `AgentRuntime` (portable, no `node:*` imports), shared with the cloud agent (section 6):

- 1 s tick: lease client step, holder step (`engine.tick()` when due, publish view, plan and post events), waits fetch, manifests fetch every 60 s, periodic handoff every 300 s, `rotationPending` ignored (agents never rotate).
- Release on `SIGTERM` with a handoff within 3 s (`LeaseTiming.releaseHandoffBudget`).
- Writes `agent-status.json` as today.
- `--simulate mac|ios` is kept for the e2e harness (`scripts/relay-e2e.sh`).

Node adapters: `http` = `fetch` with `cache: 'no-store'` (undici has no HTTP cache), `series`/`kv` = `node:sqlite` (`history.sqlite`, same schema as Swift, so an upgraded container keeps its history), `KeyStore` = `FileKeyStore` reading and writing **the same `identity.json` format** as Swift `FileKeyStore` (mode 0600 file, 0700 directory). An existing VM agent upgrades by changing the image tag; no re-pairing.

Image: esbuild single file → `gcr.io/distroless/nodejs24-debian12:nonroot`, `linux/amd64` and `linux/arm64`, data in `/data`. `node:sqlite` avoids a native addon.

> Implementation note (step 3):
> - Layout: `src/runtime/` is `AgentRuntime` and the wire codec (lint forbids `node:*` and ambient timers there); `src/node/` is everything Node (`fetch`, `node:sqlite`, `FileKeyStore`, status file, clocks, the four commands); `src/cli.ts` picks the command. `npm -w @waitboard/agent run bundle` writes `dist/waitboard-agent.mjs`; `docker/Dockerfile.agent-node` is the image (not built locally).
> - Payloads: `RelaySession` takes an injected `PayloadCodec`. relay-crypto's default `jsonCodec` writes integers only, so the agent seals the engine's own wire v1 text (`WireJson`) and reads bodies back as plain JSON for `decodePayload`/`decodeBody`.
> - `history.sqlite`: the Swift tables column for column (seconds, REAL); series rows are mapped to and from the columns, so an upgraded agent keeps its rows. The only new table is `kv` (the engine checkpoint, `checkpoint: 'everyRound'`).
> - Clocks: the lease monotonic clock is `process.hrtime` plus whatever the wall clock advanced beyond it (a suspended VM must not keep a lease that ran out meanwhile).
> - The engine, not the runtime, decides when a board poll is due (`engine.tick()`); the runtime forces `pollNow('board')` when it becomes holder or a viewer appears.
> - The image runs as uid 10001, the uid of the Swift image, so a volume written by it (`identity.json` is 0600) stays readable after changing the image tag.
> - Not carried over from Swift: a simulated `mac` agent has no local session source; `status` prints the last poll as ISO 8601.

### 5.2 `@waitboard/relay-crypto`: scope

The minimum client-side protocol an agent needs, ported from `Sources/WaitBoardRelay`:

| Module | Swift source | Agent needs |
|---|---|---|
| `encoding` | `Encoding.swift` | strict Base32, Base64URL, hex, u32be/u64be, canonical JSON |
| `identity` | `Identity.swift` | keys, `deviceId`, fingerprint, canonical id check, `KeyStore` interface |
| `signing` | `RequestSigning.swift`, `RelayHTTPClient.swift` | signed requests, clock offset, one `clock_skew` retry, error decoding |
| `envelope` | `Envelope.swift` | seal/open, header, padding, deflate, `EnvelopeReceiver` |
| `vault` | `Vault.swift`, `Enrollment.swift` (refresh path) | unwrap, keyring (current epoch only), attestation and chain verification |
| `trust` | `Pairing.swift` (`TrustChain`), `TrustRecord.swift` | trusted senders, signed roles, `chainRevoked`, `relayFlagged` |
| `pairing` | `Pairing.swift`, `Enrollment.swift` (join) | link parse, claim, result verification (agent side only) |
| `leave` | `Leave.swift` | sign the declaration |
| `lease` | `LeaseClient.swift`, `LeaseScore.swift` | lease client state machine, constant agent conditions |
| `session` | `RelaySession.swift` | publish view/handoff, post events, fetch waits/manifests, `ViewFreshness` |

Not ported (owner-only): setup, approving pairings, revoking others, rotations, verifying others' leave declarations.

### 5.3 Security requirements (must match Swift exactly)

Each item is a conformance case (section 11.3). File names are under `Sources/WaitBoardRelay/` unless noted.

1. **Strict Base32** (`Encoding.swift` `Base32.decode`): lowercase RFC 4648 alphabet only, length that comes from whole bytes, zero padding bits; one spelling per byte string. Base64URL decode accepts `[A-Za-z0-9_-]` only.
2. **Canonical ids** (`Identity.swift` `idBytes(of:)`, `isCanonical`): a device id is valid only if it decodes to 16 bytes and re-encodes to itself. Every id taken from the relay, an approval, a chain or a wrap passes this check; a set with one bad id is refused whole (`RelaySession.swift`, revocation merge).
3. **Derived ids** (`Identity.swift`): `deviceId = base32(SHA-256(signPub ‖ kxPub)[0..16])`; fingerprint = first 10 bytes, four groups of four.
4. **Relay id** (`Pairing.swift` `RelayIdentifier`): accepted as base32 or base64url of exactly 16 bytes; used raw in AAD and HKDF info.
5. **Request signing** (`RequestSigning.swift`): `WB1\nMETHOD\npath\ntimestamp\nnonce\nsha256hex(body)`, no trailing newline; `canonicalPath` strips fragment and empty query; 16 random nonce bytes.
6. **Clock offset** (`RelayHTTPClient.swift`): `offset = serverTime − (send + receive)/2`, kept only within one year and without overflow; one retry on `401 clock_skew`.
7. **Time budgets** (`RelaySession.swift` `ViewFreshness`): the relay-reported offset is clamped to ±60 s when sealing and ±60 s when reading (sum ≤ the 120 s skew); a sealed time is plausible only between 2020-01-01 and now + 1 year; all comparisons are overflow-safe.
8. **Envelope** (`Envelope.swift`): 96-byte header layout, per-object key `HKDF-SHA256(vaultKey, keySalt, "wb/v1/obj" ‖ u8(type) ‖ relayId)`, AAD = header ‖ relayId ‖ objectId, deflate above 1 KiB, padding to 1 KiB with trailing u32be length for types 1–3, inflate capped at 32 MiB (`WaitBoardCore/Deflate.swift`).
9. **Current epoch only** (`Envelope.swift` `EnvelopeReceiver.check`, `acceptNotOlder`): every type, handoffs and waits included, must carry the vault epoch the device holds.
10. **Sender rules** (`EnvelopeReceiver.check`): sender must be trusted; views and handoffs must come from the relay's current holder; events need only a trusted sender.
11. **Monotonicity** (`EnvelopeReceiver`): views and handoffs strictly increasing in `(vaultEpoch, leaseEpoch, seq)`, one persisted record per type; clock-based `seq` (manifest, deviceMeta, sharedPrefs, waitRequest) refused if more than 1 day ahead (`maxSeqAhead`) before anything is recorded, and never below the persisted floor per `(epoch, type, sender)`.
12. **Counter ceiling** (`EnvelopeReceiver.maxCounter`): `leaseEpoch` and counter `seq` above 2^40 refused on receive and never written; a stored record holding one, or a clock floor more than 30 days ahead (`loadSlack`), stops the session.
13. **Receiver record** (`EnvelopeReceiver`): version 3, bound to `relayId`; another version or format → refuse, pair again; a failed write rolls the in-memory value back and throws.
14. **Handoff lease bound** (`RelaySession.swift` `downloadHandoff(ownLeaseEpoch:)`): a handoff's `leaseEpoch` may not exceed the epoch this device was granted.
15. **Lease epoch jumps** (`LeaseClient.swift` `acceptEpoch`): at most `maxEpochJump` (1000) plus 0.2 per elapsed second above the highest seen; never above 2^40.
16. **Lease timing** (`LeaseClient.swift`): TTL clamped to ≤ 45 s (`clampedTTL`); stop starting GitHub requests 2 s before the fence deadline (`fenceGuard`); every lease deadline on the monotonic clock, never wall time.
17. **Events** (`RelaySession.swift` `notTarget`, `RelayRuntime.swift`): sealed `targets` non-empty and not containing self → refuse; `createdAt` more than 120 s ahead → refuse; older than 10 min → away summary only; applied once per `(sender, event id)`. (Agents are never targets; the rule still applies to the shared runtime.)
18. **Vault keyring** (`Vault.swift` `VaultKeyring`): holds only the current epoch's key; store written before the epoch pointer; a failed write leaves the keyring unchanged.
19. **Wrap acceptance** (`Enrollment.swift` around the rotation refresh, `Vault.swift` `VaultAttestation`, `VaultChain`): only epoch = current + 1; signer is a trusted owner by signed role, not in `chainRevoked`, not in the chain's `revokedSet`, not the device the rotation revokes; signature over `"WBVAULT2" ‖ relayId ‖ u32be(epoch) ‖ recipientId ‖ SHA-256(wrap) ‖ chainDigest`; `chain.prev` equals the stored digest of `e−1`; the recomputed digest equals the signed one; the `revokedSet` (with subtrees) is merged into `chainRevoked` and persisted **before** the key is installed. Wrap is exactly 93 bytes.
20. **Trust chain** (`Pairing.swift` `TrustChain`): trust propagates forward from approver to child only; roles come only from signed approvals or stored seeds (the relay's `role` is ignored); a device id listed twice is ignored entirely; a missing approval leaves the device untrusted; approvals must name this relay and agree with the record's kind.
21. **`chainRevoked` vs `relayFlagged`** (`Pairing.swift`, `RelaySession.swift`): `chainRevoked` is persisted and only grows from the chain or own revocations; `relayFlagged` is recomputed from every list, never stored, and makes a device and its subtree untrusted only while the relay says so.
22. **Trust record** (`TrustRecord.swift`): one record bound to `relayId` and `deviceId`, only roots plus the revoked set; unreadable or of another format stops the session; every `KeyStore` error propagates.
23. **Pairing, agent side** (`Pairing.swift` `PairingLink.parse`, `RelayURL.isAllowed`, `verifyResult`): `v=1`, `r=owner` required, `p` and `c` 26-char base32 of 16 bytes; relay URL `https`, or `http` only for loopback, `*.localhost` and `WB_ALLOW_HTTP_HOSTS`; no credentials in the URL; transcript `"WBPAIR1" ‖ pairingId ‖ signPub ‖ kxPub ‖ kind`; meta sealed with `HKDF(c, "wb/v1/pairmeta")`; result: fingerprint and derived approver id match, signature over the canonical approval JSON, relay id, pairing id and own keys match, own wrap present, `revokedDeviceIds` present, canonical, without approver or self, `vaultDigest` present and equal to genesis for epoch 1.
24. **Leave** (`Leave.swift`): `"WBLEAVE1" ‖ relayId ‖ deviceId ‖ u32be(vaultEpoch) ‖ u64be(ms)`, epoch never below the device's own.
25. **Relay text** (`RelayErrorMessage.swift`, `WaitBoardCore/LogSafe.swift`): relay-supplied `message` text is never shown; anything relay-controlled is sanitized before logging.
26. **Role limits**: agents never approve, rotate, revoke others or set up a relay.

### 5.4 Algorithms: library choice

| Primitive | Option A: all noble | Option B: WebCrypto + noble ChaCha |
|---|---|---|
| Ed25519 | `@noble/curves/ed25519` | WebCrypto `Ed25519` (Node 24, Workers) |
| X25519 | `@noble/curves/ed25519` `x25519` | WebCrypto `X25519` (Node 24; Workers support to be verified) |
| ChaCha20-Poly1305 | `@noble/ciphers/chacha` | `@noble/ciphers/chacha` (no runtime has it in WebCrypto) |
| HKDF, HMAC, SHA-256 | `@noble/hashes` | WebCrypto |
| Randomness | `crypto.getRandomValues` | same |

- **A** gives one code path on Node, Workers, and any JS runtime without WebCrypto (QuickJS, Hermes: section 11), synchronous APIs (simpler port of the Swift code), and raw 32-byte keys as Swift stores them. Costs: JS bignum arithmetic is not guaranteed constant-time (noble is written to be algorithmically constant-time; acceptable for agents, whose operator holds the keys anyway), and slower (Ed25519 sign ≈ 0.1–0.3 ms, verify ≈ 1 ms; a few per poll).
- **B** uses native constant-time code where available and is faster, but WebCrypto imports Ed25519/X25519 private keys only as PKCS#8/JWK (wrapping code for Swift's raw seeds), its API is async, X25519 availability differs between runtimes, and two backends mean two things to review.
- **Recommendation: A**, behind a small `Primitives` interface so B can be added later if a profile shows crypto in the CPU budget. The conformance suite (11.3) runs against whatever backend is configured. noble packages are pinned by exact version and integrity hash.

### 5.5 Cross-language vectors

`docs/relay/vectors/swift-vectors.json` (generated by `Tests/WaitBoardRelayTests/VectorsTests.swift`; already verified by `relay/test/unit/swift-vectors.test.ts`) is the first input of `relay-crypto`'s tests: base32, identities from seeds, signed request, approval canonical JSON and signature, envelope open, vault attestation digest and signature. Section 11.3 extends it into the conformance suite with negative cases and scenarios; Swift stays the generator for positive vectors until phase 4.

## 6. Cloud agent in a Durable Object

### 6.1 Placement

| | Inside `RelayHub` | Separate `CloudAgent` DO class (same Worker) |
|---|---|---|
| Isolation of CPU/memory | shares the relay's 128 MB and per-invocation CPU | own limits per invocation |
| Failure domain | an engine bug or slow round delays every relay request (one DO is single-threaded; awaiting GitHub `fetch` opens the input gate and interleaves relay requests with engine state) | relay unaffected |
| Protocol | tempting to skip signed requests in-process, which breaks "the agent is an ordinary device" | talks to `RelayHub` through its stub with the same signed HTTP requests; no public network hop |
| Scheduling | shares the single alarm with lease expiry and nonce purge | own alarm |
| Deployment | — | one Worker script, one more DO binding and migration |

**Recommendation: separate `CloudAgent` DO class in the relay Worker**, instance `getByName("agent")`. It replaces `AgentContainer` and the Containers dependency. `RelayHub`'s `AgentControl` port (relay 10.2) stays: `start(bundle)` = `CloudAgent.start(bundle)` RPC, `stop()` = release with handoff and wipe, `state()` = last heartbeat.

### 6.2 Scheduling with alarms

- `start(bundle)`: store the sealed bundle, set alarm now.
- `alarm()`: one `AgentRuntime` step: lease/status heartbeat (15 s while eligible), holder step (`engine.tick()`), periodic handoff (300 s), then `setAlarm(min(nextWakeAt, nextHeartbeat))`. Typical cadence 15 s.
- Idle stop and idle sweep (relay 8.3) are unchanged in meaning; "container start" becomes "set the alarm", "stop" becomes "release with handoff, delete alarm". There is no cold start beyond loading the isolate (milliseconds), so LINGER can drop from 5 min to 1 min.
- Engine state survives eviction through `checkpoint: 'everyRound'` (KV over `ctx.storage`); identity, trust and receiver records through a `KeyStore` over DO SQLite. Alarms retry on exception (at-least-once), so `tick()` and the runtime step are idempotent.

### 6.3 CPU and other limits

| Limit (verify against current Cloudflare docs at implementation) | Free | Paid ($5/month) |
|---|---|---|
| CPU per invocation (request or alarm) | 10 ms | 30 s default, raise or cap with `limits.cpu_ms` (up to 5 min) |
| Subrequests per invocation (GitHub fetches + DO stub calls) | 50 | 1,000 |
| Memory per isolate | 128 MB | 128 MB |
| Script size (compressed) | 3 MB | 10 MB |
| Durable Objects | SQLite-backed only, daily request/duration caps | included amounts, then metered |

CPU counts JavaScript and native work (JSON parsing, `CompressionStream`, WebCrypto) but not time spent waiting on `fetch`.

**Estimate per full round** (to be replaced by measurements):

| Work | Idle round (mostly 304) | Busy round (new runs, queue moving) |
|---|---|---|
| GraphQL checks, 1–4 queries, 20–100 KB each, `JSON.parse` | 0.5–2 ms | 1–4 ms |
| REST 200 bodies (runs lists ~240 KB, jobs, runners, train pulls) parse + prune | 0–1 ms | 5–25 ms |
| Engine logic (board, tracker, notify, planner) | 1–3 ms | 2–6 ms |
| ETag cache reload after eviction (300–600 KB pruned JSON) | 0 (warm) / 2–5 ms (cold) | same |
| View + handoff: canonical JSON, deflate, ChaCha20-Poly1305 (noble) | 1–2 ms (+3–8 ms on handoff rounds) | 2–4 ms |
| Signed relay requests, 3–6 Ed25519 signatures (noble) | 0.5–2 ms | 0.5–2 ms |
| **Total** | **~3–10 ms** | **~10–45 ms** |

**Initial judgement:** the Free plan's 10 ms is not reliable for a full round; busy rounds exceed it several times over, and a full round can also exceed 50 subrequests (12 repos × runs/jobs + runners + GraphQL + relay calls). Splitting each round into one phase per alarm invocation (`tick({phases: 'next'})`) keeps most invocations under 10 ms and under 50 subrequests, but a single busy phase (parsing three 240 KB runs lists) can still go over, and the round's latency grows. **Plan on Workers Paid for the cloud agent** (which the Containers design already required), set `limits.cpu_ms = 2000` as a runaway cap, and treat Free as possible only if the measurements below show p99 < 8 ms per phase.

### 6.4 Measurement plan

1. **Corpus**: tapes recorded on the Mac in shadow mode (section 7.3), anonymized by replacing owner/repo names consistently; plus the e2e fixtures of `relay/test/fake-github.ts`.
2. **Local profile** (Node 24): replay each tape through `AgentRuntime` with a fake relay; record `process.cpuUsage()` per phase and per round; report p50/p95/p99/max and the split parse vs logic vs crypto. Runs in CI as a benchmark job (non-blocking, results posted as an artifact).
3. **Workers staging**: deploy the relay Worker with `CloudAgent` to a staging account; a fake GitHub Worker serves the same tapes with ETags at the recorded cadence for 7 days. Collect per-invocation `cpuTime`/`wallTime` from Workers Logs (trace events) and the GraphQL Analytics `durableObjectsInvocationsAdaptiveGroups` dataset (CPU quantiles per alarm).
4. **Decision rule**: p99 per full round < 8 ms → Free possible with whole rounds; p99 per phase < 8 ms → Free possible with phase splitting; otherwise Paid only. The result and the monthly cost are recorded in relay 8.3 (replacing the container cost table).

### 6.5 Keys, token and trust statement

- Enrollment is unchanged (relay 8.3 steps 1–3): the owner device generates the agent keys and sends the bundle `{deviceId, signPriv, kxPriv, githubToken}` with `POST /v1/agent/cloud`.
- `RelayHub` passes the bundle to `CloudAgent.start()`. `CloudAgent` stores it sealed with AES-256-GCM under the Worker secret `AGENT_SEAL_KEY` in its own SQLite, opens it per invocation into memory, and never writes the plaintext. Vault key, trust and receiver records live in its SQLite through the `KeyStore` adapter, sealed the same way.
- The GitHub token is held by the DO host code and attached by its `http` port; the engine never sees it (2.2).
- Disable, revoke and reset delete `CloudAgent` storage (`deleteAll()`) and its alarm.

Trust statement (replaces the one in relay 8.3, shown verbatim in the enable dialog and README):

> "The cloud agent runs inside your Cloudflare account, as part of your relay Worker. To poll GitHub and publish your board, it holds your WaitBoard vault key, its own device keys and a GitHub token. Cloudflare, and anyone with access to your Cloudflare account, can technically read them, and through them your board contents and the GitHub data the token can read. End-to-end encryption does not apply to a relay that runs the cloud agent. Use a VM agent instead if that matters to you. Use a read-only fine-grained token."

### 6.6 Changes to `docs/relay/DESIGN.md`

| Section | Change |
|---|---|
| 0 Invariants, Terms | "Agent: headless Linux process" → "Node process (VM agent) or `CloudAgent` Durable Object (cloud agent)"; cloud-agent exception now refers to the DO |
| 1.1 Topology, 1.2 Responsibilities | `AgentContainer` DO → `CloudAgent` DO; `WaitBoardCore` row → "engine (TS) in every host" |
| 3.1 Algorithms | Add: agents use `@waitboard/relay-crypto` (noble), conformance-tested against Swift |
| 7.1 | Node agent may keep heartbeats only (unchanged), remove the `swift-corelibs` rationale |
| 8.1 Binary | Swift executable → `@waitboard/agent` (Node 24); same commands and env |
| 8.2 VM agent | Image: Node distroless instead of Swift static SDK; data dir and identity file unchanged |
| 8.3 Cloud agent | Rewrite: Containers → `CloudAgent` DO, alarm lifecycle (6.2), cost from CPU measurements (6.4), trust statement (6.5), no `enableInternet`/egress section |
| 10.1, 10.2, 10.4 | `agent-container.ts`, `wrangler.agent.jsonc` → `cloud-agent.ts`; new binding `AGENT` class `CloudAgent`, migration `v2` with `new_sqlite_classes: ["CloudAgent"]`, `limits.cpu_ms` |
| 11 Swift changes | Core shrinks to the "stay" set (section 1); new `WaitBoardEngineJS` target; Linux portability table P1–P15 obsolete after phase 3 |
| 13.1 Threat model | Cloud agent paragraph refers to the DO |
| 14 Phase 1b, 15 decision 2 | Acceptance in CPU ms and invocation counts instead of container hours; plan requirement from 6.3 |

## 7. Shadow mode (Mac)

### 7.1 Setup

```
 Controller (work queue)
   |
   +-- Swift Engine.poll()  -- RecordingClient --> URLSession --> GitHub
   |        |                      |
   |        |                      +-- tape: [{method, path, body, ifNoneMatch, status, etag, headers, resolvedJSON}]
   |        v
   |   Swift outputs (view, waitState, events, interval, usage, board text)
   |
   +-- EngineJS.tick()  -- ReplayHTTP(tape) (no network)
            v
        JS outputs  --> ShadowComparator --> shadow-diff.jsonl
```

- Selected by `defaults write io.github.fantasywind.waitboard WBEngine shadow` (values `swift` default, `shadow`, `ts`), also in Settings → Advanced.
- Swift stays in charge: it makes every request, drives the UI, writes `state.json` and delivers notifications. The JS engine's outputs are only compared.

> Implementation note (step 2): the switch is `WB_ENGINE=shadow` (environment) or `defaults write <bundle id> WBEngine shadow`; `WB_ENGINE=swift` forces it off. Settings → Advanced is not built. The recording hook is `GitHubClient.tape` (`TapeEntry`, recorded at the result level, 304 carries the cached body); the JS engine imports `exportState()`, the ETag map (`GitHubClient.exportCache()`) and 7 days of `History.seedRows`. The JS series is in memory, not `history-shadow.sqlite`, and the JS engine runs in `holder` mode without a token. Rounds are chained, one at a time; with more than two waiting a round is skipped and the next one restarts the JS engine from a fresh export. The fast lane (`pollWaiters`) is a round of its own.

### 7.2 No extra GitHub traffic

- `RecordingClient` wraps `GitHubClient` at the **result** level, not the transport level: for each REST call it records `(path, ifNoneMatch sent, status, etag, rate headers, resolved JSON)` where the resolved JSON is the cached body when GitHub answered 304. GraphQL: `(query hash, body, response)`.
- `ReplayHTTP` answers the JS engine from the tape: matched by `(method, path, GraphQL body)`, order-independent (Swift issues requests concurrently). If JS sends `If-None-Match` equal to the recorded etag and Swift got 304, the reply is 304; otherwise a 200 with the resolved JSON and the recorded headers. A request JS makes that is not on the tape is answered `{kind:'offline'}` and recorded as a **plan diff**; a tape entry JS never asked for is also a plan diff.
- `tokens` in shadow mode always reports available and `refresh` does nothing; the JS engine has no token at all.
- Shadow start: when the setting turns on, the JS engine imports Swift's `exportState()` plus the ETag map (`GitHubClient.exportCache`, already planned by relay 6.1, added to Swift for this) plus 2 h of usage events, so both start identical. JS uses its own `series` file (`history-shadow.sqlite`, seeded by copying `history.sqlite`) and its own notified keys, so it cannot suppress Swift's notifications.
- Both engines receive the same `now`: the JS `clock` port in shadow mode returns the time the Swift poll started.

### 7.3 What is compared

| Output | Normalization |
|---|---|
| Request plan per round | set of `(method, path or query hash, If-None-Match present)` |
| `EngineView` | canonical JSON; set-like arrays sorted by key (`snapshots` by target key, `closedPRs`, `trainData` by repo, `knownJobs` by id, `deadRepos`, `runnerOrgsGone`, `discoveredTrains`); dates at second precision; doubles compared with 1e-6 relative tolerance |
| `WaitState` | as `state.json`; `pid` and `updatedAt` excluded |
| Notice events (open prefs) and `localNotices()` | ordered list; `id` compared after replacing the embedded timestamp by the round's `now` |
| `nextInterval`, usage hourly totals, `quotaLow` | exact |
| Board | JS `BoardModel` rendered by the Swift renderer vs Swift `BoardState`, field by field (text included): tests both the model and the renderer |
| Handoff export (every 5 min) | as view, plus pacing maps |

Ordered lists that the UI shows (rows, events) are compared in order; a different order is a real diff.

> Implementation note (first long runs, causes of every difference seen):
> - **Rate `remaining`/`resetAt`** (REST and GraphQL, also in `waitState.rate`): up to six requests are in flight at once and both engines keep the quota of the answer that arrived last, so the value depends on completion order. `TapeEntry.seq` numbers each answer in the order the Swift client took it in (one lock covers the number and the write), and `TapeReplay.deliver` hands answers to the JS engine in that order. If an earlier answer is never asked for (plan difference), the gate opens after 250 ms. Tapes recorded before `seq` existed replay in asking order and can still show this difference.
> - **`stallText`**: a rendered line (app language in Swift, English in the TS wire). Only its presence is compared; receivers render from `stall`.
> - **Runner count samples of one instant**: Swift stored them in `Set` order (different per launch), TS sorted. Swift now sorts too.
> - **Measuring instance**: `relay.syncing` lives in the shared `UserDefaults` domain and the relay identity in the shared Keychain. A second copy of the app joins the relay only when a Keychain enrollment exists (not confirmed), in which case its polls run outside the shadow hooks. A measuring instance therefore uses `WB_DATA_DIR`, `WB_NO_NOTIFY=1` and an isolated defaults suite and keychain service (see below).
> - **Memory**: the JS engine keeps its series in memory (purged to 2 h of usage, 7 days of history at start); each round also allocates short-lived objects, so the worker asks JavaScriptCore to collect after every round.

> Implementation note (step 2): not compared in step 2: the board rendered by the Swift renderer, usage totals and the 5-minute handoff export (the golden tests cover usage and handoff). Events are compared against a Swift `NotifyEngine` with its own in-memory notified keys, so it cannot silence the app. Differences go to `<log dir>/shadow-diff.jsonl` (5 MB, 3 files), counters to `shadow-stats.json`, tapes of differing rounds to `shadow-tapes/` (50 newest); `waitboard shadow [--json] [--diffs N]` reads them. The allowlist, `npm run replay` and the Settings display are not built. The log directory is `Paths.logDir`, so `WB_DATA_DIR` moves everything; `WB_NO_NOTIFY=1` silences toasts for a measuring instance.

### 7.4 Recording differences

- `~/Library/Logs/WaitBoard/shadow-diff.jsonl`, one line per differing field: `{at, round, output, path, swift, js}` with values truncated to 512 characters and repo names kept (local file, same data the panel shows; no token, no headers). Rotated at 5 MB, 3 files.
- Tapes of differing rounds are kept (`shadow-tapes/<round>.json`, 50 newest) so the diff reproduces in a TS unit test: `npm -w @waitboard/engine run replay -- <tape>`.
- Counters: rounds compared, rounds with diffs, plan diffs, JS errors, JS CPU p95 (measured in Swift around each `tick`). Shown in `waitboard usage` and Settings → Advanced.
- An allowlist (`packages/engine/test/shadow-allowlist.json`) names known, accepted differences (for example a Swift bug fixed in TS on purpose); each entry has a reason and an expiry version.

### 7.5 Switch-over and rollback

Switch to `ts` by default when all hold (owner decision 2026-12-06: the logic is small enough that tests are the gate; no multi-day shadow window on a daily Mac):

- the engine vitest suite, the port check (`check:port`) and the wire tests pass in CI;
- the recorded shadow runs replay with zero non-allowlisted diffs (the step 2 run of 60 rounds had none);
- JS CPU p95 per round below 30 ms in that run.

Shadow mode stays in the app as a debugging tool (`WB_ENGINE=shadow`), not as a gate.

Rollback:

- `WBEngine swift` (setting or `defaults`) takes effect at the next round; both engines stay in the app until phase 4 ends.
- Automatic: in `ts` mode, 3 JS errors or wedged calls within 10 minutes switch the session back to the Swift engine and log it; the user setting is not changed.
- After phase 4 the Swift engine is deleted; rollback is installing the previous release.

## 8. Test strategy

### 8.1 Porting the 287 Swift Core tests

| Swift test file (count) | Destination |
|---|---|
| Gantt (44), Board (29), TrainStatus (22), Notify (13), Wait (11), Queue (11), Usage (10), TrainStall (10), RepoDiscovery (10), GitHub (10), RunTracker (9), EngineMode (9), NoticeEvent (6), TrainState (6), Session (5), Concurrency (5), TrainConfig (4), PollPolicy (3) | vitest in `packages/engine/test`, same names (`gantt.test.ts`, …). Assertions on text become assertions on descriptors; the text half moves to the Swift renderer tests. Concurrency tests become async-pool tests (≤ 6 in flight, one failure costs only its piece) |
| RepoResolver (4), UsageLog (3) | split: `parseRemote` and `line()` to vitest; `resolve(cwd:)` and file append stay Swift |
| PanelText (13), Localization (11), Hover (8), Hook (8), SafeURL (6), RefreshGate (5), Deflate (4), Portability (3), WaitFiles (2), LogSafe (2), URLSessionTransport (1) | stay Swift (the code stays) |

That is 217 tests ported whole, 7 split, 63 staying. Each ported test keeps a comment with the Swift test name; a script checks that every Swift test name in the "ported" files has a TS counterpart until the Swift file is deleted.

Fixtures (`Tests/WaitBoardCoreTests/*Support.swift` builders, JSON samples) are converted once into `packages/engine/test/fixtures/` and used by both sides until phase 4.

> Implementation note (step 1): 224 Swift tests sit in the ported files of this table; `packages/engine/scripts/port-map.mjs` (`npm -w @waitboard/engine run check:port`) checks that each has a `// Swift: Class.testName` comment in `packages/engine/test` or is listed in `port-map.stays.json`. 202 are ported one to one; 22 stay in Swift because their subject stays there (file and CLI loops, SQLite migration, `resolve(cwd:)`, URL cache, `Fmt` and `failureText` wording, prefs decode); of these, the wire half of `testRenderedEventsEqualTheStandaloneNotices` and `testStateFileCarriesTrainsAndOlderFilesStillDecode` is covered by `wire.test.ts`.

### 8.2 Proving equivalence

1. **Golden recorder (Swift).** A test target `EngineGoldenRecorder`, run with `WB_RECORD_GOLDEN=1`, drives the Swift `Engine` through scripted scenarios over a fake transport serving fixtures (`relay/test/fake-github.ts` responses and the existing test fixtures): cold start, ETag 304 round, rate limit, 401 refresh, closed PR, train phases, queue reconcile, backfill, wait kinds, holder/follower/handoff. Per round it writes the tape, the inputs and every output of 7.3 to `packages/engine/test/golden/<scenario>.json`.
2. **Golden replay (TS).** `golden.test.ts` replays each scenario through the TS engine with the same normalization as shadow mode and asserts equality.
3. **Wire fixtures.** The recorder also writes Swift-encoded `EngineView`, `EngineState`, `NoticeEvent`, `WaitRequest`, `DeviceManifest`, `WaitState`; TS must decode, re-encode and match byte for byte after canonicalization (3.2), and Swift must decode what TS writes (a Swift test reads `packages/engine/test/wire/from-ts/`).
4. **Differential properties** for pure functions (`PollPolicy`, `QueuePacing`, `Gantt.assignLanes`, `TrainLogic.phase`, quiet hours): fast-check generates inputs in TS, a tiny Swift executable (`wb-golden-eval`, test-only) evaluates the same inputs; macOS CI only.
5. **Shadow tapes** from real use (7.4) become new golden scenarios when they expose a diff.

Golden files are regenerated only on purpose (a Swift change), reviewed as diffs, and frozen when the Swift engine is retired.

> Implementation note (step 1): the golden scenarios are authored in `test/golden/scenarios.ts` and written to `test/golden/scenarios/*.json`; `EngineGoldenTests` (Swift, `WB_RECORD_GOLDEN=1` to record, plain run to guard) and `golden.test.ts` both read those files, so neither side depends on the other's fixture code. Ten scenarios are committed: cold start, ETag 304, CI failure, CI success, CI cancel, notification dedupe, train phases, wait targets, quota protection, handoff. Normalization: set-like arrays sorted by key, doubles within 1e-6, `waitState.pid` and `updatedAt` dropped, `stall` dropped from events. Requests are compared as a sorted set of method, path and presence of `If-None-Match` (GraphQL by query text). Rate limit, 401 refresh, closed-PR and backfill rounds are covered inside these scenarios only in part; separate scenarios for them remain to be added when shadow tapes (7.4) show a need.

### 8.3 Runtime parity

The same golden suite runs on:

- Node 24 (vitest, every CI run);
- JSC: `WaitBoardEngineJSTests` (macOS CI) loads the committed bundle through `EngineJS` and replays the golden scenarios;
- QuickJS: `quickjs-emscripten` in a vitest job loads the bundle and replays a subset, proving the ES2020 / no-Intl / no-BigInt rules (section 11);
- workerd: `@cloudflare/vitest-pool-workers` runs the `CloudAgent` tests with the bundle.

### 8.4 JSC bridge integration tests

`Tests/WaitBoardEngineJSTests` (macOS; iOS simulator in phase 4):

- every port round-trips (fetch success, 304 pass-through, offline rejection, timers, KV, series);
- microtask drain: a resolved fetch advances the engine within the same entry;
- thread affinity: calls from many threads are serialized on the engine queue (Thread Sanitizer on);
- error mapping: thrown JS error, schema error, wedged call (a test-only bundle with a never-settling Promise) → `EngineJSError.wedged` within the timeout;
- memory: 2,000 replayed rounds; resident size stays within 40 MB (checked with `task_info` footprint);
- the token never appears in the JS heap: a canary token, then `JSON.stringify` of every reachable engine export and the log port output are searched for it.

### 8.5 Policy

- Local runs never use Docker. TS tests run on the Mac with `heavy npm test` (vitest `maxWorkers: 2`, as `relay/vitest.config.ts`). Swift tests with `heavy swift test`.
- Linux runs in CI (`ubuntu-24.04` job) or `scripts/linux-test-remote.sh` (in progress on another branch) for the Swift Linux target until it is retired in phase 3. The Node agent and `relay-crypto` are platform-independent TS and need no Linux-specific local run.
- `scripts/relay-e2e.sh` switches its agent from the Swift binary to `node packages/agent/dist/agent.js` in phase 3; it keeps running both for one release (`WB_E2E_AGENT=swift|node`).

## 9. Repository layout and build

### 9.1 Layout

```
package.json                 # private root, npm workspaces
package-lock.json            # the only lockfile (relay/package-lock.json removed)
tsconfig.base.json
packages/
  engine/                    # @waitboard/engine: src/, test/, schema/, scripts/bundle.mjs
  relay-crypto/              # @waitboard/relay-crypto
  agent/                     # @waitboard/agent: AgentRuntime (portable) + bin/node.ts + Dockerfile
  conformance/               # @waitboard/conformance: vectors, scenarios, harness (11.3)
relay/                       # unchanged path, now a workspace member; adds src/cloudflare/cloud-agent.ts
Sources/
  WaitBoardCore/             # shrinks to the "stay" set + Swift engine until phase 4
  WaitBoardEngineJS/         # EngineJS wrapper, ports, Resources/waitboard-engine.js (+ .map, .sha256)
  WaitBoardRelay/            # unchanged
```

`relay/` stays where it is (paths in docs, Dockerfile, deploy scripts and CI keep working) and becomes a workspace member so it can import `@waitboard/agent` and `@waitboard/engine` for the `CloudAgent` DO.

### 9.2 Workspaces

```json
{
  "name": "waitboard",
  "private": true,
  "type": "module",
  "engines": { "node": ">=24" },
  "workspaces": ["packages/engine", "packages/relay-crypto", "packages/agent", "packages/conformance", "relay"],
  "scripts": {
    "build": "npm run build --workspaces --if-present",
    "typecheck": "npm run typecheck --workspaces --if-present",
    "lint": "eslint . && prettier --check .",
    "test": "npm test --workspaces --if-present",
    "bundle:engine": "npm -w @waitboard/engine run bundle",
    "check:bundle": "npm -w @waitboard/engine run bundle -- --check"
  }
}
```

TypeScript settings follow `relay/tsconfig.json` (strict, `noUncheckedIndexedAccess`, `verbatimModuleSyntax`) in `tsconfig.base.json`; the engine's `lib` is `ES2020` with no DOM and no Node types, so a stray `setTimeout` or `Buffer` fails to typecheck. Packages reference each other by workspace name; dependencies flow `engine` ← `agent` → `relay-crypto`, and `relay` → `agent`. `engine` depends on nothing but zod.

### 9.3 Code style

Same toolchain as `relay/`: ESLint flat config + `typescript-eslint`, Prettier, vitest 4, esbuild. Engine-specific lint: `eslint-plugin-es-x` (ES2020 ceiling), `no-restricted-globals` for `setTimeout`, `fetch`, `crypto`, `Intl`, `process`, `Date.parse`. Immutable data: `readonly` types, no mutation of inputs; the engine's own state lives in one module-private object updated per phase.

### 9.4 How Swift gets the bundle

| | Build phase / SwiftPM plugin | Pre-built and committed |
|---|---|---|
| Needs Node on every Swift build | yes (Xcode, iOS archive, Linux Swift CI) | no |
| SwiftPM support | build-tool plugin running `node` needs sandbox exceptions | plain `.copy` resource |
| Reproducibility | depends on the builder's Node | one artifact, hashed |
| Drift risk | none | caught by CI `check:bundle` |

**Decision: commit the bundle.** `npm run bundle:engine` writes `Sources/WaitBoardEngineJS/Resources/waitboard-engine.js`, the source map and `waitboard-engine.sha256` (hash of the JS). The target declares `resources: [.copy("Resources/waitboard-engine.js"), .copy("Resources/waitboard-engine.js.map")]`. CI rebuilds the bundle and fails if the bytes differ. `EngineJS` checks the hash at load in debug builds. A pre-commit hook (optional) runs the bundle when `packages/engine/src` changed.

### 9.5 CI

| Job | Runner | Steps |
|---|---|---|
| `ts` (new, replaces `relay`) | ubuntu | `npm ci` at the root; lint; typecheck; `npm test` (engine, relay-crypto, agent, conformance TS driver, relay contract); relay `test:workers`; `check:bundle`; JSON Schema freshness; QuickJS parity subset |
| `macos` (existing) | macos-15 | `swift test` (Core, Relay, EngineJS incl. golden replay in JSC, conformance Swift driver), app build, snapshots |
| `linux-swift` (existing) | ubuntu, Swift image | kept until phase 3 ends, then removed with the Swift agent |
| `bench` (new, non-blocking) | ubuntu | agent CPU profile over the tape corpus (6.4), artifact |
| `release.yml` | — | agent image from `packages/agent/Dockerfile` (Node) instead of the Swift static build; relay image unchanged; engine bundle hash printed in release notes |

## 10. Phases and acceptance

Sizes are relative: S < M < L < XL (XL ≈ the Swift relay phase 1a).

### Phase 1: pure TS engine (XL)

Work: workspace scaffolding; ports and fakes; wire v1 codecs; GitHub client, PollPolicy, UsageMeter; Actions, CheckQuery, RunTracker, Train*; NotifyEngine events and DeliveryPlanner; board model and descriptors; Engine phases, export/import/apply; golden recorder (Swift) and replay (TS); test port (8.1); bundle and ES2020 checks.

Acceptance:
- [ ] 217 + 7 ported tests pass in vitest; every ported Swift test name has a counterpart.
- [ ] All golden scenarios (8.2) match after normalization on Node, JSC (CLI harness) and QuickJS.
- [ ] Wire fixtures round-trip both ways (TS reads Swift, Swift reads TS).
- [ ] Bundle builds deterministically, passes the ES2020 lint, contains no `setTimeout`/`fetch`/`Intl`/`BigInt` use, and is under 400 KB.
- [ ] A canary token passed to the host fake never appears in engine exports, logs or errors.

### Phase 2: Mac shadow mode (L)

Work: `WaitBoardEngineJS` target and ports; Swift renderer for `BoardModel` and `NoticeEvent` descriptors; `RecordingClient`, `ReplayHTTP`, comparator, diff log, tapes; `GitHubClient.exportCache`; Settings → Advanced; bridge tests (8.4).

Acceptance:
- [ ] Renderer: for every Board/Notify/TrainStatus/Gantt fixture, rendering the TS model gives exactly today's `BoardState`/`Notice` text in `en` and `zh-Hant`.
- [ ] Shadow mode on: GitHub request count per hour equal (±0) to shadow off, measured over 24 h with the usage log.
- [ ] Bridge tests green with Thread Sanitizer; memory under 40 MB after 2,000 rounds.
- [ ] Switch criteria of 7.5 met; `WBEngine ts` becomes the default in a release; rollback setting verified.

### Phase 3: Node agent and cloud agent (XL)

Work: `relay-crypto` (5.2–5.4); conformance suite and drivers (11.3); `AgentRuntime`; Node agent, image, e2e switch; `CloudAgent` DO, wrangler migration, enrollment path; CPU measurement (6.4); relay DESIGN updates (6.6).

Acceptance:
- [ ] `relay-crypto` passes `swift-vectors.json` and the full conformance suite (positive, negative, malicious-relay scenarios); so does the Swift driver.
- [ ] Every item of 5.3 maps to at least one named conformance case.
- [ ] An existing Swift VM agent container upgrades to the Node image with the same `/data` volume and keeps its identity, trust record, receiver record and history (no re-pairing).
- [ ] `scripts/relay-e2e.sh` with `WB_E2E_AGENT=node` passes every scenario the Swift agent passes, including revocation by leave declaration and the false-flag refusal.
- [ ] Lid test on a real VM (relay 14, phase 1a) passes with the Node agent.
- [ ] Cloud agent: L8 (event reaches the second Mac within 90 s of the Mac sleeping) passes against the Cloudflare relay; disable wipes `CloudAgent` storage (checked in DO storage); revoked agent never runs again (alarm deleted).
- [ ] CPU measurements recorded: p50/p95/p99 per round and per phase, invocations per day, monthly cost; plan decision written into relay 8.3.

### Phase 4: iOS on the engine, Swift engine retired (L)

Work: iOS app uses `EngineJS` (foreground holder only); delete the Swift engine files of section 1 ("move" and the logic half of "split"), the golden recorder, the Linux Swift job and the Swift agent target; wire v2 proposal (not shipped until every device runs it).

Acceptance:
- [ ] iOS: foreground polling as holder, background release; JSC memory and CPU measured with Instruments on a device and recorded.
- [ ] `WaitBoardCore` contains only the "stay" set and the renderer; `swift test` passes on macOS; 63 remaining Swift Core tests plus renderer tests green.
- [ ] One release cycle with no Swift engine on any of the author's devices and no regression reports against the engine.

## 11. Porting to a new platform

### 11.1 What the engine requires of a JS runtime

ES2020 syntax and built-ins (no `BigInt`, `Intl`, `WeakRef`, lookbehind), Promises with a microtask queue the host can drain, `JSON.parse`/`stringify`, `Map`/`Set`, and a way to expose native functions taking and returning strings and numbers. No JIT, no `eval`, no timers, no WebCrypto. `relay-crypto` additionally needs `BigInt` (noble curves) and a secure random source; a host that does crypto natively does not load it.

| Platform | Runtime | ES2020 + Promises | Embedding | Recommendation |
|---|---|---|---|---|
| Android | **QuickJS** (quickjs-ng) | full (ES2023); BigInt yes | C library via JNI; small (~1 MB); interpreter only | **Recommended**: small, predictable, same interpreter-only profile as JSC on iOS |
| Android | Hermes | yes (BigInt in recent releases; some newer built-ins missing) | built for React Native; standalone embedding is possible but less documented | Choose if the app is React Native |
| Android | V8 (J2V8 or a custom build) | full | large (10+ MB per ABI), heavier JNI | Only if a V8-specific need appears |
| Windows | **Node sidecar** | full | separate process, JSON over stdio | **Recommended** for a tray app: same code as the VM agent, no embedding work |
| Windows | ClearScript (V8 for .NET) | full | in-process from C# | Recommended for a .NET app that prefers one process |
| Windows | WebView2 | full | async message passing only, a browser process per app | Not recommended: heavy, UI-oriented |
| Windows | ChakraCore | ES2019-ish, maintenance mode | — | Not recommended |
| Linux desktop | **Node sidecar** | full | as Windows | Recommended (systemd user service or app child) |
| Linux desktop | QuickJS (quickjs-ng) | full | in-process (C, Rust bindings `rquickjs`, GJS-adjacent) | Recommended for a native GTK/Qt app wanting one process |

The QuickJS parity job (8.3) is what keeps the bundle honest for the interpreter-only runtimes.

### 11.2 What a new platform implements

| Item | Requirement | Android | Windows | Linux desktop |
|---|---|---|---|---|
| `http` port | no cache, 304 pass-through, lowercased headers, 10 s timeout, Authorization added by host | OkHttp with no `Cache` | `HttpClient` (`CacheControl no-store`, `WinHttpHandler`) or Node `fetch` | libcurl / Node `fetch` |
| `kv`, `series` | SQLite with the History schema | Room or `SQLiteDatabase` | `Microsoft.Data.Sqlite` / `node:sqlite` | SQLite / `node:sqlite` |
| `clock.monotonic` | counts sleep | `SystemClock.elapsedRealtime()` | `QueryUnbiasedInterruptTime` is wrong (excludes sleep): use `QueryInterruptTime` | `CLOCK_BOOTTIME` |
| `zones` | IANA offsets | `java.time.ZoneId` | `TimeZoneInfo.FindSystemTimeZoneById` (IANA ids on .NET 6+ with ICU) | system tzdata via ICU or `localtime_r` with `TZ` |
| Crypto and trust | pass the conformance suite (11.3) | Run `relay-crypto` in QuickJS, **or** native: libsodium (lazysodium: Ed25519, X25519, ChaCha20-Poly1305 IETF, HMAC-SHA256, HKDF-SHA256 in ≥ 1.0.19) | `relay-crypto` in Node, or libsodium-net / NSec; CNG lacks Ed25519 and ChaCha20 on older builds | `relay-crypto` in Node / QuickJS, or libsodium |
| Key storage | private keys and vault key at rest, device-bound, not synced | Software keys sealed with an Android Keystore AES-GCM key (StrongBox when present, `setUserAuthenticationRequired(false)`, no backup: `android:allowBackup` excluded); Tink `AndroidKeysetManager` is an equivalent wrapper | DPAPI (`CryptProtectData`, user scope) or a CNG/NCrypt TPM-backed key wrapping the file | libsecret (Secret Service) / KWallet; fallback 0600 file with a warning |
| Notifications | render `NoticeEvent` in the device language | `NotificationManager` channels; push via FCM data messages decrypted in the app (relay needs an FCM `PushSender` and device kind `android`) | Windows App SDK `AppNotificationManager` toasts | `org.freedesktop.Notifications` over D-Bus |
| Background rules | when the device may hold the lease | Like iOS: foreground only; Doze and background limits make background polling unreliable; agents cover it | Tray app may hold while awake; detect sleep with `PowerSettingRegisterNotification` / `WM_POWERBROADCAST` | logind `PrepareForSleep` D-Bus signal; may hold while awake |
| Sensors → `DeviceConditions` | user active, viewing, on battery, network | `PowerManager`, `ConnectivityManager`, lifecycle | `GetLastInputInfo`, `GetSystemPowerStatus` | logind idle hint, UPower, NetworkManager |
| Text | renderer for descriptors and locales | Android resources | `.resw` | gettext |

Relay-side changes a new platform needs: new `kind` values (`android`, `windows`, `linux`) in the relay schema and in `DeviceKind`, scoring tiers for them (relay 4.5), and for Android an FCM `PushSender`. These are relay protocol changes and go through `docs/relay/DESIGN.md`.

### 11.3 Conformance suite

Goal: a platform's crypto and trust layer is accepted by passing a fixed, versioned suite, not by a fresh review of its code. Review then covers only the platform glue (key storage, randomness source, the driver).

**Layout** (`packages/conformance/`):

```
vectors/
  v1/primitives.json     # base32 (valid + invalid spellings), base64url, ids, fingerprints, HKDF, HMAC
  v1/signing.json        # signed strings, canonical paths, headers
  v1/envelope.json       # seal with fixed salt/nonce, open, padding, deflate; tampered header/AAD/tag cases
  v1/vault.json          # wraps, attestation messages, chain digests, genesis
  v1/pairing.json        # links (valid, r!=owner, http non-loopback, bad lengths), transcripts, approvals, results
  v1/leave.json
scenarios/
  receiver/*.json        # sequences of envelope headers + clock, expected accept/refuse and persisted record
  trust/*.json           # device lists (forged reverse edges, duplicate ids, relay role lies, flagged devices), expected trusted set
  vault/*.json           # rotation histories: skipped epoch, revoked signer, forked chain, missing revokedSet
  lease/*.json           # status replies with epoch jumps, TTL > 45 s, fence timing on a fake monotonic clock
  malicious-relay/*.json # scripted relay replies for a whole client flow (below)
harness/                 # runner (TS), driver protocol, reports
```

`docs/relay/vectors/swift-vectors.json` becomes `vectors/v1/*` (split by topic, same values); the old path stays as a copy until `relay/test/unit/swift-vectors.test.ts` points to the new files.

**Driver protocol.** Each implementation ships a driver executable that reads JSON lines on stdin and writes JSON lines on stdout. Commands are pure functions over explicit state, so the harness controls every input, clock included:

```
{"id":1,"cmd":"base32.decode","text":"..."}                -> {"id":1,"ok":true,"hex":"..."} | {"id":1,"ok":false,"error":"invalid"}
{"id":2,"cmd":"envelope.open","key":"..","relayId":"..","objectId":"view","data":".."}
{"id":3,"cmd":"receiver.check","state":{..},"header":{..},"holder":"..","trusted":[..],"epoch":7,"now":1765000000000}
                                                             -> {"ok":true,"state":{..}} | {"ok":false,"error":"staleSequence"}
{"id":4,"cmd":"trust.compute","seeds":{..},"chainRevoked":[..],"list":{..}} -> {"trusted":[..],"relayFlagged":[..]}
{"id":5,"cmd":"vault.accept","keyring":{..},"trust":{..},"wrap":{..},"identity":{..}}
{"id":6,"cmd":"pairing.verifyResult","link":"..","result":{..},"identity":{..}}
{"id":7,"cmd":"lease.step","state":{..},"monotonicMs":..,"reply":{..}}
```

Error names are fixed strings (`staleSequence`, `futureDated`, `outOfRange`, `unknownVaultEpoch`, `untrustedSender`, `notHolder`, `notTarget`, `unattested`, `fingerprintMismatch`, …), mapped from each implementation's own error types in its driver. Persisted records are compared in their wire format (the receiver and trust record JSON), which also pins storage compatibility.

**Malicious-relay scenarios.** Each file scripts a relay that lies in one way, plays a client flow against the driver (`client.*` commands that take the relay's replies as input), and states the required outcome. Initial set, each mapped to a 5.3 item:

- replays an old view after a newer one (11); replays across a restart (13);
- announces a lease epoch jump of 10,000 or 2^41 (15, 12); grants a 10-minute TTL (16);
- serves a handoff with `leaseEpoch` above the granted one (14), or sealed under the previous vault epoch (9);
- lists a forged approval "evil approved <trusted owner>" (20); lists a device twice (20); claims `role: owner` for an agent (20);
- flags a trusted device as revoked without a leave declaration (21), then stops flagging it;
- hides a revocation in a rotation (`revokedSet` without the id), forks the chain, skips an epoch, has a revoked signer sign (19);
- returns a pairing result with a swapped approver key, a missing `revokedDeviceIds`, another relay id (23);
- sends a clock offset of +2 years and an error reply with a forged `message` (6, 7, 25);
- redirects an event to a device outside its sealed targets (17).

**Who must pass.** Swift `WaitBoardRelay` (driver: test-only executable `wb-conformance-swift`, macOS and Linux CI), `@waitboard/relay-crypto` (driver: `node packages/conformance/drivers/ts.js`), and every future implementation. CI runs the harness against each driver; a platform port is "conformant at suite version N" when all cases pass and its key storage review is done.

**Relation to the relay's conformance suite.** `relay/test/support/suite.ts` tests the **server** against honest clients (the same scenarios on Node and workerd). The new suite tests **clients** against a dishonest server. They share encodings and constants (`relay/src/core/encoding.ts`, `constants.ts` move into `relay-crypto` or are imported from it) and the L/R/S ids of relay 4.12 where a scenario overlaps. End-to-end behaviour (a real relay, real devices) stays in `scripts/relay-e2e.sh`, which gains a mode that runs a client against a relay with test hooks enabled for the lies above.

**Versioning.** The suite is versioned with the protocol (`vectors/v1`). A protocol change adds cases; removing or changing a case needs a relay DESIGN change. Swift remains the generator of positive vectors until phase 4, after which positive vectors are generated by `relay-crypto` and verified by Swift.

### 11.4 Keeping the engine free of Apple assumptions

- Time: wall ms and monotonic ms through `clock`; time zones as IANA ids through `zones`; no calendar math beyond minutes-of-day offsets.
- Text: no localized strings, no number or date formatting; descriptors only.
- Data: JSON in, JSON out, UTF-8; no file paths, no `cwd`, no bundle lookups.
- Platform facts arrive as data (`DeviceConditions` is computed by the host, outside the engine).
- Concurrency: single-threaded, host-serialized; no reliance on Dispatch semantics.
- The engine's tests run on Node and QuickJS only (Linux CI), so an Apple-only dependency cannot pass CI unnoticed.

## 12. Risks

| Risk | Mitigation |
|---|---|
| Board text regressions from the descriptor rewrite (51 `L()` call sites in `BoardBuilder`) | Renderer acceptance in phase 2 compares every fixture's text in two languages; shadow mode compares rendered boards live |
| Wire v1 drift (Swift synthesized `Codable` corners) breaks mixed-version relays | Byte-level fixtures both directions; schema tests; mixed e2e (Swift Mac + Node agent) in phase 3 |
| A JS engine hang blocks the Mac's engine queue (no interrupt API on iOS) | No unbounded loops (lint + review), fuzzed parsers, watchdog → VM recreate, automatic fallback to Swift until phase 4 |
| Two client crypto implementations diverge | Conformance suite is the contract; both run it in CI on every change |
| Worker CPU or subrequest limits | Phase-split ticks, `limits.cpu_ms` cap, measurement gate before enabling the cloud agent by default |

## 13. Decisions for the user

1. **Crypto library for `relay-crypto`.** All primitives in noble (one portable code path, runs in Node, Workers, QuickJS/Hermes for future Android or desktop ports, raw keys like Swift; JS is not guaranteed constant-time and is slower) or WebCrypto for Ed25519/X25519/HKDF/SHA with noble only for ChaCha20-Poly1305 (native and faster, but PKCS#8 key juggling, async APIs, runtime differences, two backends to review). **Recommendation: all noble**, behind an interface so a WebCrypto backend can be added if profiling asks for it.
2. **Cloud agent placement and plan.** A separate `CloudAgent` Durable Object in the relay Worker (isolated CPU, memory and failures; talks to the relay through signed requests; own alarm) or inside `RelayHub` (one object, but an engine round shares and delays every relay request). Either way the first estimate puts busy rounds at 10–45 ms CPU, above the Free plan's 10 ms. **Recommendation: separate `CloudAgent` DO, cloud agent requires Workers Paid** (as the Containers plan already did), Free reconsidered only if the measurements in 6.4 show p99 < 8 ms.
3. **Where `waitboard wait` decides "done".** Move the verdict rules (`WaitEvaluator.evaluate`) into the engine and have the Swift CLI load the bundle in JSC for each call (one rule set, about 20–40 ms extra per CLI call, to be measured), or keep a Swift copy of the verdict rules for the CLI only (no start-up cost, but the rules then live in two languages and can drift from the holder's `satisfied()` logic). **Recommendation: move to the engine**, with the CLI keeping its current output and exit codes; fall back to the Swift copy only if the measured start-up exceeds 100 ms.
