import { describe, expect, it } from 'vitest';
import { DEFAULT_CONFIG, INLINE_BACKGROUND, NOOP_AGENT, NOOP_PUSH } from '../../src/core/ports';
import type { RelayCore } from '../../src/core/relay';
import { RelayCore as Core } from '../../src/core/relay';
import type { AuthHead } from '../../src/core/relay';
import { createApp } from '../../src/http/app';
import { openSqlite } from '../../src/node/sqlite';
import { Sim, errCode, wrapBytes } from '../support/sim';
import { SETUP_SECRET } from '../support/types';

const NOW = 1_800_000_000_000;

function world(): { core: RelayCore; target: { now(): number; fetch(r: Request): Promise<Response> } } {
  const core = new Core({
    sql: openSqlite(':memory:').sql,
    clock: { now: () => NOW },
    scheduler: { setNextWake: () => undefined },
    fanout: { send: () => false, broadcast: () => undefined, close: () => undefined },
    push: NOOP_PUSH,
    agent: NOOP_AGENT,
    background: INLINE_BACKGROUND,
    config: { ...DEFAULT_CONFIG, setupSecret: SETUP_SECRET, rateLimitPerMinute: 100_000 },
  });
  core.init();
  const app = createApp(core);
  return { core, target: { now: () => NOW, fetch: (r) => Promise.resolve(app.fetch(r, {})) } };
}

const headOf = (req: Request): AuthHead => ({
  method: req.method,
  path: new URL(req.url).pathname + new URL(req.url).search,
  header: (n) => req.headers.get(n),
  ip: null,
});

describe('revocation racing authentication', () => {
  it('a device revoked while its request body is read and its signature verified is refused (401 revoked)', async () => {
    const { core, target } = world();
    const mac = await Sim.create(target, 'mac');
    const setup = await mac.setup(SETUP_SECRET);
    const phone = await Sim.create(target, 'ios');
    await mac.pair(phone, setup.body.relayId as string);
    const macRow = await core.authenticateEmpty(headOf(await mac.build('GET', '/v1/devices')));

    const attempt = core.authenticate(headOf(await phone.build('GET', '/v1/devices')), () => {
      // the revocation commits between the cheap checks and the end of the signature verification
      core.revoke(macRow, phone.deviceId, {
        vault: { epoch: 2, wraps: [{ deviceId: mac.deviceId, wrap: wrapBytes() }] },
      });
      return Promise.resolve(new Uint8Array());
    });
    await expect(attempt).rejects.toMatchObject({ code: 'revoked', status: 401 });
    expect(errCode(await phone.get('/v1/devices'))).toBe('revoked');
    expect(core.isActive(phone.deviceId)).toBe(false);
    expect(core.isActive(mac.deviceId)).toBe(true);
  });

  it('two requests that reuse one nonce concurrently cannot both succeed', async () => {
    const { target } = world();
    const mac = await Sim.create(target, 'mac');
    expect((await mac.setup(SETUP_SECRET)).status).toBe(201);
    const a = await mac.build('GET', '/v1/devices', undefined, { nonce: 'shared-nonce-0001' });
    const b = await mac.build('GET', '/v1/devices', undefined, { nonce: 'shared-nonce-0001' });
    const statuses = (await Promise.all([target.fetch(a), target.fetch(b)])).map((r) => r.status).sort();
    expect(statuses).toEqual([200, 401]);
  });
});
