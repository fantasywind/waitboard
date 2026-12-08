import { DatabaseSync } from 'node:sqlite';
import { createApp } from '../../src/http/app';
import { DEFAULT_CONFIG } from '../../src/core/ports';
import type {
  AgentControl,
  ApnsPush,
  Fanout,
  PushResult,
  PushSender,
  RelayConfig,
  Scheduler,
  ServerMessage,
  Sql,
  SqlValue,
} from '../../src/core/ports';
import { RelayCore } from '../../src/core/relay';
import { openSqlite } from '../../src/node/sqlite';
import type { Harness } from '../support/types';
import { SETUP_SECRET } from '../support/types';

class FakeClock {
  constructor(public t: number) {}
  now(): number {
    return this.t;
  }
}

class ManualScheduler implements Scheduler {
  at: number | null = null;
  setNextWake(atMs: number | null): void {
    this.at = atMs;
  }
}

class RecordingFanout implements Fanout {
  readonly log = new Map<string, ServerMessage[]>();
  readonly open = new Set<string>();
  readonly closed: { id: string; code: number }[] = [];
  send(id: string, msg: ServerMessage): boolean {
    if (!this.open.has(id)) return false;
    const l = this.log.get(id) ?? [];
    l.push(msg);
    this.log.set(id, l);
    return true;
  }
  broadcast(msg: ServerMessage, filter?: (id: string) => boolean): void {
    for (const id of this.open) if (!filter || filter(id)) this.send(id, msg);
  }
  close(id: string, code: number): void {
    this.closed.push({ id, code });
    this.open.delete(id);
  }
}

/** node:sqlite adapter: the second SQL engine for the contract run (better-sqlite3 is the first). */
export function openNodeSqlite(): Sql {
  const db = new DatabaseSync(':memory:');
  let depth = 0;
  const norm = (v: SqlValue): string | number | null | Uint8Array => v;
  return {
    all: <T>(sql: string, ...p: SqlValue[]): T[] => db.prepare(sql).all(...p.map(norm)) as T[],
    run: (sql, ...p) => ({ changes: Number(db.prepare(sql).run(...p.map(norm)).changes) }),
    tx: <T>(fn: () => T): T => {
      const sp = `sp${depth++}`;
      db.exec(`SAVEPOINT ${sp}`);
      try {
        const r = fn();
        db.exec(`RELEASE ${sp}`);
        return r;
      } catch (e) {
        db.exec(`ROLLBACK TO ${sp}`);
        db.exec(`RELEASE ${sp}`);
        throw e;
      } finally {
        depth--;
      }
    },
  };
}

export type SqlEngine = 'better-sqlite3' | 'node:sqlite';

export interface NodeHarnessOptions {
  engine: SqlEngine;
  config?: Partial<RelayConfig>;
}

export function nodeHarness(opts: NodeHarnessOptions): Harness {
  const clock = new FakeClock(1_800_000_000_000);
  const scheduler = new ManualScheduler();
  const fanout = new RecordingFanout();
  const hooks = { agentStarts: 0, agentStops: 0, pushes: [] as ApnsPush[] };
  const handle =
    opts.engine === 'better-sqlite3'
      ? openSqlite(':memory:')
      : { sql: openNodeSqlite(), close: (): void => undefined };
  const push: PushSender = {
    send: (p): Promise<PushResult> => {
      hooks.pushes.push(p);
      return Promise.resolve('ok');
    },
  };
  const agent: AgentControl = {
    start: () => {
      hooks.agentStarts++;
      return Promise.resolve();
    },
    stop: () => {
      hooks.agentStops++;
      return Promise.resolve();
    },
    state: () => Promise.resolve('off'),
  };
  const pending: Promise<unknown>[] = [];
  const build = (): { core: RelayCore; app: ReturnType<typeof createApp> } => {
    const c = new RelayCore({
      sql: handle.sql,
      clock,
      scheduler,
      fanout,
      push,
      agent,
      background: { run: (p) => void pending.push(p.catch(() => undefined)) },
      config: { ...DEFAULT_CONFIG, setupSecret: SETUP_SECRET, rateLimitPerMinute: 100_000, ...opts.config },
    });
    c.init();
    return { core: c, app: createApp(c) };
  };
  let current = build();
  const settleBackground = async (): Promise<void> => {
    await Promise.all(pending.splice(0));
  };
  return {
    fetch: async (req) => {
      // the x-test-peer header stands in for the TCP peer address so tests can act as different clients
      const peer = req.headers.get('x-test-peer');
      const res = await current.app.fetch(req, peer ? { incoming: { socket: { remoteAddress: peer } } } : {});
      await settleBackground();
      return res;
    },
    now: () => clock.t,
    advance: async (ms) => {
      clock.t += ms;
      // A real timer fires at its due time; stepping reproduces that without losing intermediate wakes.
      let guard = 0;
      while (scheduler.at !== null && scheduler.at <= clock.t && guard++ < 50) {
        current.core.onWake();
      }
      await settleBackground();
    },
    messages: (id) => fanout.log.get(id) ?? [],
    connect: (sim) => {
      fanout.open.add(sim.deviceId);
      return Promise.resolve();
    },
    hooks,
    restart: () => {
      current = build();
      return Promise.resolve();
    },
    close: () => {
      handle.close();
      return Promise.resolve();
    },
  };
}
