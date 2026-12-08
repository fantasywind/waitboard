/**
 * The cloud agent taking over, against a running `wrangler dev --local` (see ../scripts/cloud-e2e.sh, which starts everything):
 *   tsx scripts/cloud-e2e.ts <relayUrl> <setupSecret> <fakeGithubUrl> <persistDir>
 * Real crypto, real clocks, nothing deployed. An owner ("Mac") and a second device ("phone") join; the owner enables the cloud agent and goes
 * to sleep; the relay starts the CloudAgent Durable Object, which enrolls itself, takes the lease and polls the fake GitHub (a golden scenario);
 * the failing check becomes an event the phone opens. Then the agent is disabled and its storage must be empty and it must stop polling.
 * The agent's storage is checked on disk (`persistDir`): the GitHub token is nowhere in it.
 */
import { existsSync, readdirSync, readFileSync, statSync } from 'node:fs';
import { join } from 'node:path';
import { DatabaseSync } from 'node:sqlite';
import type { HttpReply, HttpRequest } from '@waitboard/relay-crypto';
import { ownerWorld } from '../test/support/cloud-owner';

const [relayUrl, setupSecret, githubUrl, persistDir] = process.argv.slice(2);
if (!relayUrl || !setupSecret || !githubUrl || !persistDir) {
  console.error('usage: tsx scripts/cloud-e2e.ts <relayUrl> <setupSecret> <fakeGithubUrl> <persistDir>');
  process.exit(2);
}
const relay: string = relayUrl;
const secret: string = setupSecret;
const gh: string = githubUrl;
const dir: string = persistDir;

let failures = 0;
const check = (name: string, ok: boolean, detail?: unknown): void => {
  console.log(`${ok ? 'PASS' : 'FAIL'}  ${name}${ok ? '' : `  ${JSON.stringify(detail)}`}`);
  if (!ok) failures++;
};
const sleep = (ms: number): Promise<void> => new Promise((r) => setTimeout(r, ms));
const waitFor = async <T>(
  what: string,
  seconds: number,
  probe: () => Promise<T | null>,
): Promise<T | null> => {
  const end = Date.now() + seconds * 1000;
  for (;;) {
    const v = await probe();
    if (v !== null) return v;
    if (Date.now() > end) {
      console.log(`      gave up waiting for ${what} after ${seconds}s`);
      return null;
    }
    await sleep(1000);
  }
};

const transport = async (req: HttpRequest): Promise<HttpReply> => {
  const res = await fetch(req.url, {
    method: req.method,
    headers: { ...req.headers },
    ...(req.body === null ? {} : { body: req.body }),
  });
  return {
    status: res.status,
    headers: Object.fromEntries([...res.headers].map(([k, v]) => [k.toLowerCase(), v])),
    body: new Uint8Array(await res.arrayBuffer()),
  };
};

const ghLog = async (): Promise<string[]> => {
  const t = await (await fetch(`${gh}/__log`)).text();
  return t === '' ? [] : t.split('\n');
};

const files = (root: string): string[] =>
  !existsSync(root)
    ? []
    : readdirSync(root).flatMap((n) => {
        const p = join(root, n);
        return statSync(p).isDirectory() ? files(p) : [p];
      });

/** Rows left in the CloudAgent's own tables, read from the SQLite files wrangler persists. */
const agentRows = (): { file: string; table: string; rows: number }[] =>
  files(dir)
    .filter((f) => f.endsWith('.sqlite'))
    .flatMap((f) => {
      try {
        const db = new DatabaseSync(f, { readOnly: true });
        const tables = (
          db.prepare("SELECT name FROM sqlite_master WHERE type = 'table'").all() as { name: string }[]
        ).map((t) => t.name);
        const out = tables.includes('ca_sealed')
          ? tables
              .filter((t) => ['ca_sealed', 'ca_state', 'kv'].includes(t))
              .map((t) => ({
                file: f,
                table: t,
                rows: Number((db.prepare(`SELECT COUNT(*) AS n FROM ${t}`).get() as { n: number }).n),
              }))
          : [];
        db.close();
        return out;
      } catch {
        return [];
      }
    });

