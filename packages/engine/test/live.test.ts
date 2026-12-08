import { readFileSync } from 'node:fs';
import { deflateRawSync } from 'node:zlib';
import { join } from 'node:path';
import { describe, expect, test } from 'vitest';
import { decodeBody, encodeBody, encodeLiveState } from '../src/wire/v1';
import type { PayloadBodies } from '../src/wire/v1';
import { emptyBoard } from '../src/board';
import type { BoardState, CIResult, CIRow } from '../src/board';
import type { CheckStatus } from '../src/checkQuery';
import {
  LIVE_MAX_ROWS,
  LIVE_UPDATE_MIN_MS,
  LivePlanner,
  cutText,
  liveHostsOf,
  livePRURL,
  liveTargets,
} from '../src/live';
import type { LiveActivityState, LiveStage, LiveTrack } from '../src/live';
import { defaultDevicePrefs } from '../src/prefs';
import type { Tone } from '../src/tone';

// Swift: LiveStagePlannerTests (the same scenarios file drives both)
interface Scenario {
  readonly name: string;
  /** The planner starts as the next holder of an older handoff (nothing said about the activity). */
  readonly unknownHandoff?: boolean;
  /** GitHub Enterprise hosts the planner may link to. */
  readonly hosts?: readonly string[];
  readonly steps: readonly {
    readonly at: number;
    /** The planner changes hands (through the wire codec) before this step. */
    readonly handoffBefore?: boolean;
    readonly ci: readonly {
      readonly id: string;
      readonly title: string;
      readonly subtitle: string;
      readonly tone: Tone;
      readonly notifyOn: boolean;
      readonly checks: readonly (readonly [string, CheckStatus])[];
      readonly prURL?: string;
      readonly etaSeconds?: number;
      readonly runnerLabel?: string;
      readonly waitedSeconds?: number;
    }[];
    readonly train: readonly { readonly id: string; readonly position: 'removed' | 'boarded' }[];
    readonly results: readonly {
      readonly key: string;
      readonly outcome: CIResult['outcome'];
      readonly failedNames: readonly string[];
    }[];
    /** The phones the holder would send to: `deliveries` is what each is sent (the stage, `start` for a phone that never got the activity's start). */
    readonly targets?: readonly string[];
    readonly deliveries?: readonly { readonly target: string; readonly stage: LiveStage }[];
    readonly expect: null | {
      readonly stage: LiveStage;
      readonly liveId: string;
      readonly state: Omit<LiveActivityState, 'type' | 'v'>;
    };
  }[];
}

const file = JSON.parse(readFileSync(join(__dirname, 'live/scenarios.json'), 'utf8')) as {
  readonly base: number;
  readonly scenarios: readonly Scenario[];
};

const emptyHandoff = JSON.parse(
  readFileSync(join(__dirname, 'wire/from-ts/handoff-handoff.json'), 'utf8'),
) as PayloadBodies['handoff'];
const handoffWith = (track: LiveTrack | null): PayloadBodies['handoff'] => ({
  ...decodeBody('handoff', JSON.stringify(emptyHandoff)),
  liveSummary: track === null ? {} : { track },
});

const rowOf = (r: Scenario['steps'][number]['ci'][number]): CIRow => ({
  id: r.id,
  sha: 'abcdef0123',
  title: r.title,
  subtitle: '',
  elapsedSeconds: 0,
  status: [],
  rowStatus: [],
  tone: r.tone,
  segments: r.checks.map(([, s]) => s),
  sessions: [],
  checks: r.checks.map(([name, status]) => ({ name, status, time: { key: '' } })),
  stale: false,
  notifyOn: r.notifyOn,
  elapsedSort: 0,
  ...(r.prURL === undefined ? {} : { prURL: r.prURL }),
  ...(r.etaSeconds === undefined ? {} : { etaSeconds: r.etaSeconds }),
  ...(r.runnerLabel === undefined ? {} : { runnerLabel: r.runnerLabel }),
  ...(r.waitedSeconds === undefined ? {} : { waitedSeconds: r.waitedSeconds }),
});

