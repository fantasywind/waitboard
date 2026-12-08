// Shared preferences (relay 8.5, type 6): what a device accepts from the relay. The same cases are read by Swift (`SharedPrefsTests`).
import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import { describe, expect, it } from 'vitest';
import {
  SHARED_PREF_KEYS,
  changedSharedPrefs,
  defaultSharedPrefs,
  overlaySharedPrefs,
  sanitizeSharedPrefs,
} from '../src/prefs';
import type { SharedPrefs } from '../src/prefs';
import { decodePayload, encodePayload, payload } from '../src/wire/v1';

interface Case {
  readonly name: string;
  readonly input: unknown;
  readonly expected: 'base' | Partial<SharedPrefs>;
}
const fixture = JSON.parse(readFileSync(join(__dirname, 'wire/shared-prefs-cases.json'), 'utf8')) as {
  readonly base: SharedPrefs;
  readonly cases: readonly Case[];
};

describe('sanitizeSharedPrefs', () => {
  for (const c of fixture.cases) {
    it(c.name, () => {
      const expected = c.expected === 'base' ? fixture.base : { ...fixture.base, ...c.expected };
      expect(sanitizeSharedPrefs(c.input, fixture.base)).toEqual(expected);
    });
  }

  it('refuses lists above the limit and long strings', () => {
    const many = Array.from({ length: 501 }, (_, i) => `acme/r${i}`);
    expect(sanitizeSharedPrefs({ extraRepos: many }, fixture.base).extraRepos).toEqual(
      fixture.base.extraRepos,
    );
    expect(sanitizeSharedPrefs({ extraRepos: many.slice(0, 500) }, fixture.base).extraRepos).toHaveLength(
      500,
    );
    const long = `acme/${'x'.repeat(101)}`;
    expect(sanitizeSharedPrefs({ extraRepos: [long] }, fixture.base).extraRepos).toEqual(
      fixture.base.extraRepos,
    );
  });

  it('never throws on hostile input', () => {
    for (const v of [null, 1, 'x', [], { extraRepos: null, trainRepos: [null, 3], markedTargets: [{}] }]) {
      expect(() => sanitizeSharedPrefs(v, fixture.base)).not.toThrow();
    }
  });
});

describe('overlay and diff', () => {
  const base = defaultSharedPrefs();

  it('reports exactly the fields that differ', () => {
    expect(changedSharedPrefs(base, base)).toEqual([]);
    expect(changedSharedPrefs(base, { ...base, markedTargets: ['acme/widget#1'], historyDays: 7 })).toEqual([
      'historyDays',
      'markedTargets',
    ]);
  });

  it('does not see a change in the order of a list that is a set by meaning', () => {
    const a = {
      ...base,
      markedTargets: ['acme/widget#1', 'acme/widget#2'],
      extraRepos: ['acme/a', 'acme/b'],
    };
    const b = { ...a, markedTargets: ['acme/widget#2', 'acme/widget#1'] };
    expect(changedSharedPrefs(a, b)).toEqual([]);
    expect(changedSharedPrefs(a, { ...a, extraRepos: ['acme/b', 'acme/a'] })).toEqual(['extraRepos']);
  });

  it('two devices that changed different fields do not overwrite each other', () => {
    const mine = { ...base, markedTargets: ['acme/widget#1'] };
    const theirs = { ...base, extraRepos: ['acme/widget'], historyDays: 7 };
    const merged = overlaySharedPrefs(theirs, mine, changedSharedPrefs(base, mine));
    expect(merged).toEqual({ ...theirs, markedTargets: ['acme/widget#1'] });
  });

  it('covers every field of SharedPrefs', () => {
    expect([...SHARED_PREF_KEYS].sort()).toEqual([...Object.keys({ ...base, ownerLogin: 'x' })].sort());
  });
});

describe('wire codec', () => {
  it('round-trips and reads leniently', () => {
    const prefs: SharedPrefs = {
      ...defaultSharedPrefs(),
      markedTargets: ['acme/widget#12'],
      notifyOn: 'allDevices',
      ownerLogin: 'octo-cat',
    };
    const stamped = { ...prefs, prefsRev: 3, writtenAt: 1_800_000_000_000 };
    const text = encodePayload('sharedPrefs', payload('sharedPrefs', stamped));
    expect(decodePayload('sharedPrefs', text).body).toEqual(stamped);
    const damaged = JSON.stringify({ schema: 1, body: { ...stamped, activePollSeconds: 1 } });
    expect(decodePayload('sharedPrefs', damaged).body.activePollSeconds).toBe(15);
    expect(decodePayload('sharedPrefs', damaged).body.markedTargets).toEqual(['acme/widget#12']);
  });
});
