import { describe, expect, it } from 'vitest';
import { loadManifests, makeSessionManifest, mergeSources } from '../src/watch';
import type { SessionManifest } from '../src/watch';
import { makeSession, repoA } from './support/builders';
import { t0 } from './support/fakes';

const manifest = (sessions: ReturnType<typeof makeSession>[], at = t0): SessionManifest =>
  makeSessionManifest({
    sessions,
    contexts: Object.fromEntries(
      sessions.map((s) => [s.id, { repo: repoA, branch: 'feat', isWorktree: false }]),
    ),
    formatUnreadable: false,
    total: sessions.length,
    updatedAt: at,
  });

describe('WatchSourceTests', () => {
  it('testManifestSourceDropsCwdUnionsAndIgnoresOldManifests', () => {
    // Swift: WatchSourceTests.testManifestSourceDropsCwdUnionsAndIgnoresOldManifests
    const a = manifest([makeSession('a')]);
    const b = manifest([makeSession('b'), makeSession('a', { name: 'older', updated: t0 - 100_000 })]);
    const old = manifest([makeSession('c')], t0 - 8 * 86400_000);
    const { load, contexts } = loadManifests([a, b, old], t0);
    expect(load.sessions.map((s) => s.id)).toEqual(['a', 'b']);
    expect(load.sessions.find((s) => s.id === 'a')?.name, 'the newer entry of a duplicated id wins').toBe(
      'Widget work',
    );
    expect(
      load.sessions.every((s) => s.cwd === ''),
      'cwd never leaves the Mac',
    ).toBe(true);
    expect(Object.keys(contexts).sort()).toEqual(['a', 'b']);
  });

  it('testUnionKeepsTheLocalSessionAndAddsTheOthers', () => {
    // Swift: WatchSourceTests.testUnionKeepsTheLocalSessionAndAddsTheOthers
    const merged = mergeSources(
      {
        local: { load: { sessions: [], total: 0, failures: 0 }, contexts: {} },
        manifests: [manifest([makeSession('x')])],
      },
      t0,
    );
    expect(merged.load.sessions.map((s) => s.id)).toEqual(['x']);
    expect(merged.contexts['x']?.repo).toEqual(repoA);
    const mine = makeSession('x', { name: 'mine' });
    const both = mergeSources(
      {
        local: {
          load: { sessions: [mine], total: 1, failures: 0 },
          contexts: { x: { repo: repoA, branch: 'local', isWorktree: false } },
        },
        manifests: [manifest([makeSession('x')])],
      },
      t0,
    );
    expect(both.load.sessions.map((s) => s.name)).toEqual(['mine']);
    expect(both.contexts['x']?.branch, 'the local context wins').toBe('local');
  });

  it('testEngineUsesTheSourceItIsGiven', () => {
    // Swift: WatchSourceTests.testEngineUsesTheSourceItIsGiven (engine half: engine.test.ts)
    const merged = mergeSources({ manifests: [manifest([makeSession('m', { prs: [4] })])] }, t0);
    expect(Object.keys(merged.contexts).length).toBe(1);
    expect(merged.load.total).toBe(1);
  });
});
