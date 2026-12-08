// The glue a JavaScriptCore host loads after the bundle (DESIGN 4.2): ports built from a few native functions that take and return JSON
// strings and integers, plus one entry point, `__wbCall`, whose Promise settles through `host.done`. Shadow mode drives it (DESIGN 7).
import { createEngine } from './engine';
import type { Engine } from './engine';
import type { EngineMode } from './watch';
import { splitLegacyPrefs } from './legacyPrefs';
import type { HostPorts, HttpRequest, HttpResponse, SeriesRow, SeriesTable } from './ports';
import type { TrackerScope } from './runTracker';
import { decodeBody, decodePayload, decodeSessionManifest, encodeBody } from './wire/v1';

/** What the host provides. Everything crosses as JSON text or an integer. */
export interface NativeHost {
  /** Starts a request; the answer comes back through `__wbResolve(id, responseJSON)` or `__wbReject(id, failureJSON)`. */
  httpSend(id: number, requestJSON: string): void;
  log(level: string, event: string, fieldsJSON: string): void;
  /** Minutes east of UTC, or `UNKNOWN_ZONE`. */
  zoneOffset(zone: string, atMs: number): number;
  /** Settles a `__wbCall`. */
  done(callId: number, ok: boolean, json: string): void;
}

export const UNKNOWN_ZONE = -100_000;

interface Pending {
  readonly resolve: (r: HttpResponse) => void;
  readonly reject: (e: unknown) => void;
}

interface Globals {
  __wbResolve?: (id: number, json: string) => void;
  __wbReject?: (id: number, json: string) => void;
  __wbCall?: (callId: number, method: string, argsJSON: string) => void;
}

const byAt = (a: SeriesRow, b: SeriesRow): number => a.at - b.at;

