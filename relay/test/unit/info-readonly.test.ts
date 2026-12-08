import { describe, expect, it } from 'vitest';
import { DEFAULT_CONFIG } from '../../src/core/ports';
import type { Sql, SqlValue } from '../../src/core/ports';
import { RelayCore } from '../../src/core/relay';
import { createApp } from '../../src/http/app';
import { openNodeSqlite } from '../contract/harness';
import { SETUP_SECRET } from '../support/types';

/** An anonymous `GET /v1/info` must not open a write transaction or settle timers, and a burst of them must not reach the core every time. */
function build(): {
  core: RelayCore;
  app: ReturnType<typeof createApp>;
  stats: { tx: number; writes: number };
  clock: { t: number };
} {
  const inner = openNodeSqlite();
  const stats = { tx: 0, writes: 0 };
  const sql: Sql = {
    all: (q, ...p: SqlValue[]) => inner.all(q, ...p),
    run: (q, ...p: SqlValue[]) => {
      stats.writes++;
      return inner.run(q, ...p);
    },
    tx: (fn) => {
      stats.tx++;
      return inner.tx(fn);
    },
  };
  const clock = { t: 1_800_000_000_000 };
  const core = new RelayCore({
    sql,
    clock: { now: () => clock.t },
    scheduler: { setNextWake: () => undefined },
    fanout: { send: () => false, broadcast: () => undefined, close: () => undefined },
    push: { send: () => Promise.resolve('ok') },
    agent: {
      start: () => Promise.resolve(),
      stop: () => Promise.resolve(),
      state: () => Promise.resolve('off'),
    },
    background: { run: () => undefined },
    config: { ...DEFAULT_CONFIG, setupSecret: SETUP_SECRET },
  });
  core.init();
  return { core, app: createApp(core), stats, clock };
}

describe('GET /v1/info', () => {
  it('is read-only: no transaction and no write', () => {
    const { core, stats } = build();
    const before = { ...stats };
    core.info();
    core.info();
    expect(stats).toEqual(before);
  });

  it('is answered from a cached body for a few seconds and then asks the core again', async () => {
    const { app, core, clock } = build();
    let calls = 0;
    const real = core.info.bind(core);
    core.info = (): Record<string, unknown> => {
      calls++;
      return real();
    };
    for (let i = 0; i < 50; i++) expect((await app.request('/v1/info')).status).toBe(200);
    expect(calls).toBe(1);
    clock.t += 5001;
    await app.request('/v1/info');
    expect(calls).toBe(2);
  });
});
