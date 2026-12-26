"use strict";
var WaitBoardEngine = (() => {
  var __defProp = Object.defineProperty;
  var __getOwnPropDesc = Object.getOwnPropertyDescriptor;
  var __getOwnPropNames = Object.getOwnPropertyNames;
  var __hasOwnProp = Object.prototype.hasOwnProperty;
  var __export = (target, all) => {
    for (var name in all)
      __defProp(target, name, { get: all[name], enumerable: !0 });
  }, __copyProps = (to, from, except, desc2) => {
    if (from && typeof from == "object" || typeof from == "function")
      for (let key of __getOwnPropNames(from))
        !__hasOwnProp.call(to, key) && key !== except && __defProp(to, key, { get: () => from[key], enumerable: !(desc2 = __getOwnPropDesc(from, key)) || desc2.enumerable });
    return to;
  };
  var __toCommonJS = (mod) => __copyProps(__defProp({}, "__esModule", { value: !0 }), mod);

  // src/bundle-entry.ts
  var bundle_entry_exports = {};
  __export(bundle_entry_exports, {
    ENGINE_VERSION: () => ENGINE_VERSION,
    EngineSchemaError: () => EngineSchemaError,
    LIVE_MAX_ROWS: () => LIVE_MAX_ROWS,
    LIVE_ROW_LINGER_MS: () => LIVE_ROW_LINGER_MS,
    LIVE_UPDATE_MIN_MS: () => LIVE_UPDATE_MIN_MS,
    LivePlanner: () => LivePlanner,
    SHARED_PREFS_LIMITS: () => SHARED_PREFS_LIMITS,
    SHARED_PREF_KEYS: () => SHARED_PREF_KEYS,
    UNKNOWN_ZONE: () => UNKNOWN_ZONE,
    WIRE_SCHEMAS: () => WIRE_SCHEMAS,
    buildBoard: () => buildBoard,
    changedSharedPrefs: () => changedSharedPrefs,
    createEngine: () => createEngine,
    decodeBody: () => decodeBody,
    decodeLiveSealed: () => decodeLiveSealed,
    decodeLiveState: () => decodeLiveState,
    decodePayload: () => decodePayload,
    decodeSessionManifest: () => decodeSessionManifest,
    defaultDevicePrefs: () => defaultDevicePrefs,
    defaultSharedPrefs: () => defaultSharedPrefs,
    encodeBody: () => encodeBody,
    encodeLiveSealed: () => encodeLiveSealed,
    encodeLiveState: () => encodeLiveState,
    encodePayload: () => encodePayload,
    evaluateWait: () => evaluateWait,
    installHost: () => installHost,
    liveTargets: () => liveTargets,
    overlaySharedPrefs: () => overlaySharedPrefs,
    parseSession: () => parseSession,
    payload: () => payload,
    plannedLive: () => plannedLive,
    pollInterval: () => pollInterval,
    quotaOf: () => quotaOf,
    quotaPercentLeft: () => quotaPercentLeft,
    sanitizeSharedPrefs: () => sanitizeSharedPrefs,
    splitLegacyPrefs: () => splitLegacyPrefs
  });

  // src/github.ts
  var GitHubError = class extends Error {
    constructor(failure) {
      super(`GitHubFailure.${failure.kind}`), this.name = "GitHubError", this.failure = failure;
    }
  };
  function rateFractionOf(r) {
    return r.limit > 0 ? r.remaining / r.limit : 1;
  }
  function quotaOf(rest, graphql, usedThisHour) {
    let pick = rest === null ? graphql : graphql === null || rateFractionOf(rest) < rateFractionOf(graphql) ? rest : graphql;
    return pick === null ? null : {
      limit: pick.limit,
      remaining: pick.remaining,
      ...pick.resetAt === void 0 ? {} : { resetAt: pick.resetAt },
      usedThisHour
    };
  }
  var quotaPercentLeft = (q) => Math.floor(q.limit > 0 ? q.remaining / q.limit * 100 : 100);
  var _UsageMeter = class _UsageMeter {
    constructor(series = null) {
      this.events = [];
      this.series = series;
    }
    /** A meter that starts from what the series holds for the last two hours. */
    static async create(series, nowMs) {
      let meter = new _UsageMeter(series);
      if (series === null) return meter;
      let rows = await series.query("usage", { from: nowMs - _UsageMeter.retention * 1e3 });
      return meter.events = rows.flatMap((row) => {
        let decoded = decodeUsageData(row.data);
        return decoded === null ? [] : [{ at: row.at, kind: decoded.kind, points: decoded.points, category: row.key }];
      }), meter;
    }
    recordGraphQL(points, category, atMs) {
      return this.record({ at: atMs, kind: "graphql", points, category });
    }
    recordREST(category, atMs) {
      return this.record({ at: atMs, kind: "rest", points: 1, category });
    }
    /** A 304 answer: GitHub does not charge it, so it is kept for the report but never counts toward the hourly total. */
    recordCached(category, atMs) {
      return this.record({ at: atMs, kind: "rest", points: 0, category });
    }
    hourly(nowMs) {
      return this.window(nowMs - 36e5, null, nowMs);
    }
    /** Spend inside `[from, to)`; events older than the retention are forgotten. */
    window(fromMs, toMs, nowMs) {
      let cutoff = nowMs - _UsageMeter.retention * 1e3;
      this.events = this.events.filter((e) => e.at >= cutoff);
      let inside = this.events.filter((e) => e.at >= fromMs && (toMs === null || e.at < toMs));
      return {
        graphqlPoints: inside.filter((e) => e.kind === "graphql").reduce((sum, e) => sum + e.points, 0),
        restCalls: inside.filter((e) => e.kind === "rest" && e.points > 0).length
      };
    }
    /** Spend per request category inside `[from, to)`, busiest first (as `History.usageByCategory`). */
    byCategory(fromMs, toMs) {
      let table = this.events.filter((e) => e.at >= fromMs && e.at < toMs).reduce((acc, e) => {
        let row = acc.get(e.category) ?? {
          category: e.category,
          rest: 0,
          cached: 0,
          graphqlPoints: 0,
          graphqlCalls: 0
        };
        return acc.set(
          e.category,
          e.kind === "graphql" ? { ...row, graphqlCalls: row.graphqlCalls + 1, graphqlPoints: row.graphqlPoints + e.points } : e.points > 0 ? { ...row, rest: row.rest + 1 } : { ...row, cached: row.cached + 1 }
        ), acc;
      }, /* @__PURE__ */ new Map()), spent = (r) => r.rest + r.graphqlPoints;
      return [...table.values()].sort(
        (a, b) => spent(b) - spent(a) || b.cached - a.cached || (a.category < b.category ? -1 : a.category > b.category ? 1 : 0)
      );
    }
    /** Drops rows past the retention from the series. */
    async purge(nowMs) {
      await this.series?.purge("usage", nowMs - _UsageMeter.retention * 1e3);
    }
    async record(event) {
      this.events = [...this.events, event], await this.series?.append("usage", [
        { key: event.category, at: event.at, data: JSON.stringify({ kind: event.kind, points: event.points }) }
      ]);
    }
  };
  /** Seconds (as Swift `UsageMeter.retention`). */
  _UsageMeter.retention = 2 * 3600;
  var UsageMeter = _UsageMeter;
  function decodeUsageData(data) {
    try {
      let parsed = JSON.parse(data);
      if (!isRecord(parsed)) return null;
      let { kind, points } = parsed;
      return (kind === "rest" || kind === "graphql") && typeof points == "number" ? { kind, points } : null;
    } catch {
      return null;
    }
  }
  var MAX_IN_FLIGHT = 6, REQUEST_TIMEOUT_MS = 1e4, Semaphore = class {
    constructor(count) {
      this.waiters = [];
      this.free = count;
    }
    acquire() {
      return this.free > 0 ? (this.free -= 1, Promise.resolve()) : new Promise((resolve) => {
        this.waiters.push(resolve);
      });
    }
    release() {
      let next = this.waiters.shift();
      next === void 0 ? this.free += 1 : next();
    }
  }, ETAG_MAX_ENTRIES = 200, ETAG_MAX_BYTES = 256 * 1024, ETAG_EXPORT_MAX_BYTES = 128 * 1024;
  function utf8Length(s) {
    let n = 0;
    for (let i = 0; i < s.length; i++) {
      let c = s.charCodeAt(i);
      c < 128 ? n += 1 : c < 2048 ? n += 2 : c >= 55296 && c <= 56319 ? (n += 4, i += 1) : n += 3;
    }
    return n;
  }
  var GitHubClient = class {
    constructor(deps) {
      this.inFlight = new Semaphore(MAX_IN_FLIGHT);
      /** Insertion order is recency order (oldest first): a hit or a store moves the entry to the end. */
      this.etags = /* @__PURE__ */ new Map();
      this.etagBytes = 0;
      this.graphqlRateInfo = null;
      this.restRateInfo = null;
      this.http = deps.http, this.tokens = deps.tokens, this.clock = deps.clock, this.usage = deps.usage ?? new UsageMeter(), this.baseURL = deps.baseURL ?? "https://api.github.com", this.onRequest = deps.onRequest;
    }
    get graphqlRate() {
      return this.graphqlRateInfo;
    }
    get restRate() {
      return this.restRateInfo;
    }
    /** Lowest remaining fraction across both quotas. */
    get rateFraction() {
      let fractions = [this.graphqlRateInfo, this.restRateInfo].flatMap(
        (r) => r === null ? [] : [rateFractionOf(r)]
      );
      return fractions.length === 0 ? null : Math.min(...fractions);
    }
    /** A new holder starts from the quota the previous one last saw instead of assuming a full one. */
    seedRates(rates) {
      this.restRateInfo = rates.rest ?? this.restRateInfo, this.graphqlRateInfo = rates.graphql ?? this.graphqlRateInfo;
    }
    /**
     * The ETag cache for handoff, least recently used first (the same history always serializes the same way; `importCache` relies on the order). (Swift has no `exportCache` yet.)
     * `keep` drops paths nobody will ask for again; of the rest the most recently used are kept within `maxBytes`.
     */
    exportCache(keep = () => !0, maxBytes = ETAG_EXPORT_MAX_BYTES) {
      let picked = [...this.etags.entries()].filter(([path]) => keep(path)).reverse(), { chosen } = picked.reduce(
        (acc, [path, v]) => acc.used + v.size > maxBytes ? acc : { used: acc.used + v.size, chosen: [...acc.chosen, [path, v]] },
        { used: 0, chosen: [] }
      );
      return chosen.map(([path, v]) => ({ path, etag: v.etag, body: v.body })).reverse();
    }
    /**
     * Replaces the ETag cache (oldest first); entries whose path is unsafe or whose body is not valid JSON are skipped.
     * The same limits as at run time apply, so an oversized or corrupt handoff cannot inflate the cache.
     */
    importCache(entries) {
      this.etags.clear(), this.etagBytes = 0;
      for (let e of entries.slice(-ETAG_MAX_ENTRIES)) {
        if (typeof e.path != "string" || typeof e.etag != "string" || typeof e.body != "string" || !URLSafety.isSafeAPIPath(e.path)) continue;
        let parsed = tryParse(e.body);
        parsed !== null && this.storeEtag(e.path, e.etag, parsed.value, e.body);
      }
    }
    /** Cache an entry and evict the least recently used until both limits hold; an entry that alone exceeds the byte limit is not cached. */
    storeEtag(path, etag, json, body) {
      let size = utf8Length(path) + utf8Length(etag) + utf8Length(body), old = this.etags.get(path);
      if (old !== void 0 && (this.etagBytes -= old.size, this.etags.delete(path)), !(size > ETAG_MAX_BYTES)) {
        this.etags.set(path, { etag, json, body, size }), this.etagBytes += size;
        for (let [k, v] of this.etags) {
          if (this.etags.size <= ETAG_MAX_ENTRIES && this.etagBytes <= ETAG_MAX_BYTES) break;
          this.etags.delete(k), this.etagBytes -= v.size;
        }
      }
    }
    // MARK: requests
    async perform(build) {
      let retried = !1;
      for (; ; ) {
        if (!(retried ? await this.tokens.refresh() : await this.tokens.available())) throw new GitHubError({ kind: "notLoggedIn" });
        await this.inFlight.acquire();
        let response;
        try {
          response = await this.http.send(build());
        } catch {
          throw new GitHubError({ kind: "offline" });
        } finally {
          this.inFlight.release();
        }
        if (this.track(response), response.status === 401) {
          if (retried) throw new GitHubError({ kind: "notLoggedIn" });
          retried = !0;
          continue;
        }
        return response;
      }
    }
    track(r) {
      let limit = parseInteger(r.headers["x-ratelimit-limit"]), remaining = parseInteger(r.headers["x-ratelimit-remaining"]);
      if (limit === null || remaining === null) return;
      let reset = parseNumber(r.headers["x-ratelimit-reset"]), info = reset === null ? { limit, remaining } : { limit, remaining, resetAt: reset * 1e3 };
      r.headers["x-ratelimit-resource"] === "graphql" ? this.graphqlRateInfo = info : this.restRateInfo = info;
    }
    check(r) {
      if (!(r.status >= 200 && r.status < 300 || r.status === 304)) {
        if (r.status === 403 || r.status === 429) {
          if (r.headers["x-ratelimit-remaining"] === "0" || r.status === 429) {
            let reset = parseNumber(r.headers["x-ratelimit-reset"]);
            throw new GitHubError(
              reset === null ? { kind: "rateLimited" } : { kind: "rateLimited", resetAt: reset * 1e3 }
            );
          }
          throw new GitHubError({ kind: "forbidden" });
        }
        throw r.status === 404 ? new GitHubError({ kind: "notFound" }) : new GitHubError({ kind: "http", status: r.status });
      }
    }
    async graphql(query, category = "other") {
      let reply = await this.perform(() => ({
        method: "POST",
        url: `${this.baseURL}/graphql`,
        headers: { "User-Agent": "WaitBoard", "Content-Type": "application/json" },
        body: JSON.stringify({ query }),
        auth: "github",
        timeoutMs: REQUEST_TIMEOUT_MS,
        category
      }));
      this.check(reply), this.onRequest?.({
        kind: "graphql",
        path: "graphql",
        category,
        status: reply.status,
        notModified: !1
      });
      let parsed = tryParse(reply.body);
      if (parsed === null || !isRecord(parsed.value)) throw new GitHubError({ kind: "malformed" });
      let obj2 = parsed.value, data = obj2.data;
      if (isRecord(data)) {
        let rateLimit = data.rateLimit, cost = isRecord(rateLimit) ? rateLimit.cost : void 0;
        return await this.usage.recordGraphQL(
          typeof cost == "number" && Number.isInteger(cost) ? cost : 1,
          category,
          this.clock.now()
        ), data;
      }
      let errors = obj2.errors;
      if (Array.isArray(errors) && errors.some((e) => isRecord(e) && e.type === "RATE_LIMITED")) {
        let resetAt = this.graphqlRateInfo?.resetAt;
        throw new GitHubError(
          resetAt === void 0 ? { kind: "rateLimited" } : { kind: "rateLimited", resetAt }
        );
      }
      throw new GitHubError({ kind: "malformed" });
    }
    /** GET with ETag: an unchanged resource answers 304, which costs no quota, and the cached body is returned. */
    async rest(path, category = "other") {
      if (!URLSafety.isSafeAPIPath(path)) throw new GitHubError({ kind: "malformed" });
      let cached = this.etags.get(path);
      cached !== void 0 && (this.etags.delete(path), this.etags.set(path, cached));
      let headers = cached === void 0 ? { Accept: "application/vnd.github+json", "User-Agent": "WaitBoard" } : { Accept: "application/vnd.github+json", "User-Agent": "WaitBoard", "If-None-Match": cached.etag }, reply = await this.perform(() => ({
        method: "GET",
        url: `${this.baseURL}/${path}`,
        headers,
        auth: "github",
        timeoutMs: REQUEST_TIMEOUT_MS,
        category
      }));
      if (this.check(reply), reply.status === 304 && cached !== void 0)
        return await this.usage.recordCached(category, this.clock.now()), this.onRequest?.({ kind: "rest", path, category, status: 304, notModified: !0 }), { json: cached.json, notModified: !0 };
      await this.usage.recordREST(category, this.clock.now()), this.onRequest?.({ kind: "rest", path, category, status: reply.status, notModified: !1 });
      let parsed = tryParse(reply.body);
      if (parsed === null) throw new GitHubError({ kind: "malformed" });
      let etag = reply.headers.etag;
      return etag !== void 0 && this.storeEtag(path, etag, parsed.value, JSON.stringify(parsed.value)), { json: parsed.value, notModified: !1 };
    }
  };
  function isRecord(v) {
    return typeof v == "object" && v !== null && !Array.isArray(v);
  }
  function tryParse(text2) {
    try {
      return { value: JSON.parse(text2) };
    } catch {
      return null;
    }
  }
  function parseInteger(s) {
    return s !== void 0 && /^[+-]?\d+$/.test(s) ? Number(s) : null;
  }
  function parseNumber(s) {
    return s !== void 0 && /^[+-]?(\d+\.?\d*|\.\d+)([eE][+-]?\d+)?$/.test(s) ? Number(s) : null;
  }
  var URLSafety = {
    /** One path segment or query value: everything but letters, digits and `-._~` is percent-encoded. */
    component(s) {
      try {
        return encodeURIComponent(s).replace(
          /[!'()*]/g,
          (c) => `%${c.charCodeAt(0).toString(16).toUpperCase()}`
        );
      } catch {
        return "";
      }
    },
    /** A branch name as a path: each `/`-separated segment encoded on its own. */
    branchPath(name) {
      return name.split("/").map((segment) => URLSafety.component(segment)).join("/");
    },
    /** Letters, digits, `-._~`, `/` between non-empty segments, no `.` or `..` segment; the query (after `?`) has no whitespace, control character or `#`. */
    isSafeAPIPath(p) {
      let q = p.indexOf("?");
      return (q < 0 ? p : p.slice(0, q)).split("/").every((s) => s !== "" && s !== "." && s !== ".." && /^[A-Za-z0-9\-._~%]+$/.test(s)) ? q < 0 ? !0 : Array.from(p.slice(q + 1)).every((c) => {
        let code = c.codePointAt(0) ?? 0;
        return code > 32 && code < 127 && c !== "#";
      }) : !1;
    },
    /** Branch names and prefixes from a train config: `[A-Za-z0-9._/-]`, at most 100 characters, no `..`, no `//`, no leading `/` (a trailing `/` only for prefixes). */
    isSafeRefName(s, prefix = !1) {
      return s !== "" && Array.from(s).length <= 100 && !s.includes("..") && !s.includes("//") && !s.startsWith("/") && (prefix || !s.endsWith("/")) && !s.startsWith("-") && !s.endsWith(".lock") && /^[A-Za-z0-9._/-]+$/.test(s);
    }
  };
  function pollInterval(args) {
    let { active, rateFraction = null, usedThisHour, activeSeconds = 15, idleSeconds = 60 } = args;
    return rateFraction !== null && rateFraction <= 0.1 || usedThisHour > 650 ? 300 : rateFraction !== null && rateFraction < 0.4 ? Math.max(active ? activeSeconds : idleSeconds, 60) : active ? activeSeconds : idleSeconds;
  }

  // src/util.ts
  var ISO_PATTERN = /^(\d{4})-(\d{2})-(\d{2})T(\d{2}):(\d{2}):(\d{2})(?:\.(\d+))?(Z|[+-]\d{2}:\d{2})$/, isLeapYear = (y) => y % 4 === 0 && y % 100 !== 0 || y % 400 === 0, daysInMonth = (y, m) => m === 2 ? isLeapYear(y) ? 29 : 28 : m === 4 || m === 6 || m === 9 || m === 11 ? 30 : 31;
  function parseISO(s) {
    if (s == null || s === "") return null;
    let m = ISO_PATTERN.exec(s);
    if (m === null) return null;
    let [year, month, day, hour, minute, second] = [m[1], m[2], m[3], m[4], m[5], m[6]].map((x) => Number(x));
    if (year === void 0 || month === void 0 || day === void 0 || hour === void 0 || minute === void 0 || second === void 0 || month < 1 || month > 12 || day < 1 || day > daysInMonth(year, month) || hour > 23 || minute > 59 || second > 59) return null;
    let zone = m[8] ?? "Z", offsetMinutes = zone === "Z" ? 0 : (zone.startsWith("-") ? -1 : 1) * (Number(zone.slice(1, 3)) * 60 + Number(zone.slice(4, 6)));
    if (zone !== "Z" && (Number(zone.slice(1, 3)) > 23 || Number(zone.slice(4, 6)) > 59)) return null;
    let millis = m[7] === void 0 ? 0 : Number(`${m[7]}000`.slice(0, 3)), date2 = /* @__PURE__ */ new Date(0);
    return date2.setUTCFullYear(year, month - 1, day), date2.setUTCHours(hour, minute, second, millis), date2.getTime() - offsetMinutes * 6e4;
  }
  function formatISO(ms) {
    return new Date(Math.floor(ms / 1e3) * 1e3).toISOString().replace(".000Z", "Z");
  }
  function median(xs) {
    if (xs.length === 0) return null;
    let s = [...xs].sort((a, b) => a - b), n = s.length, mid = Math.floor(n / 2);
    return n % 2 === 1 ? s[mid] : (s[mid - 1] + s[mid]) / 2;
  }
  function shortSHA(sha) {
    return sha.slice(0, 7);
  }
  async function pool(items, work, limit = 6) {
    let results = [], next = 0, worker = async () => {
      for (; ; ) {
        let i = next;
        if (next += 1, i >= items.length) return;
        results[i] = await work(items[i], i);
      }
    }, workers = Math.min(Math.max(limit, 1), items.length);
    return await Promise.all(Array.from({ length: workers }, () => worker())), results;
  }
  async function attempt(body) {
    try {
      return { ok: !0, value: await body() };
    } catch (e) {
      return { ok: !1, failure: e instanceof GitHubError ? e.failure : { kind: "offline" } };
    }
  }
  function poolAttempt(items, work, limit = 6) {
    return pool(items, (item, index) => attempt(() => work(item, index)), limit);
  }
  function isoOf(v) {
    return typeof v == "string" ? parseISO(v) ?? void 0 : void 0;
  }
  function unwrap(a) {
    if (a.ok) return a.value;
    throw new GitHubError(a.failure);
  }

  // src/backfill.ts
  var BACKFILL_ROUND_CAP = 20, BACKFILL_HOURLY_CEILING = 400, BACKFILL_PACE = 60, BACKFILL_LIST_AGAIN = 1800;
  function backfillBudget(usedThisHour, roundCap = BACKFILL_ROUND_CAP, ceiling = BACKFILL_HOURLY_CEILING) {
    return usedThisHour < ceiling ? Math.min(roundCap, Math.trunc((ceiling - usedThisHour) / 4)) : 0;
  }
  var backfillOverlaps = (start, end, windows) => windows.some((w) => start <= w.end && end >= w.start), backfillListPath = (repo, since) => `repos/${repo}/actions/runs?status=completed&per_page=100&created=%3E%3D${formatISO(since)}`;
  function backfillTake(pending2, budget) {
    let n = Math.max(0, Math.min(budget, pending2.length));
    return { now: pending2.slice(0, n), later: pending2.slice(n) };
  }

  // src/json.ts
  var isObject = (v) => typeof v == "object" && v !== null && !Array.isArray(v), asObject = (v) => isObject(v) ? v : void 0, asArray = (v) => Array.isArray(v) ? v : void 0, objectsOf = (v) => (asArray(v) ?? []).filter(isObject), asString = (v) => typeof v == "string" ? v : void 0, asInt = (v) => typeof v == "number" && Number.isInteger(v) ? v : void 0;
  var asBool = (v) => typeof v == "boolean" ? v : void 0, asText = (v) => {
    let s = asString(v);
    return s === void 0 || s === "" ? void 0 : s;
  }, stringsOf = (v) => {
    let a = asArray(v);
    return a !== void 0 && a.every((x) => typeof x == "string") ? a : void 0;
  };
  function tryParseJSON(text2) {
    try {
      return { value: JSON.parse(text2) };
    } catch {
      return null;
    }
  }
  var B64 = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
  function base64Decode(input) {
    let s = input.replace(/=+$/, "");
    if (s.length % 4 === 1) return null;
    let out = [], acc = 0, bits = 0;
    for (let ch of s) {
      let v = B64.indexOf(ch);
      if (v < 0) return null;
      acc = acc << 6 | v, bits += 6, bits >= 8 && (bits -= 8, out.push(acc >> bits & 255));
    }
    return out;
  }
  function utf8Decode(bytes) {
    let out = "";
    for (let i = 0; i < bytes.length; ) {
      let b = bytes[i], need = b < 128 ? 0 : b >= 194 && b < 224 ? 1 : b >= 224 && b < 240 ? 2 : b >= 240 && b < 245 ? 3 : -1;
      if (need < 0) return null;
      let cp = need === 0 ? b : b & 63 >> need;
      for (let k = 1; k <= need; k += 1) {
        let c = bytes[i + k];
        if (c === void 0 || (c & 192) !== 128) return null;
        cp = cp << 6 | c & 63;
      }
      if (need === 2 && cp < 2048 || need === 3 && (cp < 65536 || cp > 1114111) || cp >= 55296 && cp < 57344)
        return null;
      out += String.fromCodePoint(cp), i += need + 1;
    }
    return out;
  }

  // src/repo.ts
  var repoSlug = (r) => `${r.owner}/${r.name}`, splitParts = (s, sep) => s.split(sep).filter((p) => p !== "");
  function repoFromSlug(slug) {
    let p = splitParts(slug, "/"), owner = p[0], name = p[1];
    return p.length === 2 && owner !== void 0 && name !== void 0 ? { owner, name } : null;
  }
  function compareRepos(a, b) {
    let x = repoSlug(a).toLowerCase(), y = repoSlug(b).toLowerCase();
    return x < y ? -1 : x > y ? 1 : 0;
  }

  // src/runner.ts
  var ARCH_ARM64 = "ARM64", ARCH_OTHER = "Other";
  function normalizeArch(name) {
    let lower = name.toLowerCase(), tokens = lower.split(/[^\p{L}\p{N}]+/u).filter((t) => t !== "");
    return tokens.some((t) => t === "arm64" || t === "aarch64") ? ARCH_ARM64 : tokens.some((t) => t === "x64" || t === "amd64") || lower.includes("x86-64") || lower.includes("x86_64") ? "x64" : ARCH_OTHER;
  }
  function normalizeArchKeys(keys) {
    let normalized = keys.map((key) => {
      let bar = key.lastIndexOf("|");
      return bar < 0 ? key : `${key.slice(0, bar)}|${normalizeArch(key.slice(bar + 1))}`;
    });
    return normalized.filter((k, i) => normalized.indexOf(k) === i);
  }
  function archOfLabels(labels) {
    return labels.map(normalizeArch).find((a) => a !== ARCH_OTHER) ?? ARCH_OTHER;
  }
  function archOrder(arch) {
    let a = normalizeArch(arch);
    return a === "x64" ? 0 : a === ARCH_ARM64 ? 1 : 2;
  }

  // src/actions.ts
  var DISTANT_PAST = -621355968e5, isSelfHosted = (j) => j.labels.some((l) => l.toLowerCase() === "self-hosted"), isQueued = (j) => j.status !== "in_progress", runnerArch = (r) => archOfLabels(r.labels);
  function runnerAccepts(r, jobLabels) {
    let mine = new Set(r.labels.map((l) => l.toLowerCase()));
    return jobLabels.every((l) => mine.has(l.toLowerCase()));
  }
  var EMPTY_QUEUE = {
    jobs: [],
    runners: [],
    runnerOrgsDenied: [],
    fetchedAt: DISTANT_PAST
  }, opt = (key, v) => v === void 0 ? {} : { [key]: v };
  function parseActionJobs(json, repo, run, includeCompleted = !1) {
    let list2 = objectsOf(asObject(json)?.jobs), runID = asInt(run.id) ?? 0;
    return list2.flatMap((j) => {
      let id = asInt(j.id), status = asString(j.status), created = isoOf(j.created_at);
      return id === void 0 || status === void 0 || !(includeCompleted || status !== "completed") || created === void 0 ? [] : [
        {
          id,
          runID,
          repo,
          name: asString(j.name) ?? "",
          labels: stringsOf(j.labels) ?? [],
          status,
          createdAt: created,
          ...opt("startedAt", isoOf(j.started_at)),
          ...opt("runnerName", asString(j.runner_name)),
          workflow: asString(run.name) ?? "",
          runNumber: asInt(run.run_number) ?? 0,
          runURL: asString(run.html_url) ?? "",
          headSHA: asString(run.head_sha) ?? "",
          headBranch: asString(run.head_branch) ?? asString(j.head_branch) ?? "",
          ...opt("completedAt", isoOf(j.completed_at)),
          ...opt("runnerID", asInt(j.runner_id)),
          ...opt("conclusion", asString(j.conclusion))
        }
      ];
    });
  }
  function parseActionRunners(json, org) {
    return objectsOf(asObject(json)?.runners).flatMap((r) => {
      let id = asInt(r.id), name = asString(r.name);
      if (id === void 0 || name === void 0) return [];
      let labels = objectsOf(r.labels).flatMap((l) => {
        let n = asString(l.name);
        return n === void 0 ? [] : [n];
      });
      return [
        { id, org, name, online: asString(r.status) === "online", busy: asBool(r.busy) ?? !1, labels }
      ];
    });
  }
  async function fetchActionJobs(client, repo) {
    let lists = await poolAttempt(
      ["queued", "in_progress"],
      (status) => client.rest(`repos/${repoSlug(repo)}/actions/runs?status=${status}&per_page=30`, "queue-runs").then((r) => r.json)
    ), seen = /* @__PURE__ */ new Set(), runs = [];
    for (let list2 of lists) {
      let json = unwrap(list2);
      for (let run of objectsOf(asObject(json)?.workflow_runs).slice(0, 20)) {
        let id = asInt(run.id);
        id === void 0 || seen.has(id) || (seen.add(id), runs.push({ id, run }));
      }
    }
    return (await poolAttempt(
      runs,
      (r) => client.rest(`repos/${repoSlug(repo)}/actions/runs/${r.id}/jobs?per_page=100`, "queue-jobs").then((x) => parseActionJobs(x.json, repo, r.run))
    )).flatMap((d) => unwrap(d));
  }
  async function fetchActionRunners(client, org) {
    let r = await client.rest(`orgs/${org}/actions/runners?per_page=100`, "runners");
    return parseActionRunners(r.json, org);
  }
  var IDLE_QUEUE_EVERY = 300;
  function dueQueueRepos(repos, hot, lastAsked, now, idleEvery = IDLE_QUEUE_EVERY) {
    return repos.filter((r) => {
      let asked = lastAsked.get(repoSlug(r));
      return hot.has(repoSlug(r).toLowerCase()) || asked === void 0 || (now - asked) / 1e3 >= idleEvery;
    });
  }
  var labelKey = (labels) => [...new Set(labels.map((l) => l.toLowerCase()))].sort().join("\0");
  function queueLine(job, jobs) {
    let key = labelKey(job.labels);
    return jobs.filter((j) => isQueued(j) && labelKey(j.labels) === key).sort((a, b) => a.createdAt - b.createdAt || a.id - b.id);
  }
  function queuePosition(job, jobs) {
    let i = queueLine(job, jobs).findIndex((j) => j.id === job.id);
    return i < 0 ? void 0 : i + 1;
  }
  function startEstimate(args) {
    let { ahead, runners, medianJob, samples, minSamples = 5 } = args;
    if (!(runners <= 0 || samples < minSamples || medianJob === null))
      return Math.max(Math.ceil(ahead / runners), 1) * medianJob;
  }
  function vanishedIDs(previous, current) {
    return new Set([...previous].filter((id) => !current.has(id)));
  }

  // src/board.ts
  function makeMenuStatus(o = {}) {
    return {
      running: Math.max(0, o.running ?? 0),
      queued: Math.max(0, o.queued ?? 0),
      unseenFailure: o.unseenFailure ?? !1,
      offline: o.offline ?? !1
    };
  }
  var IDLE_MENU = makeMenuStatus();
  var emptyBoard = (updatedAt) => ({
    updatedAt,
    ci: [],
    train: [],
    trainStatus: [],
    trainRepos: [],
    runners: [],
    banners: [],
    results: [],
    runnerFull: !1,
    runnerHistory: {},
    menu: IDLE_MENU,
    failureKeys: []
  });

  // src/checkQuery.ts
  var isCheckComplete = (s) => s === "pass" || s === "fail" || s === "cancelled";
  var prTarget = (repo, number) => ({ kind: "pr", repo, number });
  var targetKey = (t) => t.kind === "pr" ? `${repoSlug(t.repo)}#${t.number}` : `${repoSlug(t.repo)}@${t.branch}`, failedChecks = (s) => s.checks.filter((c) => c.status === "fail"), unfinishedChecks = (s) => s.checks.filter((c) => !isCheckComplete(c.status)), times = (xs) => xs.flatMap((x) => x === void 0 ? [] : [x]), snapshotFinishedAt = (s) => {
    let t = times(s.checks.map((c) => c.completedAt));
    return t.length === 0 ? void 0 : Math.max(...t);
  }, snapshotStartedAt = (s) => {
    let t = times(s.checks.map((c) => c.startedAt));
    return t.length === 0 ? void 0 : Math.min(...t);
  }, lit = (s) => JSON.stringify(s), ROLLUP = `statusCheckRollup { state contexts(first: 60) { nodes {
  __typename
  ... on CheckRun { name status conclusion startedAt completedAt detailsUrl checkSuite { workflowRun { url workflow { name } } } }
  ... on StatusContext { context state targetUrl createdAt }
} } }`, COMMIT = `oid messageHeadline committedDate ${ROLLUP}`;
  function buildCheckQuery(targets) {
    return `query { ${targets.map(
      (t, i) => t.kind === "pr" ? `t${i}: repository(owner: ${lit(t.repo.owner)}, name: ${lit(t.repo.name)}) { pullRequest(number: ${t.number}) {
  title url state isDraft headRefName labels(first: 10) { nodes { name } }
  comments(last: 5) { nodes { author { __typename login } body createdAt } }
  commits(last: 1) { nodes { commit { ${COMMIT} } } } } }` : `t${i}: repository(owner: ${lit(t.repo.owner)}, name: ${lit(t.repo.name)}) { ref(qualifiedName: ${lit(`refs/heads/${t.branch}`)}) { target { ... on Commit { ${COMMIT} } } } }`
    ).join(`
`)} rateLimit { cost remaining limit resetAt } }`;
  }
  function mapRunStatus(status, conclusion) {
    switch (status) {
      case "COMPLETED":
        switch (conclusion) {
          case "SUCCESS":
          case "NEUTRAL":
          case "SKIPPED":
            return "pass";
          case "FAILURE":
          case "TIMED_OUT":
          case "STARTUP_FAILURE":
            return "fail";
          default:
            return "cancelled";
        }
      case "IN_PROGRESS":
        return "run";
      default:
        return "queue";
    }
  }
  var opt2 = (key, v) => v === void 0 ? {} : { [key]: v };
  function parseCheckContext(n) {
    switch (asString(n.__typename)) {
      case "CheckRun": {
        let name = asString(n.name);
        if (name === void 0) return null;
        let run = asObject(asObject(n.checkSuite)?.workflowRun);
        return {
          name,
          status: mapRunStatus(asString(n.status), asString(n.conclusion)),
          ...opt2("startedAt", isoOf(n.startedAt)),
          ...opt2("completedAt", isoOf(n.completedAt)),
          ...opt2("url", asString(n.detailsUrl)),
          ...opt2("workflow", asString(asObject(run?.workflow)?.name)),
          ...opt2("runURL", asString(run?.url))
        };
      }
      case "StatusContext": {
        let name = asString(n.context);
        if (name === void 0) return null;
        let state = asString(n.state);
        return {
          name,
          status: state === "SUCCESS" ? "pass" : state === "FAILURE" || state === "ERROR" ? "fail" : "run",
          ...opt2("startedAt", isoOf(n.createdAt)),
          ...opt2("url", asString(n.targetUrl))
        };
      }
      default:
        return null;
    }
  }
  function makeSnapshot(t, node, now, p) {
    let rollup = asObject(node?.statusCheckRollup), nodes = objectsOf(asObject(rollup?.contexts)?.nodes);
    return {
      target: t,
      ...opt2("prTitle", p.title),
      ...opt2("prURL", p.url),
      prOpen: p.open,
      isDraft: p.draft,
      ...opt2("headRef", p.head),
      labels: p.labels,
      comments: p.comments,
      sha: asString(node?.oid) ?? "",
      headline: asString(node?.messageHeadline) ?? "",
      ...opt2("committedAt", isoOf(node?.committedDate)),
      checks: nodes.flatMap((n) => {
        let c = parseCheckContext(n);
        return c === null ? [] : [c];
      }),
      fetchedAt: now
    };
  }
  function parseCheckData(data, targets, now) {
    let out = /* @__PURE__ */ new Map();
    return targets.forEach((t, i) => {
      let repo = asObject(data[`t${i}`]);
      if (repo !== void 0)
        if (t.kind === "pr") {
          let pr = asObject(repo.pullRequest);
          if (pr === void 0) return;
          let node = asObject(objectsOf(asObject(pr.commits)?.nodes)[0]?.commit), labels = objectsOf(asObject(pr.labels)?.nodes).flatMap((l) => {
            let n = asString(l.name);
            return n === void 0 ? [] : [n];
          }), comments = objectsOf(asObject(pr.comments)?.nodes).flatMap(
            (c) => {
              let body = asString(c.body), at = isoOf(c.createdAt), by = asObject(c.author), login = asString(by?.login), author = login !== void 0 && asString(by?.__typename) === "Bot" ? `${login}[bot]` : login;
              return body === void 0 ? [] : [{ body, ...opt2("at", at), ...opt2("author", author) }];
            }
          );
          out.set(
            targetKey(t),
            makeSnapshot(t, node, now, {
              ...opt2("title", asString(pr.title)),
              ...opt2("url", asString(pr.url)),
              open: asString(pr.state) === "OPEN",
              draft: asBool(pr.isDraft) ?? !1,
              ...opt2("head", asString(pr.headRefName)),
              labels,
              comments
            })
          );
        } else {
          let node = asObject(asObject(repo.ref)?.target);
          if (node === void 0) return;
          out.set(
            targetKey(t),
            makeSnapshot(t, node, now, { open: !0, draft: !1, labels: [], comments: [] })
          );
        }
    }), out;
  }

  // src/descriptor.ts
  var desc = (key, ...args) => args.length === 0 ? { key } : { key, args }, literal = (text2) => ({ key: "%@", args: [text2] }), fmt = (kind, value, ref) => ref === void 0 ? { fmt: kind, value } : { fmt: kind, value, ref };
  var list = (...items) => ({ list: items }), isBlank = (d) => d.key === "%@" && d.args?.length === 1 && d.args[0] === "";

  // src/train.ts
  var TRAIN_DEFAULTS = {
    memberLabel: "merge-train",
    failedLabel: "train-failed",
    trainTitlePrefix: "train:",
    base: "main",
    trainBranchPrefix: "train/",
    deployBranch: "staging"
  };
  var trainId = (c) => c.repo.toLowerCase(), trainLabels = (c) => /* @__PURE__ */ new Set([c.memberLabel, c.failedLabel]);
  function isValidTrainConfig(c) {
    let r = repoFromSlug(c.repo);
    return URLSafety.isSafeRefName(c.base) && URLSafety.isSafeRefName(c.trainBranchPrefix, !0) && (c.deployBranch === void 0 || URLSafety.isSafeRefName(c.deployBranch)) && r !== null && URLSafety.isSafeRefName(r.owner) && URLSafety.isSafeRefName(r.name) && !r.owner.includes("/") && !r.name.includes("/");
  }
  function parseTrainConfig(text2, repo) {
    let parsed = tryParseJSON(text2), o = parsed === null ? void 0 : asObject(parsed.value);
    if (o === void 0) return null;
    let d = TRAIN_DEFAULTS, deploy = o.deploy === null ? void 0 : isObject(o.deploy) ? asText(o.deploy.branch) ?? d.deployBranch : d.deployBranch;
    return {
      repo,
      memberLabel: asText(o.memberLabel) ?? d.memberLabel,
      failedLabel: asText(o.failedLabel) ?? d.failedLabel,
      trainTitlePrefix: asText(o.trainTitlePrefix) ?? d.trainTitlePrefix,
      base: asText(o.base) ?? d.base,
      trainBranchPrefix: asText(o.trainBranchPrefix) ?? d.trainBranchPrefix,
      ...deploy === void 0 ? {} : { deployBranch: deploy }
    };
  }
  function trainConfigFromContents(json, repo) {
    let o = asObject(json), encoded = o === void 0 ? void 0 : o.content;
    if (typeof encoded != "string") return null;
    let bytes = base64Decode(encoded.replace(/\n/g, "")), text2 = bytes === null ? null : utf8Decode(bytes);
    return text2 === null ? null : parseTrainConfig(text2, repo);
  }
  function normalizeTrainConfig(raw) {
    let o = asObject(raw), repo = o === void 0 ? void 0 : o.repo;
    if (o === void 0 || typeof repo != "string") return null;
    let str2 = (k, d) => typeof o[k] == "string" ? o[k] : d, deploy = "deployBranch" in o ? typeof o.deployBranch == "string" ? o.deployBranch : void 0 : TRAIN_DEFAULTS.deployBranch;
    return {
      repo,
      memberLabel: str2("memberLabel", TRAIN_DEFAULTS.memberLabel),
      failedLabel: str2("failedLabel", TRAIN_DEFAULTS.failedLabel),
      trainTitlePrefix: str2("trainTitlePrefix", TRAIN_DEFAULTS.trainTitlePrefix),
      base: str2("base", TRAIN_DEFAULTS.base),
      trainBranchPrefix: str2("trainBranchPrefix", TRAIN_DEFAULTS.trainBranchPrefix),
      ...deploy === void 0 ? {} : { deployBranch: deploy }
    };
  }
  function effectiveTrains(discovered, manual) {
    return [...discovered, ...manual].reduce(
      (m, c) => new Map(m).set(trainId(c), c),
      /* @__PURE__ */ new Map()
    );
  }

  // src/prefs.ts
  function defaultPrefs() {
    return {
      extraRepos: [],
      removedRepos: [],
      trainRepos: [],
      runnerQueueMinutes: 30,
      ciScope: "all",
      notifyCIFailed: !0,
      notifyCIDone: !0,
      notifyRunnerQueue: !0,
      notifyTrainStall: !0,
      trainStallMinutes: 20,
      activePollSeconds: 15,
      idlePollSeconds: 60,
      historyDays: 30,
      markedTargets: [],
      hiddenRunnerOrgs: [],
      hiddenRunnerArchs: []
    };
  }
  function defaultSharedPrefs() {
    let {
      notifyCIFailed: _a,
      notifyCIDone: _b,
      notifyRunnerQueue: _c,
      notifyTrainStall: _d,
      ciScope: _e,
      ...shared
    } = defaultPrefs();
    return { ...shared, notifyOn: "activeDevice" };
  }
  function defaultDevicePrefs(timeZone = "UTC") {
    return {
      notifyCIFailed: !0,
      notifyCIDone: !0,
      notifyRunnerQueue: !0,
      notifyTrainStall: !0,
      ciScope: "all",
      timeZone
    };
  }
  function isRunnerArchHidden(prefs, org, arch) {
    return normalizeArchKeys(prefs.hiddenRunnerArchs).includes(`${org}|${normalizeArch(arch)}`);
  }
  function isMuted(prefs, nowMs) {
    return prefs.mutedUntil !== void 0 && prefs.mutedUntil > nowMs;
  }
  function inQuietHours(prefs, nowMs, zones, timeZone) {
    let s = prefs.quietStartMinute, e = prefs.quietEndMinute;
    if (s === void 0 || e === void 0 || s === e) return !1;
    let offset = timeZone === void 0 ? 0 : zones.offsetMinutes(timeZone, nowMs) ?? 0, m = ((Math.floor(nowMs / 6e4) + offset) % 1440 + 1440) % 1440;
    return s < e ? m >= s && m < e : m >= s || m < e;
  }
  var SHARED_PREF_KEYS = [
    "extraRepos",
    "removedRepos",
    "trainRepos",
    "runnerQueueMinutes",
    "trainStallMinutes",
    "activePollSeconds",
    "idlePollSeconds",
    "historyDays",
    "markedTargets",
    "hiddenRunnerOrgs",
    "hiddenRunnerArchs",
    "notifyOn",
    "ownerLogin"
  ], SHARED_PREFS_LIMITS = {
    repos: 500,
    trainRepos: 50,
    markedTargets: 500,
    runnerOrgs: 100,
    runnerArchs: 200,
    text: 200,
    targetText: 300,
    minutes: { min: 1, max: 1440 },
    activePollSeconds: { min: 10, max: 3600 },
    idlePollSeconds: { min: 30, max: 3600 },
    historyDays: { min: 1, max: 365 }
  }, REPO_SLUG = /^[A-Za-z0-9_.-]{1,100}\/[A-Za-z0-9_.-]{1,100}$/, isRepoSlug = (s) => REPO_SLUG.test(s) && s.split("/").every((p) => p !== "." && p !== ".."), ORG_NAME = /^[A-Za-z0-9_.-]{1,100}$/, LOGIN = /^[A-Za-z0-9-]{1,39}$/, TARGET_KEY = /^[A-Za-z0-9_.-]{1,100}\/[A-Za-z0-9_.-]{1,100}[#@].+$/s, noControl = (s) => [...s].every((c) => c.charCodeAt(0) > 31 && c.charCodeAt(0) !== 127), isRecord2 = (v) => typeof v == "object" && v !== null && !Array.isArray(v), stringList = (v, max, ok) => {
    if (!Array.isArray(v) || v.length > max) return;
    let out = [];
    for (let x of v) {
      if (typeof x != "string" || !ok(x)) return;
      out.push(x);
    }
    return out;
  }, intIn = (v, r) => typeof v == "number" && Number.isInteger(v) && v >= r.min && v <= r.max ? v : void 0, text = (v) => typeof v == "string" && v.length <= SHARED_PREFS_LIMITS.text && noControl(v) ? v : void 0;
  function trainList(v) {
    if (!Array.isArray(v) || v.length > SHARED_PREFS_LIMITS.trainRepos) return;
    let out = [];
    for (let x of v) {
      if (!isRecord2(x) || typeof x.repo != "string" || !isRepoSlug(x.repo)) return;
      let memberLabel = text(x.memberLabel), failedLabel = text(x.failedLabel), trainTitlePrefix = text(x.trainTitlePrefix), base = text(x.base), trainBranchPrefix = text(x.trainBranchPrefix);
      if (memberLabel === void 0 || failedLabel === void 0 || trainTitlePrefix === void 0 || base === void 0 || trainBranchPrefix === void 0)
        return;
      let deploy = x.deployBranch === void 0 ? void 0 : text(x.deployBranch);
      if (x.deployBranch !== void 0 && deploy === void 0) return;
      let config = {
        repo: x.repo,
        memberLabel,
        failedLabel,
        trainTitlePrefix,
        base,
        trainBranchPrefix,
        ...deploy === void 0 ? {} : { deployBranch: deploy }
      };
      if (!isValidTrainConfig(config)) return;
      out.push(config);
    }
    return out;
  }
  var L = SHARED_PREFS_LIMITS;
  function sanitizeSharedPrefs(raw, base) {
    if (!isRecord2(raw)) return base;
    let pick = (v, fallback) => v === void 0 ? fallback : v, owner = typeof raw.ownerLogin == "string" && LOGIN.test(raw.ownerLogin) ? raw.ownerLogin : base.ownerLogin;
    return {
      extraRepos: pick(stringList(raw.extraRepos, L.repos, isRepoSlug), base.extraRepos),
      removedRepos: pick(stringList(raw.removedRepos, L.repos, isRepoSlug), base.removedRepos),
      trainRepos: pick(trainList(raw.trainRepos), base.trainRepos),
      runnerQueueMinutes: pick(intIn(raw.runnerQueueMinutes, L.minutes), base.runnerQueueMinutes),
      trainStallMinutes: pick(intIn(raw.trainStallMinutes, L.minutes), base.trainStallMinutes),
      activePollSeconds: pick(intIn(raw.activePollSeconds, L.activePollSeconds), base.activePollSeconds),
      idlePollSeconds: pick(intIn(raw.idlePollSeconds, L.idlePollSeconds), base.idlePollSeconds),
      historyDays: pick(intIn(raw.historyDays, L.historyDays), base.historyDays),
      markedTargets: pick(
        stringList(
          raw.markedTargets,
          L.markedTargets,
          (s) => s.length <= L.targetText && TARGET_KEY.test(s) && noControl(s) && isRepoSlug(s.split(/[#@]/, 1)[0] ?? "")
        ),
        base.markedTargets
      ),
      hiddenRunnerOrgs: pick(
        stringList(raw.hiddenRunnerOrgs, L.runnerOrgs, (s) => ORG_NAME.test(s) && s !== "." && s !== ".."),
        base.hiddenRunnerOrgs
      ),
      hiddenRunnerArchs: pick(
        stringList(
          raw.hiddenRunnerArchs,
          L.runnerArchs,
          (s) => s.length <= L.text && noControl(s) && s.includes("|")
        ),
        base.hiddenRunnerArchs
      ),
      notifyOn: raw.notifyOn === "activeDevice" || raw.notifyOn === "allDevices" ? raw.notifyOn : base.notifyOn,
      ...owner === void 0 ? {} : { ownerLogin: owner }
    };
  }
  var SET_LIKE = /* @__PURE__ */ new Set([
    "removedRepos",
    "markedTargets",
    "hiddenRunnerOrgs",
    "hiddenRunnerArchs"
  ]), sameValue = (k, a, b) => SET_LIKE.has(k) && Array.isArray(a) && Array.isArray(b) ? JSON.stringify([...a].sort()) === JSON.stringify([...b].sort()) : JSON.stringify(a) === JSON.stringify(b);
  function changedSharedPrefs(prev, next) {
    return SHARED_PREF_KEYS.filter((k) => !sameValue(k, prev[k], next[k]));
  }
  function overlaySharedPrefs(base, from, keys) {
    let named = keys, kept = Object.entries(base).filter(([k]) => !named.includes(k)), laid = keys.flatMap((k) => from[k] === void 0 ? [] : [[k, from[k]]]);
    return Object.fromEntries([...kept, ...laid]);
  }

  // src/runnerSummary.ts
  var archText = (busy, total, arch) => busy > 0 ? desc("%@ %d/%d busy", desc(arch), busy, total) : desc("%@ %d/%d", desc(arch), busy, total), queueText = (count, oldest) => desc("%d queued \xB7 oldest %@", count, fmt("duration", oldest));

  // src/session.ts
  var prRefKey = (p) => `${repoSlug(p.repo)}#${p.number}`;
  function parsePRRef(href) {
    let m = /^[A-Za-z][A-Za-z0-9+.-]*:\/\/(?:[^/@?#]*@)?github\.com(?::\d+)?(\/[^?#]*)?(?:[?#].*)?$/.exec(
      href
    );
    if (m === null) return null;
    let parts = (m[1] ?? "").split("/").filter((p) => p !== "").map(decode), [owner, name, pull, n] = parts;
    return parts.length < 4 || owner === void 0 || name === void 0 || pull !== "pull" || n === void 0 ? null : /^[+-]?\d+$/.test(n) ? { repo: { owner, name }, number: Number(n) } : null;
  }
  var decode = (s) => {
    try {
      return decodeURIComponent(s);
    } catch {
      return s;
    }
  };
  function sessionPRRefs(s) {
    let seen = /* @__PURE__ */ new Set();
    return s.children.filter((c) => c.kind === "pr").flatMap((c) => {
      let p = parsePRRef(c.href);
      return p === null ? [] : [p];
    }).filter((p) => {
      let k = prRefKey(p);
      return seen.has(k) ? !1 : (seen.add(k), !0);
    });
  }
  var PHASES = ["working", "blocked", "done", "other"];
  function parseSession(text2, id) {
    let parsed = tryParseJSON(text2);
    if (parsed === null) return { ok: !1, failure: "notJSON" };
    let o = asObject(parsed.value);
    if (o === void 0) return { ok: !1, failure: "notObject" };
    let stateText2 = asString(o.state);
    if (stateText2 === void 0) return { ok: !1, failure: "missingState" };
    let phase = PHASES.find((p) => p === stateText2) ?? "other", children = (asArray(o.children) ?? []).filter(isObject).flatMap((c) => {
      let href = asString(c.href), kind = asString(c.kind);
      if (href === void 0 || kind === void 0) return [];
      let title = asString(c.title);
      return [{ id: asString(c.id) ?? href, href, kind, ...title === void 0 ? {} : { title } }];
    }), rawName = asString(o.name), intent = asString(o.intent), name = rawName !== void 0 && rawName !== "" ? rawName : intent !== void 0 ? Array.from(intent).slice(0, 24).join("") : id, updatedAt = isoOf(o.updatedAt), lastTerminalAt = isoOf(o.lastTerminalAt), cliVersion = asString(o.cliVersion);
    return {
      ok: !0,
      session: {
        id,
        name,
        phase,
        cwd: asString(o.cwd) ?? "",
        children,
        ...updatedAt === void 0 ? {} : { updatedAt },
        ...lastTerminalAt === void 0 ? {} : { lastTerminalAt },
        ...cliVersion === void 0 ? {} : { cliVersion }
      }
    };
  }

  // src/trainAuthors.ts
  function trustedTrainAuthors(data, integrators = []) {
    return new Set(
      [data?.train?.author, data?.closedTrainAuthor, ...integrators].flatMap(
        (a) => a === void 0 || a === "" ? [] : [a.toLowerCase()]
      )
    );
  }

  // src/trainNote.ts
  var ENGLISH_DROP_PREFIX = "Merge train removed this PR", isRemoval = (note) => note.includes("\u79FB\u51FA") || note.toLowerCase().includes("removed this pr"), NEWLINE = /[\n\v\f\r\u0085\u2028\u2029]/, trimWhitespace = (s) => s.replace(/^[ \t]+|[ \t]+$/g, ""), trimSeparators = (s) => s.replace(/^[：: ]+|[：: ]+$/g, ""), firstLine = (text2) => text2.split(NEWLINE).find((l) => l !== "") ?? "";
  function stripEmoji(text2) {
    return trimWhitespace(text2.replace(/\p{Emoji_Presentation}|️|[\u{1F000}-\u{10FFFF}]/gu, ""));
  }
  function firstSentence(text2) {
    let chars = Array.from(text2), stop = chars.findIndex((c, i) => {
      if (c === "\u3002" || c === "\uFF1A" || c === ":") return !0;
      if (c !== ".") return !1;
      let next = chars[i + 1];
      return next === void 0 || /\s/.test(next);
    });
    return trimWhitespace((stop < 0 ? chars : chars.slice(0, stop)).join(""));
  }
  function prNumbers(text2) {
    let found = Array.from(text2.matchAll(/#(\d+)/g)).map((m) => Number(m[1]));
    return found.filter((n, i) => found.indexOf(n) === i);
  }
  function boardedText(note) {
    let m = /^\s*🚂\s*(?:Boarded merge train|搭上列車)\s*#(\d+)/.exec(note);
    if (m !== null) return desc("Train #%@", m[1]);
    let u = /\/pull\/(\d+)/.exec(note);
    return u !== null ? desc("Train #%@", u[1]) : literal(firstSentence(stripEmoji(note)));
  }
  var conflictLine = (numbers) => desc("Conflicts with %@", numbers.map((n) => `#${n}`).join(" "));
  function englishConflict(reason) {
    let m = /^Conflicts with (\S+) or train members \(([^)]*)\)/i.exec(reason);
    if (m === null) return null;
    let numbers = prNumbers(m[2]);
    return numbers.length === 0 ? desc("Conflicts with %@", m[1]) : conflictLine(numbers);
  }
  function conflict(reason) {
    let english = englishConflict(reason);
    if (english !== null) return english;
    let at = reason.indexOf("\u885D\u7A81");
    if (at < 0) return null;
    let numbers = prNumbers(reason.slice(0, at));
    return numbers.length === 0 ? null : conflictLine(numbers);
  }
  function baseText(reason) {
    let m = /^Base is `?[^`,]+`?,\s*not `?([^`\s(]+)`?/i.exec(reason);
    return m === null ? null : desc("Base is not %@", m[1]);
  }
  function trainFailure(reason) {
    let en = /^Train\s*#(\d+) CI failed\s*\(([^)]+)\)/i.exec(reason);
    if (en !== null) return desc("Train #%1$@: %2$@ failed", en[1], en[2]);
    let zh = /(?:合併)?列車\s*#(\d+)\s*的\s*(.+?)\s*失敗/.exec(reason);
    return zh === null ? null : desc("Train #%1$@: %2$@ failed", zh[1], zh[2]);
  }
  function dropReason(body) {
    let first = stripEmoji(firstLine(body)), marker = first.indexOf("\u79FB\u51FA"), reason = first.startsWith(ENGLISH_DROP_PREFIX) ? trimSeparators(first.slice(ENGLISH_DROP_PREFIX.length)) : marker >= 0 && Array.from(first.slice(0, marker)).length <= 12 ? (
      // Older Chinese-language integrators open with a removal phrase that ends in this keyword.
      trimSeparators(first.slice(marker + 2))
    ) : first;
    return conflict(reason) ?? trainFailure(reason) ?? baseText(reason) ?? literal(firstSentence(reason === "" ? first : reason));
  }

  // src/trainData.ts
  var ciFailed = (c) => c.failed > 0, ciGreen = (c) => c.total > 0 && c.done === c.total && c.failed === 0, trainDataId = (d) => d.repo.toLowerCase();
  function newTrainData(repo, fetchedAt) {
    return {
      repo,
      readable: !0,
      configInvalid: !1,
      passengers: [],
      removed: [],
      releaseIsDeploy: !1,
      fetchedAt
    };
  }
  var RELEASED_WINDOW = 900;
  function landedCount(d) {
    if (d.train === void 0) return 0;
    let open = new Set([...d.passengers, ...d.removed].map((p) => p.number));
    return d.train.members.filter((n) => !open.has(n)).length;
  }
  function trainPhase(d, now) {
    if (d.train === void 0)
      return d.passengers.length > 0 ? { kind: "waiting" } : d.lastRelease !== void 0 && (now - d.lastRelease) / 1e3 < RELEASED_WINDOW && now >= d.lastRelease ? { kind: "released" } : { kind: "idle" };
    let ci = d.ci;
    if (ci === void 0 || ci.total <= 0) return { kind: "ci", done: 0, total: 0 };
    if (ciFailed(ci)) return { kind: "failed" };
    if (!ciGreen(ci)) return { kind: "ci", done: ci.done, total: ci.total };
    let landed = landedCount(d), total = d.train.members.length;
    return landed >= total && total > 0 ? { kind: "deploying" } : { kind: "merging", landed, total };
  }
  function lastActivity(d) {
    let passengerTimes = d.passengers.flatMap((p) => p.updatedAt === void 0 ? [] : [p.updatedAt]), all = [
      d.train?.updatedAt,
      d.lastComment,
      d.lastRelease,
      d.ci?.finishedAt,
      passengerTimes.length === 0 ? void 0 : Math.max(...passengerTimes)
    ].flatMap((t) => t === void 0 ? [] : [t]);
    return all.length === 0 ? void 0 : Math.max(...all);
  }
  function isStalled(d, now, minutes) {
    let last = lastActivity(d);
    return !d.readable || d.passengers.length === 0 || last === void 0 || trainPhase(d, now).kind === "ci" ? !1 : (now - last) / 1e3 > minutes * 60;
  }

  // src/trainStatus.ts
  function trainAgo(seconds) {
    let minutes = Math.max(0, Math.trunc(seconds / 60));
    return minutes < 60 ? desc("%d min ago", minutes) : desc("%d hr ago", Math.trunc(minutes / 60));
  }
  function phaseText(phase, trainNumber) {
    let n = trainNumber === void 0 ? "" : String(trainNumber);
    switch (phase.kind) {
      case "idle":
        return desc("Idle");
      case "waiting":
        return desc("Waiting to assemble");
      case "ci":
        return phase.total === 0 ? desc("Train #%@ \xB7 starting CI", n) : desc("Train #%1$@ \xB7 CI %2$d/%3$d", n, phase.done, phase.total);
      case "failed":
        return desc("Train #%@ \xB7 CI failed", n);
      case "merging":
        return phase.total === 0 ? desc("Train #%@ \xB7 merging", n) : desc("Train #%1$@ \xB7 merging %2$d/%3$d", n, phase.landed, phase.total);
      case "deploying":
        return desc("Train #%@ \xB7 deploying", n);
      case "released":
        return desc("Just released");
    }
  }
  function stalledParts(activityAgeSec, driver) {
    return [
      desc("Integrator may have stopped"),
      desc("Last activity %@", trainAgo(activityAgeSec)),
      ...driver === void 0 ? [] : [desc("Driver %@", driver)]
    ];
  }
  var lines = (list2) => [...list2].sort((a, b) => a.number - b.number).map((p) => ({
    number: p.number,
    title: p.title,
    url: p.url,
    merged: !1,
    ...optional("author", p.author)
  })), optional = (key, v) => v === void 0 ? {} : { [key]: v };
  function trainStatusRow(d, now, minutes) {
    let name = d.repo.split("/").filter((p) => p !== "").pop() ?? d.repo;
    if (!d.readable)
      return {
        id: trainDataId(d),
        repo: d.repo,
        name,
        phase: { kind: "idle" },
        trainTitle: "",
        waiting: [],
        removed: [],
        members: [],
        releaseIsDeploy: !1,
        stalled: !1,
        unreadable: !0,
        status: [
          d.configInvalid ? desc("Invalid merge train settings in .github/merge-train.json") : desc("Can't read this repo's merge train (no access)")
        ],
        tone: "neutral"
      };
    let phase = trainPhase(d, now), stalled = isStalled(d, now, minutes), last = lastActivity(d), open = new Set([...d.passengers, ...d.removed].map((p) => p.number)), byNumber = /* @__PURE__ */ new Map();
    for (let p of [...d.passengers, ...d.removed]) byNumber.has(p.number) || byNumber.set(p.number, p);
    let members = (d.train?.members ?? []).map((n) => ({
      number: n,
      title: byNumber.get(n)?.title ?? "",
      url: byNumber.get(n)?.url ?? `https://github.com/${d.repo}/pull/${n}`,
      merged: !open.has(n),
      ...optional("author", byNumber.get(n)?.author)
    })), status, tone = "neutral", stall;
    if (stalled && last !== void 0) {
      let age = (now - last) / 1e3;
      status = stalledParts(age, d.driver), stall = { activityAgeSec: age, ...optional("driver", d.driver) }, tone = "warn";
    } else
      status = [
        ...d.train !== void 0 && d.driver !== void 0 ? [desc("%@ driving", d.driver)] : [],
        phaseText(phase, d.train?.number),
        ...d.passengers.length > 0 ? [desc("%d waiting", d.passengers.length)] : [],
        ...d.removed.length > 0 ? [desc("%d removed", d.removed.length)] : [],
        ...d.lastRelease === void 0 ? [] : [
          desc(
            "%@ %@",
            desc(d.releaseIsDeploy ? "Last release" : "Last merge"),
            fmt("dayTime", d.lastRelease, now)
          )
        ]
      ], tone = phase.kind === "failed" ? "fail" : phase.kind === "ci" || phase.kind === "merging" || phase.kind === "deploying" ? "run" : "neutral";
    return {
      id: trainDataId(d),
      repo: d.repo,
      name,
      phase,
      ...optional("driver", d.driver),
      ...optional("trainNumber", d.train?.number),
      trainTitle: d.train?.title ?? "",
      ...optional("trainURL", d.train?.url),
      waiting: lines(d.passengers),
      removed: lines(d.removed),
      members,
      ...optional("lastRelease", d.lastRelease),
      releaseIsDeploy: d.releaseIsDeploy,
      ...optional("lastActivity", last),
      stalled,
      unreadable: !1,
      status,
      tone,
      ...optional("stall", stall)
    };
  }
  function trainStatusRows(data, now, prefs) {
    return [...data].sort((a, b) => trainDataId(a) < trainDataId(b) ? -1 : trainDataId(a) > trainDataId(b) ? 1 : 0).map((d) => trainStatusRow(d, now, prefs.trainStallMinutes));
  }
  function waitTrainOf(row, data) {
    let base = {
      repo: row.repo,
      phase: row.phase.kind,
      readable: !row.unreadable,
      waiting: row.waiting.length,
      removed: row.removed.length,
      stalled: row.stalled,
      releaseIsDeploy: row.releaseIsDeploy,
      ...optional("driver", row.driver),
      ...optional("trainPR", row.trainNumber),
      ...optional("trainURL", row.trainURL),
      ...optional("lastActivityAt", row.lastActivity),
      ...optional("lastReleaseAt", row.lastRelease)
    }, phaseNumbers = row.phase.kind === "ci" ? { ciDone: row.phase.done, ciTotal: row.phase.total } : row.phase.kind === "merging" ? { membersMerged: row.phase.landed, membersTotal: row.phase.total } : {}, withMembers = row.trainNumber !== void 0 && !("membersTotal" in phaseNumbers) ? {
      ...phaseNumbers,
      membersTotal: row.members.length,
      membersMerged: row.members.filter((m) => m.merged).length
    } : phaseNumbers, ci = data?.ci, withCI = ci !== void 0 && !("ciTotal" in withMembers) && row.trainNumber !== void 0 ? { ...withMembers, ciDone: ci.done, ciTotal: ci.total } : withMembers;
    return { ...base, ...withCI };
  }
  function stallTextEnglish(info) {
    let minutes = Math.max(0, Math.trunc(info.activityAgeSec / 60));
    return [
      "Integrator may have stopped",
      `Last activity ${minutes < 60 ? `${minutes} min ago` : `${Math.trunc(minutes / 60)} hr ago`}`,
      ...info.driver === void 0 ? [] : [`Driver ${info.driver}`]
    ].join(" \xB7 ");
  }

  // src/boardBuilder.ts
  var FAILURE_WINDOW = 6 * 3600, FINISHED_SESSION_WINDOW = 24 * 3600, cmp = (a, b) => a < b ? -1 : a > b ? 1 : 0, sortBy = (xs, key) => [...xs].sort((a, b) => cmp(key(a), key(b))), times2 = (xs) => xs.flatMap((x) => x === void 0 ? [] : [x]), min = (xs) => xs.length === 0 ? void 0 : Math.min(...xs), lit2 = (s) => literal(s), opt3 = (key, v) => v === void 0 ? {} : { [key]: v };
  function trackedSessions(sessions, now) {
    return sessions.filter(
      (s) => s.phase !== "done" || (now - (s.lastTerminalAt ?? s.updatedAt ?? -1 / 0)) / 1e3 < FINISHED_SESSION_WINDOW
    );
  }
  function related(names) {
    let unique = names.filter((n, i) => names.indexOf(n) === i);
    if (unique.length === 0) return;
    let shown = unique.length > 2 ? [...unique.slice(0, 2).map(lit2), desc("%d more", unique.length - 2)] : unique.map(lit2);
    return desc("Related sessions: %@", list(...shown));
  }
  function trainConfigsOf(input) {
    return input.trains ?? effectiveTrains([], input.prefs.trainRepos);
  }
  function latestTrainComment(s, trusted) {
    return [...s.comments].reverse().find(
      (c) => c.author !== void 0 && trusted.has(c.author.toLowerCase()) && c.body.trim().startsWith("\u{1F682}")
    );
  }
  function trustedFor(input, repo) {
    let slug = repoSlug(repo).toLowerCase();
    return trustedTrainAuthors(
      input.trainData?.find((d) => d.repo.toLowerCase() === slug),
      input.trainIntegrators?.get(slug)
    );
  }
  function firstPRNumber(text2) {
    for (let re of [/#(\d+)/, /\/pull\/(\d+)/]) {
      let m = re.exec(text2);
      if (m !== null) return Number(m[1]);
    }
  }
  function buildBoard(input) {
    let now = input.now, snapshots = input.snapshots ?? [], trainSnapshots = input.trainSnapshots ?? [], tracked = trackedSessions(input.sessions, now), unreadable = input.formatUnreadable ?? !1, owners = /* @__PURE__ */ new Map(), own = (key, s) => {
      owners.set(key, [...owners.get(key) ?? [], s]);
    };
    if (!unreadable)
      for (let s of tracked) {
        for (let pr of sessionPRRefs(s).slice(-5))
          own(targetKey({ kind: "pr", repo: pr.repo, number: pr.number }), s);
        let ctx = input.contexts?.[s.id];
        ctx?.branch !== void 0 && own(targetKey({ kind: "branch", repo: ctx.repo, branch: ctx.branch }), s);
      }
    let trains = trainConfigsOf(input), openPRs = snapshots.filter((s) => s.target.kind === "pr" && s.prOpen), isTrain = (s) => {
      let c = trains.get(repoSlug(s.target.repo).toLowerCase());
      return c !== void 0 && s.labels.some((l) => l === c.memberLabel || l === c.failedLabel);
    }, redundantBranch = (s) => {
      let t = s.target;
      return t.kind !== "branch" ? !1 : openPRs.some(
        (o) => sameRepo(o.target.repo, t.repo) && (o.sha === s.sha || o.headRef === t.branch)
      );
    }, ordered = sortBy(snapshots, (s) => targetKey(s.target)), ciRows = [], results = [];
    for (let snap of ordered) {
      if (snap.checks.length === 0 || isTrain(snap) || !snap.prOpen || redundantBranch(snap)) continue;
      let sessionList = owners.get(targetKey(snap.target)) ?? [];
      if (sessionList.length === 0 && !unreadable) continue;
      let label = labelFor(snap);
      results.push(makeResult(snap, sessionList, label));
      let row = makeCIRow(snap, sessionList, input);
      row !== null && ciRows.push(row);
    }
    for (let train2 of sortBy(trainSnapshots, (s) => targetKey(s.target))) {
      if (train2.checks.length === 0 || train2.target.kind !== "pr") continue;
      let { repo, number } = train2.target, sessionList = ordered.filter((snap) => {
        let c = latestTrainComment(snap, trustedFor(input, snap.target.repo))?.body;
        return snap.prOpen && isTrain(snap) && sameRepo(snap.target.repo, repo) && c !== void 0 && firstPRNumber(c) === number;
      }).flatMap((r) => owners.get(targetKey(r.target)) ?? []), row = makeCIRow(train2, sessionList, input);
      row !== null && ciRows.push(row);
    }
    let rank2 = (t) => t === "fail" ? 0 : t === "queue" ? 1 : t === "run" ? 2 : 3, ci = [...ciRows].sort((a, b) => rank2(a.tone) - rank2(b.tone) || a.elapsedSort - b.elapsedSort), trainRows = ordered.flatMap((snap) => {
      if (!snap.prOpen || !isTrain(snap)) return [];
      let sessionList = owners.get(targetKey(snap.target));
      return sessionList === void 0 || sessionList.length === 0 ? [] : [makeTrainRow(snap, sessionList, input, trains)];
    }), train = sortBy(trainRows, (r) => r.id), trainRepos = [...new Set(train.map((t) => t.repo))].sort(cmp), trainStatus = trainStatusRows(input.trainData ?? [], now, input.prefs), runners = runnerGroups(input), runnerFull = runners.some((r) => r.total > 0 && r.busy >= r.total && r.queued > 0), banners = makeBanners(input), seen = input.seenFailures ?? /* @__PURE__ */ new Set(), unseenFail = ci.some((r) => r.tone === "fail" && !r.stale && !seen.has(r.failureKey ?? "")), menu = makeMenuStatus({
      // One dot per CI run = one per CI row; a merge train has its own row, shared by all its members.
      running: ci.filter((r) => r.tone === "run").length,
      queued: ci.filter((r) => r.tone === "queue").length,
      unseenFailure: unseenFail,
      offline: input.githubFailure !== void 0
    });
    return {
      ...emptyBoard(input.lastGitHubOK ?? now),
      ci,
      results,
      failureKeys: ci.flatMap((r) => r.failureKey === void 0 ? [] : [r.failureKey]),
      train,
      trainRepos,
      trainStatus,
      runners,
      runnerFull,
      banners,
      menu
    };
  }
  var sameRepo = (a, b) => a.owner === b.owner && a.name === b.name;
  function labelFor(s) {
    return s.target.kind === "pr" ? `${s.target.repo.name} #${s.target.number}` : `${s.target.repo.name} ${s.target.branch}`;
  }
  var commitURL = (s) => s.sha === "" ? void 0 : `https://github.com/${repoSlug(s.target.repo)}/commit/${s.sha}`;
  function makeResult(s, sessions, label) {
    let failed = failedChecks(s), outcome2 = failed.length > 0 ? "failed" : unfinishedChecks(s).length > 0 ? "pending" : s.checks.every((c) => c.status === "pass") ? "passed" : "other";
    return {
      key: targetKey(s.target),
      sha: s.sha,
      outcome: outcome2,
      failedNames: failed.map((c) => c.name),
      checkCount: s.checks.length,
      ...opt3("finishedAt", snapshotFinishedAt(s)),
      ...opt3("startedAt", snapshotStartedAt(s)),
      sessionKey: sessions[0]?.name ?? s.target.repo.name,
      sessionNames: sessions.map((x) => x.name),
      label,
      ...opt3("prURL", s.prURL ?? commitURL(s)),
      ...opt3(
        "runURL",
        failed[0]?.runURL ?? s.checks.flatMap((c) => c.runURL === void 0 ? [] : [c.runURL])[0]
      )
    };
  }
  var orderRank = (s) => s === "fail" ? 0 : s === "run" ? 1 : s === "queue" ? 2 : s === "pass" ? 3 : 4, segmentRank = (s) => s === "pass" ? 0 : s === "fail" ? 1 : s === "run" ? 2 : s === "queue" ? 3 : 4;
  function waitingParts(sessions, repoName, ended) {
    if (sessions.length === 0) return [desc("No matching session")];
    let names = sessions.map((s) => s.name).filter((n) => n.trim().toLowerCase() !== repoName.toLowerCase());
    if (names.length === 0) return ended ? [desc("Related sessions ended")] : [];
    let r = related(names);
    return ended && r !== void 0 ? [r, desc("Ended")] : r === void 0 ? [] : [r];
  }
  function startEstimateOf(job, position, input) {
    let usable = input.queue.runners.filter(
      (r) => r.online && r.org.toLowerCase() === job.repo.owner.toLowerCase() && runnerAccepts(r, job.labels)
    ), hist = input.medianJob?.(job.labels) ?? { median: null, samples: 0 }, start = startEstimate({
      ahead: position - 1,
      runners: usable.length,
      medianJob: hist.median,
      samples: hist.samples
    });
    if (!(start === void 0 || hist.median === null))
      return {
        start,
        explain: desc(
          "%1$d jobs ahead \xF7 %2$d usable runners \xD7 median job %3$@ (last 7 days, same runner labels) \u2248 starts in %4$@.",
          position - 1,
          usable.length,
          fmt("approx", hist.median),
          fmt("estimate", start)
        )
      };
  }
  function makeCIRow(s, sessions, input) {
    let now = input.now, failed = failedChecks(s), unfinished = unfinishedChecks(s), recentFail = failed.length > 0 && (now - (snapshotFinishedAt(s) ?? s.committedAt ?? s.fetchedAt)) / 1e3 < FAILURE_WINDOW;
    if (unfinished.length === 0 && !recentFail) return null;
    let jobs = input.queue.jobs, queuedJobs = jobs.filter(
      (j) => sameRepo(j.repo, s.target.repo) && j.headSHA === s.sha && isQueued(j)
    ), tone = failed.length > 0 ? "fail" : s.checks.some((c) => c.status === "run") ? "run" : "queue", start = min([...times2([snapshotStartedAt(s)]), ...queuedJobs.map((j) => j.createdAt)]) ?? s.committedAt ?? s.fetchedAt, passed = s.checks.filter((c) => c.status === "pass").length, parts = [], rowParts = [], eta, etaSeconds, positions = queuedJobs.flatMap((j) => {
      let p = queuePosition(j, jobs);
      return p === void 0 ? [] : [p];
    }), passedText = desc("%d/%d passed", passed, s.checks.length);
    if (tone === "fail") {
      let first = failed[0];
      parts = [
        desc("Failed"),
        failed.length === 1 ? lit2(first?.name ?? "") : desc("%1$@ and others (%2$d)", first?.name ?? "", failed.length)
      ], rowParts = parts.slice(0, 2), unfinished.length > 0 && parts.push(desc("%d not finished", unfinished.length));
    } else if (tone === "queue") {
      parts = [desc("Queued")], rowParts = [desc("Queued")], passed > 0 && parts.push(passedText);
      let p = min(positions), job = p === void 0 ? void 0 : queuedJobs.find((j) => queuePosition(j, jobs) === p);
      if (p !== void 0 && job !== void 0) {
        parts.push(desc("#%d in queue", p)), rowParts.push(desc("#%d in queue", p));
        let est = startEstimateOf(job, p, input);
        est !== void 0 && (parts.push(desc("starts in %@", fmt("estimate", est.start))), eta = est.explain);
      }
    } else {
      parts = [desc("Running"), passedText], rowParts = [desc("Running"), passedText];
      let wf = s.checks.find((c) => c.status === "run")?.workflow ?? s.checks.flatMap((c) => c.workflow === void 0 ? [] : [c.workflow])[0];
      if (wf !== void 0) {
        let m = input.medianRun?.(repoSlug(s.target.repo), wf) ?? { median: null, samples: 0 };
        if (m.samples >= 5 && m.median !== null) {
          let remain = m.median - (now - start) / 1e3;
          remain > 60 && (parts.push(desc("done in %@", fmt("estimate", remain))), etaSeconds = remain), eta = desc(
            "Estimated from the median of this workflow's last %1$d successful runs (%2$@).",
            m.samples,
            fmt("approx", m.median)
          );
        }
      }
    }
    let stale = input.githubFailure !== void 0;
    stale && (parts.push(desc("data as of %@", fmt("time", s.fetchedAt))), rowParts.push(desc("data as of %@", fmt("time", s.fetchedAt))));
    let ended = sessions.length > 0 && sessions.every((x) => x.phase === "done"), checks = [...s.checks].sort((a, b) => orderRank(a.status) - orderRank(b.status)).map((c) => {
      let time;
      switch (c.status) {
        case "pass":
        case "fail":
        case "cancelled": {
          let d = c.startedAt !== void 0 && c.completedAt !== void 0 ? Math.max(0, (c.completedAt - c.startedAt) / 1e3) : void 0;
          time = d === void 0 ? lit2("\u2014") : desc("%@", fmt("clock", d));
          break;
        }
        case "run":
          time = c.startedAt === void 0 ? desc("Running") : desc("%@ so far", fmt("duration", (now - c.startedAt) / 1e3));
          break;
        case "queue":
          time = desc("queue.wait", fmt("duration", (now - start) / 1e3));
          break;
      }
      return { name: c.name, status: c.status, time, ...opt3("url", c.url) };
    }), title = s.target.kind === "pr" ? `${s.target.repo.name} \xB7 #${s.target.number}` : `${s.target.repo.name} \xB7 ${s.target.branch}`, key = targetKey(s.target), oldestQueued = [...queuedJobs].sort((a, b) => a.createdAt - b.createdAt)[0], arch = oldestQueued === void 0 ? void 0 : archOfLabels(oldestQueued.labels);
    return {
      id: key,
      sha: s.sha,
      title,
      subtitle: s.prTitle ?? s.headline,
      elapsedSeconds: (now - start) / 1e3,
      status: parts,
      rowStatus: rowParts,
      tone,
      segments: s.checks.map((c) => c.status).sort((a, b) => segmentRank(a) - segmentRank(b)),
      sessions: waitingParts(sessions, s.target.repo.name, ended),
      checks,
      ...opt3("eta", eta),
      ...opt3("prURL", s.prURL ?? commitURL(s)),
      ...opt3(
        "runURL",
        failed[0]?.runURL ?? unfinished.flatMap((c) => c.runURL === void 0 ? [] : [c.runURL])[0] ?? s.checks.flatMap((c) => c.runURL === void 0 ? [] : [c.runURL])[0]
      ),
      stale,
      notifyOn: input.prefs.markedTargets.includes(key),
      ...tone === "fail" ? { failureKey: `${key}:${s.sha}` } : {},
      elapsedSort: -((now - start) / 1e3),
      ...opt3("etaSeconds", etaSeconds),
      ...opt3("runnerLabel", arch === void 0 || arch === ARCH_OTHER ? void 0 : arch),
      ...opt3(
        "waitedSeconds",
        oldestQueued === void 0 ? void 0 : Math.max(0, (now - oldestQueued.createdAt) / 1e3)
      )
    };
  }
  function makeTrainRow(s, sessions, input, trains) {
    if (s.target.kind !== "pr") throw new Error("train rows come from PR snapshots");
    let { repo, number } = s.target, slug = repoSlug(repo), failedLabel = trains.get(slug.toLowerCase())?.failedLabel ?? "train-failed", names = sessions.map((x) => x.name), latest = latestTrainComment(s, trustedFor(input, repo)), sinceMs = latest?.at, common = { prTitle: s.prTitle ?? s.headline, note: latest?.body ?? "" }, title = `${repo.name} \xB7 #${number}`, note = latest === void 0 ? void 0 : firstLine(latest.body).trim(), base = {
      id: targetKey(s.target),
      title,
      ...opt3("url", s.prURL),
      ...sinceMs === void 0 ? {} : { sinceSeconds: Math.max(0, (input.now - sinceMs) / 1e3) },
      repo: slug,
      prTitle: common.prTitle,
      note: common.note,
      sessionNames: names
    };
    if (s.labels.includes(failedLabel) || note !== void 0 && isRemoval(note)) {
      let reason = note === void 0 ? void 0 : dropReason(note);
      return {
        ...base,
        position: "removed",
        text: reason === void 0 || isBlank(reason) ? [] : [reason],
        tone: "warn"
      };
    }
    let parts = note === void 0 ? [] : [boardedText(note)].filter((d) => !isBlank(d)), tone = "run", num2 = note === void 0 ? void 0 : firstPRNumber(note), trainSnap = num2 === void 0 ? void 0 : input.trainSnapshots?.find((t) => t.target.kind === "pr" && t.target.number === num2);
    if (trainSnap !== void 0) {
      let done2 = trainSnap.checks.filter((c) => c.status === "pass").length;
      failedChecks(trainSnap).length > 0 ? (parts.push(desc("CI %@", desc("Failed"))), tone = "fail") : unfinishedChecks(trainSnap).length === 0 && trainSnap.checks.length > 0 ? (parts.push(desc("CI %@", desc("Passed"))), tone = "pass") : parts.push(desc("CI %@ %@", desc("Running"), desc("%d/%d passed", done2, trainSnap.checks.length)));
    }
    return { ...base, position: "boarded", text: parts, tone };
  }
  function runningJobOf(runner, jobs) {
    let newest = jobs.filter(
      (j) => !isQueued(j) && j.runnerName === runner.name && j.repo.owner.toLowerCase() === runner.org.toLowerCase()
    ).reduce((best, j) => {
      if (best === void 0) return j;
      let a = j.startedAt ?? j.createdAt, b = best.startedAt ?? best.createdAt;
      return a > b || a === b && j.id > best.id ? j : best;
    }, void 0);
    return newest === void 0 ? void 0 : { repo: newest.repo.name, name: newest.name, startedAt: newest.startedAt ?? newest.createdAt };
  }
  var stateOf = (r) => r.busy ? "busy" : r.online ? "idle" : "offline", stateText = (s) => desc(s === "busy" ? "Busy" : s === "idle" ? "Idle" : "Offline"), byAge = (a, b) => a.createdAt - b.createdAt || a.id - b.id;
  function queueLines(jobs, now) {
    return jobs.slice(0, 5).map((j, i) => ({
      left: lit2(`${i + 1}  ${j.repo.name} #${j.runNumber} \xB7 ${j.name}`),
      right: desc("%@", fmt("duration", (now - j.createdAt) / 1e3))
    }));
  }
  function runnerGroups(input) {
    let now = input.now, q = input.queue, groups = /* @__PURE__ */ new Map();
    for (let r of q.runners) {
      if (!(r.online || r.busy)) continue;
      let key = `${r.org}|${runnerArch(r)}`;
      groups.set(key, [...groups.get(key) ?? [], r]);
    }
    let rows = [], claimed = /* @__PURE__ */ new Set();
    for (let key of [...groups.keys()].sort(cmp)) {
      let members = groups.get(key), org = members[0].org, arch = runnerArch(members[0]), names = new Set(members.map((m) => m.name)), queued = q.jobs.filter(
        (j) => isQueued(j) && isSelfHosted(j) && j.repo.owner.toLowerCase() === org.toLowerCase() && members.some((m) => runnerAccepts(m, j.labels))
      ).sort(byAge);
      queued.forEach((j) => claimed.add(j.id));
      let running = q.jobs.filter(
        (j) => !isQueued(j) && j.runnerName !== void 0 && names.has(j.runnerName)
      ), busy = members.filter((m) => m.busy).length, oldest = queued.length === 0 ? 0 : Math.max(...queued.map((j) => (now - j.createdAt) / 1e3)), text2 = [
        archText(busy, members.length, arch),
        ...queued.length === 0 ? [] : [queueText(queued.length, oldest)]
      ], tone = busy >= members.length && queued.length > 0 ? "warn" : busy > 0 ? "run" : "neutral", table = q.runners.filter((r) => r.org === org).sort((a, b) => cmp(a.name, b.name)).map((r) => {
        let job = r.busy ? runningJobOf(r, q.jobs) : void 0;
        return { name: r.name, arch: runnerArch(r), state: stateOf(r), busy: r.busy, ...opt3("job", job) };
      }), others = q.runners.filter((r) => r.org === org && !names.has(r.name)).map((r) => ({
        left: lit2(r.name),
        right: desc("%@ \xB7 %@", desc(runnerArch(r)), stateText(stateOf(r)))
      }));
      rows.push({
        id: key,
        name: desc("%@ \xB7 %@", lit2(org), lit2(arch)),
        busy,
        total: members.length,
        queued: queued.length,
        oldestWait: oldest,
        text: text2,
        tone,
        running: running.map((j) => ({
          left: lit2(j.runnerName ?? ""),
          right: desc(
            "%@ \xB7 %@ \xB7 %@",
            lit2(j.repo.name),
            lit2(j.name),
            desc("%@ so far", fmt("duration", (now - (j.startedAt ?? j.createdAt)) / 1e3))
          )
        })),
        queue: queueLines(queued, now),
        queueMore: Math.max(0, queued.length - 5),
        others,
        inferred: !0,
        org,
        arch,
        members: table,
        queuedJobIDs: queued.map((j) => j.id),
        accessDenied: !1
      });
    }
    let rest = q.jobs.filter((j) => isQueued(j) && isSelfHosted(j) && !claimed.has(j.id)), denied = new Set(q.runnerOrgsDenied.map((o) => o.toLowerCase())), byOrg = rest.reduce(
      (m, j) => m.set(j.repo.owner, [...m.get(j.repo.owner) ?? [], j]),
      /* @__PURE__ */ new Map()
    );
    for (let org of [...byOrg.keys()].sort(cmp)) {
      let jobs = byOrg.get(org), oldest = Math.max(...jobs.map((j) => (now - j.createdAt) / 1e3)), sorted2 = [...jobs].sort(byAge), refused = denied.has(org.toLowerCase());
      rows.push({
        id: `queue|${org}`,
        name: desc("%@ \xB7 %@", lit2(org), desc("Queued")),
        busy: 0,
        total: 0,
        queued: jobs.length,
        oldestWait: oldest,
        text: refused ? [queueText(jobs.length, oldest)] : [queueText(jobs.length, oldest), desc("runners unreadable")],
        tone: refused ? "neutral" : "warn",
        running: [],
        queue: queueLines(sorted2, now),
        queueMore: Math.max(0, jobs.length - 5),
        others: [],
        inferred: !0,
        org,
        arch: "",
        members: [],
        queuedJobIDs: jobs.map((j) => j.id),
        accessDenied: refused
      });
    }
    let shown = new Set(rows.map((r) => r.org.toLowerCase()));
    for (let org of [...q.runnerOrgsDenied].sort(cmp))
      shown.has(org.toLowerCase()) || rows.push({
        id: `denied|${org}`,
        name: desc("%@ \xB7 %@", lit2(org), desc("No runner list access")),
        busy: 0,
        total: 0,
        queued: 0,
        oldestWait: 0,
        text: [desc("No runner list access")],
        tone: "neutral",
        running: [],
        queue: [],
        queueMore: 0,
        others: [],
        inferred: !1,
        org,
        arch: "",
        members: [],
        queuedJobIDs: [],
        accessDenied: !0
      });
    let hiddenOrgs = new Set(input.prefs.hiddenRunnerOrgs);
    return rows.filter((r) => !hiddenOrgs.has(r.org) && !isRunnerArchHidden(input.prefs, r.org, r.arch));
  }
  function makeBanners(input) {
    let out = [], f = input.githubFailure, ok = input.lastGitHubOK === void 0 ? lit2("\u2014") : fmt("time", input.lastGitHubOK);
    if (f !== void 0 && (f.kind === "notLoggedIn" ? out.push({
      kind: "githubLogin",
      title: desc("Can't read GitHub: gh is not logged in"),
      text: desc(
        "Run the command below in a terminal to log in. WaitBoard reconnects on its own. Session status is not affected."
      ),
      command: "gh auth login"
    }) : f.kind === "rateLimited" ? out.push({
      kind: "rateLimited",
      title: f.resetAt === void 0 ? desc("GitHub API quota used up, back later") : desc("GitHub API quota used up, back at %@", fmt("time", f.resetAt)),
      text: desc("CI status is frozen at %@ and greyed out.", ok)
    }) : out.push({
      kind: "offline",
      title: desc("Can't reach GitHub"),
      text: desc("CI status is frozen at %@ and greyed out; sessions are unaffected.", ok)
    })), input.formatUnreadable === !0) {
      let v = input.cliVersions?.[input.cliVersions.length - 1];
      out.push({
        kind: "sessionFormat",
        title: desc("Can't read session status"),
        text: v === void 0 ? desc(
          "The format of ~/.claude/jobs may have changed. Session matching is paused; CI for watched repos is unaffected."
        ) : desc(
          "Claude Code %@ may have changed the format of ~/.claude/jobs. Session matching is paused; CI for watched repos is unaffected.",
          v
        )
      });
    }
    return out;
  }

  // src/notice.ts
  var hasFailure = (e) => e.failCount > 0;
  function makeNoticeEvent(e) {
    return {
      entries: [],
      sessionKey: "",
      groupName: "",
      queued: 0,
      oldestWait: 0,
      thresholdMinutes: 0,
      trainName: "",
      stallText: "",
      dedupeKeys: [],
      ...e
    };
  }

  // src/delivery.ts
  var NONE = { pass: 0, fail: 0, wasMuted: !1 };
  function allows(e, p, markedTargets) {
    let passOK = p.notifyCIDone && (p.ciScope === "all" || e.entries.some((x) => !x.failed && markedTargets.has(x.key)));
    switch (e.kind) {
      case "ciFailed":
        return p.notifyCIFailed;
      case "ciPassed":
        return passOK;
      case "ciMixed":
        return e.failCount > 0 && p.notifyCIFailed || e.passCount > 0 && passOK;
      case "runnerQueue":
        return p.notifyRunnerQueue;
      case "trainStalled":
        return p.notifyTrainStall;
      case "summary":
        return !0;
    }
  }
  var DeliveryPlanner = class {
    constructor(zones) {
      this.zones = zones;
      this.state = { held: {} };
    }
    plan(args) {
      let { events, devices, notifyOn, now } = args, marked = args.markedTargets ?? /* @__PURE__ */ new Set(), humans = devices.filter((d) => d.isHuman), held = new Map(Object.entries(this.state.held)), summaries = [], isMutedNow = (d) => d.prefs.mutedUntil !== void 0 && d.prefs.mutedUntil > now;
      for (let d of humans) {
        let h = held.get(d.id) ?? NONE, muted = isMutedNow(d), next = h;
        !muted && h.wasMuted && h.pass + h.fail > 0 && (summaries.push({
          event: makeNoticeEvent({
            id: `summary-${d.id}-${Math.floor(now / 1e3)}`,
            kind: "summary",
            passCount: h.pass,
            failCount: h.fail
          }),
          targets: [d.id]
        }), next = { ...next, pass: 0, fail: 0 }), held.set(d.id, { ...next, wasMuted: muted });
      }
      for (let id of [...held.keys()]) humans.some((d) => d.id === id) || held.delete(id);
      let out = [];
      for (let e of events) {
        let allowed = [];
        for (let d of humans)
          if (allows(e, d.prefs, marked)) {
            if (isMutedNow(d)) {
              let h = held.get(d.id) ?? NONE;
              held.set(d.id, { ...h, pass: h.pass + e.passCount, fail: h.fail + e.failCount });
              continue;
            }
            inQuietHours(d.prefs, now, this.zones, d.prefs.timeZone) && !hasFailure(e) || allowed.push(d);
          }
        let active = allowed.filter((d) => d.userActive), chosen = notifyOn === "allDevices" || active.length === 0 ? allowed : active;
        chosen.length > 0 && out.push({ event: e, targets: chosen.map((d) => d.id) });
      }
      return this.state = { held: Object.fromEntries(held) }, [...summaries, ...out];
    }
  };

  // src/engineState.ts
  var fromEntries = (m) => Object.fromEntries(
    [...m].map(([k, v]) => [String(k), v]).sort(([a], [b]) => a < b ? -1 : a > b ? 1 : 0)
  ), toNumberMap = (r) => new Map(Object.entries(r).map(([k, v]) => [Number(k), v]));
  function trackerToWire(t) {
    return {
      runs: t.runs,
      failedJobs: fromEntries(t.failedJobs),
      prSnapshots: [...t.prSnapshots.values()],
      acks: fromEntries(t.acks),
      listedAt: fromEntries(t.listedAt),
      firstSeen: fromEntries(t.firstSeen)
    };
  }
  function trackerFromWire(w, keyOf) {
    return {
      runs: w.runs,
      failedJobs: toNumberMap(w.failedJobs),
      prSnapshots: new Map(w.prSnapshots.map((s) => [keyOf(s), s])),
      acks: new Map(Object.entries(w.acks)),
      listedAt: new Map(Object.entries(w.listedAt)),
      firstSeen: toNumberMap(w.firstSeen)
    };
  }

  // src/live.ts
  var LIVE_UPDATE_MIN_MS = 6e4, LIVE_MAX_ROWS = 4, LIVE_MAX_TRACKED = 32, LIVE_ROW_LINGER_MS = 3e5, MAX_REPO = 32, MAX_REF = 24, MAX_NAME = 24, MAX_RUNNER = 16, MAX_URL = 100, MAX_KEY = 64, isFinalPhase = (p) => p === "passed" || p === "failed", isFinalRow = (r) => isFinalPhase(r.phase), utf8Width = (cp) => cp < 128 ? 1 : cp < 2048 ? 2 : cp < 65536 ? 3 : 4;
  function utf8Bytes(s) {
    let out = [];
    for (let c of s) {
      let cp = c.codePointAt(0) ?? 0;
      cp < 128 ? out.push(cp) : cp < 2048 ? out.push(192 | cp >> 6, 128 | cp & 63) : cp < 65536 ? out.push(224 | cp >> 12, 128 | cp >> 6 & 63, 128 | cp & 63) : out.push(240 | cp >> 18, 128 | cp >> 12 & 63, 128 | cp >> 6 & 63, 128 | cp & 63);
    }
    return out;
  }
  var utf8Length2 = (s) => [...s].reduce((n, c) => n + utf8Width(c.codePointAt(0) ?? 0), 0), MARK = /\p{M}/u, PICTOGRAPH = /\p{Extended_Pictographic}/u, isRegionalIndicator = (cp) => cp >= 127462 && cp <= 127487;
  function textClusters(s) {
    let cps = Array.from(s), out = [], i = 0;
    for (; i < cps.length; ) {
      let c = cps[i++];
      for (isRegionalIndicator(c.codePointAt(0) ?? 0) && i < cps.length && isRegionalIndicator(cps[i].codePointAt(0) ?? 0) && (c += cps[i++]); i < cps.length; ) {
        let n = cps[i], cp = n.codePointAt(0) ?? 0;
        if (cp === 8205)
          c += n, i++, i < cps.length && PICTOGRAPH.test(cps[i]) && (c += cps[i++]);
        else if (MARK.test(n) || cp >= 127995 && cp <= 127999 || cp >= 917536 && cp <= 917631)
          c += n, i++;
        else break;
      }
      out.push(c);
    }
    return out;
  }
  function cutText(s, n) {
    if (utf8Length2(s) <= n) return s;
    let out = "", bytes = 0;
    for (let c of textClusters(s)) {
      let w = utf8Length2(c);
      if (bytes + w > n - 3) break;
      out += c, bytes += w;
    }
    return `${out}\u2026`;
  }
  function takeBytes(s, n) {
    let out = "", bytes = 0;
    for (let c of s) {
      let w = utf8Width(c.codePointAt(0) ?? 0);
      if (bytes + w > n) break;
      out += c, bytes += w;
    }
    return out;
  }
  function liveRowKey(id) {
    if (utf8Length2(id) <= MAX_KEY) return id;
    let h = 2166136261;
    for (let b of utf8Bytes(id)) h = Math.imul(h ^ b, 16777619) >>> 0;
    return `${takeBytes(id, MAX_KEY - 12)}~${h.toString(16).padStart(8, "0")}`;
  }
  function repoAndRef(title) {
    let parts = title.split(" \xB7 ");
    return { repo: parts[0] ?? title, ref: parts[1] ?? "" };
  }
  var liveQueuedSince = (now, waitedSeconds) => Math.floor((Math.round(now) - Math.round(waitedSeconds * 1e3) + 3e4) / 6e4) * 6e4;
  function liveRowOf(row, board, now, hosts = []) {
    let failed = row.checks.filter((c) => c.status === "fail").map((c) => c.name), active = row.checks.some((c) => !isCheckComplete(c.status)), phase = row.tone === "fail" || !active && failed.length > 0 ? "failed" : !active && row.checks.length > 0 || row.tone === "pass" ? "passed" : row.tone === "queue" ? "queued" : "running", { repo, ref } = repoAndRef(row.title), final = isFinalPhase(phase), etaAt = phase === "running" && row.etaSeconds !== void 0 ? Math.floor((now + row.etaSeconds * 1e3 + 3e4) / 6e4) * 6e4 : void 0, url = livePRURL(row.prURL, hosts);
    return {
      rowId: liveRowKey(row.id),
      repo: cutText(repo, MAX_REPO),
      ref: cutText(ref, MAX_REF),
      phase,
      done: row.checks.filter((c) => c.status === "pass").length,
      total: row.checks.length,
      ...etaAt === void 0 ? {} : { etaAt },
      ...phase === "failed" && failed[0] !== void 0 ? { failedName: cutText(failed[0], MAX_NAME) } : {},
      failedCount: phase === "failed" ? failed.length : 0,
      ...phase === "queued" && row.runnerLabel !== void 0 ? { runner: cutText(row.runnerLabel, MAX_RUNNER) } : {},
      ...phase === "queued" && row.waitedSeconds !== void 0 ? { queuedSince: liveQueuedSince(now, row.waitedSeconds) } : {},
      train: board.train.some((t) => t.id === row.id && t.position === "boarded"),
      ...url === void 0 ? {} : { url },
      ...final ? { finishedAt: now } : {}
    };
  }
  function livePRURL(text2, hosts = []) {
    if (text2 === void 0 || utf8Length2(text2) > MAX_URL) return;
    for (let i = 0; i < text2.length; i++) {
      let c = text2.charCodeAt(i);
      if (c <= 32 || c === 127) return;
    }
    if (text2.length <= 8 || text2.slice(0, 8).toLowerCase() !== "https://") return;
    let rest = text2.slice(8), slash = rest.search(/[/?#]/);
    if (slash < 0 || rest[slash] !== "/") return;
    let host = rest.slice(0, slash);
    if (host.endsWith(":443") && (host = host.slice(0, -4)), host === "" || /[^!-~]|[@:]/.test(host)) return;
    let name = host.toLowerCase();
    return name !== "github.com" && !hosts.includes(name) ? void 0 : (rest.slice(slash).split(/[?#]/, 1)[0] ?? "").includes("/pull/") ? text2 : void 0;
  }
  function liveHostsOf(githubAPI) {
    let host = /^https:\/\/([^/:?#@]+)/i.exec(githubAPI)?.[1]?.toLowerCase();
    return host === void 0 || host === "api.github.com" ? [] : host.startsWith("api.") ? [host, host.slice(4)] : [host];
  }
  function rank(r) {
    switch (r.phase) {
      case "failed":
        return 0;
      case "running":
        return r.etaAt === void 0 ? 2 : 1;
      case "queued":
        return 3;
      case "passed":
        return 4;
    }
  }
  function liveRowOrder(a, b) {
    if (rank(a) !== rank(b)) return rank(a) - rank(b);
    if (a.etaAt !== void 0 && b.etaAt !== void 0 && a.etaAt !== b.etaAt) return a.etaAt - b.etaAt;
    let ra = a.total - a.done, rb = b.total - b.done;
    return ra !== rb ? ra - rb : compareUtf8(a.rowId, b.rowId);
  }
  function compareUtf8(a, b) {
    let x = Array.from(a, (c) => c.codePointAt(0) ?? 0), y = Array.from(b, (c) => c.codePointAt(0) ?? 0);
    for (let i = 0; i < Math.min(x.length, y.length); i++)
      if (x[i] !== y[i]) return x[i] - y[i];
    return x.length - y.length;
  }
  function advanceLive(prev, tracked, board, now, hosts = []) {
    let known2 = tracked ?? prev?.rows ?? [], knownIds = new Set(known2.map((r) => r.rowId)), rows = known2.map((t) => {
      if (isFinalRow(t)) return t;
      let row = board.ci.find((r) => liveRowKey(r.id) === t.rowId);
      if (row !== void 0) return liveRowOf(row, board, now, hosts);
      let res = board.results.find((r) => liveRowKey(r.key) === t.rowId), phase = res?.outcome === "failed" ? "failed" : "passed", { etaAt: _e, runner: _r, queuedSince: _w, failedName: _f, ...rest } = t, name = res?.failedNames[0];
      return {
        ...rest,
        phase,
        done: phase === "passed" ? t.total : t.done,
        failedCount: res?.failedNames.length ?? 0,
        ...name === void 0 ? {} : { failedName: cutText(name, MAX_NAME) },
        finishedAt: now
      };
    }), kept = rows.filter((r) => !(isFinalRow(r) && now - (r.finishedAt ?? now) >= LIVE_ROW_LINGER_MS));
    for (let r of board.ci) {
      if (kept.length >= LIVE_MAX_TRACKED) break;
      if (!r.notifyOn || r.tone !== "run" && r.tone !== "queue" || knownIds.has(liveRowKey(r.id))) continue;
      let x = liveRowOf(r, board, now, hosts);
      isFinalRow(x) || kept.push(x);
    }
    if (kept.length === 0) {
      if (prev === null || prev.rows.length === 0) return null;
      let results = [...rows].sort(liveRowOrder).slice(0, LIVE_MAX_ROWS);
      return { state: {
        type: "live",
        v: 2,
        rows: results.length === 0 ? prev.rows : results,
        waiting: 0,
        startedAt: prev.startedAt,
        updatedAt: now
      }, tracked: [], ended: !0 };
    }
    let active = kept.filter((r) => !isFinalRow(r)), etas = active.flatMap((r) => r.etaAt === void 0 ? [] : [r.etaAt]), fastest = etas.length === 0 ? void 0 : Math.min(...etas);
    return {
      state: {
        type: "live",
        v: 2,
        rows: [...kept].sort(liveRowOrder).slice(0, LIVE_MAX_ROWS),
        waiting: active.length,
        ...fastest === void 0 ? {} : { fastestEtaAt: fastest },
        startedAt: prev?.startedAt ?? now,
        updatedAt: now
      },
      tracked: kept,
      ended: !1
    };
  }
  function sameContent(a, b) {
    return a.waiting === b.waiting && a.fastestEtaAt === b.fastestEtaAt && a.rows.length === b.rows.length && a.rows.every((r, i) => JSON.stringify(sortedKeys(r)) === JSON.stringify(sortedKeys(b.rows[i])));
  }
  var sortedKeys = (r) => Object.entries(r).sort(([x], [y]) => x < y ? -1 : x > y ? 1 : 0), LivePlanner = class {
    /** `hosts`: GitHub Enterprise hosts a row may link to besides github.com (lower case). */
    constructor(hosts = []) {
      this.hosts = hosts;
      this.current = null;
      /** False after a handoff that did not say whether an activity runs: the first card seen is then continued with an update, not started. */
      this.known = !0;
    }
    get track() {
      return this.current;
    }
    get isKnown() {
      return this.known;
    }
    /** Restores what `track` returned (the agent keeps it between instances). */
    restore(t) {
      this.current = t, this.known = !0;
    }
    /** Takes over from the previous holder; `undefined` (a handoff of an older build, which has no `liveSummary`) means the previous holder's activity is not known. */
    restoreHandoff(h) {
      this.current = h?.track ?? null, this.known = h !== void 0;
    }
    reset() {
      this.current = null, this.known = !0;
    }
    /** The next step for this board, or null for nothing to send. Advances its own memory only for a step it returns. */
    plan(board, now) {
      let cur = this.current;
      if (cur === null) {
        let wasKnown = this.known;
        this.known = !0;
        let first = advanceLive(null, null, board, now, this.hosts);
        if (first === null || first.ended) return null;
        let liveId = `live-${now.toString(36)}`;
        return this.current = {
          liveId,
          state: first.state,
          tracked: first.tracked,
          pushedAt: now,
          ...wasKnown ? { started: [] } : {}
        }, { stage: wasKnown ? "start" : "update", liveId, state: first.state };
      }
      let stamp = Math.max(now, (Math.floor(cur.state.updatedAt / 1e3) + 1) * 1e3), next = advanceLive(cur.state, cur.tracked, board, stamp, this.hosts);
      return next === null ? (this.current = null, null) : next.ended ? (this.current = null, { stage: "end", liveId: cur.liveId, state: next.state }) : sameContent(next.state, cur.state) || now - cur.pushedAt < LIVE_UPDATE_MIN_MS ? (this.current = { ...cur, tracked: next.tracked }, null) : (this.current = {
        liveId: cur.liveId,
        state: next.state,
        tracked: next.tracked,
        pushedAt: now,
        ...cur.started === void 0 ? {} : { started: cur.started }
      }, { stage: "update", liveId: cur.liveId, state: next.state });
    }
    /**
     * What each of `targets` is sent for `step` (null: nothing planned this round). A phone that was never sent this activity's `start` (it joined, or published
     * its key, while the activity ran) gets the current card as a `start` instead of an `update` (an update goes only to a phone that has an activity), also when
     * nothing else is planned. An `end` goes to everyone. Advances the memory of who was sent a start, so a round that did not reach the relay is rolled back with
     * `restore`.
     */
    deliveries(step, targets) {
      if (step !== null && step.stage === "end") return targets.map((target) => ({ target, step }));
      let cur = this.current;
      if (cur === null) return [];
      let started = cur.started, has = (t) => started === void 0 || started.includes(t), out = targets.flatMap((target) => step !== null ? [
        { target, step: step.stage === "update" && !has(target) ? { ...step, stage: "start" } : step }
      ] : has(target) ? [] : [{ target, step: { stage: "start", liveId: cur.liveId, state: cur.state } }]);
      return out.length > 0 && (this.current = {
        ...cur,
        started: [.../* @__PURE__ */ new Set([...started ?? [], ...out.map((d) => d.target)])].sort()
      }), out;
    }
  };
  function liveTargets(devices, holderId, now) {
    return devices.filter(
      (d) => d.isHuman && d.isPhone === !0 && d.id !== holderId && d.prefs.notifyCIDone && !(d.prefs.mutedUntil !== void 0 && d.prefs.mutedUntil > now)
    ).map((d) => d.id).sort();
  }
  var plannedLive = (step, targets) => ({
    stage: step.stage,
    collapseId: step.liveId,
    dedupeKeys: [`${step.liveId}:${step.stage}:${step.state.updatedAt}`],
    state: step.state,
    targets
  });

  // src/history.ts
  var jobArch = (j) => archOfLabels(j.labels);
  var isRunning = (j) => j.startedAt !== void 0 && j.completedAt === void 0;
  function makeRunnerHistory(args) {
    let { org, jobs, counts, now } = args, hiddenArchs = args.hiddenArchs ?? [], capacityEstimated = args.capacityEstimated ?? !1;
    return {
      org,
      jobs,
      counts,
      hiddenArchs,
      now,
      util: args.util ?? utilization({ jobs, counts, hiddenArchs, now, estimated: capacityEstimated }),
      capacityEstimated,
      estimatedNow: capacityEstimated ? estimateNow(jobs, hiddenArchs, now) : []
    };
  }

  // src/gantt.ts
  var GAP_THRESHOLD = 600;
  var STEP = 900;
  var ESTIMATE_WINDOW = 3600, cmp2 = (a, b) => a < b ? -1 : a > b ? 1 : 0, CapacitySeries = class {
    constructor(arch, samples) {
      this.arch = arch, this.points = samples.filter((s) => s.arch === arch).sort((a, b) => a.ts - b.ts).map((s) => ({ ts: s.ts, online: s.online }));
    }
    /** Runners online at `t`; undefined when the last reading is older than `threshold` (the app was not looking) or none exists yet. */
    valueAt(t, threshold = GAP_THRESHOLD) {
      let lo = 0, hi = this.points.length;
      for (; lo < hi; ) {
        let mid = Math.floor((lo + hi) / 2);
        this.points[mid].ts <= t ? lo = mid + 1 : hi = mid;
      }
      let p = lo > 0 ? this.points[lo - 1] : void 0;
      return p !== void 0 && (t - p.ts) / 1e3 <= threshold ? p.online : void 0;
    }
  }, known = (xs) => xs.flatMap((x) => x === void 0 ? [] : [x]);
  var mergeAdjacent = (spans) => spans.reduce((acc, s) => {
    let last = acc[acc.length - 1];
    return last !== void 0 && last.end >= s.start ? acc[acc.length - 1] = { start: last.start, end: Math.max(last.end, s.end) } : acc.push(s), acc;
  }, []);
  function findGaps(samples, from, to, threshold = GAP_THRESHOLD) {
    let sorted2 = [...samples].sort((a, b) => a - b), out = [], last = [...sorted2].reverse().find((t) => t <= from);
    for (let t of sorted2)
      t > from && t <= to && ((t - (last ?? from)) / 1e3 > threshold && out.push({ start: Math.max(last ?? from, from), end: t }), last = t);
    return (to - (last ?? from)) / 1e3 > threshold && out.push({ start: Math.max(last ?? from, from), end: to }), mergeAdjacent(out);
  }
  function shouldRecord(args) {
    let { previous: p, online, busy, now, heartbeat = 120 } = args;
    return p === void 0 || p.online !== online || p.busy !== busy || (now - p.at) / 1e3 >= heartbeat;
  }
  function jobSpan(j, from, now) {
    if (j.startedAt === void 0) return null;
    let start = Math.max(j.startedAt, from), end = Math.min(j.completedAt ?? now, now);
    return end > start ? { start, end } : null;
  }
  function utilization(args) {
    let { jobs, counts, now } = args, hours = args.hours ?? 24, estimated = args.estimated ?? !1, hidden = new Set((args.hiddenArchs ?? []).map(normalizeArch)), from = now - hours * 36e5, minutes = hours * 60, series = estimated ? [] : [...new Set(counts.map((c) => c.arch))].filter((a) => !hidden.has(normalizeArch(a))).map((a) => new CapacitySeries(a, counts)), guess = estimated ? estimateCapacity(
      jobs.filter((j) => !hidden.has(normalizeArch(jobArch(j)))),
      from,
      hours * 4,
      now
    ) : [], busy = Array.from({ length: minutes }, () => 0);
    for (let j of jobs) {
      if (hidden.has(normalizeArch(jobArch(j)))) continue;
      let s = jobSpan(j, from, now);
      if (s === null) continue;
      let a = Math.max(0, Math.floor((s.start - from) / 6e4)), b = Math.min(minutes - 1, Math.ceil((s.end - from) / 6e4) - 1);
      for (let m = a; m <= b; m += 1) busy[m] = busy[m] + 1;
    }
    let perStep = STEP / 60;
    return Array.from({ length: Math.floor(minutes / perStep) }, (_, k) => {
      let cap = 0, used = 0, seen = !1;
      for (let m = k * perStep; m < (k + 1) * perStep; m += 1) {
        let t = from + (m + 0.5) * 6e4, g = guess[k], values = estimated ? g == null ? [] : [g] : known(series.map((s) => s.valueAt(t)));
        if (values.length === 0) continue;
        seen = !0;
        let c = values.reduce((a, b) => a + b, 0);
        cap += c, used += Math.min(busy[m], c);
      }
      return seen ? cap > 0 ? used / cap : 0 : null;
    });
  }
  var countsAsCapacity = (j) => j.startedAt !== void 0 && j.labels.some((l) => l.toLowerCase() === "self-hosted") && !j.runner.startsWith("GitHub Actions");
  function estimateWindowCapacity(jobs, from, to, now) {
    let spans = jobs.flatMap((j) => {
      if (!countsAsCapacity(j) || j.startedAt === void 0) return [];
      let start = Math.max(j.startedAt, from), end = Math.min(j.completedAt ?? now, to);
      return end > start ? [{ job: j, start, end }] : [];
    });
    if (spans.length === 0) return;
    let names = new Set(spans.map((s) => s.job.runner).filter((r) => r !== "")).size, peak = spans.flatMap(
      (s) => [
        [s.start, 1],
        [s.end, -1]
      ]
    ).sort((a, b) => a[0] - b[0] || a[1] - b[1]).reduce((acc, e) => ({ now: acc.now + e[1], max: Math.max(acc.max, acc.now + e[1]) }), {
      now: 0,
      max: 0
    }).max;
    return Math.max(names, peak);
  }
  function estimateCapacity(jobs, from, steps, now) {
    return Array.from({ length: steps }, (_, k) => {
      let end = from + (k + 1) * STEP * 1e3;
      return estimateWindowCapacity(jobs, end - ESTIMATE_WINDOW * 1e3, Math.min(end, now), now);
    });
  }
  function estimateNow(jobs, hiddenArchs, now) {
    let hidden = new Set(hiddenArchs.map(normalizeArch));
    return [...new Set(jobs.filter(countsAsCapacity).map(jobArch))].filter(
      (a) => !hidden.has(normalizeArch(a))
    ).sort((a, b) => archOrder(a) - archOrder(b) || cmp2(a, b)).flatMap((arch) => {
      let mine = jobs.filter((j) => jobArch(j) === arch), total = estimateWindowCapacity(mine, now - ESTIMATE_WINDOW * 1e3, now, now);
      if (total === void 0) return [];
      let busy = mine.filter((j) => countsAsCapacity(j) && isRunning(j)).length;
      return [{ arch, total: Math.max(total, busy), busy }];
    });
  }

  // src/historyStore.ts
  var DAY = 864e5, labelKey2 = (labels) => labels.map((l) => l.toLowerCase()).sort().join(","), parse = (row) => {
    try {
      return JSON.parse(row.data);
    } catch {
      return null;
    }
  }, HistoryStore = class _HistoryStore {
    constructor(series, clock) {
      this.series = series;
      this.clock = clock;
      this.jobs = /* @__PURE__ */ new Map();
      this.runs = /* @__PURE__ */ new Map();
      this.counts = [];
      this.notified = /* @__PURE__ */ new Map();
      this.backfilled = /* @__PURE__ */ new Map();
      /** Writes started by `markNotified` (a synchronous interface) that the engine awaits at the end of a round. */
      this.pending = [];
    }
    /** Loads what the series holds (everything newer than `since`). */
    static async open(series, clock, since) {
      let h = new _HistoryStore(series, clock), load = (table) => series.query(table, { from: since }), [jobs, runs, counts, notified, backfilled] = await Promise.all(
        ["jobs", "runs", "runnerCounts", "notified", "backfilled"].map(load)
      );
      for (let r of jobs ?? []) {
        let j = parse(r);
        j !== null && h.jobs.set(j.id, { ...j, seenAt: r.at });
      }
      for (let r of runs ?? []) {
        let j = parse(r);
        j !== null && h.runs.set(j.id, { ...j, seenAt: r.at });
      }
      h.counts = (counts ?? []).flatMap((r) => {
        let c = parse(r);
        return c === null ? [] : [{ ...c, ts: r.at }];
      });
      for (let r of notified ?? []) h.notified.set(r.key, r.at);
      for (let r of backfilled ?? []) h.backfilled.set(Number(r.key), r.at);
      return h;
    }
    write(table, key, at, data) {
      return this.series.append(table, [{ key, at, data: JSON.stringify(data) }]);
    }
    // MARK: jobs and runs
    recordJob(args) {
      let seenAt = args.seenAt ?? this.clock(), row = {
        id: args.id,
        repo: args.repo,
        labels: labelKey2(args.labels),
        workflow: args.workflow,
        queuedAt: args.queuedAt,
        startedAt: args.startedAt,
        completedAt: args.completedAt,
        seenAt,
        ...args.runnerName === void 0 ? {} : { runnerName: args.runnerName },
        ...args.jobName === void 0 ? {} : { jobName: args.jobName },
        ...args.runID === void 0 ? {} : { runID: args.runID },
        ...args.headBranch === void 0 ? {} : { headBranch: args.headBranch },
        ...args.conclusion === void 0 ? {} : { conclusion: args.conclusion }
      };
      return this.jobs.set(row.id, row), this.write("jobs", String(row.id), seenAt, row);
    }
    recordRun(args) {
      let seenAt = this.clock(), row = { ...args, seenAt };
      return this.runs.set(row.id, row), this.write("runs", String(row.id), seenAt, row);
    }
    /** Median execution time (seconds) of jobs with this label set over the past `days` days. */
    medianJob(labels, now, days = 7) {
      let key = labelKey2(labels), cutoff = now - days * DAY, xs = [...this.jobs.values()].filter((j) => j.labels === key && j.completedAt >= cutoff).map((j) => (j.completedAt - j.startedAt) / 1e3);
      return { median: median(xs), samples: xs.length };
    }
    /** Median duration of the last `last` successful runs of this workflow. */
    medianRun(repo, workflow, last = 20) {
      let xs = [...this.runs.values()].filter((r) => r.repo === repo && r.workflow === workflow && r.success).sort((a, b) => b.seenAt - a.seenAt).slice(0, last).map((r) => r.duration);
      return { median: median(xs), samples: xs.length };
    }
    // MARK: runner history (the Gantt chart)
    /** Finished self-hosted jobs of an organization that ended after `since`. */
    ganttJobs(org, since) {
      let prefix = `${org.toLowerCase()}/`;
      return [...this.jobs.values()].filter(
        (j) => j.completedAt >= since && j.repo.toLowerCase().startsWith(prefix) && j.labels.includes("self-hosted") && !(j.runnerName ?? "").startsWith("GitHub Actions")
      ).sort((a, b) => a.startedAt - b.startedAt).map((j) => ({
        id: j.id,
        repo: j.repo,
        labels: j.labels === "" ? [] : j.labels.split(","),
        workflow: j.workflow,
        jobName: j.jobName ?? "",
        branch: j.headBranch ?? "",
        runner: j.runnerName ?? "",
        ...j.conclusion === void 0 ? {} : { conclusion: j.conclusion },
        queuedAt: j.queuedAt,
        startedAt: j.startedAt,
        completedAt: j.completedAt
      }));
    }
    /** One reading of how many runners of an architecture were online and busy. */
    recordRunnerCount(org, arch, online, busy, at) {
      let row = { org, arch, ts: at, online, busy };
      return this.counts = [...this.counts, row], this.write("runnerCounts", `${org.toLowerCase()}|${arch}`, at, row);
    }
    runnerCounts(org, since) {
      let o = org.toLowerCase();
      return this.counts.filter((c) => c.org.toLowerCase() === o && c.ts >= since).sort((a, b) => a.ts - b.ts).map((c) => ({ ts: c.ts, arch: c.arch, online: c.online, busy: c.busy }));
    }
    // MARK: backfill bookkeeping
    /** Of these workflow runs, the ones whose jobs were already fetched (a finished run never changes, so it is fetched once). */
    backfilledRuns(ids) {
      return new Set(ids.filter((id) => this.backfilled.has(id)));
    }
    markBackfilled(runID, createdAt) {
      return this.backfilled.set(runID, createdAt), this.write("backfilled", String(runID), createdAt, { runID });
    }
    // MARK: notification de-duplication
    wasNotified(key) {
      return this.notified.has(key);
    }
    markNotified(key, at) {
      this.notified.set(key, at), this.pending.push(this.write("notified", key, at, {}));
    }
    async flush() {
      let p = this.pending;
      this.pending = [], await Promise.all(p);
    }
    /** Keys of the last `windowMs` (relay 6.1 `notifiedKeys`). */
    notifiedKeys(now, windowMs) {
      return [...this.notified].filter(([, at]) => at >= now - windowMs).map(([k]) => k).sort();
    }
    /**
     * Forget job and run durations (everything except notification de-duplication). The `notified` keys stay: dropping them would
     * re-announce every CI result still on the board.
     */
    async clearAll() {
      this.jobs = /* @__PURE__ */ new Map(), this.runs = /* @__PURE__ */ new Map(), this.counts = [], this.backfilled = /* @__PURE__ */ new Map(), await Promise.all(
        ["jobs", "runs", "runnerCounts", "backfilled"].map(
          (t) => this.series.purge(t, Number.MAX_SAFE_INTEGER)
        )
      );
    }
    async purge(olderThanDays, now) {
      let cutoff = now - olderThanDays * DAY;
      this.jobs = new Map([...this.jobs].filter(([, j]) => j.seenAt >= cutoff)), this.runs = new Map([...this.runs].filter(([, r]) => r.seenAt >= cutoff)), this.notified = new Map([...this.notified].filter(([, at]) => at >= cutoff)), this.counts = this.counts.filter((c) => c.ts >= cutoff), this.backfilled = new Map([...this.backfilled].filter(([, at]) => at >= cutoff)), await Promise.all(
        ["jobs", "runs", "notified", "runnerCounts", "backfilled"].map(
          (t) => this.series.purge(t, cutoff)
        )
      );
    }
  };

  // src/notify.ts
  var MERGE_WINDOW = 120, MAX_LAST_OUTCOMES = 500, MAX_RUNNER_ALERTED = 100;
  function staleKeys(keys, live, max) {
    let all = [...keys], excess = all.length - max;
    return excess <= 0 ? [] : all.filter((k) => !live.has(k)).slice(0, excess);
  }
  var cmp3 = (a, b) => a < b ? -1 : a > b ? 1 : 0, secs = (ms) => Math.floor(ms / 1e3), NotifyEngine = class {
    constructor(store) {
      this.store = store;
      this.lastOutcome = /* @__PURE__ */ new Map();
      this.recent = /* @__PURE__ */ new Map();
      this.runnerAlerted = /* @__PURE__ */ new Set();
      /** Merge train repos whose current stall was already announced; a repo leaves the set when it moves again, so the next stall is announced anew. */
      this.trainAlerted = /* @__PURE__ */ new Set();
      this.wasMuted = !1;
      this.suppressed = { pass: 0, fail: 0 };
    }
    /**
     * Every candidate the board produced, with the preferences passed in (the holder passes all kinds on, no quiet hours, no mute: relay DESIGN 7.2).
     * Trackers advance whether or not a kind is switched off.
     */
    events(board, now, prefs, quiet = !1) {
      let ci = this.ciNotices(board, now, prefs, quiet), runners = this.runnerNotices(board, prefs), stalls = this.trainNotices(board);
      return [...ci, ...prefs.notifyRunnerQueue ? runners : [], ...prefs.notifyTrainStall ? stalls : []];
    }
    /** The notices a device shows itself: mute holds everything back (and counts it), quiet hours let only failures through. */
    evaluate(board, now, prefs, quiet) {
      let candidates = this.events(board, now, prefs, quiet), muted = isMuted(prefs, now), wasMuted = this.wasMuted;
      if (this.wasMuted = muted, muted)
        return this.suppressed = {
          pass: this.suppressed.pass + candidates.reduce((a, n) => a + n.passCount, 0),
          fail: this.suppressed.fail + candidates.reduce((a, n) => a + n.failCount, 0)
        }, [];
      let summary = wasMuted ? this.muteSummary(now) : void 0;
      return summary !== void 0 && (this.suppressed = { pass: 0, fail: 0 }), [
        ...summary === void 0 ? [] : [summary],
        ...quiet ? candidates.filter(hasFailure) : candidates
      ];
    }
    /** "While paused: 2 passed, 1 failed" for what was held back, or undefined when nothing was. */
    muteSummary(now) {
      return this.suppressed.pass + this.suppressed.fail > 0 ? makeNoticeEvent({
        id: `summary-${secs(now)}`,
        kind: "summary",
        passCount: this.suppressed.pass,
        failCount: this.suppressed.fail
      }) : void 0;
    }
    exportState() {
      return {
        lastOutcome: Object.fromEntries(this.lastOutcome),
        recent: Object.fromEntries(this.recent),
        runnerAlerted: [...this.runnerAlerted].sort(cmp3),
        trainAlerted: [...this.trainAlerted].sort(cmp3),
        suppressed: { ...this.suppressed },
        wasMuted: this.wasMuted
      };
    }
    importState(s) {
      this.lastOutcome = new Map(Object.entries(s.lastOutcome)), this.recent = new Map(Object.entries(s.recent)), this.runnerAlerted = new Set(s.runnerAlerted), this.trainAlerted = new Set(s.trainAlerted), this.suppressed = { ...s.suppressed }, this.wasMuted = s.wasMuted;
    }
    // MARK: CI
    ciNotices(board, now, prefs, quiet) {
      let fresh = /* @__PURE__ */ new Map(), add = (sk, e) => {
        fresh.set(sk, [...fresh.get(sk) ?? [], e]);
      };
      for (let r of board.results) {
        let prev = this.lastOutcome.get(r.key);
        this.lastOutcome.set(r.key, { sha: r.sha, outcome: r.outcome });
        let sameSHA = prev?.sha === r.sha, justFinished = r.finishedAt !== void 0 && (now - r.finishedAt) / 1e3 < MERGE_WINDOW, wasPending = sameSHA && prev?.outcome === "pending", duration = r.startedAt !== void 0 && r.finishedAt !== void 0 ? Math.max(0, (r.finishedAt - r.startedAt) / 1e3) : void 0, entry = (failed) => ({
          key: r.key,
          label: r.label,
          short: r.label.split(" ").filter((p) => p !== "").pop() ?? "",
          failed,
          failedNames: r.failedNames,
          checkCount: r.checkCount,
          ...duration === void 0 ? {} : { duration },
          session: r.sessionNames[0] ?? "",
          ...r.prURL === void 0 ? {} : { prURL: r.prURL },
          ...r.runURL === void 0 ? {} : { runURL: r.runURL },
          dedupeKey: `${r.key}:${r.sha}:${failed ? "fail" : "pass"}`
        });
        if (r.outcome === "failed") {
          let key = `${r.key}:${r.sha}:fail`;
          if (this.store.wasNotified(key) || (this.store.markNotified(key, now), !sameSHA && !justFinished) || !prefs.notifyCIFailed) continue;
          add(r.sessionKey, entry(!0));
        } else if (r.outcome === "passed") {
          let key = `${r.key}:${r.sha}:pass`;
          if (this.store.wasNotified(key)) continue;
          if (!(wasPending || !sameSHA && justFinished)) {
            this.store.markNotified(key, now);
            continue;
          }
          if (!(prefs.ciScope === "all" || prefs.markedTargets.includes(r.key))) continue;
          this.store.markNotified(key, now), !quiet && prefs.notifyCIDone && add(r.sessionKey, entry(!1));
        }
      }
      let liveKeys = new Set(board.results.map((r) => r.key));
      for (let k of staleKeys(this.lastOutcome.keys(), liveKeys, MAX_LAST_OUTCOMES))
        this.lastOutcome.delete(k);
      this.recent = new Map([...this.recent].filter(([, v]) => (now - v.at) / 1e3 < 300));
      let out = [];
      for (let sk of [...fresh.keys()].sort(cmp3)) {
        let entries = fresh.get(sk), all = entries, id = `ci-${sk}-${secs(now)}`, r = this.recent.get(sk);
        r !== void 0 && (now - r.at) / 1e3 < MERGE_WINDOW && (all = [...r.entries, ...entries], id = r.id), this.recent.set(sk, { at: now, entries: all, id }), out.push(compose(sk, all, id));
      }
      return out;
    }
    // MARK: merge train
    /** One notice per stall. Quiet hours, pausing and the preference are applied by `evaluate`, like for the runner queue. */
    trainNotices(board) {
      let stalled = board.trainStatus.filter((r) => r.stalled), ids = new Set(stalled.map((r) => r.id));
      return this.trainAlerted = new Set([...this.trainAlerted].filter((id) => ids.has(id))), stalled.filter((r) => this.trainAlerted.has(r.id) ? !1 : (this.trainAlerted.add(r.id), !0)).map(
        (r) => makeNoticeEvent({
          id: `train-stalled-${r.id}`,
          kind: "trainStalled",
          rowKey: r.id,
          passCount: 0,
          failCount: 0,
          trainName: r.name,
          stallText: r.stall === void 0 ? "" : stallTextEnglish(r.stall),
          ...r.stall === void 0 ? {} : { stall: r.stall }
        })
      );
    }
    // MARK: runner queue
    runnerNotices(board, prefs) {
      let out = [], limit = prefs.runnerQueueMinutes * 60, liveGroups = new Set(board.runners.map((g) => g.id));
      for (let id of staleKeys(this.runnerAlerted, liveGroups, MAX_RUNNER_ALERTED))
        this.runnerAlerted.delete(id);
      for (let g of board.runners)
        g.queued > 0 && g.oldestWait >= limit ? this.runnerAlerted.has(g.id) || (this.runnerAlerted.add(g.id), out.push(
          makeNoticeEvent({
            id: `runner-${g.id}`,
            kind: "runnerQueue",
            rowKey: g.id,
            passCount: 0,
            failCount: 0,
            groupName: runnerGroupName(g),
            queued: g.queued,
            oldestWait: g.oldestWait,
            thresholdMinutes: prefs.runnerQueueMinutes
          })
        )) : g.queued === 0 && this.runnerAlerted.delete(g.id);
      return out;
    }
  }, runnerGroupName = (g) => `${g.org} \xB7 ${g.arch === "" ? "Queued" : g.arch}`;
  function compose(sk, entries, id) {
    let fails = entries.filter((e) => e.failed).length, passes = entries.length - fails, kind = entries.length === 1 ? fails === 1 ? "ciFailed" : "ciPassed" : "ciMixed", only = entries.length === 1 ? entries[0] : void 0;
    return makeNoticeEvent({
      id,
      kind,
      passCount: passes,
      failCount: fails,
      entries,
      sessionKey: sk,
      dedupeKeys: entries.map((e) => e.dedupeKey),
      ...only === void 0 ? {} : { rowKey: only.key }
    });
  }

  // src/wait.ts
  var waitRepoRef = (w) => repoFromSlug(w.repo), WAIT_STATE_VERSION = 1, isRunComplete = (r) => r.status === "completed", EMPTY_COUNTS = { pass: 0, fail: 0, run: 0, queue: 0, cancelled: 0 }, countsTotal = (c) => c.pass + c.fail + c.run + c.queue + c.cancelled;
  var WaitExit = { success: 0, failure: 1, usage: 2, cancelled: 3, timeout: 4 }, NO_CHECKS_AFTER = 300, NO_RUN_AFTER = 600, SIBLING_GRACE = 30, pad2 = (n) => n < 10 ? `0${n}` : String(n);
  function shortDuration(seconds) {
    let s = Math.max(0, Math.round(seconds));
    return s < 60 ? `${s}s` : s < 3600 ? `${Math.floor(s / 60)}m${pad2(s % 60)}s` : `${Math.floor(s / 3600)}h${pad2(Math.floor(s % 3600 / 60))}m`;
  }
  function exitCodeFor(conclusion) {
    switch (conclusion ?? "") {
      case "success":
      case "neutral":
      case "skipped":
        return WaitExit.success;
      case "cancelled":
        return WaitExit.cancelled;
      default:
        return WaitExit.failure;
    }
  }
  var describeRun = (r) => `${r.repo} run ${r.id}${r.workflow === "" ? "" : ` "${r.workflow}"`}`;
  function finish(r) {
    let code = exitCodeFor(r.conclusion), line = [
      `waitboard: ${describeRun(r)}: ${r.conclusion ?? "completed"}`,
      code === WaitExit.success && r.createdAt !== void 0 ? ` in ${shortDuration((r.updatedAt - r.createdAt) / 1e3)}` : "",
      r.failedJobs.length > 0 ? `; failed jobs: ${r.failedJobs.join(", ")}` : "",
      r.url !== "" ? `; ${r.url}` : ""
    ].join("");
    return { kind: "done", code, line };
  }
  var done = (code, line) => ({ kind: "done", code, line }), pending = (progress, head) => head === void 0 ? { kind: "pending", progress } : { kind: "pending", progress, head }, sameRepoName = (a, b) => a.toLowerCase() === b.toLowerCase();
  function runMatchesWait(r, w) {
    let sha = w.sha?.toLowerCase();
    return !sameRepoName(r.repo, w.repo) || sha === void 0 || sha === "" || !r.headSha.toLowerCase().startsWith(sha) ? !1 : w.workflow === void 0 || r.workflow.toLowerCase() === w.workflow.toLowerCase();
  }
  function evaluateWait(w, state, now) {
    let waited = (now - w.createdAt) / 1e3;
    if (state.waits.find((a) => a.id === w.id)?.status === "notFound")
      return done(
        WaitExit.failure,
        `waitboard: ${w.repo} ${w.kind === "pr" ? `PR #${w.pr ?? 0}` : `run ${w.run ?? 0}`} was not found`
      );
    switch (w.kind) {
      case "run": {
        let r = state.runs.find((x) => x.id === w.run && sameRepoName(x.repo, w.repo));
        if (r === void 0)
          return pending(
            `waitboard: ${w.repo} run ${w.run ?? 0}: waiting for its first status (${shortDuration(waited)})`
          );
        if (isRunComplete(r)) return finish(r);
        let since = r.createdAt === void 0 ? shortDuration(waited) : shortDuration((now - r.createdAt) / 1e3);
        return pending(`waitboard: ${describeRun(r)}: ${r.status} for ${since}`);
      }
      case "sha": {
        let sha = (w.sha ?? "").toLowerCase(), mine = state.runs.filter(
          (r) => sameRepoName(r.repo, w.repo) && r.headSha.toLowerCase().startsWith(sha) && (w.workflow === void 0 || r.workflow.toLowerCase() === w.workflow.toLowerCase())
        );
        if (mine.length === 0)
          return waited >= NO_RUN_AFTER ? done(
            WaitExit.timeout,
            `waitboard: no workflow run appeared for ${w.repo}@${shortSHA(sha)}${w.workflow === void 0 ? "" : ` (${w.workflow})`} after ${shortDuration(waited)}`
          ) : pending(`waitboard: ${w.repo}@${shortSHA(sha)}: no run yet (${shortDuration(waited)})`);
        let open = mine.filter((r) => !isRunComplete(r)), created = mine.flatMap((r) => r.createdAt === void 0 ? [] : [r.createdAt]), newest = created.length === 0 ? void 0 : Math.max(...created), settling = w.workflow === void 0 && newest !== void 0 && (now - newest) / 1e3 < SIBLING_GRACE;
        if (open.length > 0 || settling) {
          let names = (open.length === 0 ? mine : open).map((r) => r.workflow === "" ? String(r.id) : r.workflow).join(", ");
          return pending(
            `waitboard: ${w.repo}@${shortSHA(sha)}: ${open.length} of ${mine.length} runs still going (${names})`
          );
        }
        let first = mine[0];
        if (mine.length === 1 && first !== void 0) return finish(first);
        let codes = mine.map((r) => exitCodeFor(r.conclusion)), overall = codes.includes(WaitExit.failure) ? WaitExit.failure : codes.includes(WaitExit.cancelled) ? WaitExit.cancelled : WaitExit.success, bad = mine.filter((r) => exitCodeFor(r.conclusion) !== WaitExit.success), lines2 = bad.map(
          (r) => `; ${r.workflow === "" ? String(r.id) : r.workflow} ${r.conclusion ?? ""}${r.failedJobs.length === 0 ? "" : ` (${r.failedJobs.join(", ")})`}`
        ), url = (bad[0] ?? mine[0])?.url, line = `waitboard: ${w.repo}@${shortSHA(sha)}: ${mine.length} runs, ${overall === WaitExit.success ? "all succeeded" : `${bad.length} not successful`}${lines2.join("")}${url !== void 0 && url !== "" ? `; ${url}` : ""}`;
        return done(overall, line);
      }
      case "pr": {
        let p = state.prs.find((x) => x.number === w.pr && sameRepoName(x.repo, w.repo));
        if (p === void 0)
          return pending(
            `waitboard: ${w.repo}#${w.pr ?? 0}: waiting for its first status (${shortDuration(waited)})`
          );
        let c = p.checks, total = countsTotal(c), head = shortSHA(p.headSha), tag = `waitboard: ${w.repo}#${p.number} @${head}`;
        return p.open ? total === 0 ? waited >= NO_CHECKS_AFTER ? done(WaitExit.success, `${tag}: no checks reported; ${p.url}`) : pending(`${tag}: no checks yet (${shortDuration(waited)})`, p.headSha) : c.run + c.queue > 0 ? pending(
          `${tag}: ${c.pass + c.fail + c.cancelled}/${total} checks done${c.fail > 0 ? `, ${c.fail} failed` : ""}`,
          p.headSha
        ) : c.fail > 0 ? done(
          WaitExit.failure,
          `${tag}: ${c.fail} of ${total} checks failed: ${p.failedChecks.join(", ")}; ${p.url}`
        ) : c.cancelled > 0 ? done(WaitExit.cancelled, `${tag}: ${c.cancelled} of ${total} checks cancelled; ${p.url}`) : done(WaitExit.success, `${tag}: all ${total} checks passed; ${p.url}`) : done(WaitExit.cancelled, `waitboard: ${w.repo}#${p.number} is no longer open; ${p.url}`);
      }
    }
  }

  // src/runTracker.ts
  var RUN_WINDOW = 2 * 3600, IDLE_LIST_EVERY = 300, HOT_LIST_EVERY = 60, FAILED_JOB_LOOKUPS_PER_POLL = 3, REFRESH_LOOKUPS_PER_POLL = 4;
  function parseRun(j, repo, now) {
    let id = asInt(j.id), status = asString(j.status);
    if (id === void 0 || status === void 0) return null;
    let pr = objectsOf(j.pull_requests).map((p) => asInt(p.number)).find((n) => n !== void 0), conclusion = asString(j.conclusion), createdAt = isoOf(j.created_at);
    return {
      repo,
      id,
      workflow: asString(j.name) ?? "",
      headSha: asString(j.head_sha) ?? "",
      branch: asString(j.head_branch) ?? "",
      event: asString(j.event) ?? "",
      ...pr === void 0 ? {} : { pr },
      status,
      ...conclusion === void 0 ? {} : { conclusion },
      failedJobs: [],
      url: asString(j.html_url) ?? "",
      ...createdAt === void 0 ? {} : { createdAt },
      updatedAt: isoOf(j.updated_at) ?? createdAt ?? now
    };
  }
  var parseRuns = (json, repo, now) => objectsOf(asObject(json)?.workflow_runs).flatMap((r) => {
    let run = parseRun(r, repo, now);
    return run === null ? [] : [run];
  }), isFailureConclusion = (c) => c === "failure" || c === "timed_out" || c === "startup_failure" || c === "action_required", prKey = (repo, n) => `${repo.toLowerCase()}#${n}`;
  function prEntry(s) {
    if (s.target.kind !== "pr") return null;
    let checks = s.checks.reduce((c, k) => ({ ...c, [k.status]: c[k.status] + 1 }), EMPTY_COUNTS);
    return {
      repo: repoSlug(s.target.repo),
      number: s.target.number,
      headSha: s.sha,
      open: s.prOpen,
      url: s.prURL ?? "",
      checks,
      failedChecks: failedChecks(s).map((c) => c.name),
      updatedAt: s.fetchedAt
    };
  }
  var without = (m, keep) => new Map([...m].filter(([k, v]) => keep(k, v))), RunTracker = class {
    constructor() {
      this.runs = /* @__PURE__ */ new Map();
      this.failedJobs = /* @__PURE__ */ new Map();
      this.prSnapshots = /* @__PURE__ */ new Map();
      this.acks = /* @__PURE__ */ new Map();
      this.listedAt = /* @__PURE__ */ new Map();
      this.firstSeen = /* @__PURE__ */ new Map();
    }
    exportState() {
      return {
        runs: [...this.runs.values()],
        failedJobs: this.failedJobs,
        prSnapshots: this.prSnapshots,
        acks: this.acks,
        listedAt: this.listedAt,
        firstSeen: this.firstSeen
      };
    }
    /** API paths of the runs still being asked about: unfinished ones, and finished ones inside the window (lower case). */
    livePaths(now) {
      let cutoff = now - RUN_WINDOW * 1e3;
      return new Set(
        [...this.runs.values()].filter((r) => !isRunComplete(r) || r.updatedAt >= cutoff).flatMap((r) => {
          let base = `repos/${r.repo}/actions/runs/${r.id}`.toLowerCase();
          return [base, `${base}/jobs?per_page=100`];
        })
      );
    }
    importState(s) {
      this.runs = new Map(s.runs.map((r) => [r.id, r])), this.failedJobs = new Map(s.failedJobs), this.prSnapshots = new Map(s.prSnapshots), this.acks = new Map(s.acks), this.listedAt = new Map(s.listedAt), this.firstSeen = new Map(s.firstSeen);
    }
    /** True once the request needs no more polling: its run finished, its runs for the commit all finished, or its PR checks all finished. */
    satisfied(w, now) {
      switch (w.kind) {
        case "run": {
          let r = w.run === void 0 ? void 0 : this.runs.get(w.run);
          return r !== void 0 && isRunComplete(r);
        }
        case "sha": {
          let mine = [...this.runs.values()].filter((r) => runMatchesWait(r, w));
          if (mine.length === 0 || !mine.every(isRunComplete)) return !1;
          if (w.workflow !== void 0) return !0;
          let seen = mine.flatMap((r) => {
            let t = this.firstSeen.get(r.id);
            return t === void 0 ? [] : [t];
          });
          return seen.length === 0 ? !0 : (now - Math.max(...seen)) / 1e3 >= 30;
        }
        case "pr": {
          let s = w.pr === void 0 ? void 0 : this.prSnapshots.get(prKey(w.repo, w.pr));
          return s !== void 0 && (!s.prOpen || s.checks.length > 0 && unfinishedChecks(s).length === 0);
        }
      }
    }
    hasPending(waiters, now) {
      return waiters.some((w) => !this.satisfied(w, now) && this.acks.get(w.id) !== "notFound");
    }
    // MARK: polling
    /** `repos`: watched repos, listed when `hot` (something running there, lowercase slugs) or when their last listing is old. */
    async poll(args) {
      let { client, repos, hot, waiters, now } = args, board = (args.scope ?? "board") === "board", live = waiters.filter((w) => w.expiresAt > now);
      this.acks = without(this.acks, (k) => live.some((w) => w.id === k));
      let pending2 = live.filter((w) => !this.satisfied(w, now)), exactSHA = (w) => w.kind === "sha" && Array.from(w.sha ?? "").length === 40, waitRepos = new Map(
        pending2.filter((w) => board || w.kind === "sha" && !exactSHA(w)).flatMap((w) => {
          let r = waitRepoRef(w);
          return r === null ? [] : [[repoSlug(r), r]];
        })
      ), tracked = new Set(
        [...this.runs.values()].filter((r) => !isRunComplete(r)).map((r) => r.repo.toLowerCase())
      ), toList = new Map(waitRepos);
      if (board)
        for (let r of repos) {
          let s = repoSlug(r).toLowerCase(), every = hot.has(s) || tracked.has(s) ? HOT_LIST_EVERY : IDLE_LIST_EVERY, at = this.listedAt.get(s);
          (at === void 0 || (now - at) / 1e3 >= every - 2) && toList.set(repoSlug(r), r);
        }
      let paths = [
        ...toList.values()
      ].sort(compareRepos).map((r) => ({
        repo: r,
        path: `repos/${repoSlug(r)}/actions/runs?per_page=30`,
        category: waitRepos.has(repoSlug(r)) ? "wait-target" : "runs-list"
      }));
      for (let w of pending2.filter(exactSHA)) {
        let r = waitRepoRef(w);
        r !== null && w.sha !== void 0 && paths.push({
          repo: r,
          path: `repos/${repoSlug(r)}/actions/runs?head_sha=${w.sha}&per_page=30`,
          category: "wait-target"
        });
      }
      let lists = await poolAttempt(paths, (p) => client.rest(p.path, p.category).then((x) => x.json)), listedNow = /* @__PURE__ */ new Set(), cutoff = now - RUN_WINDOW * 1e3;
      lists.forEach((answer, i) => {
        let repo = paths[i].repo;
        if (answer.ok) {
          board && this.listedAt.set(repoSlug(repo).toLowerCase(), now);
          for (let r of parseRuns(answer.value, repoSlug(repo), now))
            (!isRunComplete(r) || r.updatedAt >= cutoff || live.some((w) => runMatchesWait(r, w))) && (this.absorb(r, now), listedNow.add(r.id));
        }
      });
      let lookups = board ? [...this.runs.values()].filter((r) => !isRunComplete(r) && !listedNow.has(r.id)).sort((a, b) => a.id - b.id).slice(0, REFRESH_LOOKUPS_PER_POLL).map((r) => ({ repo: r.repo, id: r.id, category: "run" })) : [];
      for (let w of live)
        if (w.kind === "run" && !this.satisfied(w, now) && this.acks.get(w.id) !== "notFound") {
          let id = w.run;
          id !== void 0 && !listedNow.has(id) && !lookups.some((l) => l.id === id) && lookups.push({ repo: w.repo, id, category: "wait-target" });
        }
      (await poolAttempt(
        lookups,
        (l) => client.rest(`repos/${l.repo}/actions/runs/${l.id}`, l.category).then((x) => x.json)
      )).forEach((answer, i) => {
        let { repo, id } = lookups[i];
        if (answer.ok) {
          let o = asObject(answer.value), r = o === void 0 ? null : parseRun(o, repo, now);
          r !== null && this.absorb(r, now);
        } else if (answer.failure.kind === "notFound") {
          let w = live.find((x) => x.kind === "run" && x.run === id);
          w !== void 0 && this.acks.set(w.id, "notFound"), this.runs.delete(id);
        }
      });
      let prTargets = pending2.flatMap((w) => {
        let r = waitRepoRef(w);
        return w.kind === "pr" && r !== null && w.pr !== void 0 ? [{ w, r, n: w.pr }] : [];
      });
      if (prTargets.length > 0) {
        let targets = prTargets.map((t) => prTarget(t.r, t.n)), [answer] = await poolAttempt([0], () => client.graphql(buildCheckQuery(targets), "wait-target"));
        if (answer !== void 0 && answer.ok) {
          let parsed = parseCheckData(answer.value, targets, now);
          for (let t of prTargets) {
            let s = parsed.get(targetKey(prTarget(t.r, t.n)));
            s !== void 0 ? this.prSnapshots.set(prKey(repoSlug(t.r), t.n), s) : this.acks.set(t.w.id, "notFound");
          }
        }
      }
      let needJobs = [...this.runs.values()].filter(
        (r) => isRunComplete(r) && isFailureConclusion(r.conclusion) && !this.failedJobs.has(r.id) && r.updatedAt >= cutoff && (board || live.some((w) => runMatchesWait(r, w) || w.kind === "run" && w.run === r.id))
      ).sort((a, b) => b.updatedAt - a.updatedAt || b.id - a.id).slice(0, FAILED_JOB_LOOKUPS_PER_POLL), jobCategory = board ? "jobs" : "wait-target";
      (await poolAttempt(
        needJobs,
        (r) => client.rest(`repos/${r.repo}/actions/runs/${r.id}/jobs?per_page=100`, jobCategory).then((x) => x.json)
      )).forEach((answer, i) => {
        let r = needJobs[i];
        if (answer.ok) {
          let jobs = objectsOf(asObject(answer.value)?.jobs);
          this.failedJobs.set(
            r.id,
            jobs.flatMap((j) => isFailureConclusion(asString(j.conclusion)) ? [asString(j.name)] : []).flatMap((n) => n === void 0 ? [] : [n])
          );
        } else (answer.failure.kind === "notFound" || answer.failure.kind === "forbidden") && this.failedJobs.set(r.id, []);
      }), this.runs = without(
        this.runs,
        (id, r) => !isRunComplete(r) || r.updatedAt >= cutoff || live.some((w) => runMatchesWait(r, w) || w.kind === "run" && w.run === id)
      ), this.failedJobs = without(this.failedJobs, (k) => this.runs.has(k)), this.firstSeen = without(this.firstSeen, (k) => this.runs.has(k));
      let keepPR = new Set(live.flatMap((w) => w.pr === void 0 ? [] : [prKey(w.repo, w.pr)]));
      this.prSnapshots = without(this.prSnapshots, (k) => keepPR.has(k));
    }
    absorb(r, now) {
      this.firstSeen.has(r.id) || this.firstSeen.set(r.id, now), this.runs.set(r.id, r);
    }
    // MARK: output
    runEntries(now) {
      let cutoff = now - RUN_WINDOW * 1e3;
      return [...this.runs.values()].filter((r) => !isRunComplete(r) || r.updatedAt >= cutoff).map((r) => ({ ...r, failedJobs: this.failedJobs.get(r.id) ?? [] })).sort((a, b) => b.updatedAt - a.updatedAt || b.id - a.id);
    }
    prEntries() {
      return [...this.prSnapshots.values()].flatMap((s) => {
        let e = prEntry(s);
        return e === null ? [] : [e];
      }).sort((a, b) => (a.repo < b.repo ? -1 : a.repo > b.repo ? 1 : 0) || a.number - b.number);
    }
    waitAcks(waiters) {
      return waiters.map((w) => ({ id: w.id, status: this.acks.get(w.id) ?? "tracking" }));
    }
  };

  // src/trainFetcher.ts
  var TRAIN_ACTIVE_EVERY = 60, TRAIN_IDLE_EVERY = 300, CLOSED_EVERY = 300, isTrainActive = (d) => d === void 0 || d.train !== void 0 || d.passengers.length > 0, isTrainDue = (d, asked, now) => asked === void 0 || (now - asked) / 1e3 >= (isTrainActive(d) ? TRAIN_ACTIVE_EVERY : TRAIN_IDLE_EVERY) - 2;
  function isTrainPR(p, config) {
    let head = asObject(p.head), ref = asString(head?.ref) ?? "", from = asString(asObject(head?.repo)?.full_name) ?? "";
    return ref.startsWith(config.trainBranchPrefix) && (asString(p.title) ?? "").startsWith(config.trainTitlePrefix) && from.toLowerCase() === config.repo.toLowerCase();
  }
  function trainMembers(body) {
    let start = body.indexOf("<!-- merge-train-meta"), end = start < 0 ? -1 : body.indexOf("-->", start + 21);
    if (start >= 0 && end >= 0) {
      let parsed = tryParseJSON(body.slice(start + 21, end).trim()), list2 = parsed === null ? void 0 : asArray(asObject(parsed.value)?.members);
      if (list2 !== void 0)
        return list2.flatMap((m) => {
          let n = asInt(asObject(m)?.number);
          return n === void 0 ? [] : [n];
        });
    }
    return body.split(/[\n\v\f\r\u0085\u2028\u2029]/).flatMap((line) => {
      let t = line.replace(/^[ \t]+|[ \t]+$/g, "");
      if (!t.startsWith("- #")) return [];
      let digits = /^\p{N}*/u.exec(t.slice(3))?.[0] ?? "";
      return /^\d+$/.test(digits) ? [Number(digits)] : [];
    });
  }
  function prInfo(p) {
    let number = asInt(p.number), sha = asString(asObject(p.head)?.sha);
    if (number === void 0 || sha === void 0) return null;
    let author = asString(asObject(p.user)?.login), updatedAt = isoOf(p.updated_at);
    return {
      number,
      title: asString(p.title) ?? "",
      url: asString(p.html_url) ?? "",
      ...author === void 0 ? {} : { author },
      headSha: sha,
      ...updatedAt === void 0 ? {} : { updatedAt },
      members: trainMembers(asString(p.body) ?? "")
    };
  }
  function trainChecks(json) {
    let runs = objectsOf(asObject(json)?.check_runs), red = /* @__PURE__ */ new Set(["failure", "cancelled", "timed_out", "action_required", "startup_failure", "stale"]), finished = runs.filter((r) => asString(r.status) === "completed"), failed = finished.filter((r) => red.has(asString(r.conclusion) ?? "")).length, times3 = finished.flatMap((r) => {
      let t = isoOf(r.completed_at);
      return t === void 0 ? [] : [t];
    }), at = times3.length === 0 ? void 0 : Math.max(...times3);
    return {
      done: finished.length,
      total: runs.length,
      failed,
      ...finished.length === runs.length && at !== void 0 ? { finishedAt: at } : {}
    };
  }
  var labelsOf = (p) => new Set(
    objectsOf(p.labels).flatMap(
      (l) => asString(l.name) === void 0 ? [] : [asString(l.name)]
    )
  ), failureOf = (e) => e instanceof GitHubError ? e.failure : { kind: "offline" }, ignorable = (f) => f.kind === "notFound" || f.kind === "forbidden";
  async function fetchTrain(client, config, previous, now, integrators = []) {
    let slug = config.repo, base = newTrainData(slug, now);
    if (!isValidTrainConfig(config))
      return { ok: !0, data: { ...base, readable: !1, configInvalid: !0 } };
    let data = {
      ...base,
      ...previous?.closedFetchedAt === void 0 ? {} : { closedFetchedAt: previous.closedFetchedAt },
      ...previous?.lastRelease === void 0 ? {} : { lastRelease: previous.lastRelease },
      releaseIsDeploy: previous?.releaseIsDeploy ?? !1
    }, seenAuthor = previous?.train?.author ?? previous?.closedTrainAuthor;
    seenAuthor !== void 0 && (data = { ...data, closedTrainAuthor: seenAuthor });
    let set = (patch) => {
      data = { ...data, ...patch };
    }, drop = (...keys) => {
      data = Object.fromEntries(
        Object.entries(data).filter(([k]) => !keys.includes(k))
      );
    }, attemptRest = async (path) => {
      try {
        return { json: (await client.rest(path, "train")).json };
      } catch (e) {
        return failureOf(e);
      }
    }, isFailure = (r) => "kind" in r, encode = URLSafety.component, pulls = [];
    for (let page = 1; page <= 3; page += 1) {
      let r = await attemptRest(
        `repos/${slug}/pulls?state=open&base=${encode(config.base)}&per_page=100&page=${page}`
      );
      if (isFailure(r))
        return ignorable(r) ? { ok: !0, data: { ...data, readable: !1 } } : { ok: !1, failure: r };
      let list2 = objectsOf(r.json);
      if (pulls = [...pulls, ...list2], list2.length < 100) break;
    }
    let trainPR = pulls.filter((p) => isTrainPR(p, config)).reduce(
      (best, p) => best === void 0 || (asInt(best.number) ?? 0) < (asInt(p.number) ?? 0) ? p : best,
      void 0
    ), train = trainPR === void 0 ? void 0 : prInfo(trainPR) ?? void 0;
    train === void 0 ? drop("train") : set({ train });
    let trainNumber = train?.number, passenger = (p) => {
      let n = asInt(p.number);
      if (n === void 0) return [];
      let updatedAt = isoOf(p.updated_at), author = asString(asObject(p.user)?.login);
      return [
        {
          number: n,
          title: asString(p.title) ?? "",
          url: asString(p.html_url) ?? `https://github.com/${slug}/pull/${n}`,
          ...updatedAt === void 0 ? {} : { updatedAt },
          ...author === void 0 ? {} : { author }
        }
      ];
    };
    if (set({
      passengers: pulls.filter((p) => asInt(p.number) !== trainNumber && labelsOf(p).has(config.memberLabel)).flatMap(passenger),
      removed: pulls.filter(
        (p) => asInt(p.number) !== trainNumber && labelsOf(p).has(config.failedLabel) && !labelsOf(p).has(config.memberLabel)
      ).flatMap(passenger)
    }), drop("ci"), data.train !== void 0) {
      let r = await attemptRest(
        `repos/${slug}/commits/${encode(data.train.headSha)}/check-runs?per_page=100`
      );
      if (isFailure(r)) {
        if (!ignorable(r)) return { ok: !1, failure: r };
      } else set({ ci: trainChecks(r.json) });
    }
    let trainComments = [];
    if (data.train !== void 0 || data.passengers.length > 0) {
      let r = await attemptRest(`repos/${slug}/issues/comments?sort=created&direction=desc&per_page=30`);
      if (isFailure(r)) {
        if (!ignorable(r)) return { ok: !1, failure: r };
      } else
        trainComments = objectsOf(r.json).filter(
          (c) => (asString(c.body) ?? "").replace(/^\s+|\s+$/g, "").startsWith("\u{1F682}")
        );
    }
    let released = !1;
    if (config.deployBranch !== void 0) {
      let r = await attemptRest(`repos/${slug}/branches/${URLSafety.branchPath(config.deployBranch)}`);
      if (isFailure(r)) {
        if (!ignorable(r)) return { ok: !1, failure: r };
      } else {
        let commit = asObject(asObject(asObject(r.json)?.commit)?.commit), t = isoOf(asObject(commit?.committer)?.date) ?? isoOf(asObject(commit?.author)?.date);
        t !== void 0 && (set({ lastRelease: t, releaseIsDeploy: !0 }), released = !0);
      }
    }
    if (!released) {
      set({ releaseIsDeploy: !1 });
      let vanished = previous?.train !== void 0 && data.train === void 0;
      if (data.closedFetchedAt === void 0 || (now - data.closedFetchedAt) / 1e3 >= CLOSED_EVERY || vanished) {
        let r = await attemptRest(
          `repos/${slug}/pulls?state=closed&base=${encode(config.base)}&sort=updated&direction=desc&per_page=30`
        );
        if (isFailure(r)) {
          if (!ignorable(r)) return { ok: !1, failure: r };
        } else {
          let closed = objectsOf(r.json).filter((p) => isTrainPR(p, config)).flatMap((p) => {
            let at = isoOf(p.closed_at);
            return at === void 0 ? [] : [{ at, author: asString(asObject(p.user)?.login) }];
          }).reduce(
            (best, c) => best === void 0 || best.at < c.at ? c : best,
            void 0
          );
          closed === void 0 ? drop("lastRelease") : set({ lastRelease: closed.at });
          let author = closed?.author ?? data.closedTrainAuthor;
          author !== void 0 && set({ closedTrainAuthor: author }), set({ closedFetchedAt: now });
        }
      }
    }
    let trusted = trustedTrainAuthors(data, integrators), trustedLogin = (a) => a !== void 0 && trusted.has(a.toLowerCase()) ? a : void 0, loginOf = (c) => asString(asObject(c.user)?.login), hit = trainComments.find((c) => trustedLogin(loginOf(c)) !== void 0), commentedAt = hit === void 0 ? void 0 : isoOf(hit.created_at);
    commentedAt === void 0 ? drop("lastComment") : set({ lastComment: commentedAt });
    let commenter = hit === void 0 ? trustedLogin(previous?.commentAuthor) : loginOf(hit);
    commenter !== void 0 && set({ commentAuthor: commenter });
    let driver = data.train?.author ?? data.commentAuthor ?? data.closedTrainAuthor;
    return driver === void 0 ? drop("driver") : set({ driver }), { ok: !0, data };
  }

  // src/usageLog.ts
  var pad = (n, width = 2) => String(Math.abs(n)).padStart(width, "0");
  function isoInZone(atMs, offsetMinutes) {
    let d = new Date(atMs + offsetMinutes * 6e4), zone = offsetMinutes === 0 ? "Z" : `${offsetMinutes < 0 ? "-" : "+"}${pad(Math.trunc(Math.abs(offsetMinutes) / 60))}:${pad(Math.abs(offsetMinutes) % 60)}`;
    return `${d.getUTCFullYear()}-${pad(d.getUTCMonth() + 1)}-${pad(d.getUTCDate())}T${pad(d.getUTCHours())}:${pad(d.getUTCMinutes())}:${pad(d.getUTCSeconds())}${zone}`;
  }
  function usageLogLine(args) {
    let quota2 = (r) => r === null ? "n/a" : `${r.remaining}/${r.limit}`, by = (args.categories ?? []).filter((c) => c.rest + c.graphqlPoints > 0).map((c) => `${c.category}:${c.rest + c.graphqlPoints}`).join(",");
    return `${isoInZone(args.hourStart, args.offsetMinutes ?? 0)} rest=${args.rest} graphql=${args.graphql} account_rest=${quota2(args.restRate)} account_graphql=${quota2(args.graphqlRate)}` + (by === "" ? "" : ` by=${by}`);
  }
  var HourlyUsageLogger = class {
    constructor(meter, start, rates, offsetMinutes = () => 0) {
      this.meter = meter;
      this.rates = rates;
      this.offsetMinutes = offsetMinutes;
      this.lastHour = hourOf(start);
    }
    tick(now) {
      let current = hourOf(now);
      if (current <= this.lastHour) return;
      this.lastHour = current;
      let from = (current - 1) * 36e5, to = current * 36e5, spent = this.meter.window(from, to, now), r = this.rates();
      return usageLogLine({
        hourStart: from,
        rest: spent.restCalls,
        graphql: spent.graphqlPoints,
        restRate: r.rest,
        graphqlRate: r.graphql,
        categories: this.meter.byCategory(from, to),
        offsetMinutes: this.offsetMinutes(from)
      });
    }
  }, hourOf = (ms) => Math.floor(ms / 36e5);

  // src/watch.ts
  var MANIFEST_MAX_AGE = 7 * 86400, cmp4 = (a, b) => a < b ? -1 : a > b ? 1 : 0;
  function loadManifests(manifests, now) {
    let fresh = manifests.filter((m) => (now - m.updatedAt) / 1e3 <= MANIFEST_MAX_AGE), byId = /* @__PURE__ */ new Map();
    for (let m of fresh)
      for (let s of m.sessions)
        (byId.get(s.id)?.updatedAt ?? -1 / 0) <= (s.updatedAt ?? -1 / 0) && byId.set(s.id, s);
    let contexts = /* @__PURE__ */ new Map();
    for (let m of fresh)
      for (let [id, c] of Object.entries(m.contexts)) contexts.has(id) || contexts.set(id, c);
    return {
      load: {
        sessions: [...byId.values()].sort((a, b) => cmp4(a.id, b.id)),
        total: fresh.reduce((n, m) => n + m.total, 0),
        failures: 0
      },
      contexts: Object.fromEntries([...contexts].filter(([id]) => byId.has(id)))
    };
  }
  function mergeSources(input, now) {
    let other = loadManifests(input.manifests, now);
    if (input.local === void 0) return other;
    let { load: a, contexts: ac } = input.local, have = new Set(a.sessions.map((s) => s.id)), sessions = [...a.sessions, ...other.load.sessions.filter((s) => !have.has(s.id))], wanted = new Set(sessions.map((s) => s.id)), contexts = Object.fromEntries(
      Object.entries({ ...other.contexts, ...ac }).filter(([id]) => wanted.has(id))
    );
    return {
      load: { sessions, total: a.total + other.load.total, failures: a.failures + other.load.failures },
      contexts
    };
  }

  // src/wire/codec.ts
  var DecodeFailure = class extends Error {
    constructor(path, expected) {
      super(`${path}: expected ${expected}`);
      this.path = path;
      this.expected = expected;
      this.name = "DecodeFailure";
    }
  }, isObject2 = (j) => typeof j == "object" && j !== null && !Array.isArray(j), str = {
    encode: (v) => v,
    decode: (j, p) => {
      if (typeof j != "string") throw new DecodeFailure(p, "string");
      return j;
    }
  }, num = {
    encode: (v) => v,
    decode: (j, p) => {
      if (typeof j != "number" || !Number.isFinite(j)) throw new DecodeFailure(p, "number");
      return j;
    }
  }, int = {
    encode: (v) => v,
    decode: (j, p) => {
      if (typeof j != "number" || !Number.isSafeInteger(j)) throw new DecodeFailure(p, "integer");
      return j;
    }
  }, bool = {
    encode: (v) => v,
    decode: (j, p) => {
      if (typeof j != "boolean") throw new DecodeFailure(p, "boolean");
      return j;
    }
  }, date = {
    encode: (v) => formatISO(v),
    decode: (j, p) => {
      let ms = typeof j == "string" ? parseISO(j) : null;
      if (ms === null) throw new DecodeFailure(p, "ISO 8601 date");
      return ms;
    }
  }, oneOf = (...values) => ({
    encode: (v) => v,
    decode: (j, p) => {
      let found = values.find((v) => v === j);
      if (found === void 0) throw new DecodeFailure(p, values.join(" | "));
      return found;
    }
  }), arr = (c) => ({
    encode: (v) => v.map((x) => c.encode(x)),
    decode: (j, p) => {
      if (!Array.isArray(j)) throw new DecodeFailure(p, "array");
      return j.map((x, i) => c.decode(x, `${p}[${i}]`));
    }
  }), sortedStrings = {
    encode: (v) => [...v].sort((a, b) => a < b ? -1 : a > b ? 1 : 0),
    decode: (j, p) => arr(str).decode(j, p)
  }, record = (c) => ({
    encode: (v) => Object.fromEntries(Object.entries(v).map(([k, x]) => [k, c.encode(x)])),
    decode: (j, p) => {
      if (!isObject2(j)) throw new DecodeFailure(p, "object");
      return Object.fromEntries(Object.entries(j).map(([k, x]) => [k, c.decode(x, `${p}.${k}`)]));
    }
  }), nullable = (c) => ({
    encode: (v) => v === null ? null : c.encode(v),
    decode: (j, p) => j === null ? null : c.decode(j, p)
  }), req = (codec) => ({ codec, kind: "req" }), opt4 = (codec) => ({ codec, kind: "opt" }), withDefault = (codec, fallback) => ({ codec, kind: "def", fallback });
  function obj(shape) {
    let keys = Object.keys(shape);
    return {
      encode: (v) => Object.fromEntries(
        keys.flatMap((k) => {
          let x = v[k], field = shape[k];
          return x === void 0 ? [] : [[k, field.codec.encode(x)]];
        })
      ),
      decode: (j, p) => {
        if (!isObject2(j)) throw new DecodeFailure(p, "object");
        return Object.fromEntries(
          keys.flatMap((k) => {
            let raw = j[k], field = shape[k];
            if (raw == null) {
              if (field.kind === "req") throw new DecodeFailure(`${p}.${k}`, "a value");
              return field.kind === "def" ? [[k, field.fallback]] : [];
            }
            return [[k, field.codec.decode(raw, `${p}.${k}`)]];
          })
        );
      }
    };
  }
  var custom = (encode, decode2) => ({
    encode,
    decode: decode2
  }), asObject2 = (j, p) => {
    if (!isObject2(j)) throw new DecodeFailure(p, "object");
    return j;
  };
  function canonicalJSON(v) {
    return Array.isArray(v) ? `[${v.map(canonicalJSON).join(",")}]` : isObject2(v) ? `{${Object.keys(v).filter((k) => v[k] !== void 0).sort((a, b) => a < b ? -1 : a > b ? 1 : 0).map((k) => `${JSON.stringify(k)}:${canonicalJSON(v[k])}`).join(",")}}` : JSON.stringify(v) ?? "null";
  }

  // src/wire/v1.ts
  var WIRE_SCHEMAS = { view: 1, handoff: 1, event: 1, wait: 1, manifest: 1, sharedPrefs: 1 }, EngineSchemaError = class extends Error {
    constructor(payloadType, path, message) {
      super(`${payloadType}: ${message}`);
      this.payloadType = payloadType;
      this.path = path;
      this.name = "EngineSchemaError";
    }
  }, repoRef = obj({ owner: req(str), name: req(str) }), gitContext = obj({
    repo: req(repoRef),
    branch: opt4(str),
    isWorktree: req(bool)
  }), rateInfo = obj({ limit: req(int), remaining: req(int), resetAt: opt4(date) }), quotaInfo = obj({
    limit: req(int),
    remaining: req(int),
    resetAt: opt4(date),
    usedThisHour: req(int)
  }), caseObject = (j, p) => {
    let o = asObject2(j, p), names = Object.keys(o), name = names[0];
    if (names.length !== 1 || name === void 0) throw new DecodeFailure(p, "a single-case object");
    return { name, body: asObject2(o[name], `${p}.${name}`) };
  }, checkTarget = custom(
    (t) => t.kind === "pr" ? { pr: { _0: repoRef.encode(t.repo), _1: t.number } } : { branch: { _0: repoRef.encode(t.repo), _1: t.branch } },
    (j, p) => {
      let { name, body } = caseObject(j, p), repo = repoRef.decode(body._0, `${p}.${name}._0`);
      if (name === "pr") return { kind: "pr", repo, number: int.decode(body._1, `${p}.pr._1`) };
      if (name === "branch") return { kind: "branch", repo, branch: str.decode(body._1, `${p}.branch._1`) };
      throw new DecodeFailure(p, "pr | branch");
    }
  ), gitHubFailure = custom(
    (f) => {
      switch (f.kind) {
        case "rateLimited":
          return { rateLimited: f.resetAt === void 0 ? {} : { resetAt: date.encode(f.resetAt) } };
        case "http":
          return { http: { _0: f.status } };
        default:
          return { [f.kind]: {} };
      }
    },
    (j, p) => {
      let { name, body } = caseObject(j, p);
      switch (name) {
        case "notLoggedIn":
        case "offline":
        case "forbidden":
        case "notFound":
        case "malformed":
          return { kind: name };
        case "rateLimited":
          return body.resetAt === void 0 ? { kind: "rateLimited" } : { kind: "rateLimited", resetAt: date.decode(body.resetAt, `${p}.rateLimited.resetAt`) };
        case "http":
          return { kind: "http", status: int.decode(body._0, `${p}.http._0`) };
        default:
          throw new DecodeFailure(p, "a GitHubFailure case");
      }
    }
  ), sessionChild = obj({
    id: req(str),
    href: req(str),
    kind: req(str),
    title: opt4(str)
  }), session = obj({
    id: req(str),
    name: req(str),
    phase: req(oneOf("working", "blocked", "done", "other")),
    cwd: req(str),
    children: req(arr(sessionChild)),
    updatedAt: opt4(date),
    lastTerminalAt: opt4(date),
    cliVersion: opt4(str)
  }), sessionManifest = obj({
    sessions: req(arr(session)),
    contexts: req(record(gitContext)),
    formatUnreadable: req(bool),
    total: req(int),
    timeZone: req(str),
    updatedAt: req(date)
  }), devicePrefs = obj({
    notifyCIFailed: req(bool),
    notifyCIDone: req(bool),
    notifyRunnerQueue: req(bool),
    notifyTrainStall: req(bool),
    ciScope: req(oneOf("all", "marked")),
    quietStartMinute: opt4(int),
    quietEndMinute: opt4(int),
    mutedUntil: opt4(date),
    timeZone: req(str)
  }), deviceManifest = obj({
    sessions: opt4(sessionManifest),
    prefs: req(devicePrefs),
    timeZone: req(str),
    publishedAt: req(date)
  }), checkItem = obj({
    name: req(str),
    status: req(oneOf("pass", "fail", "run", "queue", "cancelled")),
    startedAt: opt4(date),
    completedAt: opt4(date),
    url: opt4(str),
    workflow: opt4(str),
    runURL: opt4(str)
  }), trainComment = obj({
    body: req(str),
    at: opt4(date),
    author: opt4(str)
  }), checkSnapshot = obj({
    target: req(checkTarget),
    prTitle: opt4(str),
    prURL: opt4(str),
    prOpen: req(bool),
    isDraft: req(bool),
    headRef: opt4(str),
    labels: req(arr(str)),
    comments: req(arr(trainComment)),
    sha: req(str),
    headline: req(str),
    committedAt: opt4(date),
    checks: req(arr(checkItem)),
    fetchedAt: req(date)
  }), actionJob = obj({
    id: req(int),
    runID: req(int),
    repo: req(repoRef),
    name: req(str),
    labels: req(arr(str)),
    status: req(str),
    createdAt: req(date),
    startedAt: opt4(date),
    runnerName: opt4(str),
    workflow: req(str),
    runNumber: req(int),
    runURL: req(str),
    headSHA: req(str),
    headBranch: req(str),
    completedAt: opt4(date),
    runnerID: opt4(int),
    conclusion: opt4(str)
  }), actionRunner = obj({
    id: req(int),
    org: req(str),
    name: req(str),
    online: req(bool),
    busy: req(bool),
    labels: req(arr(str))
  }), queueSnapshot = obj({
    jobs: req(arr(actionJob)),
    runners: req(arr(actionRunner)),
    runnerOrgsDenied: req(arr(str)),
    fetchedAt: req(date)
  }), trainConfig = custom(
    (c) => obj({
      repo: req(str),
      memberLabel: req(str),
      failedLabel: req(str),
      trainTitlePrefix: req(str),
      base: req(str),
      trainBranchPrefix: req(str),
      deployBranch: opt4(str)
    }).encode(c),
    (j, p) => {
      let c = normalizeTrainConfig(asObject2(j, p));
      if (c === null) throw new DecodeFailure(p, "a train config with a repo");
      return c;
    }
  ), trainPRInfo = obj({
    number: req(int),
    title: req(str),
    url: req(str),
    author: opt4(str),
    headSha: req(str),
    updatedAt: opt4(date),
    members: req(arr(int))
  }), trainPassenger = obj({
    number: req(int),
    title: req(str),
    url: req(str),
    updatedAt: opt4(date),
    author: opt4(str)
  }), trainCI = obj({
    done: req(int),
    total: req(int),
    failed: req(int),
    finishedAt: opt4(date)
  }), trainData = obj({
    repo: req(str),
    readable: req(bool),
    configInvalid: req(bool),
    driver: opt4(str),
    train: opt4(trainPRInfo),
    ci: opt4(trainCI),
    passengers: req(arr(trainPassenger)),
    removed: req(arr(trainPassenger)),
    lastRelease: opt4(date),
    releaseIsDeploy: req(bool),
    lastComment: opt4(date),
    commentAuthor: opt4(str),
    closedTrainAuthor: opt4(str),
    closedFetchedAt: opt4(date),
    fetchedAt: req(date)
  }), ganttJob = obj({
    id: req(int),
    repo: req(str),
    labels: req(arr(str)),
    workflow: req(str),
    jobName: req(str),
    branch: req(str),
    runner: req(str),
    conclusion: opt4(str),
    queuedAt: req(date),
    startedAt: opt4(date),
    completedAt: opt4(date)
  }), runnerCount = obj({
    ts: req(date),
    arch: req(str),
    online: req(int),
    busy: req(int)
  }), estimatedCapacity = obj({
    arch: req(str),
    total: req(int),
    busy: req(int)
  }), runnerHistory = obj({
    org: req(str),
    jobs: req(arr(ganttJob)),
    counts: req(arr(runnerCount)),
    hiddenArchs: req(sortedStrings),
    now: req(date),
    util: req(arr(nullable(num))),
    capacityEstimated: req(bool),
    estimatedNow: req(arr(estimatedCapacity))
  }), waitCounts = obj({
    pass: req(int),
    fail: req(int),
    run: req(int),
    queue: req(int),
    cancelled: req(int)
  }), waitRun = obj({
    repo: req(str),
    id: req(int),
    workflow: req(str),
    headSha: req(str),
    branch: req(str),
    event: req(str),
    pr: opt4(int),
    status: req(str),
    conclusion: opt4(str),
    failedJobs: req(arr(str)),
    url: req(str),
    createdAt: opt4(date),
    updatedAt: req(date)
  }), waitPR = obj({
    repo: req(str),
    number: req(int),
    headSha: req(str),
    open: req(bool),
    url: req(str),
    checks: req(waitCounts),
    failedChecks: req(arr(str)),
    updatedAt: req(date)
  }), waitQuota = obj({
    limit: req(int),
    remaining: req(int),
    resetAt: opt4(date)
  }), waitRate = obj({ rest: opt4(waitQuota), graphql: opt4(waitQuota) }), waitAck = obj({ id: req(str), status: req(str) }), waitTrain = obj({
    repo: req(str),
    phase: req(str),
    readable: req(bool),
    driver: opt4(str),
    trainPR: opt4(int),
    trainURL: opt4(str),
    ciDone: opt4(int),
    ciTotal: opt4(int),
    membersTotal: opt4(int),
    membersMerged: opt4(int),
    waiting: req(int),
    removed: req(int),
    stalled: req(bool),
    lastActivityAt: opt4(date),
    lastReleaseAt: opt4(date),
    releaseIsDeploy: req(bool)
  }), waitSource = obj({
    mode: req(str),
    holder: opt4(str),
    holderKind: opt4(str),
    degraded: req(bool)
  }), waitState = obj({
    version: req(int),
    updatedAt: req(date),
    pollInterval: req(num),
    pid: opt4(int),
    runs: req(arr(waitRun)),
    prs: req(arr(waitPR)),
    rate: req(waitRate),
    waits: req(arr(waitAck)),
    trains: withDefault(arr(waitTrain), []),
    source: opt4(waitSource)
  }), waitRequest = obj({
    id: req(str),
    kind: req(oneOf("run", "pr", "sha")),
    repo: req(str),
    run: opt4(int),
    pr: opt4(int),
    sha: opt4(str),
    workflow: opt4(str),
    createdAt: req(date),
    expiresAt: req(date)
  }), noticeEntry = obj({
    key: req(str),
    label: req(str),
    short: req(str),
    failed: req(bool),
    failedNames: req(arr(str)),
    checkCount: req(int),
    duration: opt4(num),
    session: req(str),
    prURL: opt4(str),
    runURL: opt4(str),
    dedupeKey: req(str)
  }), stallInfo = obj({ activityAgeSec: req(num), driver: opt4(str) }), noticeEvent = obj({
    id: req(str),
    kind: req(oneOf("ciFailed", "ciPassed", "ciMixed", "runnerQueue", "trainStalled", "summary")),
    rowKey: opt4(str),
    passCount: req(int),
    failCount: req(int),
    entries: req(arr(noticeEntry)),
    sessionKey: req(str),
    groupName: req(str),
    queued: req(int),
    oldestWait: req(num),
    thresholdMinutes: req(int),
    trainName: req(str),
    stallText: req(str),
    stall: opt4(stallInfo),
    dedupeKeys: req(arr(str))
  }), engineView = obj({
    snapshots: req(arr(checkSnapshot)),
    closedPRs: req(arr(checkTarget)),
    trainSnapshots: req(arr(checkSnapshot)),
    trainData: req(arr(trainData)),
    discoveredTrains: req(arr(trainConfig)),
    queue: req(queueSnapshot),
    knownArchs: req(record(sortedStrings)),
    runnerHistories: req(arr(runnerHistory)),
    failure: opt4(gitHubFailure),
    lastOK: opt4(date),
    polledAt: opt4(date),
    nextInterval: req(num),
    waitState: req(waitState),
    restRate: opt4(rateInfo),
    graphqlRate: opt4(rateInfo),
    quotaLow: req(bool),
    quota: opt4(quotaInfo)
  }), liveRow = obj({
    rowId: req(str),
    repo: req(str),
    ref: req(str),
    phase: req(oneOf("queued", "running", "passed", "failed")),
    done: req(int),
    total: req(int),
    etaAt: opt4(date),
    failedName: opt4(str),
    failedCount: req(int),
    runner: opt4(str),
    queuedSince: opt4(date),
    train: req(bool),
    url: opt4(str),
    finishedAt: opt4(date)
  }), liveVersion = {
    encode: (v) => v,
    decode: (j, p) => {
      if (j !== 2) throw new DecodeFailure(p, "live body version 2");
      return 2;
    }
  }, liveActivityState = obj({
    type: req(oneOf("live")),
    v: req(liveVersion),
    rows: req(arr(liveRow)),
    waiting: req(int),
    fastestEtaAt: opt4(date),
    startedAt: req(date),
    updatedAt: req(date)
  }), liveTrack = obj({
    liveId: req(str),
    state: req(liveActivityState),
    tracked: req(arr(liveRow)),
    pushedAt: req(date),
    started: opt4(arr(str))
  }), liveHandoff = obj({ track: opt4(liveTrack) }), encodeLiveState = (s) => canonicalJSON(liveActivityState.encode(s)), encodeLiveSealed = (s, sealedAtMs) => canonicalJSON({ sealedAt: sealedAtMs, state: liveActivityState.encode(s) });
  function decodeLiveSealed(text2) {
    try {
      let j = asObject2(JSON.parse(text2), "$"), sealedAt = j.sealedAt;
      if (typeof sealedAt != "number" || !Number.isInteger(sealedAt))
        throw new DecodeFailure("$.sealedAt", "integer");
      return { sealedAt, state: liveActivityState.decode(j.state, "$.state") };
    } catch (e) {
      throw new EngineSchemaError("event", "$", e instanceof Error ? e.message : "not a sealed live card");
    }
  }
  function decodeLiveState(text2) {
    try {
      return liveActivityState.decode(JSON.parse(text2), "$");
    } catch (e) {
      throw new EngineSchemaError("event", "$", e instanceof Error ? e.message : "not a live state");
    }
  }
  var runTracker = obj({
    runs: req(arr(waitRun)),
    failedJobs: req(record(arr(str))),
    prSnapshots: req(arr(checkSnapshot)),
    acks: req(record(str)),
    listedAt: req(record(date)),
    firstSeen: req(record(date))
  }), etagEntry = obj({ path: req(str), etag: req(str), body: req(str) }), outcome = oneOf("failed", "passed", "pending", "other"), notifyState = obj({
    lastOutcome: req(
      record(
        obj({
          sha: req(str),
          outcome: req(outcome)
        })
      )
    ),
    recent: req(
      record(
        obj({ at: req(num), entries: req(arr(noticeEntry)), id: req(str) })
      )
    ),
    runnerAlerted: req(sortedStrings),
    trainAlerted: req(sortedStrings),
    suppressed: req(obj({ pass: req(int), fail: req(int) })),
    wasMuted: req(bool)
  }), engineState = obj({
    view: req(engineView),
    trainAskedAt: req(record(date)),
    queueAskedAt: req(record(date)),
    runnersAskedAt: req(record(date)),
    listedAt: req(record(date)),
    waiterPolledAt: opt4(date),
    backfilledAt: opt4(date),
    knownJobs: req(arr(actionJob)),
    deadRepos: req(arr(repoRef)),
    runnerOrgsGone: req(sortedStrings),
    waiters: req(arr(waitRequest)),
    tracker: req(runTracker),
    etagCache: opt4(arr(etagEntry)),
    notify: opt4(notifyState),
    notifiedKeys: opt4(sortedStrings),
    liveSummary: opt4(liveHandoff)
  }), sharedPrefsCodec = custom(
    (p) => obj({
      prefsRev: req(int),
      writtenAt: req(int),
      extraRepos: req(arr(str)),
      removedRepos: req(arr(str)),
      trainRepos: req(arr(trainConfig)),
      runnerQueueMinutes: req(int),
      trainStallMinutes: req(int),
      activePollSeconds: req(int),
      idlePollSeconds: req(int),
      historyDays: req(int),
      markedTargets: req(arr(str)),
      hiddenRunnerOrgs: req(arr(str)),
      hiddenRunnerArchs: req(arr(str)),
      notifyOn: req(oneOf("activeDevice", "allDevices")),
      ownerLogin: opt4(str)
    }).encode(p),
    (j) => {
      let r = typeof j == "object" && j !== null ? j : {}, rev = r.prefsRev, at = r.writtenAt;
      return {
        ...sanitizeSharedPrefs(j, defaultSharedPrefs()),
        prefsRev: typeof rev == "number" && Number.isInteger(rev) ? rev : 0,
        writtenAt: typeof at == "number" && Number.isInteger(at) ? at : 0
      };
    }
  ), SCHEMA = {
    view: 1,
    handoff: 1,
    event: 1,
    manifest: 1,
    sharedPrefs: 1,
    wait: 1,
    waitRequest: 1
  }, codecs = {
    view: engineView,
    handoff: engineState,
    event: noticeEvent,
    manifest: deviceManifest,
    sharedPrefs: sharedPrefsCodec,
    wait: waitState,
    waitRequest
  }, payload = (type, body) => ({
    schema: SCHEMA[type],
    body
  });
  function encodePayload(type, p) {
    return canonicalJSON({ schema: p.schema, body: codecs[type].encode(p.body) });
  }
  function decodePayload(type, text2) {
    let json;
    try {
      json = JSON.parse(text2);
    } catch {
      throw new EngineSchemaError(type, "$", "not JSON");
    }
    try {
      let o = asObject2(json, "$"), schema = int.decode(o.schema, "$.schema");
      if (schema !== SCHEMA[type]) throw new DecodeFailure("$.schema", `schema ${SCHEMA[type]}`);
      return { schema, body: codecs[type].decode(o.body, "$.body") };
    } catch (e) {
      throw e instanceof DecodeFailure ? new EngineSchemaError(type, e.path, e.message) : e;
    }
  }
  function encodeBody(type, body) {
    return canonicalJSON(codecs[type].encode(body));
  }
  function decodeBody(type, text2) {
    let json;
    try {
      json = JSON.parse(text2);
    } catch {
      throw new EngineSchemaError(type, "$", "not JSON");
    }
    try {
      return codecs[type].decode(json, "$");
    } catch (e) {
      throw e instanceof DecodeFailure ? new EngineSchemaError(type, e.path, e.message) : e;
    }
  }
  function decodeSessionManifest(text2) {
    try {
      return sessionManifest.decode(JSON.parse(text2), "$");
    } catch (e) {
      throw e instanceof DecodeFailure ? new EngineSchemaError("manifest", e.path, e.message) : new EngineSchemaError("manifest", "$", "not JSON");
    }
  }

  // src/engine.ts
  var DAY2 = 864e5;
  function checked(type, p) {
    if (p.schema !== 1) throw new EngineSchemaError(type, "$.schema", `unsupported schema ${String(p.schema)}`);
    return p.body;
  }
  var CHECKPOINT_KEY = "engine/state", CHUNK = 1e5, RUNNERS_EVERY = 30, WAITER_EVERY = 30, cmp5 = (a, b) => a < b ? -1 : a > b ? 1 : 0, sorted = (xs) => [...xs].sort(cmp5), recordOf = (m) => Object.fromEntries([...m].sort(([a], [b]) => cmp5(a, b))), opt5 = (key, v) => v === void 0 ? {} : { [key]: v }, targetOf = (s) => s.target.kind === "pr" ? prKey(repoSlug(s.target.repo), s.target.number) : targetKey(s.target), snapshotKey = (s) => targetKey(s.target), quota = (r) => r === null ? void 0 : { limit: r.limit, remaining: r.remaining, ...opt5("resetAt", r.resetAt) };
  async function createEngine(ports, init) {
    let now = ports.clock.now(), history = await HistoryStore.open(ports.series, () => ports.clock.now(), now - 30 * DAY2), meter = await UsageMeter.create(ports.series, now), engine = new EngineImpl(ports, init, history, meter);
    return init.checkpoint === "everyRound" && await engine.restore(), engine;
  }
  var EngineImpl = class {
    constructor(ports, init, history, meter) {
      this.ports = ports;
      this.init = init;
      this.history = history;
      this.tracker = new RunTracker();
      this.requests = [];
      this.fence = null;
      this.externalDemand = !1;
      this.seen = /* @__PURE__ */ new Set();
      this.prefs = defaultPrefs();
      this.shared = null;
      this.device = defaultDevicePrefs();
      this.input = { manifests: [] };
      this.load = { sessions: [], total: 0, failures: 0 };
      this.allContexts = {};
      this.waiters = [];
      this.discoveredTrains = /* @__PURE__ */ new Map();
      this.knownArchs = /* @__PURE__ */ new Map();
      this.snapshots = /* @__PURE__ */ new Map();
      this.closedPRs = /* @__PURE__ */ new Map();
      this.trainSnapshots = [];
      this.trainData = /* @__PURE__ */ new Map();
      this.trainAskedAt = /* @__PURE__ */ new Map();
      this.queue = EMPTY_QUEUE;
      this.knownJobs = /* @__PURE__ */ new Map();
      this.deadRepos = /* @__PURE__ */ new Map();
      this.runnerOrgsGone = /* @__PURE__ */ new Set();
      this.lastCounts = /* @__PURE__ */ new Map();
      this.queueRepos = [];
      this.queueAskedAt = /* @__PURE__ */ new Map();
      this.runnersAskedAt = /* @__PURE__ */ new Map();
      this.pendingRuns = [];
      this.listedAt = /* @__PURE__ */ new Map();
      this.runnerHistories = /* @__PURE__ */ new Map();
      this.localEvents = [];
      this.holderEvents = [];
      this.chain = Promise.resolve();
      this.mode = init.mode, this.client = new GitHubClient({
        http: ports.http,
        tokens: ports.tokens,
        clock: ports.clock,
        usage: meter,
        baseURL: init.githubAPI,
        onRequest: (r) => {
          this.requests = [...this.requests, r];
        }
      }), this.notify = new NotifyEngine(history), this.livePlanner = new LivePlanner(liveHostsOf(init.githubAPI)), this.planner = new DeliveryPlanner(ports.zones), this.logger = new HourlyUsageLogger(
        meter,
        ports.clock.now(),
        () => ({ rest: this.client.restRate, graphql: this.client.graphqlRate }),
        (at) => ports.zones.offsetMinutes(this.device.timeZone, at) ?? 0
      );
    }
    // MARK: configuration
    setMode(mode) {
      mode === "follower" && this.mode !== "follower" && this.livePlanner.reset(), this.mode = mode;
    }
    setFence(fence) {
      this.fence = fence;
    }
    setPrefs(p) {
      let { notifyOn: _n, ownerLogin: _o, ...rest } = p.shared, { timeZone: _t, ...dev } = p.device;
      this.shared = p.shared, this.device = p.device, this.prefs = { ...rest, ...dev };
    }
    setSources(s) {
      this.input = s, this.reloadSessions();
    }
    setWaiters(local, remote) {
      let seen = /* @__PURE__ */ new Set();
      this.waiters = [...local, ...remote].filter((w) => !seen.has(w.id) && seen.add(w.id) !== void 0);
    }
    setDemand(external) {
      this.externalDemand = external;
    }
    seenFailures(keys) {
      this.seen = new Set(keys);
    }
    reloadSessions() {
      let merged = mergeSources(this.input, this.ports.clock.now());
      this.load = merged.load, this.allContexts = merged.contexts;
    }
    // MARK: derived
    /** False for a follower and when the holder lost its lease: no request may leave. */
    get mayPoll() {
      switch (this.mode) {
        case "standalone":
        case "degraded":
          return !0;
        case "holder":
          return this.fence?.() ?? !0;
        case "follower":
          return !1;
      }
    }
    tracked(now) {
      return trackedSessions(this.load.sessions, now);
    }
    contextsFor(sessions) {
      return Object.fromEntries(
        sessions.flatMap(
          (s) => this.allContexts[s.id] === void 0 ? [] : [[s.id, this.allContexts[s.id]]]
        )
      );
    }
    get trainConfigs() {
      return effectiveTrains(
        [...this.discoveredTrains.values()].flatMap((d) => d.config === void 0 ? [] : [d.config]),
        this.prefs.trainRepos
      );
    }
    watchedRepos(sessions, contexts) {
      let set = /* @__PURE__ */ new Map();
      for (let s of sessions) {
        let c = contexts[s.id];
        c !== void 0 && set.set(repoSlug(c.repo), c.repo);
      }
      for (let slug of this.prefs.extraRepos) {
        let r = repoFromSlug(slug);
        r !== null && set.set(repoSlug(r), r);
      }
      for (let slug of this.prefs.removedRepos) {
        let r = repoFromSlug(slug);
        r !== null && set.delete(repoSlug(r));
      }
      return [...set.values()].sort(compareRepos);
    }
    /** What to ask GitHub about: each tracked session's recent PRs and its branch head. */
    plan(sessions, contexts) {
      let seen = /* @__PURE__ */ new Set(), out = [], add = (t) => {
        let k = targetKey(t);
        !this.closedPRs.has(k) && !seen.has(k) && (seen.add(k), out.push(t));
      }, rank2 = (s) => [
        s.phase === "done" ? 1 : 0,
        -(s.updatedAt ?? -1 / 0)
      ], ordered = [...sessions].sort((a, b) => {
        let [a0, a1] = rank2(a), [b0, b1] = rank2(b);
        return a0 - b0 || (a1 < b1 ? -1 : a1 > b1 ? 1 : 0);
      });
      for (let s of ordered) {
        for (let r of sessionPRRefs(s).slice(-5)) add({ kind: "pr", repo: r.repo, number: r.number });
        let c = contexts[s.id];
        c?.branch !== void 0 && add({ kind: "branch", repo: c.repo, branch: c.branch });
      }
      return out.slice(0, 80);
    }
    hotRepos() {
      let hot = new Set(this.queue.jobs.map((j) => repoSlug(j.repo).toLowerCase()));
      for (let j of this.knownJobs.values()) hot.add(repoSlug(j.repo).toLowerCase());
      for (let s of this.snapshots.values())
        unfinishedChecks(s).length > 0 && hot.add(repoSlug(s.target.repo).toLowerCase());
      return hot;
    }
    get active() {
      let now = this.ports.clock.now();
      return [...this.snapshots.values()].some((s) => unfinishedChecks(s).length > 0) || this.queue.jobs.length > 0 || this.tracker.hasPending(this.waiters, now) || this.externalDemand;
    }
    get usedThisHour() {
      let u = this.client.usage.hourly(this.ports.clock.now());
      return u.graphqlPoints + u.restCalls;
    }
    /** Seconds. */
    nextInterval() {
      return this.mode === "follower" && this.appliedInterval !== void 0 ? this.appliedInterval : pollInterval({
        active: this.active,
        rateFraction: this.client.rateFraction,
        usedThisHour: this.usedThisHour,
        activeSeconds: this.prefs.activePollSeconds,
        idleSeconds: this.prefs.idlePollSeconds
      });
    }
    nextIntervalMs() {
      return this.nextInterval() * 1e3;
    }
    /** True when a wait target is unfinished and its last look is `WAITER_EVERY` old; off below 10% of the account quota. */
    waitersDue(now) {
      return !this.mayPoll || this.waiters.length === 0 || !this.tracker.hasPending(this.waiters, now) || (this.client.rateFraction ?? 1) <= 0.1 ? !1 : this.waiterPolledAt === void 0 || (now - this.waiterPolledAt) / 1e3 >= WAITER_EVERY - 0.5;
    }
    // MARK: tick
    tick() {
      return this.serial(() => this.run(void 0));
    }
    pollNow(scope) {
      return this.serial(() => this.run(scope));
    }
    serial(work) {
      let next = this.chain.then(work, work);
      return this.chain = next.catch(() => {
      }), next;
    }
    async run(force) {
      this.requests = [], this.hourLine = void 0;
      let now = this.ports.clock.now(), polled = "none";
      if (this.mayPoll) {
        let boardDue = this.polledAt === void 0 || (now - this.polledAt) / 1e3 >= this.nextInterval() - 0.5;
        force === "board" || force === void 0 && boardDue ? (this.reloadSessions(), await this.poll(now), polled = "board") : (force === "waitersOnly" ? this.waiters.length > 0 : this.waitersDue(now)) && (await this.pollWaiters(now), polled = "waitersOnly");
      }
      let events = polled === "board" ? this.collectEvents(now) : [];
      this.hourLine = this.logger.tick(now), await this.history.flush();
      let nextWakeAt = this.nextWake(now);
      this.ports.scheduler.wakeAt(this.mode === "follower" ? null : nextWakeAt);
      let result = {
        polled,
        viewChanged: polled !== "none",
        events,
        nextWakeAt,
        requests: this.requests
      };
      return this.init.checkpoint === "everyRound" && polled !== "none" && await this.checkpoint(), this.failure?.kind !== this.lastFailureEmitted?.kind && (this.lastFailureEmitted = this.failure, this.ports.emit.emit({ type: "failure", failure: this.failure ?? null })), this.ports.emit.emit({ type: "tick", result }), result;
    }
    nextWake(now) {
      let board = this.polledAt === void 0 ? now : this.polledAt + this.nextInterval() * 1e3, waiter = this.mayPoll && this.waiters.length > 0 && this.tracker.hasPending(this.waiters, now) && (this.client.rateFraction ?? 1) > 0.1 ? (this.waiterPolledAt ?? now) + (WAITER_EVERY - 0.5) * 1e3 : 1 / 0;
      return Math.max(now, Math.min(board, waiter));
    }
    collectEvents(now) {
      let board = this.board();
      if (this.mode === "holder") {
        let open = {
          ...this.prefs,
          notifyCIFailed: !0,
          notifyCIDone: !0,
          notifyRunnerQueue: !0,
          notifyTrainStall: !0,
          ciScope: "all"
        };
        return this.holderEvents = this.notify.events(board, now, open, !1), this.holderEvents;
      }
      if (this.mode === "follower") return [];
      let quiet = inQuietHours(this.prefs, now, this.ports.zones, this.device.timeZone);
      return this.localEvents = this.notify.evaluate(board, now, this.prefs, quiet), this.localEvents;
    }
    // MARK: poll phases
    /** One full GitHub cycle. Failures are recorded per source; what was fetched earlier stays. */
    async poll(now) {
      if (!this.mayPoll) return;
      this.polledAt = now;
      let sessions = this.tracked(now), ctx = this.contextsFor(sessions);
      await this.pollChecks(sessions, ctx, now), !(this.failure?.kind === "notLoggedIn" || !this.mayPoll) && (await this.pollTrain(now), this.mayPoll && (await this.pollQueue(this.watchedRepos(sessions, ctx), now), this.mayPoll && (await this.backfill(now), this.mayPoll && (await this.pollRuns(now), await this.refreshRunnerHistories(now), this.mayPoll && (await this.discoverTrains(this.watchedRepos(sessions, ctx), now), this.mayPoll && (await this.pollTrainStatus(now), await this.history.purge(this.prefs.historyDays, now)))))));
    }
    async pollRuns(now) {
      if (this.failure?.kind === "notLoggedIn") return;
      let sessions = this.tracked(now), watched = this.watchedRepos(sessions, this.contextsFor(sessions));
      this.waiterPolledAt = now, await this.tracker.poll({
        client: this.client,
        repos: watched.slice(0, 12),
        hot: this.hotRepos(),
        waiters: this.waiters,
        now
      });
    }
    /** Only the wait targets (the few runs or PRs somebody waits for, not the board). */
    async pollWaiters(now) {
      this.waiters.length === 0 || this.failure?.kind === "notLoggedIn" || !this.mayPoll || (this.waiterPolledAt = now, await this.tracker.poll({
        client: this.client,
        repos: [],
        hot: /* @__PURE__ */ new Set(),
        waiters: this.waiters,
        now,
        scope: "waitersOnly"
      }));
    }
    async pollChecks(sessions, contexts, now) {
      let targets = this.load.total > 0 && this.load.sessions.length === 0 ? await this.unreadableTargets() : this.plan(sessions, contexts), chunks = Array.from(
        { length: Math.ceil(targets.length / 20) },
        (_, i) => targets.slice(i * 20, i * 20 + 20)
      ), answers = await poolAttempt(chunks, async (chunk) => ({
        chunk,
        data: await this.client.graphql(buildCheckQuery(chunk), "pr-graphql")
      })), failed = answers.find((a) => !a.ok);
      if (failed !== void 0 && !failed.ok) {
        this.failure = failed.failure;
        return;
      }
      let fetched = /* @__PURE__ */ new Map();
      for (let a of answers) {
        let { chunk, data } = unwrap(a);
        for (let [k, v] of parseCheckData(data, chunk, now)) fetched.set(k, v);
      }
      this.failure = void 0, this.lastOK = now;
      let snapshots = new Map(this.snapshots), closed = new Map(this.closedPRs);
      for (let t of targets) {
        let k = targetKey(t), s = fetched.get(k);
        s !== void 0 ? t.kind === "pr" && !s.prOpen ? closed.set(k, t) : snapshots.set(k, s) : t.kind === "branch" && snapshots.delete(k);
      }
      let keep = new Set(targets.map(targetKey));
      this.closedPRs = closed, this.snapshots = new Map([...snapshots].filter(([k]) => keep.has(k) && !closed.has(k)));
    }
    /** With unreadable sessions there is nothing to map from: fall back to your open PRs in the watched repos. */
    async unreadableTargets() {
      let wanted = new Set(
        this.prefs.extraRepos.flatMap((s) => {
          let r = repoFromSlug(s);
          return r === null ? [] : [repoSlug(r)];
        })
      ), a = await attempt(
        () => this.client.graphql(
          "query { viewer { pullRequests(first: 30, states: OPEN, orderBy: {field: UPDATED_AT, direction: DESC}) { nodes { number repository { nameWithOwner } } } } }",
          "pr-graphql"
        )
      );
      if (!a.ok) return [];
      let viewer = asObject(a.value.viewer);
      return objectsOf(asObject(viewer?.pullRequests)?.nodes).flatMap((n) => {
        let num2 = asInt(n.number), slug = asString(asObject(n.repository)?.nameWithOwner), repo = slug === void 0 ? null : repoFromSlug(slug);
        return num2 === void 0 || repo === null || !(wanted.size === 0 || wanted.has(repoSlug(repo))) ? [] : [{ kind: "pr", repo, number: num2 }];
      });
    }
    /** Look for `.github/merge-train.json` in each watched repo, at most once an hour per repo (ETag keeps repeats free). */
    async discoverTrains(repos, now) {
      let due = repos.filter((r) => {
        let d = this.discoveredTrains.get(repoSlug(r).toLowerCase());
        return d === void 0 || (now - d.at) / 1e3 >= 3600;
      }), answers = await poolAttempt(
        due.slice(0, 8),
        (repo) => this.client.rest(`repos/${repoSlug(repo)}/contents/.github/merge-train.json`, "discovery")
      ), next = new Map(this.discoveredTrains);
      due.slice(0, 8).forEach((repo, i) => {
        let a = answers[i];
        if (a === void 0) return;
        let key = repoSlug(repo).toLowerCase();
        a.ok ? next.set(key, {
          ...opt5("config", trainConfigFromContents(a.value.json, repoSlug(repo)) ?? void 0),
          at: now
        }) : a.failure.kind === "notFound" && next.set(key, { at: now });
      }), this.discoveredTrains = next;
    }
    /** Train PRs referenced by the latest train comment of a train-labelled PR ("Train #120"). */
    async pollTrain(now) {
      let trains = this.trainConfigs, wanted = /* @__PURE__ */ new Map();
      for (let s of this.snapshots.values()) {
        let c = trains.get(repoSlug(s.target.repo).toLowerCase());
        if (!s.prOpen || c === void 0) continue;
        let labels = trainLabels(c);
        if (!s.labels.some((l) => labels.has(l))) continue;
        let trusted = trustedTrainAuthors(this.trainData.get(repoSlug(s.target.repo).toLowerCase())), body = latestTrainComment(s, trusted)?.body, n = body === void 0 ? void 0 : firstPRNumber(body);
        if (n !== void 0) {
          let t = { kind: "pr", repo: s.target.repo, number: n };
          wanted.set(targetKey(t), t);
        }
      }
      let targets = [...wanted.entries()].sort(([a2], [b]) => cmp5(a2, b)).map(([, t]) => t);
      if (targets.length === 0) {
        this.trainSnapshots = [];
        return;
      }
      let a = await attempt(() => this.client.graphql(buildCheckQuery(targets), "train"));
      a.ok && (this.trainSnapshots = [...parseCheckData(a.value, targets, now).values()]);
    }
    /** Every merge train repo is looked at: each minute while a train is out or PRs wait, every 5 minutes otherwise. */
    async pollTrainStatus(now) {
      let configs = this.trainConfigs;
      this.trainData = new Map([...this.trainData].filter(([k]) => configs.has(k))), this.trainAskedAt = new Map([...this.trainAskedAt].filter(([k]) => configs.has(k)));
      let due = [...configs.values()].sort((a, b) => cmp5(a.repo.toLowerCase(), b.repo.toLowerCase())).filter(
        (c) => isTrainDue(
          this.trainData.get(c.repo.toLowerCase()),
          this.trainAskedAt.get(c.repo.toLowerCase()),
          now
        )
      ).slice(0, 6), answers = await poolAttempt(
        due,
        (c) => fetchTrain(this.client, c, this.trainData.get(c.repo.toLowerCase()), now)
      );
      due.forEach((c, i) => {
        let id = c.repo.toLowerCase();
        this.trainAskedAt.set(id, now);
        let a = answers[i];
        a === void 0 || !a.ok || (a.value.ok ? this.trainData.set(id, a.value.data) : a.value.failure.kind === "rateLimited" && (this.failure = a.value.failure));
      });
    }
    async pollQueue(repos, now) {
      let liveRepos = repos.slice(0, 12).filter((r) => !this.deadRepos.has(repoSlug(r))), jobRepos = dueQueueRepos(liveRepos, this.hotRepos(), this.queueAskedAt, now);
      for (let r of jobRepos) this.queueAskedAt.set(repoSlug(r), now);
      let skipped = new Set(this.prefs.hiddenRunnerOrgs), orgs = sorted(new Set(repos.map((r) => r.owner))).filter(
        (o) => !this.runnerOrgsGone.has(o) && !skipped.has(o)
      ), orgsDue = orgs.filter((o) => {
        let at = this.runnersAskedAt.get(o);
        return at === void 0 || (now - at) / 1e3 >= RUNNERS_EVERY - 2;
      });
      for (let o of orgsDue) this.runnersAskedAt.set(o, now);
      let [jobAnswers, runnerAnswers] = await Promise.all([
        poolAttempt(jobRepos, (repo) => fetchActionJobs(this.client, repo)),
        poolAttempt(orgsDue, (org) => fetchActionRunners(this.client, org))
      ]), jobs = [];
      jobRepos.forEach((repo, i) => {
        let a = jobAnswers[i];
        a !== void 0 && (a.ok ? jobs.push(...a.value) : a.failure.kind === "notFound" || a.failure.kind === "forbidden" ? this.deadRepos.set(repoSlug(repo), repo) : (a.failure.kind === "rateLimited" && (this.failure = a.failure), jobs.push(...[...this.knownJobs.values()].filter((j) => repoSlug(j.repo) === repoSlug(repo)))));
      });
      let runners = this.queue.runners.filter(
        (r) => orgs.includes(r.org) && !orgsDue.includes(r.org)
      ), denied = this.queue.runnerOrgsDenied.filter(
        (o) => orgs.includes(o) && !orgsDue.includes(o)
      );
      for (let [i, org] of orgsDue.entries()) {
        let a = runnerAnswers[i];
        a !== void 0 && (a.ok ? (this.knownArchs.set(org, /* @__PURE__ */ new Set([...this.knownArchs.get(org) ?? [], ...a.value.map(runnerArch)])), await this.recordCounts(org, a.value, now), runners.push(...a.value)) : a.failure.kind === "forbidden" ? denied.push(org) : a.failure.kind === "notFound" && this.runnerOrgsGone.add(org));
      }
      this.queueRepos = liveRepos, await this.reconcile(jobs, now), this.queue = { jobs, runners, runnerOrgsDenied: denied, fetchedAt: now };
    }
    /** Jobs that left the queued/in-progress lists have finished: look each up once for its real timings. */
    async reconcile(current, now) {
      let cur = new Set(current.map((j) => j.id)), gone = vanishedIDs(new Set(this.knownJobs.keys()), cur), ids = [...gone].sort((a, b) => a - b).slice(0, 8), lookedUp = await poolAttempt(ids, async (id) => {
        let old = this.knownJobs.get(id);
        if (old === void 0) return null;
        let json = (await this.client.rest(`repos/${repoSlug(old.repo)}/actions/jobs/${id}`, "reconcile")).json;
        return { id, old, j: asObject(json) };
      });
      for (let a of lookedUp) {
        if (!a.ok || a.value === null || a.value.j === void 0) continue;
        let { id, old, j } = a.value, start = isoOf(j.started_at), end = isoOf(j.completed_at);
        start === void 0 || end === void 0 || await this.history.recordJob({
          id,
          repo: repoSlug(old.repo),
          labels: old.labels,
          workflow: old.workflow,
          queuedAt: old.createdAt,
          startedAt: start,
          completedAt: end,
          ...opt5("runnerName", asString(j.runner_name) ?? old.runnerName),
          ...opt5("jobName", asString(j.name) ?? old.name),
          runID: old.runID,
          ...opt5("headBranch", asString(j.head_branch) ?? old.headBranch),
          ...opt5("conclusion", asString(j.conclusion))
        });
      }
      let currentRuns = new Set(current.map((j) => j.runID)), runIDs = [...new Set(
        [...this.knownJobs.values()].filter((j) => gone.has(j.id) && !currentRuns.has(j.runID)).map((j) => j.runID)
      )].sort((a, b) => a - b).slice(0, 6), ranUp = await poolAttempt(runIDs, async (rid) => {
        let old = [...this.knownJobs.values()].find((j) => j.runID === rid);
        if (old === void 0) return null;
        let json = (await this.client.rest(`repos/${repoSlug(old.repo)}/actions/runs/${rid}`, "reconcile")).json;
        return { rid, old, r: asObject(json) };
      });
      for (let a of ranUp) {
        if (!a.ok || a.value === null || a.value.r === void 0) continue;
        let { rid, old, r } = a.value, start = isoOf(r.run_started_at), end = isoOf(r.updated_at);
        start === void 0 || end === void 0 || await this.history.recordRun({
          id: rid,
          repo: repoSlug(old.repo),
          workflow: old.workflow,
          duration: (end - start) / 1e3,
          success: asString(r.conclusion) === "success"
        });
      }
      this.knownJobs = new Map(current.map((j) => [j.id, j]));
    }
    // MARK: runner history
    /** One row per architecture of the organization, read from the runner list this poll already fetched (no extra request). */
    async recordCounts(org, runners, now) {
      let present = runners.filter((r) => r.online || r.busy), archs = sorted(/* @__PURE__ */ new Set([...this.knownArchs.get(org) ?? [], ...present.map(runnerArch)]));
      for (let arch of archs) {
        let mine = present.filter((r) => runnerArch(r) === arch), key = `${org}|${arch}`, busy = mine.filter((r) => r.busy).length, previous = this.lastCounts.get(key);
        shouldRecord({ ...previous === void 0 ? {} : { previous }, online: mine.length, busy, now }) && (await this.history.recordRunnerCount(org, arch, mine.length, busy, now), this.lastCounts.set(key, { at: now, online: mine.length, busy }));
      }
    }
    /**
     * Fill the spans the app was closed for: finished runs of the watched repos, their jobs fetched once and cached for good.
     * A poll spends at most `BACKFILL_ROUND_CAP` requests and none once the hour is nearly used, so the poll rate never drops for this.
     */
    async backfill(now) {
      let frac = this.client.rateFraction;
      if (this.failure !== void 0 || !(frac === null || frac > 0.3) || this.backfilledAt !== void 0 && (now - this.backfilledAt) / 1e3 < BACKFILL_PACE) return;
      let budget = backfillBudget(this.usedThisHour);
      if (budget <= 0) return;
      this.backfilledAt = now;
      let from = now - DAY2, windows = /* @__PURE__ */ new Map();
      for (let org of sorted(new Set(this.queue.runners.map((r) => r.org)))) {
        let spans = findGaps(
          this.history.runnerCounts(org, from - GAP_THRESHOLD * 1e3).map((c) => c.ts),
          from,
          now
        );
        spans.length > 0 && windows.set(org.toLowerCase(), spans);
      }
      if (windows.size === 0) {
        this.pendingRuns = [];
        return;
      }
      let due = this.queueRepos.filter((r) => {
        if (!windows.has(r.owner.toLowerCase())) return !1;
        let at = this.listedAt.get(repoSlug(r));
        return at === void 0 || (now - at) / 1e3 >= BACKFILL_LIST_AGAIN;
      }), listing = backfillTake(due, Math.max(1, Math.trunc(budget / 2))).now;
      budget -= listing.length;
      let lists = await poolAttempt(listing, async (repo) => {
        let spans = windows.get(repo.owner.toLowerCase()) ?? [], since = spans.length === 0 ? from : Math.min(...spans.map((s) => s.start)) - 3 * 36e5;
        return (await this.client.rest(backfillListPath(repoSlug(repo), since), "backfill")).json;
      }), pending2 = [...this.pendingRuns];
      for (let [i, repo] of listing.entries()) {
        let a = lists[i];
        if (a === void 0) continue;
        if (!a.ok) {
          a.failure.kind === "rateLimited" && (this.failure = { kind: "rateLimited", ...opt5("resetAt", this.client.restRate?.resetAt) });
          continue;
        }
        this.listedAt.set(repoSlug(repo), now);
        let runs = objectsOf(asObject(a.value)?.workflow_runs).flatMap((r) => {
          let id = asInt(r.id), end = isoOf(r.updated_at), start = isoOf(r.run_started_at) ?? isoOf(r.created_at);
          return id === void 0 || end === void 0 || start === void 0 ? [] : backfillOverlaps(start, end, windows.get(repo.owner.toLowerCase()) ?? []) ? [
            {
              repo,
              id,
              workflow: asString(r.name) ?? "",
              branch: asString(r.head_branch) ?? "",
              createdAt: start
            }
          ] : [];
        }), done2 = this.history.backfilledRuns(runs.map((r) => r.id));
        pending2 = [...pending2, ...runs.filter((r) => !done2.has(r.id) && !pending2.some((p) => p.id === r.id))];
      }
      let { now: batch, later } = backfillTake(pending2, budget);
      pending2 = [...later];
      let fetched = await poolAttempt(
        batch,
        async (run) => (await this.client.rest(
          `repos/${repoSlug(run.repo)}/actions/runs/${run.id}/jobs?per_page=100`,
          "backfill"
        )).json
      );
      for (let [i, run] of batch.entries()) {
        let a = fetched[i];
        if (a !== void 0)
          if (a.ok) {
            let jobs = parseActionJobs(
              a.value,
              run.repo,
              { id: run.id, name: run.workflow, head_branch: run.branch },
              !0
            );
            for (let j of jobs)
              !isSelfHosted(j) || j.status !== "completed" || j.startedAt === void 0 || j.completedAt === void 0 || j.runnerName === void 0 || j.runnerName.startsWith("GitHub Actions") || await this.history.recordJob({
                id: j.id,
                repo: repoSlug(run.repo),
                labels: j.labels,
                workflow: run.workflow,
                queuedAt: j.createdAt,
                startedAt: j.startedAt,
                completedAt: j.completedAt,
                runnerName: j.runnerName,
                jobName: j.name,
                runID: run.id,
                headBranch: run.branch,
                ...opt5("conclusion", j.conclusion),
                seenAt: j.completedAt
              });
            await this.history.markBackfilled(run.id, run.createdAt);
          } else a.failure.kind === "notFound" || a.failure.kind === "forbidden" ? await this.history.markBackfilled(run.id, run.createdAt) : (a.failure.kind === "rateLimited" && (this.failure = { kind: "rateLimited", ...opt5("resetAt", this.client.restRate?.resetAt) }), pending2 = [...pending2, run]);
      }
      this.pendingRuns = pending2;
    }
    /** Jobs and runner counts of the last day per organization, as the panel's usage line and the Gantt chart draw them. */
    async refreshRunnerHistories(now) {
      let from = now - DAY2, refused = new Set(this.queue.runnerOrgsDenied), out = /* @__PURE__ */ new Map();
      for (let org of sorted(/* @__PURE__ */ new Set([...this.queue.runners.map((r) => r.org), ...refused]))) {
        let jobs = new Map(
          this.history.ganttJobs(org, from).map((j) => [j.id, j])
        );
        for (let j of this.queue.jobs)
          !isSelfHosted(j) || j.repo.owner.toLowerCase() !== org.toLowerCase() || (j.runnerName ?? "").startsWith("GitHub Actions") || jobs.set(j.id, {
            id: j.id,
            repo: repoSlug(j.repo),
            labels: j.labels,
            workflow: j.workflow,
            jobName: j.name,
            branch: j.headBranch,
            runner: j.runnerName ?? "",
            queuedAt: j.createdAt,
            ...isQueued(j) ? {} : { startedAt: j.startedAt ?? j.createdAt }
          });
        let archs = /* @__PURE__ */ new Set([
          ...this.knownArchs.get(org) ?? [],
          ...[...jobs.values()].map(
            (j) => runnerArch({ id: 0, org, name: "", online: !0, busy: !1, labels: j.labels })
          )
        ]), hidden = sorted(archs).filter((a) => isRunnerArchHidden(this.prefs, org, a));
        out.set(
          org,
          makeRunnerHistory({
            org,
            jobs: [...jobs.values()].sort((a, b) => a.queuedAt - b.queuedAt || a.id - b.id),
            counts: this.history.runnerCounts(org, from - GAP_THRESHOLD * 1e3),
            hiddenArchs: hidden,
            now,
            capacityEstimated: refused.has(org)
          })
        );
      }
      this.runnerHistories = out;
    }
    // MARK: observation
    board() {
      let now = this.ports.clock.now(), sessions = this.load.sessions, ctx = this.contextsFor(trackedSessions(sessions, now)), history = this.history;
      return {
        ...buildBoard({
          now,
          sessions,
          formatUnreadable: this.load.total > 0 && sessions.length === 0,
          cliVersions: sorted(
            new Set(sessions.flatMap((s) => s.cliVersion === void 0 ? [] : [s.cliVersion]))
          ),
          contexts: ctx,
          snapshots: [...this.snapshots.values()],
          trainSnapshots: this.trainSnapshots,
          queue: this.queue,
          ...opt5("githubFailure", this.failure),
          ...opt5("lastGitHubOK", this.lastOK),
          prefs: this.prefs,
          seenFailures: this.seen,
          medianJob: (labels) => history.medianJob(labels, now),
          medianRun: (repo, workflow) => history.medianRun(repo, workflow),
          trains: this.trainConfigs,
          trainData: [...this.trainData.values()]
        }),
        runnerHistory: Object.fromEntries([...this.runnerHistories].sort(([a], [b]) => cmp5(a, b))),
        ...opt5("quota", this.quota() ?? void 0)
      };
    }
    waitState() {
      let now = this.ports.clock.now();
      if (this.mode === "follower" && this.appliedWaitState !== void 0) return this.appliedWaitState;
      let rest = quota(this.client.restRate), graphql = quota(this.client.graphqlRate);
      return {
        version: WAIT_STATE_VERSION,
        updatedAt: now,
        pollInterval: this.nextInterval(),
        runs: this.tracker.runEntries(now),
        prs: this.tracker.prEntries(),
        rate: { ...opt5("rest", rest), ...opt5("graphql", graphql) },
        waits: this.tracker.waitAcks(this.waiters),
        trains: trainStatusRows([...this.trainData.values()], now, this.prefs).map(
          (r) => waitTrainOf(r, this.trainData.get(r.id))
        )
      };
    }
    view() {
      return payload("view", this.viewBody());
    }
    viewBody() {
      let rates = { rest: this.client.restRate, graphql: this.client.graphqlRate };
      return {
        snapshots: [...this.snapshots.entries()].sort(([a], [b]) => cmp5(a, b)).map(([, s]) => s),
        closedPRs: [...this.closedPRs.entries()].sort(([a], [b]) => cmp5(a, b)).map(([, t]) => t),
        trainSnapshots: this.trainSnapshots,
        trainData: [...this.trainData.entries()].sort(([a], [b]) => cmp5(a, b)).map(([, d]) => d),
        discoveredTrains: [...this.discoveredTrains.entries()].sort(([a], [b]) => cmp5(a, b)).flatMap(([, d]) => d.config === void 0 ? [] : [d.config]),
        queue: this.queue,
        knownArchs: Object.fromEntries(
          [...this.knownArchs].sort(([a], [b]) => cmp5(a, b)).map(([k, v]) => [k, sorted(v)])
        ),
        runnerHistories: [...this.runnerHistories.entries()].sort(([a], [b]) => cmp5(a, b)).map(([, h]) => h),
        ...opt5("failure", this.failure),
        ...opt5("lastOK", this.lastOK),
        ...opt5("polledAt", this.polledAt),
        nextInterval: this.nextInterval(),
        waitState: this.waitState(),
        ...opt5("restRate", rates.rest ?? void 0),
        ...opt5("graphqlRate", rates.graphql ?? void 0),
        quotaLow: (this.client.rateFraction ?? 1) <= 0.1,
        ...opt5("quota", this.quota() ?? void 0)
      };
    }
    quota() {
      return this.mode === "follower" ? this.appliedQuota ?? null : quotaOf(this.client.restRate, this.client.graphqlRate, this.usedThisHour);
    }
    usage() {
      let now = this.ports.clock.now(), hour = this.client.usage.hourly(now);
      return {
        graphqlPointsHour: hour.graphqlPoints,
        restCallsHour: hour.restCalls,
        byCategory: this.client.usage.byCategory(now - 36e5, now + 1),
        rest: this.client.restRate,
        graphql: this.client.graphqlRate,
        quotaLow: (this.client.rateFraction ?? 1) <= 0.1,
        ...opt5("hourLine", this.hourLine)
      };
    }
    runnerCatalog() {
      let now = this.ports.clock.now(), sessions = this.tracked(now), watched = this.watchedRepos(sessions, this.contextsFor(sessions)), orgs = /* @__PURE__ */ new Set([...watched.map((r) => r.owner), ...this.knownArchs.keys()]);
      for (let g of this.runnerOrgsGone) orgs.delete(g);
      return sorted(orgs).map((org) => ({ org, archs: sorted(this.knownArchs.get(org) ?? []) }));
    }
    // MARK: relay
    applyView(p) {
      this.applyBody(checked("view", p));
    }
    applyBody(v) {
      let now = this.ports.clock.now();
      this.snapshots = new Map(v.snapshots.map((s) => [snapshotKey(s), s])), this.closedPRs = new Map(v.closedPRs.map((t) => [targetKey(t), t])), this.trainSnapshots = v.trainSnapshots, this.trainData = new Map(v.trainData.map((d) => [d.repo.toLowerCase(), d])), this.discoveredTrains = new Map(
        v.discoveredTrains.map((c) => [c.repo.toLowerCase(), { config: c, at: now }])
      ), this.queue = v.queue, this.knownArchs = new Map(Object.entries(v.knownArchs).map(([k, a]) => [k, new Set(a)])), this.runnerHistories = new Map(v.runnerHistories.map((h) => [h.org, h])), this.failure = v.failure, this.lastOK = v.lastOK, this.polledAt = v.polledAt, this.client.seedRates({ rest: v.restRate ?? null, graphql: v.graphqlRate ?? null }), this.appliedWaitState = v.waitState, this.appliedInterval = v.nextInterval, this.appliedQuota = v.quota;
    }
    exportHandoff() {
      return payload("handoff", this.stateBody());
    }
    stateBody() {
      let now = this.ports.clock.now();
      return {
        view: this.viewBody(),
        trainAskedAt: recordOf(this.trainAskedAt),
        queueAskedAt: recordOf(this.queueAskedAt),
        runnersAskedAt: recordOf(this.runnersAskedAt),
        listedAt: recordOf(this.listedAt),
        ...opt5("waiterPolledAt", this.waiterPolledAt),
        ...opt5("backfilledAt", this.backfilledAt),
        knownJobs: [...this.knownJobs.values()].sort((a, b) => a.id - b.id),
        deadRepos: [...this.deadRepos.entries()].sort(([a], [b]) => cmp5(a, b)).map(([, r]) => r),
        runnerOrgsGone: sorted(this.runnerOrgsGone),
        waiters: this.waiters,
        tracker: trackerToWire(this.tracker.exportState()),
        etagCache: this.client.exportCache(this.etagKeeper(now)),
        notify: this.notify.exportState(),
        notifiedKeys: this.history.notifiedKeys(now, 48 * 36e5),
        // an engine that does not know about the activity passes that on, so the next holder does not take "nothing" for "none"
        ...this.livePlanner.isKnown ? { liveSummary: { ...opt5("track", this.livePlanner.track ?? void 0) } } : {}
      };
    }
    /** Whether a cached path will still be asked for: run-specific paths only while the run is live, other repo paths only for watched repos. */
    etagKeeper(now) {
      let sessions = this.tracked(now), repos = new Set(
        this.watchedRepos(sessions, this.contextsFor(sessions)).map((r) => repoSlug(r).toLowerCase())
      );
      for (let w of this.waiters) {
        let r = waitRepoRef(w);
        r !== null && repos.add(repoSlug(r).toLowerCase());
      }
      let live = this.tracker.livePaths(now);
      return (path) => {
        let p = path.toLowerCase(), m = /^repos\/([^/?]+\/[^/?]+)(\/.*)?$/.exec(p);
        if (m === null) return !0;
        if (!repos.has(m[1])) return !1;
        let rest = m[2] ?? "";
        return /^\/actions\/runs\/\d+/.test(rest) ? live.has(p) : !(/^\/actions\/jobs\/\d+/.test(rest) || rest.startsWith("/actions/runs?") && /[?&](head_sha|created)=/.test(rest));
      };
    }
    importHandoff(p) {
      let s = checked("handoff", p), now = this.ports.clock.now();
      this.applyBody(s.view), this.trainAskedAt = new Map(Object.entries(s.trainAskedAt)), this.queueAskedAt = new Map(Object.entries(s.queueAskedAt)), this.runnersAskedAt = new Map(Object.entries(s.runnersAskedAt)), this.listedAt = new Map(Object.entries(s.listedAt)), this.waiterPolledAt = s.waiterPolledAt, this.backfilledAt = s.backfilledAt, this.knownJobs = new Map(s.knownJobs.map((j) => [j.id, j])), this.deadRepos = new Map(s.deadRepos.map((r) => [repoSlug(r), r])), this.runnerOrgsGone = new Set(s.runnerOrgsGone), this.waiters = s.waiters, this.tracker.importState(trackerFromWire(s.tracker, targetOf)), s.etagCache !== void 0 && this.client.importCache(s.etagCache), s.notify !== void 0 && this.notify.importState(s.notify);
      for (let k of s.notifiedKeys ?? []) this.history.wasNotified(k) || this.history.markNotified(k, now);
      this.livePlanner.restoreHandoff(s.liveSummary), this.appliedWaitState = void 0, this.appliedInterval = void 0, this.appliedQuota = void 0;
    }
    localNotices() {
      return this.localEvents;
    }
    planDeliveries(devices, notifyOn) {
      let events = this.holderEvents;
      return this.holderEvents = [], this.planner.plan({
        events,
        devices,
        notifyOn,
        markedTargets: new Set(this.shared?.markedTargets ?? this.prefs.markedTargets),
        now: this.ports.clock.now()
      });
    }
    planLive(devices, holderId) {
      let now = this.ports.clock.now(), targets = liveTargets(devices, holderId, now);
      if (targets.length === 0) return [];
      let step = this.livePlanner.plan(this.board(), now), byStage = /* @__PURE__ */ new Map();
      for (let d of this.livePlanner.deliveries(step, targets)) {
        let group = byStage.get(d.step.stage) ?? { step: d.step, targets: [] };
        group.targets.push(d.target), byStage.set(d.step.stage, group);
      }
      return [...byStage.values()].map((g) => plannedLive(g.step, g.targets));
    }
    liveTrack() {
      return this.livePlanner.track;
    }
    restoreLiveTrack(t) {
      this.livePlanner.restore(t);
    }
    async markDelivered(eventId) {
      let key = `delivered:${eventId}`;
      return this.history.wasNotified(key) ? !1 : (this.history.markNotified(key, this.ports.clock.now()), await this.history.flush(), !0);
    }
    // MARK: checkpoint
    async checkpoint() {
      let text2 = encodePayload("handoff", this.exportHandoff()), parts = Array.from(
        { length: Math.ceil(text2.length / CHUNK) },
        (_, i) => text2.slice(i * CHUNK, (i + 1) * CHUNK)
      ), old = await this.ports.kv.list(`${CHECKPOINT_KEY}/`);
      await Promise.all(
        parts.map((p, i) => this.ports.kv.put(`${CHECKPOINT_KEY}/${String(i).padStart(4, "0")}`, p))
      ), await Promise.all(
        old.filter((k) => !parts.some((_, i) => k === `${CHECKPOINT_KEY}/${String(i).padStart(4, "0")}`)).map((k) => this.ports.kv.delete(k))
      );
    }
    /** Reads the last checkpoint back, if any (a damaged one is ignored: the engine starts cold, as the Mac app does). */
    async restore() {
      let keys = [...await this.ports.kv.list(`${CHECKPOINT_KEY}/`)].sort();
      if (keys.length === 0) return;
      let parts = await Promise.all(keys.map((k) => this.ports.kv.get(k)));
      if (!parts.some((p) => p === null))
        try {
          this.importHandoff(decodePayload("handoff", parts.join(""))), this.appliedWaitState = void 0, this.appliedInterval = void 0, this.appliedQuota = void 0;
        } catch {
          this.ports.log.log("warn", "checkpoint.unreadable");
        }
    }
  };

  // src/legacyPrefs.ts
  var DEVICE_KEYS = /* @__PURE__ */ new Set([
    "notifyCIFailed",
    "notifyCIDone",
    "notifyRunnerQueue",
    "notifyTrainStall",
    "ciScope",
    "quietStartMinute",
    "quietEndMinute"
  ]);
  function splitLegacyPrefs(raw, timeZone = "UTC") {
    let shared = { ...defaultSharedPrefs() }, device = { ...defaultDevicePrefs(timeZone) };
    for (let [k, v] of Object.entries(raw))
      if (k === "trainRepos")
        shared[k] = (Array.isArray(v) ? v : []).flatMap((c) => normalizeTrainConfig(c) ?? []);
      else if (k === "mutedUntil") {
        let ms = typeof v == "string" ? parseISO(v) : void 0;
        ms != null && (device[k] = ms);
      } else DEVICE_KEYS.has(k) ? device[k] = v : shared[k] = v;
    return { shared, device };
  }

  // src/hostShim.ts
  var UNKNOWN_ZONE = -1e5, byAt = (a, b) => a.at - b.at;
  function installHost(host, g) {
    let pending2 = /* @__PURE__ */ new Map(), kv = /* @__PURE__ */ new Map(), tables = /* @__PURE__ */ new Map(), nextId = 0, wall = 0, engine = null, timeZone = "UTC", rows = (t) => tables.get(t) ?? [], ports = {
      http: {
        send: (req2) => new Promise((resolve, reject) => {
          nextId += 1;
          let id = nextId;
          pending2.set(id, { resolve, reject }), host.httpSend(id, JSON.stringify(req2));
        })
      },
      clock: { now: () => wall, monotonic: () => wall },
      scheduler: { wakeAt: () => {
      } },
      kv: {
        get: (k) => Promise.resolve(kv.get(k) ?? null),
        put: (k, v) => (kv.set(k, v), Promise.resolve()),
        delete: (k) => (kv.delete(k), Promise.resolve()),
        list: (prefix) => Promise.resolve([...kv.keys()].filter((k) => k.startsWith(prefix)).sort())
      },
      series: {
        append: (t, rs) => (tables.set(t, [...rows(t), ...rs]), Promise.resolve()),
        query: (t, q) => Promise.resolve(
          rows(t).filter(
            (r) => r.at >= q.from && (q.to === void 0 || r.at < q.to) && (q.keyPrefix === void 0 || r.key.startsWith(q.keyPrefix))
          ).sort(byAt).slice(0, q.limit ?? Number.MAX_SAFE_INTEGER)
        ),
        has: (t, keys) => {
          let have = new Set(rows(t).map((r) => r.key));
          return Promise.resolve(new Set(keys.filter((k) => have.has(k))));
        },
        purge: (t, before) => (tables.set(
          t,
          rows(t).filter((r) => r.at >= before)
        ), Promise.resolve())
      },
      log: {
        log: (level, event, fields) => host.log(level, event, JSON.stringify(fields ?? {}))
      },
      emit: { emit: () => {
      } },
      tokens: { available: () => Promise.resolve(!0), refresh: () => Promise.resolve(!1) },
      zones: {
        offsetMinutes: (zone, atMs) => {
          let m = host.zoneOffset(zone, atMs);
          return m === UNKNOWN_ZONE ? null : m;
        }
      }
    }, need = () => {
      if (engine === null) throw new Error("engine is not created");
      return engine;
    }, methods = {
      create: async (a) => {
        wall = Number(a.nowMs), timeZone = String(a.timeZone ?? "UTC"), tables.clear(), kv.clear();
        for (let r of a.series ?? [])
          tables.set(r.table, [...rows(r.table), { key: r.key, at: r.at, data: r.data }]);
        return engine = await createEngine(ports, {
          githubAPI: String(a.githubAPI),
          mode: a.mode,
          checkpoint: "none"
        }), {};
      },
      configure: (a) => {
        let e = need();
        return a.prefs !== void 0 && e.setPrefs(splitLegacyPrefs(a.prefs, timeZone)), e.setSources({
          manifests: a.manifest === void 0 ? [] : [decodeSessionManifest(JSON.stringify(a.manifest))]
        }), e.setWaiters(
          (a.waiters ?? []).map(
            (w) => decodeBody("waitRequest", JSON.stringify(w))
          ),
          []
        ), e.setDemand(a.demand === !0), Promise.resolve({});
      },
      importState: (a) => {
        let body = { ...a.state, etagCache: a.etags ?? [] };
        return need().importHandoff(decodePayload("handoff", JSON.stringify({ schema: 1, body }))), Promise.resolve({});
      },
      export: () => Promise.resolve({ state: JSON.parse(encodeBody("handoff", need().exportHandoff().body)) }),
      poll: async (a) => {
        let e = need();
        wall = Number(a.nowMs);
        let r = await e.pollNow(a.scope), view = e.view().body;
        return {
          polled: r.polled,
          events: r.events.map((x) => JSON.parse(encodeBody("event", x))),
          view: JSON.parse(encodeBody("view", view)),
          nextInterval: view.nextInterval,
          usage: e.usage()
        };
      }
    };
    g.__wbResolve = (id, json) => {
      let p = pending2.get(id);
      pending2.delete(id), p?.resolve(JSON.parse(json));
    }, g.__wbReject = (id, json) => {
      let p = pending2.get(id);
      pending2.delete(id), p?.reject(JSON.parse(json));
    }, g.__wbCall = (callId, method, argsJSON) => {
      let run = methods[method];
      if (run === void 0) {
        host.done(callId, !1, JSON.stringify({ name: "Error", message: `unknown method ${method}` }));
        return;
      }
      let args;
      try {
        args = JSON.parse(argsJSON);
      } catch (e) {
        host.done(callId, !1, JSON.stringify({ name: "SyntaxError", message: String(e) }));
        return;
      }
      run(args).then(
        (v) => host.done(callId, !0, JSON.stringify(v)),
        (e) => {
          let err = e;
          host.done(
            callId,
            !1,
            JSON.stringify({
              name: err.name ?? "Error",
              message: err.message ?? String(e),
              stack: err.stack ?? ""
            })
          );
        }
      );
    };
  }

  // src/index.ts
  var ENGINE_VERSION = "0.1.0";
  return __toCommonJS(bundle_entry_exports);
})();