export function installHost(host: NativeHost, g: Globals): void {
  const pending = new Map<number, Pending>();
  const kv = new Map<string, string>();
  const tables = new Map<SeriesTable, SeriesRow[]>();
  let nextId = 0;
  let wall = 0;
  let engine: Engine | null = null;
  let timeZone = 'UTC';

  const rows = (t: SeriesTable): SeriesRow[] => tables.get(t) ?? [];
  const ports: HostPorts = {
    http: {
      send: (req: HttpRequest): Promise<HttpResponse> =>
        new Promise<HttpResponse>((resolve, reject) => {
          nextId += 1;
          const id = nextId;
          pending.set(id, { resolve, reject });
          host.httpSend(id, JSON.stringify(req));
        }),
    },
    clock: { now: () => wall, monotonic: () => wall },
    scheduler: { wakeAt: () => undefined },
    kv: {
      get: (k) => Promise.resolve(kv.get(k) ?? null),
      put: (k, v) => {
        kv.set(k, v);
        return Promise.resolve();
      },
      delete: (k) => {
        kv.delete(k);
        return Promise.resolve();
      },
      list: (prefix) => Promise.resolve([...kv.keys()].filter((k) => k.startsWith(prefix)).sort()),
    },
    series: {
      append: (t, rs) => {
        tables.set(t, [...rows(t), ...rs]);
        return Promise.resolve();
      },
      query: (t, q) =>
        Promise.resolve(
          rows(t)
            .filter(
              (r) =>
                r.at >= q.from &&
                (q.to === undefined || r.at < q.to) &&
                (q.keyPrefix === undefined || r.key.startsWith(q.keyPrefix)),
            )
            .sort(byAt)
            .slice(0, q.limit ?? Number.MAX_SAFE_INTEGER),
        ),
      has: (t, keys) => {
        const have = new Set(rows(t).map((r) => r.key));
        return Promise.resolve(new Set(keys.filter((k) => have.has(k))));
      },
      purge: (t, before) => {
        tables.set(
          t,
          rows(t).filter((r) => r.at >= before),
        );
        return Promise.resolve();
      },
    },
    log: {
      log: (level, event, fields) => host.log(level, event, JSON.stringify(fields ?? {})),
    },
    emit: { emit: () => undefined },
    tokens: { available: () => Promise.resolve(true), refresh: () => Promise.resolve(false) },
    zones: {
      offsetMinutes: (zone, atMs) => {
        const m = host.zoneOffset(zone, atMs);
        return m === UNKNOWN_ZONE ? null : m;
      },
    },
  };

  const need = (): Engine => {
    if (engine === null) throw new Error('engine is not created');
    return engine;
  };

  const methods: Readonly<Record<string, (a: Record<string, unknown>) => Promise<unknown>>> = {
    create: async (a) => {
      wall = Number(a['nowMs']);
      timeZone = String(a['timeZone'] ?? 'UTC');
      tables.clear();
      kv.clear();
      for (const r of (a['series'] as readonly (SeriesRow & { table: SeriesTable })[] | undefined) ?? [])
        tables.set(r.table, [...rows(r.table), { key: r.key, at: r.at, data: r.data }]);
      engine = await createEngine(ports, {
        githubAPI: String(a['githubAPI']),
        mode: a['mode'] as EngineMode,
        checkpoint: 'none',
      });
      return {};
    },
    configure: (a) => {
      const e = need();
      if (a['prefs'] !== undefined)
        e.setPrefs(splitLegacyPrefs(a['prefs'] as Record<string, unknown>, timeZone));
      e.setSources({
        manifests: a['manifest'] === undefined ? [] : [decodeSessionManifest(JSON.stringify(a['manifest']))],
      });
      e.setWaiters(
        ((a['waiters'] as readonly unknown[] | undefined) ?? []).map((w) =>
          decodeBody('waitRequest', JSON.stringify(w)),
        ),
        [],
      );
      e.setDemand(a['demand'] === true);
      return Promise.resolve({});
    },
    importState: (a) => {
      const body = { ...(a['state'] as Record<string, unknown>), etagCache: a['etags'] ?? [] };
      need().importHandoff(decodePayload('handoff', JSON.stringify({ schema: 1, body })));
      return Promise.resolve({});
    },
    export: () =>
      Promise.resolve({ state: JSON.parse(encodeBody('handoff', need().exportHandoff().body)) as unknown }),
    poll: async (a) => {
      const e = need();
      wall = Number(a['nowMs']);
      const r = await e.pollNow(a['scope'] as TrackerScope);
      const view = e.view().body;
      return {
        polled: r.polled,
        events: r.events.map((x) => JSON.parse(encodeBody('event', x)) as unknown),
        view: JSON.parse(encodeBody('view', view)) as unknown,
        nextInterval: view.nextInterval,
        usage: e.usage(),
      };
    },
  };

  g.__wbResolve = (id, json) => {
    const p = pending.get(id);
    pending.delete(id);
    p?.resolve(JSON.parse(json) as HttpResponse);
  };
  g.__wbReject = (id, json) => {
    const p = pending.get(id);
    pending.delete(id);
    p?.reject(JSON.parse(json) as unknown);
  };
  g.__wbCall = (callId, method, argsJSON) => {
    const run = methods[method];
    if (run === undefined) {
      host.done(callId, false, JSON.stringify({ name: 'Error', message: `unknown method ${method}` }));
      return;
    }
    let args: Record<string, unknown>;
    try {
      args = JSON.parse(argsJSON) as Record<string, unknown>;
    } catch (e) {
      host.done(callId, false, JSON.stringify({ name: 'SyntaxError', message: String(e) }));
      return;
    }
    run(args).then(
      (v) => host.done(callId, true, JSON.stringify(v)),
      (e: unknown) => {
        const err = e as { name?: string; message?: string; stack?: string };
        host.done(
          callId,
          false,
          JSON.stringify({
            name: err.name ?? 'Error',
            message: err.message ?? String(e),
            stack: err.stack ?? '',
          }),
        );
      },
    );
  };
}
