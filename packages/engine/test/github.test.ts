import { expect, test } from 'vitest';
import { GitHubClient, PollPolicy } from '../src/github';
import type { GitHubFailure } from '../src/github';
import {
  branchTarget,
  buildCheckQuery,
  checkDuration,
  failedChecks,
  mapRunStatus,
  parseCheckData,
  prTarget,
  targetKey,
  unfinishedChecks,
} from '../src/checkQuery';
import { attempt } from '../src/util';
import { repoA } from './support/builders';
import { FakeClock, FakeHttp, FakeTokens, reply, t0 } from './support/fakes';

const makeClient = (http: FakeHttp, tokens: FakeTokens = new FakeTokens()): GitHubClient =>
  new GitHubClient({ http, tokens, clock: new FakeClock() });

/** The failure a call ends with, or null when it succeeded. */
async function failureOf<R>(body: () => Promise<R>): Promise<GitHubFailure | null> {
  const result = await attempt(body);
  return result.ok ? null : result.failure;
}

// Swift: GitHubTests.testETagReturnsCachedBodyOn304AndIsNotCounted
test('testETagReturnsCachedBodyOn304AndIsNotCounted', async () => {
  const http = new FakeHttp().queue(reply(200, '{"a":1}', { etag: 'W/"1"' }), reply(304, ''));
  const clock = new FakeClock();
  const gh = new GitHubClient({ http, tokens: new FakeTokens(), clock });
  const first = await gh.rest('repos/a/b/actions/runs');
  expect(first.notModified).toBe(false);
  const second = await gh.rest('repos/a/b/actions/runs');
  expect(second.notModified).toBe(true);
  expect((second.json as Record<string, number>)['a']).toBe(1);
  expect(http.header(1, 'If-None-Match')).toBe('W/"1"');
  expect(gh.usage.hourly(clock.now()).restCalls, 'a 304 does not count against quota').toBe(1);
});

// Swift: GitHubTests.testGraphQLRecordsCostAndRateHeaders
test('testGraphQLRecordsCostAndRateHeaders', async () => {
  const http = new FakeHttp().queue(
    reply(200, '{"data":{"rateLimit":{"cost":3,"remaining":4990}}}', {
      'x-ratelimit-limit': '5000',
      'x-ratelimit-remaining': '4990',
      'x-ratelimit-resource': 'graphql',
      'x-ratelimit-reset': '1800003600',
    }),
  );
  const clock = new FakeClock();
  const gh = new GitHubClient({ http, tokens: new FakeTokens(), clock });
  await gh.graphql('query { x }');
  expect(gh.usage.hourly(clock.now()).graphqlPoints).toBe(3);
  expect(gh.graphqlRate?.remaining).toBe(4990);
  expect(gh.rateFraction ?? 0).toBeCloseTo(0.998, 3);
});

// Swift: GitHubTests.testNoTokenMeansNotLoggedIn
test('testNoTokenMeansNotLoggedIn', async () => {
  const http = new FakeHttp();
  const gh = makeClient(http, new FakeTokens(false));
  expect(await failureOf(() => gh.graphql('query { x }'))).toEqual({ kind: 'notLoggedIn' });
  expect(http.requests, 'nothing is sent without a token').toEqual([]);
});

// Swift: GitHubTests.testUnauthorizedRefreshesTokenOnce
// The Swift test also asserts the retried request carries "bearer tok2"; Authorization is the host's job now, so the
// assertion is that the engine refreshed exactly once and marked both requests auth:'github'.
test('testUnauthorizedRefreshesTokenOnce', async () => {
  const http = new FakeHttp().queue(reply(401, '{}'), reply(200, '{"data":{}}'));
  const tokens = new FakeTokens();
  const gh = makeClient(http, tokens);
  await gh.graphql('query { x }');
  expect(tokens.refreshCalls).toBe(1);
  expect(http.requests).toHaveLength(2);
  expect(http.requests.map((r) => r.auth)).toEqual(['github', 'github']);
  expect(http.header(1, 'Authorization')).toBeUndefined();
});

// Swift: GitHubTests.testRateLimitedAndForbidden
test('testRateLimitedAndForbidden', async () => {
  const http = new FakeHttp().queue(
    reply(403, '{}', { 'x-ratelimit-remaining': '0', 'x-ratelimit-reset': '1800003600' }),
    reply(403, '{}'),
  );
  const gh = makeClient(http);
  expect(await failureOf(() => gh.rest('a'))).toEqual({ kind: 'rateLimited', resetAt: 1_800_003_600_000 });
  expect(await failureOf(() => gh.rest('b'))).toEqual({ kind: 'forbidden' });
});

// MARK: polling policy

