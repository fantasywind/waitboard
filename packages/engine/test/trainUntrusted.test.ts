import { describe, expect, it } from 'vitest';
import { backfillListPath } from '../src/backfill';
import { GitHubClient, URLSafety } from '../src/github';
import { isValidTrainConfig, makeTrainConfig } from '../src/train';
import { fetchTrain } from '../src/trainFetcher';
import { trainStatusRows } from '../src/trainStatus';
import { defaultPrefs } from '../src/prefs';
import { FakeClock, FakeHttp, FakeTokens, reply, t0 } from './support/fakes';
import { renderStatus } from './support/render';

const hostile = [
  '../../user',
  'a?x=1',
  'a#b',
  'has space',
  'a&b=c',
  '/abs',
  'trail/',
  'a//b',
  '..',
  'a'.repeat(101),
  'x\ny',
];
const client = (http: FakeHttp): GitHubClient =>
  new GitHubClient({ http, tokens: new FakeTokens(), clock: new FakeClock() });

describe('TrainUntrustedNameTests', () => {
  it('testEncodersLeaveNothingThatCanChangeThePath', () => {
    // Swift: TrainUntrustedNameTests.testEncodersLeaveNothingThatCanChangeThePath
    for (const name of hostile) {
      const c = URLSafety.component(name);
      const b = URLSafety.branchPath(name);
      expect(/^[A-Za-z0-9\-._~%]*$/.test(c), `${name} -> ${c}`).toBe(true);
      expect(/[?#& ]/.test(b), `${name} -> ${b}`).toBe(false);
    }
    expect(URLSafety.component('a?x=1')).toBe('a%3Fx%3D1');
    expect(URLSafety.component('a#b')).toBe('a%23b');
    expect(URLSafety.component('has space')).toBe('has%20space');
    expect(URLSafety.branchPath('feat/x y')).toBe('feat/x%20y');
  });

  it('testRequestPathsAreCheckedBeforeSending', async () => {
    // Swift: TrainUntrustedNameTests.testRequestPathsAreCheckedBeforeSending
    for (const bad of [
      'repos/a/b/branches/../../user',
      'repos/a/b/branches/a?x=1#f',
      'repos/a/b/x y',
      'repos//a',
      'repos/a/b/./c',
      'repos/a/b?q=a b',
    ]) {
      expect(URLSafety.isSafeAPIPath(bad), bad).toBe(false);
    }
    expect(URLSafety.isSafeAPIPath('repos/a/b/contents/.github/merge-train.json')).toBe(true);
    expect(URLSafety.isSafeAPIPath('repos/a/b/pulls?state=open&base=main&per_page=100&page=1')).toBe(true);
    expect(URLSafety.isSafeAPIPath(backfillListPath('a/b', t0))).toBe(true);
    const http = new FakeHttp();
    await expect(client(http).rest('repos/a/b/branches/../../user')).rejects.toBeDefined();
    expect(http.requests.length, 'nothing was sent').toBe(0);
  });

  it('testConfigWithOddNamesIsInvalidAndNothingIsRequested', async () => {
    // Swift: TrainUntrustedNameTests.testConfigWithOddNamesIsInvalidAndNothingIsRequested
    for (const name of hostile) {
      expect(isValidTrainConfig(makeTrainConfig('a/b', { base: name })), `base ${name}`).toBe(false);
      expect(isValidTrainConfig(makeTrainConfig('a/b', { deployBranch: name })), `deploy ${name}`).toBe(
        false,
      );
    }
    expect(isValidTrainConfig(makeTrainConfig('a/b', { trainBranchPrefix: '../x' }))).toBe(false);
    expect(
      isValidTrainConfig(
        makeTrainConfig('a/b', {
          base: 'release/1.2',
          trainBranchPrefix: 'train/',
          deployBranch: 'deploy-prod',
        }),
      ),
    ).toBe(true);
    expect(isValidTrainConfig(makeTrainConfig('a/b'))).toBe(true);
    const http = new FakeHttp();
    const r = await fetchTrain(
      client(http),
      makeTrainConfig('a/b', { deployBranch: '../../user' }),
      undefined,
      t0,
    );
    if (!r.ok) throw new Error('expected data');
    expect(http.requests.length).toBe(0);
    expect(r.data.configInvalid === true && !r.data.readable).toBe(true);
    const row = trainStatusRows([r.data], t0, defaultPrefs())[0];
    expect(row?.unreadable).toBe(true);
    expect(renderStatus(row?.status ?? [])).toBe('Invalid merge train settings in .github/merge-train.json');
  });

  it('testAnEncodedBranchNeverEscapesItsSegment', async () => {
    // Swift: TrainUntrustedNameTests.testAnEncodedBranchNeverEscapesItsSegment
    const http = new FakeHttp().queue(reply(200, '[]'), reply(404, '{}'), reply(200, '[]'));
    const r = await fetchTrain(
      client(http),
      makeTrainConfig('a/b', { deployBranch: 'rel_1.2/prod' }),
      undefined,
      t0,
    );
    expect(r.ok).toBe(true);
    expect(http.paths[1]?.split('?')[0]).toBe('/repos/a/b/branches/rel_1.2/prod');
  });
});
