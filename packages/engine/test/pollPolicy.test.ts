import { expect, test } from 'vitest';
import { GitHubClient, PollPolicy } from '../src/github';
import { dueQueueRepos } from '../src/actions';
import { repoSlug } from '../src/repo';
import { repoA } from './support/builders';
import { FakeClock, FakeHttp, FakeTokens, reply, t0 } from './support/fakes';

// Swift: PollPolicyTests.testAccountQuotaSlowsPolling
test('testAccountQuotaSlowsPolling', () => {
  const interval = PollPolicy.interval;
  expect(interval({ active: true, rateFraction: 0.5, usedThisHour: 0 })).toBe(15);
  expect(
    interval({ active: true, rateFraction: 0.39, usedThisHour: 0 }),
    'below 40% left: active polls every minute',
  ).toBe(60);
  expect(interval({ active: false, rateFraction: 0.39, usedThisHour: 0 })).toBe(60);
  expect(
    interval({ active: false, rateFraction: 0.39, usedThisHour: 0, idleSeconds: 120 }),
    "never faster than the user's own setting",
  ).toBe(120);
  expect(interval({ active: true, rateFraction: 0.09, usedThisHour: 0 }), 'below 10%: five minutes').toBe(
    300,
  );
  expect(interval({ active: true, rateFraction: null, usedThisHour: 0 })).toBe(15);
});

// Swift: PollPolicyTests.testRateFractionTakesTheLowerQuota
test('testRateFractionTakesTheLowerQuota', async () => {
  const http = new FakeHttp().queue(
    reply(200, '{}', {
      'x-ratelimit-limit': '5000',
      'x-ratelimit-remaining': '4000',
      'x-ratelimit-resource': 'core',
    }),
    reply(200, '{"data":{}}', {
      'x-ratelimit-limit': '5000',
      'x-ratelimit-remaining': '1000',
      'x-ratelimit-resource': 'graphql',
    }),
  );
  const gh = new GitHubClient({ http, tokens: new FakeTokens(), clock: new FakeClock() });
  await gh.rest('x');
  await gh.graphql('query { x }');
  expect(gh.rateFraction ?? 1).toBeCloseTo(0.2, 3);
  expect(PollPolicy.interval({ active: true, rateFraction: gh.rateFraction, usedThisHour: 0 })).toBe(60);
});

// Not ported here: PollPolicyTests.testQuietReposAreAskedAboutTheirQueueEveryFiveMinutes (QueuePacing is in Actions.swift -> actions.test.ts).

// Swift: PollPolicyTests.testQuietReposAreAskedAboutTheirQueueEveryFiveMinutes
test('testQuietReposAreAskedAboutTheirQueueEveryFiveMinutes', () => {
  const other = { owner: 'Acme', name: 'Other' };
  const asked = new Map([
    ['Acme/Widget', t0 - 60_000],
    ['Acme/Other', t0 - 60_000],
  ]);
  const due = (
    hot: readonly string[],
    now: number,
    lastAsked: ReadonlyMap<string, number> = asked,
  ): readonly string[] => dueQueueRepos([repoA, other], new Set(hot), lastAsked, now).map(repoSlug);
  expect(due([], t0), 'asked a minute ago, nothing running').toEqual([]);
  expect(due(['acme/widget'], t0), 'something is running in one: every round').toEqual(['Acme/Widget']);
  expect(due([], t0 + 241_000)).toEqual(['Acme/Widget', 'Acme/Other']);
  expect(dueQueueRepos([repoA], new Set(), new Map(), t0).map(repoSlug), 'never asked yet').toEqual([
    'Acme/Widget',
  ]);
});
