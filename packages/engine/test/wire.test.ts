// Wire v1 (DESIGN 3): what the codecs read and write must equal what Swift's `Codable` produces.
// Regenerate the files Swift decodes with `WB_WRITE_WIRE=1 npx vitest run test/wire.test.ts`.
import { mkdirSync, readFileSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { describe, expect, it } from 'vitest';
import { LivePlanner } from '../src/live';
import { canonicalJSON } from '../src/wire/codec';
import {
  EngineSchemaError,
  decodeBody,
  decodeLiveState,
  decodePayload,
  encodeBody,
  encodeLiveState,
  encodePayload,
  payload,
} from '../src/wire/v1';
import type { PayloadType } from '../src/wire/v1';

const dir = __dirname;
const read = (rel: string): string => readFileSync(join(dir, rel), 'utf8');
const canonical = (text: string): string => canonicalJSON(JSON.parse(text) as never);
const swiftFixtures: readonly (readonly [string, PayloadType])[] = [
  ['event', 'event'],
  ['event-train', 'event'],
  ['manifest', 'manifest'],
  ['wait', 'wait'],
  ['waitRequest', 'waitRequest'],
];

describe('wire v1', () => {
  for (const [name, type] of swiftFixtures) {
    it(`${name}: a Swift-encoded body round-trips byte-equal`, () => {
      // Swift: EngineWireFixtureTests.testSwiftEncodingMatchesTheFixturesAndReadsWhatTypeScriptWrites
      const text = read(`wire/v1/${name}.json`);
      const body = decodeBody(type, text);
      const back = JSON.parse(encodeBody(type, body)) as Record<string, unknown>;
      // TypeScript adds only the structured `stall` of an event
      delete back['stall'];
      expect(canonicalJSON(back as never)).toBe(canonical(text));
    });
  }

  for (const scenario of ['train-phases', 'handoff', 'wait-targets']) {
    it(`golden ${scenario}: the view and handoff round-trip`, () => {
      // Swift: EngineWireFixtureTests.testSwiftEncodingMatchesTheFixturesAndReadsWhatTypeScriptWrites
      const g = JSON.parse(read(`golden/${scenario}.golden.json`)) as {
        rounds: { view: unknown }[];
        handoff: unknown;
      };
      const view = JSON.stringify(g.rounds[g.rounds.length - 1]?.view);
      expect(canonical(encodeBody('view', decodeBody('view', view)))).toBe(canonical(view));
      const handoff = JSON.stringify(g.handoff);
      expect(canonical(encodeBody('handoff', decodeBody('handoff', handoff)))).toBe(canonical(handoff));
    });
  }

  it('a payload is canonical JSON: sorted keys, no whitespace, slashes unescaped', () => {
    const body = decodeBody('waitRequest', read('wire/v1/waitRequest.json'));
    const text = encodePayload('waitRequest', payload('waitRequest', body));
    expect(text).toBe(
      '{"body":{"createdAt":"2027-01-15T08:00:00Z","expiresAt":"2027-01-15T09:00:00Z","id":"w-1","kind":"sha","repo":"acme/api","sha":"' +
        'a'.repeat(40) +
        '","workflow":"CI"},"schema":1}',
    );
    expect(decodePayload('waitRequest', text).body).toEqual(body);
  });

  it('an unknown schema number is rejected with EngineSchemaError', () => {
    const body = JSON.parse(read('wire/v1/waitRequest.json')) as unknown;
    expect(() => decodePayload('waitRequest', JSON.stringify({ schema: 2, body }))).toThrow(
      EngineSchemaError,
    );
    expect(() => decodePayload('waitRequest', 'not json')).toThrow(EngineSchemaError);
    expect(() => decodePayload('waitRequest', JSON.stringify({ schema: 1, body: { id: 3 } }))).toThrow(
      EngineSchemaError,
    );
  });

  it('unknown fields are ignored', () => {
    const body = { ...(JSON.parse(read('wire/v1/waitRequest.json')) as object), future: { x: 1 } };
    expect(decodePayload('waitRequest', JSON.stringify({ schema: 1, body, extra: true })).body.id).toBe(
      'w-1',
    );
  });

  it('a wait state written before trains existed decodes with trains = []', () => {
    // Swift: TrainStateTests.testStateFileCarriesTrainsAndOlderFilesStillDecode
    const old = JSON.parse(read('wire/v1/wait.json')) as Record<string, unknown>;
    delete old['trains'];
    expect(decodeBody('wait', JSON.stringify(old)).trains).toEqual([]);
  });

  it('writes the files Swift decodes (wire/from-ts)', () => {
    const out = join(dir, 'wire/from-ts');
    const files: Record<string, string> = {};
    for (const [name, type] of swiftFixtures)
      files[`${name}.json`] = encodeBody(type, decodeBody(type, read(`wire/v1/${name}.json`)));
    files['live.json'] = encodeLiveState({
      type: 'live',
      v: 2,
      rows: [
        {
          rowId: 'acme/api#219',
          repo: 'acme/api',
          ref: '#219',
          phase: 'failed',
          done: 2,
          total: 4,
          failedName: 'lint',
          failedCount: 2,
          train: false,
          url: 'https://github.com/acme/api/pull/219',
          finishedAt: 1_800_000_090_000,
        },
        {
          rowId: 'acme/web#7',
          repo: 'acme/web',
          ref: '#7',
          phase: 'running',
          done: 8,
          total: 12,
          etaAt: 1_800_000_600_000,
          failedCount: 0,
          train: true,
        },
        {
          rowId: 'acme/app#3',
          repo: 'acme/app',
          ref: '#3',
          phase: 'queued',
          done: 0,
          total: 2,
          failedCount: 0,
          runner: 'ARM64',
          queuedSince: 1_800_000_000_000 - 4 * 60_000,
          train: false,
        },
      ],
      waiting: 2,
      fastestEtaAt: 1_800_000_600_000,
      startedAt: 1_800_000_000_000,
      updatedAt: 1_800_000_090_000,
    });
    for (const scenario of ['train-phases', 'handoff']) {
      const g = JSON.parse(read(`golden/${scenario}.golden.json`)) as {
        rounds: { view: unknown }[];
        handoff: unknown;
      };
      files[`view-${scenario}.json`] = encodeBody(
        'view',
        decodeBody('view', JSON.stringify(g.rounds[g.rounds.length - 1]?.view)),
      );
      files[`handoff-${scenario}.json`] = encodeBody(
        'handoff',
        decodeBody('handoff', JSON.stringify(g.handoff)),
      );
    }
    files['handoff-live.json'] = encodeBody('handoff', {
      ...decodeBody('handoff', read('wire/from-ts/handoff-handoff.json')),
      liveSummary: {
        track: {
          liveId: 'live-mo4x9z',
          pushedAt: 1_800_000_060_000,
          tracked: [
            {
              rowId: 'acme/api#219',
              repo: 'acme/api',
              ref: '#219',
              phase: 'running',
              done: 1,
              total: 3,
              failedCount: 0,
              train: false,
            },
            {
              rowId: 'acme/web#7',
              repo: 'acme/web',
              ref: '#7',
              phase: 'queued',
              done: 0,
              total: 1,
              failedCount: 0,
              queuedSince: 1_800_000_000_000,
              train: false,
            },
          ],
          state: {
            type: 'live',
            v: 2,
            rows: [
              {
                rowId: 'acme/api#219',
                repo: 'acme/api',
                ref: '#219',
                phase: 'running',
                done: 1,
                total: 3,
                failedCount: 0,
                train: false,
              },
            ],
            waiting: 1,
            startedAt: 1_800_000_000_000,
            updatedAt: 1_800_000_060_000,
          },
        },
      },
    });
    if (process.env['WB_WRITE_WIRE'] === '1') {
      mkdirSync(out, { recursive: true });
      for (const [f, t] of Object.entries(files)) writeFileSync(join(out, f), `${t}\n`);
    }
    for (const [f, t] of Object.entries(files)) expect(read(`wire/from-ts/${f}`).trim()).toBe(t);
  });

  it('a live state of the single-CI version 1 does not decode', () => {
    const v1 = {
      type: 'live',
      rowId: 'acme/api#219',
      repo: 'acme/api',
      ref: '#219',
      title: 'Add rate limiting',
      phase: 'running',
      done: 1,
      total: 3,
      line: 'integration running',
      failedNames: [],
      startedAt: '2027-01-15T08:00:00Z',
      updatedAt: '2027-01-15T08:01:00Z',
    };
    expect(() => decodeLiveState(JSON.stringify(v1))).toThrow();
  });

  it('a handoff of an older build (its memory in `live`, a single-CI track) reads and means not known', () => {
    const handoff = JSON.parse(read('wire/from-ts/handoff-live.json')) as Record<string, unknown>;
    delete handoff['liveSummary'];
    handoff['live'] = {
      track: {
        liveId: 'live-x',
        pushedAt: '2027-01-15T08:01:00Z',
        state: { type: 'live', rowId: 'acme/api#219', title: 'Add rate limiting', phase: 'running' },
      },
    };
    const body = decodeBody('handoff', JSON.stringify(handoff));
    expect(body.liveSummary).toBeUndefined();
    const p = new LivePlanner();
    p.restoreHandoff(body.liveSummary);
    expect(p.track).toBeNull();
    expect(p.isKnown).toBe(false);
  });

  it('a new handoff never writes `live`, so a holder of an older build sees no memory instead of failing to read it', () => {
    const json = JSON.parse(read('wire/from-ts/handoff-live.json')) as Record<string, unknown>;
    expect('live' in json).toBe(false);
    expect('liveSummary' in json).toBe(true);
    const again = JSON.parse(encodeBody('handoff', decodeBody('handoff', JSON.stringify(json)))) as Record<
      string,
      unknown
    >;
    expect('live' in again).toBe(false);
  });
});