// Swift: GitHubTests.testPollIntervals
test('testPollIntervals', () => {
  const interval = PollPolicy.interval;
  expect(interval({ active: true, rateFraction: 0.9, usedThisHour: 0 })).toBe(15);
  expect(interval({ active: false, rateFraction: 0.9, usedThisHour: 0 })).toBe(60);
  expect(
    interval({ active: true, rateFraction: 0.1, usedThisHour: 0 }),
    '10% left slows everything to 5 minutes',
  ).toBe(300);
  expect(
    interval({ active: true, rateFraction: 0.5, usedThisHour: 700 }),
    'own budget of 700/hour exceeded',
  ).toBe(300);
  expect(
    interval({ active: true, rateFraction: null, usedThisHour: 0, activeSeconds: 30, idleSeconds: 120 }),
  ).toBe(30);
});

// Swift: GitHubTests.testHourlyBudgetStaysUnderTarget
test('testHourlyBudgetStaysUnderTarget', () => {
  // spec: GraphQL every 15 s while active = 240/h; REST per repo 60 s with 304s free; fully active worst case with 3 repos
  const graphql = 3600 / 15;
  const rest = 3 * (3600 / 60) * 2;
  expect(graphql + rest).toBeLessThan(700);
});

// Not ported here (their Swift subjects belong to other modules): GitHubTests.testBuildQueryEscapesAndAliases,
// testParseSnapshot, testConclusionMapping (CheckQuery -> checkQuery.test.ts).

// Swift: GitHubTests.testBuildQueryEscapesAndAliases
test('testBuildQueryEscapesAndAliases', () => {
  const q = buildCheckQuery([prTarget(repoA, 5), branchTarget(repoA, 'feat/"x"')]);
  expect(q).toContain('t0: repository(owner: "Acme", name: "Widget") { pullRequest(number: 5)');
  expect(q).toContain('t1:');
  expect(q).toContain('refs/heads/feat/\\"x\\"');
  expect(q).toContain('rateLimit');
});

// Swift: GitHubTests.testParseSnapshot
test('testParseSnapshot', () => {
  const data =
    JSON.parse(`{"t0":{"pullRequest":{"title":"T","url":"https://github.com/Acme/Widget/pull/5","state":"OPEN","isDraft":false,"headRefName":"feat",
    "labels":{"nodes":[{"name":"merge-train"}]},
    "comments":{"nodes":[{"body":"🚂 hi","createdAt":"2026-12-02T10:00:00Z"}]},
    "commits":{"nodes":[{"commit":{"oid":"abc","messageHeadline":"m","committedDate":"2026-12-02T09:00:00Z",
      "statusCheckRollup":{"state":"PENDING","contexts":{"nodes":[
        {"__typename":"CheckRun","name":"build","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-12-02T09:01:00Z","completedAt":"2026-12-02T09:04:08Z","detailsUrl":"u","checkSuite":{"workflowRun":{"url":"r","workflow":{"name":"CI"}}}},
        {"__typename":"CheckRun","name":"test","status":"QUEUED","conclusion":null,"startedAt":null,"completedAt":null},
        {"__typename":"CheckRun","name":"e2e","status":"COMPLETED","conclusion":"TIMED_OUT"},
        {"__typename":"StatusContext","context":"ext","state":"PENDING"}]}}}}]}}},
   "t1":{"ref":null}}`) as Record<string, unknown>;
  const out = parseCheckData(data, [prTarget(repoA, 5), branchTarget(repoA, 'gone')], t0);
  expect(out.size, 'a deleted branch yields no snapshot').toBe(1);
  const s = out.get(targetKey(prTarget(repoA, 5)));
  expect(s?.labels).toEqual(['merge-train']);
  expect(s?.comments[0]?.body).toBe('🚂 hi');
  expect(s?.checks.map((c) => c.status)).toEqual(['pass', 'queue', 'fail', 'run']);
  expect(s?.checks[0] === undefined ? undefined : checkDuration(s.checks[0])).toBe(188);
  expect(s?.checks[0]?.workflow).toBe('CI');
  expect(s === undefined ? [] : failedChecks(s).map((c) => c.name)).toEqual(['e2e']);
  expect(s === undefined ? 0 : unfinishedChecks(s).length).toBe(2);
});

// Swift: GitHubTests.testConclusionMapping
test('testConclusionMapping', () => {
  expect(mapRunStatus('COMPLETED', 'SKIPPED')).toBe('pass');
  expect(mapRunStatus('COMPLETED', 'CANCELLED')).toBe('cancelled');
  expect(mapRunStatus('COMPLETED', 'FAILURE')).toBe('fail');
  expect(mapRunStatus('WAITING', undefined)).toBe('queue');
  expect(mapRunStatus('IN_PROGRESS', undefined)).toBe('run');
});
