/**
 * A fake GitHub API for the relay end-to-end run (scripts/relay-e2e.sh).
 *   tsx test/fake-github.ts <port>
 * Serves one workflow run (e2e/demo run 777) that stays in_progress until `POST /__complete`, answers GraphQL with an
 * the check state of two pull requests (e2e/demo#12 and #13, which finish on `POST /__complete-pr`) and an empty document for anything else, and logs `<token> <METHOD> <path>` per request, so the run can tell which device polled.
 */
import { createServer, type IncomingMessage } from 'node:http';

const port = Number(process.argv[2] ?? 9911);
let complete = false;
let prDone = false;
const stamp = '2026-12-05T00:00:00Z';

const run = (): Record<string, unknown> => ({
  id: 777,
  name: 'ci',
  head_sha: 'a'.repeat(40),
  head_branch: 'main',
  event: 'push',
  status: complete ? 'completed' : 'in_progress',
  conclusion: complete ? 'success' : null,
  html_url: 'https://github.com/e2e/demo/actions/runs/777',
  created_at: stamp,
  updated_at: complete ? new Date().toISOString() : stamp,
  pull_requests: [],
});

/** `t0: repository(owner: "e2e", name: "demo") { pullRequest(number: 12) ...`: one answer per alias, only for the two pull requests this fake knows. */
const graphql = (query: string): unknown => {
  const data: Record<string, unknown> = {};
  const alias = /(t\d+): repository\(owner: "e2e", name: "demo"\) \{ pullRequest\(number: (\d+)\)/g;
  for (const m of query.matchAll(alias)) {
    const [, key, n] = m;
    if (key === undefined || (n !== '12' && n !== '13')) continue;
    data[key] = {
      pullRequest: {
        title: `fake pull request ${n}`,
        url: `https://github.com/e2e/demo/pull/${n}`,
        state: 'OPEN',
        isDraft: false,
        headRefName: `feat-${n}`,
        labels: { nodes: [] },
        comments: { nodes: [] },
        commits: {
          nodes: [
            {
              commit: {
                oid: 'b'.repeat(40),
                messageHeadline: 'fake commit',
                committedDate: stamp,
                statusCheckRollup: {
                  state: prDone ? 'SUCCESS' : 'PENDING',
                  contexts: {
                    nodes: [
                      {
                        __typename: 'CheckRun',
                        name: 'ci',
                        status: prDone ? 'COMPLETED' : 'IN_PROGRESS',
                        conclusion: prDone ? 'SUCCESS' : null,
                        startedAt: stamp,
                        completedAt: prDone ? new Date().toISOString() : null,
                        detailsUrl: `https://github.com/e2e/demo/runs/${n}`,
                      },
                    ],
                  },
                },
              },
            },
          ],
        },
      },
    };
  }
  return {
    data: {
      ...data,
      rateLimit: {
        cost: 1,
        remaining: 4900,
        limit: 5000,
        resetAt: new Date(Date.now() + 3_000_000).toISOString(),
      },
    },
  };
};

const readBody = (req: IncomingMessage): Promise<string> =>
  new Promise((resolve) => {
    const chunks: Buffer[] = [];
    req.on('data', (c: Buffer) => chunks.push(c));
    req.on('end', () => resolve(Buffer.concat(chunks).toString('utf8')));
  });

createServer((req, res) => {
  const path = req.url ?? '/';
  const token = (req.headers.authorization ?? '').replace(/^bearer /i, '') || '-';
  const send = (status: number, body: unknown): void => {
    res.writeHead(status, {
      'content-type': 'application/json',
      'x-ratelimit-limit': '5000',
      'x-ratelimit-remaining': '4900',
      'x-ratelimit-reset': String(Math.floor(Date.now() / 1000) + 3000),
    });
    res.end(JSON.stringify(body));
  };
  if (path === '/__complete') {
    complete = true;
    console.log(`${Date.now()} control complete`);
    return send(200, {});
  }
  console.log(`${Date.now()} ${token} ${req.method} ${path}`);
  if (path === '/__complete-pr') {
    prDone = true;
    console.log(`${Date.now()} control complete-pr`);
    return send(200, {});
  }
  if (path === '/graphql') {
    void readBody(req).then((body) => {
      let query = '';
      try {
        query = String((JSON.parse(body) as { query?: unknown }).query ?? '');
      } catch {
        // an empty answer below
      }
      const prs = [...query.matchAll(/pullRequest\(number: (\d+)\)/g)].map((m) => m[1]);
      if (prs.length > 0) console.log(`${Date.now()} graphql-pr ${token} ${prs.join(',')}`);
      send(200, query.includes('pullRequest(number:') ? graphql(query) : { data: {} });
    });
    return;
  }
  if (path.startsWith('/repos/e2e/demo/actions/runs/777')) return send(200, run());
  if (path.startsWith('/repos/e2e/demo/actions/runs')) return send(200, { workflow_runs: [run()] });
  return send(404, { message: 'Not Found' });
}).listen(port, '127.0.0.1', () => console.log(`${Date.now()} fake github on ${port}`));