async function main(): Promise<void> {
  const token = 'github_pat_e2e_secret_value_0123456789';
  const w = await ownerWorld({ base: relay, transport, now: () => Date.now(), setupSecret: secret });
  check('owner set the relay up', w.relayId.length > 0);
  await w.publishSessions();
  const phone = await w.joinPhone();
  check('a second device joined by pairing', phone.identity.deviceId !== w.owner.identity.deviceId);
  const { agent, bundle } = await w.enableCloudAgent(token);
  check('cloud agent enabled (bundle sealed by the relay)', JSON.parse(bundle).githubToken === token);
  const status = async (): Promise<Record<string, unknown>> =>
    JSON.parse(
      new TextDecoder().decode((await w.owner.client.send('GET', '/v1/agent/cloud')).body),
    ) as Record<string, unknown>;
  check('before the Mac sleeps the agent is off', (await status()).state === 'off', await status());

  console.log('--- the Mac sleeps; the relay starts the cloud agent after 5 s');
  const slept = Date.now();
  await w.macSleeps();
  const started = await waitFor('the cloud agent to start', 60, async () => {
    const s = await status();
    return s.state === 'starting' || s.state === 'running' ? s : null;
  });
  check(
    `the relay started the CloudAgent (${Math.round((Date.now() - slept) / 1000)} s after the Mac slept)`,
    started !== null,
    started,
  );

  const holder = await waitFor('the cloud agent to hold the lease', 90, async () => {
    const r = await w.owner.client.postStatus({
      eligible: false,
      score: 0,
      tier: 'human',
      viewing: false,
      protocol: 1,
      schema: 1,
    });
    return r.lease.holder === agent.deviceId ? r : null;
  });
  check('the cloud agent enrolled itself and holds the lease', holder !== null, holder);
  check('the agent reports running', (await status()).state === 'running', await status());

  console.log('--- the PR check fails on GitHub');
  await fetch(`${gh}/__round/2`, { method: 'POST' });
  const event = await waitFor('the phone to read an event', 90, async () => {
    const got = (await w.eventsFor(phone)).find((e) => e.event['kind'] === 'ciFailed');
    return got ?? null;
  });
  check('the second device opened a ciFailed event posted by the cloud agent', event !== null);
  check(
    'exactly one event was posted for it',
    (await w.rawEvents()).length === 1,
    (await w.rawEvents()).length,
  );
  const log = await ghLog();
  check(
    'GitHub saw the agent token on every request (attached by the host)',
    log.length > 0 && log.every((l) => l.endsWith(token)),
    log.slice(0, 3),
  );

  console.log('--- what is on disk');
  const rows = agentRows();
  check(
    'the CloudAgent keeps its enrollment in storage',
    rows.some((r) => r.table === 'ca_sealed' && r.rows >= 4),
    rows,
  );
  const leaked = files(dir).filter((f) => readFileSync(f).includes(Buffer.from(token)));
  check('the GitHub token is in no persisted file (sealed)', leaked.length === 0, leaked);
  const leakedKey = files(dir).filter((f) =>
    readFileSync(f).includes(Buffer.from(Buffer.from(agent.signKey).toString('base64url'))),
  );
  check('the agent private key is in no persisted file', leakedKey.length === 0, leakedKey);

  console.log('--- disable: the owner removes the cloud agent');
  const disable = await w.owner.client.send('DELETE', '/v1/agent/cloud', {
    body: await w.rotation(agent.deviceId),
  });
  check('disable accepted', disable.status === 204, disable.status);
  await sleep(3000);
  const after = await ghLog();
  await sleep(25_000);
  const later = await ghLog();
  check('the agent stopped polling GitHub (no alarm left)', later.length === after.length, [
    after.length,
    later.length,
  ]);
  const left = agentRows().filter((r) => r.rows > 0);
  check('the CloudAgent storage is empty', left.length === 0, left);
  const s = await status();
  check('the relay reports it disabled', s.enabled === false && s.state === 'off', s);
}

main()
  .catch((e: unknown) => {
    console.log(`FAIL  unexpected error: ${e instanceof Error ? `${e.name}: ${e.message}` : String(e)}`);
    failures++;
  })
  .finally(() => {
    console.log(failures === 0 ? 'ALL PASSED' : `${failures} FAILED`);
    process.exit(failures === 0 ? 0 : 1);
  });