describe('LivePlanner scenarios', () => {
  for (const sc of file.scenarios) {
    test(sc.name, () => {
      let p = new LivePlanner(sc.hosts);
      if (sc.unknownHandoff === true) p.restoreHandoff(undefined);
      for (const s of sc.steps) {
        if (s.handoffBefore === true) {
          // the next holder gets what the handoff carries, through the wire codec
          const track = p.track;
          const body = decodeBody('handoff', encodeBody('handoff', handoffWith(track)));
          p = new LivePlanner(sc.hosts);
          p.restoreHandoff(body.liveSummary);
        }
        const now = file.base + s.at;
        const board: BoardState = {
          ...emptyBoard(now),
          ci: s.ci.map(rowOf),
          train: s.train.map((t) => ({
            id: t.id,
            title: '',
            position: t.position,
            text: [],
            tone: 'run' as const,
            repo: '',
            prTitle: '',
            note: '',
            sessionNames: [],
          })),
          results: s.results.map((r) => ({
            key: r.key,
            sha: '',
            outcome: r.outcome,
            failedNames: r.failedNames,
            checkCount: 0,
            sessionKey: '',
            sessionNames: [],
            label: '',
          })),
        };
        const got = p.plan(board, now);
        if (s.targets !== undefined) {
          const sent = p.deliveries(got, s.targets).map((d) => ({ target: d.target, stage: d.step.stage }));
          expect(sent, `${sc.name} at +${String(s.at)} ms: deliveries`).toEqual(s.deliveries ?? []);
        }
        if (s.expect === null) {
          expect(got, `at +${String(s.at)} ms`).toBeNull();
        } else {
          expect(got?.stage).toBe(s.expect.stage);
          expect(got?.liveId).toBe(s.expect.liveId);
          expect(got?.state).toEqual({ type: 'live', v: 2, ...s.expect.state });
        }
      }
    });
  }

  // The size of what the relay pushes through APNs, built from relay-crypto's envelope rules (96-byte header, deflate above 1 KiB, padding to a multiple of 1 KiB with a
  // 4-byte length, 16-byte tag; `sealEnvelope`) and the push body of relay/src/core/apns.ts. Swift measures the real sealed event (LiveStateOpenerTests).
  const ID = 'a'.repeat(26); // a device id and an event id are both base32 of 16 bytes
  function sealedSize(state: LiveActivityState): { readonly body: number; readonly payload: number } {
    const plain = new TextEncoder().encode(
      JSON.stringify({ targets: [ID], event: JSON.parse(encodeLiveState(state)) as unknown }),
    );
    const packed = plain.length > 1024 ? deflateRawSync(plain) : plain;
    const body = Math.ceil(((packed.length < plain.length ? packed : plain).length + 4) / 1024) * 1024;
    const envelope = 96 + body + 16;
    const e = 'A'.repeat(Math.ceil((envelope * 4) / 3));
    const payload = JSON.stringify({
      aps: {
        timestamp: 1_800_000_000,
        event: 'start',
        'content-state': { v: 1, id: ID, e },
        'stale-date': 1_800_028_800,
        'attributes-type': 'WaitBoardActivityAttributes',
        attributes: {},
        alert: { title: 'WaitBoard', body: 'CI update' },
      },
    });
    return { body, payload: new TextEncoder().encode(payload).length };
  }

  // random text does not compress (repeated rows would flatter the result); CJK is 3 bytes a character, the emoji 4
  const noise = (seed: number, n: number, alphabet: readonly string[]): string => {
    let x = seed;
    let out = '';
    for (let i = 0; i < n; i++) {
      x = (Math.imul(x ^ (x >>> 15), 0x2c1b3c6d) + 0x297a2d39) >>> 0;
      out += alphabet[x % alphabet.length] as string;
    }
    return out;
  };
  const scripts: readonly (readonly [string, readonly string[]])[] = [
    ['ascii', [...'abcdefghijklmnopqrstuvwxyz0123456789']],
    ['cjk', Array.from({ length: 4096 }, (_, i) => String.fromCodePoint(0x4e00 + i))],
    ['emoji', Array.from({ length: 256 }, (_, i) => String.fromCodePoint(0x1f300 + i))],
  ];

  for (const [name, alphabet] of scripts) {
    test(`four worst-case rows of ${name} text seal below 4 KB of APNs payload and inside the first padding step`, () => {
      let seed = 7;
      const next = (n: number): string => noise(seed++, n, alphabet);
      // four queued CIs whose every text is far over its limit and every optional number is there
      const ci = [1, 2, 3, 4].map((n) =>
        rowOf({
          id: next(300),
          title: `${next(80)} · #${next(80)}`,
          subtitle: '',
          tone: 'queue',
          notifyOn: true,
          checks: [[next(200), 'queue']],
          prURL: `https://github.com/acme/${next(60).replace(/[^a-z0-9]/g, 'o')}/pull/${String(n)}`,
          runnerLabel: 'ARM64',
          waitedSeconds: 600_000,
        }),
      );
      const queued = new LivePlanner().plan({ ...emptyBoard(0), ci }, 0)?.state as LiveActivityState;
      expect(queued.rows.length).toBe(LIVE_MAX_ROWS);
      // two of them over and failed: the failed name and the finish time are there as well, at their largest
      const failed: LiveActivityState = {
        ...queued,
        rows: queued.rows.map((r, i) =>
          i < 2
            ? {
                ...r,
                phase: 'failed' as const,
                failedName: cutText(next(200), 24),
                failedCount: 99,
                finishedAt: 1_800_000_000_000,
              }
            : r,
        ),
      };
      for (const [label, state] of [
        ['queued', queued],
        ['with failures', failed],
      ] as const) {
        const size = sealedSize(state);
        expect(size.payload, `${name} ${label}: ${String(size.payload)} bytes`).toBeLessThan(4096);
        // the byte limits of every text keep the worst case inside the first padding step (1 KiB), whatever the script; Swift measures the same payload size
        expect(size.body, `${name} ${label}: padded body`).toBe(1024);
      }
    });
  }

  test('the throttle is one minute', () => {
    expect(LIVE_UPDATE_MIN_MS).toBe(60_000);
  });
});

