/**
 * A fake GitHub API that plays one of the engine's golden scenarios (packages/engine/test/golden/scenarios/*.json): the routes of the
 * current round answer, the round is chosen by the test. Used in-process by the Workers tests (miniflare `outboundService`) and as a
 * standalone server by the cloud-agent end-to-end run (`tsx test/support/scenario-github.ts <port> [scenario]`).
 *   POST /__round/<n>   choose the round whose routes answer
 *   GET  /__log         the requests seen, one `METHOD path token` per line
 * Every answer carries the rate-limit headers the engine reads. The scenarios use the made-up repository Acme/Widget.
 */
import { readFileSync } from 'node:fs';
import { createServer } from 'node:http';
import { fileURLToPath } from 'node:url';

export interface Route {
  readonly url: string;
  readonly body?: string;
  readonly status?: number;
  readonly headers?: Readonly<Record<string, string>>;
  readonly json?: unknown;
}
export interface Round {
  readonly routes: readonly Route[];
}
export interface Scenario {
  readonly name: string;
  readonly rounds: readonly Round[];
}

export const loadScenario = (name: string): Scenario =>
  JSON.parse(
    readFileSync(
      fileURLToPath(
        new URL(`../../../packages/engine/test/golden/scenarios/${name}.json`, import.meta.url).href,
      ),
      'utf8',
    ),
  ) as Scenario;

export interface FakeReply {
  readonly status: number;
  readonly headers: Readonly<Record<string, string>>;
  readonly body: string;
}

export class ScenarioGithub {
  round = 0;
  readonly log: string[] = [];

  constructor(private readonly scenario: Scenario) {}

  respond(method: string, url: string, body: string, authorization: string): FakeReply {
    const path = url.replace(/^[a-z]+:\/\/[^/]+/, '');
    const json = (status: number, v: unknown): FakeReply => ({
      status,
      headers: { 'content-type': 'application/json' },
      body: JSON.stringify(v),
    });
    if (path.startsWith('/__round/')) {
      this.round = Number(path.slice('/__round/'.length));
      return json(200, { round: this.round });
    }
    if (path === '/__log') return { status: 200, headers: {}, body: this.log.join('\n') };
    this.log.push(`${method} ${path} ${authorization.replace(/^bearer /i, '') || '-'}`);
    const routes = this.scenario.rounds[Math.min(this.round, this.scenario.rounds.length - 1)]?.routes ?? [];
    const hit = routes.find((r) => url.includes(r.url) && (r.body === undefined || body.includes(r.body)));
    return {
      status: hit?.status ?? (hit === undefined ? 404 : 200),
      headers: {
        'content-type': 'application/json',
        ...Object.fromEntries(Object.entries(hit?.headers ?? {}).map(([k, v]) => [k.toLowerCase(), v])),
      },
      body: hit === undefined ? '{}' : hit.json === undefined ? '' : JSON.stringify(hit.json),
    };
  }
}

/** A web `Request` to an answer, for `outboundService`. */
export const serve =
  (gh: ScenarioGithub) =>
  async (request: Request): Promise<Response> => {
    const r = gh.respond(
      request.method,
      request.url,
      request.method === 'GET' ? '' : await request.text(),
      request.headers.get('authorization') ?? '',
    );
    return new Response(r.status === 304 ? null : r.body, { status: r.status, headers: r.headers });
  };

if (process.argv[1] !== undefined && fileURLToPath(import.meta.url) === process.argv[1]) {
  const port = Number(process.argv[2] ?? 9912);
  const gh = new ScenarioGithub(loadScenario(process.argv[3] ?? 'ci-failure'));
  createServer((req, res) => {
    const chunks: Buffer[] = [];
    req.on('data', (c: Buffer) => chunks.push(c));
    req.on('end', () => {
      const r = gh.respond(
        req.method ?? 'GET',
        `http://127.0.0.1:${port}${req.url ?? '/'}`,
        Buffer.concat(chunks).toString('utf8'),
        req.headers.authorization ?? '',
      );
      res.writeHead(r.status, r.headers);
      res.end(r.status === 304 ? undefined : r.body);
    });
  }).listen(port, '127.0.0.1', () => console.log(`${Date.now()} scenario github on ${port}`));
}
