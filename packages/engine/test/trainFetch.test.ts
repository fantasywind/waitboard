import { describe, expect, it } from 'vitest';
import { GitHubClient } from '../src/github';
import { makeTrainConfig, parseTrainConfig, normalizeTrainConfig } from '../src/train';
import type { TrainConfig } from '../src/train';
import { fetchTrain, isTrainDue } from '../src/trainFetcher';
import type { TrainData } from '../src/trainData';
import { parseISO } from '../src/util';
import { trainData as data } from './support/builders';
import { FakeClock, FakeHttp, FakeTokens, reply, t0 } from './support/fakes';
import type { Scripted } from './support/fakes';

const config = makeTrainConfig('Acme/Widget');

function pull(
  n: number,
  o: {
    title: string;
    ref: string;
    repo?: string;
    labels?: readonly string[];
    user?: string;
    body?: string;
    updated?: string;
  },
): string {
  const l = (o.labels ?? []).map((x) => `{"name":"${x}"}`).join(',');
  const b = (o.body ?? '').replace(/\n/g, '\\n').replace(/"/g, '\\"');
  return `{"number":${n},"title":"${o.title}","html_url":"https://github.com/Acme/Widget/pull/${n}","user":{"login":"${o.user ?? 'dev'}"},"updated_at":"${o.updated ?? '2027-01-15T07:50:00Z'}","labels":[${l}],"body":"${b}","head":{"ref":"${o.ref}","sha":"sha${n}","repo":{"full_name":"${o.repo ?? 'Acme/Widget'}"}}}`;
}

async function fetchWith(
  replies: readonly Scripted[],
  o: { previous?: TrainData; config?: TrainConfig; integrators?: readonly string[] } = {},
): Promise<{ data: TrainData | undefined; urls: readonly string[] }> {
  const http = new FakeHttp().queue(...replies);
  const gh = new GitHubClient({ http, tokens: new FakeTokens(), clock: new FakeClock() });
  const r = await fetchTrain(gh, o.config ?? config, o.previous, t0, o.integrators);
  return {
    data: r.ok ? r.data : undefined,
    urls: http.requests.map((q) => q.url.replace('https://api.github.com/', '')),
  };
}

describe('TrainFetchTests', () => {
  it('testReadsTrainPassengersCIReleaseAndDriver', async () => {
    // Swift: TrainFetchTests.testReadsTrainPassengersCIReleaseAndDriver
    const meta =
      'Merge train\n- #101\n\n<!-- merge-train-meta\n{"base":"main","members":[{"number":101,"sha":"a"},{"number":102,"sha":"b"}]}\n-->';
    const pulls =
      '[' +
      [
        pull(120, { title: 'train: #101 #102', ref: 'train/20270115', user: 'bot', body: meta }),
        pull(101, { title: 'feat: a', ref: 'feat-a', labels: ['merge-train'] }),
        pull(102, { title: 'feat: b', ref: 'feat-b', labels: ['merge-train', 'other'] }),
        pull(103, { title: 'fix: c', ref: 'fix-c', labels: ['train-failed'] }),
        pull(104, { title: 'docs: d', ref: 'docs-d' }),
        pull(105, { title: 'train: lookalike', ref: 'train/evil', repo: 'mallory/Widget', user: 'mallory' }),
      ].join(',') +
      ']';
    const checks =
      '{"check_runs":[{"status":"completed","conclusion":"success","completed_at":"2027-01-15T07:40:00Z"},{"status":"in_progress","conclusion":null},{"status":"completed","conclusion":"skipped","completed_at":"2027-01-15T07:41:00Z"}]}';
    const comments =
      '[{"body":"ok thanks","created_at":"2027-01-15T07:59:00Z","user":{"login":"human"}},{"body":"🚂 Boarded merge train #120","created_at":"2027-01-15T07:30:00Z","user":{"login":"bot"}}]';
    const branch = '{"commit":{"commit":{"committer":{"date":"2027-01-14T14:20:00Z"}}}}';
    const { data: d, urls } = await fetchWith([
      reply(200, pulls),
      reply(200, checks),
      reply(200, comments),
      reply(200, branch),
    ]);
    expect(d?.train?.number).toBe(120);
    expect(d?.train?.members).toEqual([101, 102]);
    expect(d?.driver).toBe('bot');
    expect(d?.passengers.map((p) => p.number)).toEqual([101, 102]);
    expect(d?.removed.map((p) => p.number)).toEqual([103]);
    expect(
      d?.passengers.map((p) => p.author),
      "the author is the PR's user.login",
    ).toEqual(['dev', 'dev']);
    expect(d?.removed.map((p) => p.author)).toEqual(['dev']);
    expect(d?.ci).toEqual({ done: 2, total: 3, failed: 0 });
    expect(d?.lastComment, 'the newest comment that starts with the train emoji').toBe(
      parseISO('2027-01-15T07:30:00Z'),
    );
    expect(d?.lastRelease).toBe(parseISO('2027-01-14T14:20:00Z'));
    expect(d?.releaseIsDeploy).toBe(true);
    expect(urls[0]).toBe('repos/Acme/Widget/pulls?state=open&base=main&per_page=100&page=1');
    expect(urls[1]).toBe('repos/Acme/Widget/commits/sha120/check-runs?per_page=100');
    expect(urls[3]).toBe('repos/Acme/Widget/branches/staging');
    expect(urls.length).toBe(4);
  });

  it('testOnlyATrustedAuthorsTrainCommentNamesTheDriver', async () => {
    // Swift: TrainFetchTests.testAStrangersTrainCommentNamesNoDriverAndIsNoActivity
    const read = async (user: string): Promise<TrainData | undefined> =>
      (
        await fetchWith([
          reply(200, '[' + pull(101, { title: 'a', ref: 'a', labels: ['merge-train'] }) + ']'),
          reply(
            200,
            `[{"body":"🚂 Boarded merge train #1","created_at":"2027-01-15T07:59:00Z","user":{"login":"${user}"}}]`,
          ),
          reply(200, '{"commit":{"commit":{"committer":{"date":"2027-01-14T14:20:00Z"}}}}'),
        ])
      ).data;
    const d = await read('mallory');
    expect(d?.driver).toBeUndefined();
    expect(d?.commentAuthor).toBeUndefined();
    expect(d?.lastComment).toBeUndefined();
  });

  const commentedBy = async (
    user: string,
    o: { previous?: TrainData; integrators?: readonly string[] },
  ): Promise<TrainData | undefined> =>
    (
      await fetchWith(
        [
          reply(200, '[' + pull(101, { title: 'a', ref: 'a', labels: ['merge-train'] }) + ']'),
          reply(
            200,
            `[{"body":"🚂 Boarded merge train #1","created_at":"2027-01-15T07:59:00Z","user":{"login":"${user}"}}]`,
          ),
          reply(200, '{"commit":{"commit":{"committer":{"date":"2027-01-14T14:20:00Z"}}}}'),
        ],
        o,
      )
    ).data;

  it('testAnIntegratorsCommentNamesTheDriver', async () => {
    // Swift: TrainFetchTests.testAnIntegratorsCommentNamesTheDriver
    const d = await commentedBy('Train-Bot', { integrators: ['train-bot'] });
    expect(d?.driver).toBe('Train-Bot');
    expect(d?.lastComment).toBe(parseISO('2027-01-15T07:59:00Z'));
  });

  it('testTheAuthorOfTheTrainThatJustClosedStaysTheDriver', async () => {
    // Swift: TrainFetchTests.testTheAuthorOfTheTrainThatJustClosedStaysTheDriver
    const previous: TrainData = {
      ...data(),
      train: { number: 9, title: 'train: 9', url: 'u', author: 'train-bot', headSha: 's', members: [] },
    };
    const d = await commentedBy('train-bot', { previous });
    expect(d?.driver).toBe('train-bot');
    expect(d?.lastComment).toBe(parseISO('2027-01-15T07:59:00Z'));
  });

  it('testNoDeployBranchUsesTheLatestClosedTrainPR', async () => {
    // Swift: TrainFetchTests.testNoDeployBranchUsesTheLatestClosedTrainPR
    const closed =
      '[' +
      [
        pull(110, { title: 'fix', ref: 'fix' }),
        pull(118, { title: 'train: #90', ref: 'train/1', user: 'bot' }).replace(
          '"updated_at"',
          '"closed_at":"2027-01-15T06:00:00Z","updated_at"',
        ),
      ].join(',') +
      ']';
    const { deployBranch: _drop, ...rest } = config;
    const { data: d, urls } = await fetchWith(
      [
        reply(200, '[' + pull(101, { title: 'a', ref: 'a', labels: ['merge-train'] }) + ']'),
        reply(200, '[]'),
        reply(200, closed),
      ],
      { config: rest },
    );
    expect(d?.lastRelease).toBe(parseISO('2027-01-15T06:00:00Z'));
    expect(d?.releaseIsDeploy).toBe(false);
    expect(d?.driver, 'without a train PR the driver is the author of the last train').toBe('bot');
    expect(urls[2]).toContain('state=closed');
  });

  it('testAMissingDeployBranchFallsBackToClosedTrains', async () => {
    // Swift: TrainFetchTests.testAMissingDeployBranchFallsBackToClosedTrains
    const { data: d, urls } = await fetchWith([reply(200, '[]'), reply(404, '{}'), reply(200, '[]')]);
    expect(d).toBeDefined();
    expect(urls.length).toBe(3);
    expect(urls[1]).toContain('branches/staging');
    expect(urls[2]).toContain('state=closed');
  });

  it('testNoAccessIsAnUnreadableRowNotAnError', async () => {
    // Swift: TrainFetchTests.testNoAccessIsAnUnreadableRowNotAnError
    expect((await fetchWith([reply(404, '{}')])).data?.readable).toBe(false);
    expect((await fetchWith([reply(403, '{}')])).data?.readable).toBe(false);
  });

  it('testOtherFailuresKeepWhatWasKnown', async () => {
    // Swift: TrainFetchTests.testOtherFailuresKeepWhatWasKnown
    expect(
      (await fetchWith([reply(500, '{}')])).data,
      'a server error is a failure for the engine to ignore, not a row',
    ).toBeUndefined();
  });

  it('testIdleRepoAsksOnlyForPullsAndDeployBranch', async () => {
    // Swift: TrainFetchTests.testIdleRepoAsksOnlyForPullsAndDeployBranch
    const { urls } = await fetchWith([
      reply(200, '[]'),
      reply(200, '{"commit":{"commit":{"committer":{"date":"2027-01-14T14:20:00Z"}}}}'),
    ]);
    expect(urls.length, 'no train and nobody waiting: no check or comment lookups').toBe(2);
  });

  it('testPollingPace', () => {
    // Swift: TrainFetchTests.testPollingPace
    expect(isTrainDue(undefined, undefined, t0)).toBe(true);
    const quiet = data();
    expect(isTrainDue(quiet, t0 - 60_000, t0), 'nothing going on: every 5 minutes').toBe(false);
    expect(isTrainDue(quiet, t0 - 300_000, t0)).toBe(true);
    const busy = data({ passengers: [101] });
    expect(isTrainDue(busy, t0 - 60_000, t0), 'someone waits: every minute').toBe(true);
    expect(isTrainDue(busy, t0 - 30_000, t0)).toBe(false);
  });

  it('testConfigReadsBaseBranchPrefixAndDeploy', () => {
    // Swift: TrainFetchTests.testConfigReadsBaseBranchPrefixAndDeploy
    const c = parseTrainConfig(
      '{"base":"develop","trainBranchPrefix":"tr/","deploy":{"branch":"prod"}}',
      'a/b',
    );
    expect([c?.base, c?.trainBranchPrefix, c?.deployBranch ?? '']).toEqual(['develop', 'tr/', 'prod']);
    expect(parseTrainConfig('{"deploy":null}', 'a/b')?.deployBranch).toBeUndefined();
    expect(parseTrainConfig('{}', 'a/b')?.deployBranch).toBe('staging');
    const old = normalizeTrainConfig({
      repo: 'a/b',
      memberLabel: 'x',
      failedLabel: 'y',
      trainTitlePrefix: 't:',
    });
    expect([old?.base, old?.trainBranchPrefix, old?.deployBranch ?? '']).toEqual([
      'main',
      'train/',
      'staging',
    ]);
  });
});