describe('livePRURL', () => {
  const ghe = ['ghe.example.com'];
  test('a PR page on github.com or a configured host is kept', () => {
    for (const u of [
      'https://github.com/acme/api/pull/1',
      'HTTPS://GitHub.com:443/acme/api/pull/1?x=1#y',
      'https://ghe.example.com/acme/api/pull/9',
    ])
      expect(livePRURL(u, ghe), u).toBe(u);
  });
  test('another scheme, host, port, credentials or page is dropped', () => {
    const refused = [
      'waitboard://github.com/acme/api/pull/1',
      'javascript:alert(1)//github.com/pull/1',
      'http://github.com/acme/api/pull/1',
      'https://evil.example/acme/api/pull/1',
      'https://github.com.evil.example/acme/api/pull/1',
      'https://github.com@evil.example/acme/api/pull/1',
      'https://evil.example@github.com/acme/api/pull/1',
      'https://github.com:8443/acme/api/pull/1',
      'https://github.com/acme/api/commit/abc',
      'https://github.com/?x=/pull/1',
      'https://github.com',
      'https://github.com/acme/ api/pull/1',
      'https://gіthub.com/acme/api/pull/1',
      '',
      'https://',
    ];
    for (const u of refused) expect(livePRURL(u, ghe), u).toBeUndefined();
    expect(livePRURL('https://ghe.example.com/acme/api/pull/9', [])).toBeUndefined();
    expect(livePRURL(undefined)).toBeUndefined();
  });
  test('the limit is in UTF-8 bytes, not characters', () => {
    const head = 'https://github.com/acme/api/pull/1/';
    const fits = head + 'a'.repeat(100 - head.length);
    expect(livePRURL(fits)).toBe(fits);
    expect(livePRURL(`${fits}a`)).toBeUndefined();
    const wide = head + '測'.repeat(40);
    expect(wide.length).toBeLessThan(100);
    expect(livePRURL(wide)).toBeUndefined();
  });
  test('the hosts of a GitHub Enterprise API base', () => {
    expect(liveHostsOf('https://api.github.com')).toEqual([]);
    expect(liveHostsOf('https://ghe.example.com/api/v3')).toEqual(['ghe.example.com']);
    expect(liveHostsOf('https://API.ghe.example.com')).toEqual(['api.ghe.example.com', 'ghe.example.com']);
    expect(liveHostsOf('not a url')).toEqual([]);
  });
});

describe('liveTargets', () => {
  const prefs = defaultDevicePrefs('Asia/Taipei');
  const phone = (
    id: string,
    over: Partial<typeof prefs> = {},
  ): Parameters<typeof liveTargets>[0][number] => ({
    id,
    isHuman: true,
    isPhone: true,
    prefs: { ...prefs, ...over },
  });
  test('only iPhones that want it, are not muted and are not the holder', () => {
    const now = 1_000;
    const devices = [
      phone('p-off', { notifyCIDone: false }),
      phone('p-muted', { mutedUntil: now + 1 }),
      phone('p-ok-b'),
      phone('p-ok-a'),
      phone('holder'),
      { id: 'mac', isHuman: true, prefs },
      { id: 'agent', isHuman: false, isPhone: true, prefs },
      phone('p-unmuted', { mutedUntil: now }),
    ];
    expect(liveTargets(devices, 'holder', now)).toEqual(['p-ok-a', 'p-ok-b', 'p-unmuted']);
  });
});
