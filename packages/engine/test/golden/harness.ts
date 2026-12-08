// Runs one golden scenario through the TypeScript engine and returns what the Swift recorder writes (EngineGoldenTests.swift).
import { createEngine } from '../../src/engine';
import type { Engine } from '../../src/engine';
import type { EngineState } from '../../src/engineState';
import type { HostPorts, HttpPort, HttpRequest, HttpResponse } from '../../src/ports';
import { splitLegacyPrefs } from '../../src/legacyPrefs';
import { parseISO } from '../../src/util';
import type { SessionManifest } from '../../src/watch';
import { makeSessionManifest } from '../../src/watch';
import { decodeBody, decodePayload, encodeBody, encodePayload, payload } from '../../src/wire/v1';
import { fakePorts } from '../support/fakes';
import type { FakeClock } from '../support/fakes';
import type { GoldenRoute, GoldenScenario } from './scenarios';

export interface GoldenRound {
  readonly at: string;
  readonly requests: readonly string[];
  readonly view: unknown;
  readonly events: readonly unknown[];
  readonly usage: { readonly graphqlPointsHour: number; readonly restCallsHour: number };
  readonly nextInterval: number;
}
export interface GoldenOutput {
  readonly scenario: string;
  readonly rounds: readonly GoldenRound[];
  readonly handoff: unknown;
}

/** Answers from the routes of the current round and keeps the request lines in the form the Swift transport writes. */
class ScriptedHttp implements HttpPort {
  routes: readonly GoldenRoute[] = [];
  log: string[] = [];
  send(req: HttpRequest): Promise<HttpResponse> {
    const path = req.url.replace(/^[a-z]+:\/\/[^/]+/, '');
    let line = `${req.method} ${path}`;
    if (req.body !== undefined) {
      const q = (JSON.parse(req.body) as { query?: string }).query;
      if (q !== undefined) line += `\n${q}`;
    }
    if (req.headers['If-None-Match'] !== undefined) line += ' [if-none-match]';
    this.log.push(line);
    const hit = this.routes.find(
      (r) => req.url.includes(r.url) && (r.body === undefined || (req.body ?? '').includes(r.body)),
    );
    return Promise.resolve({
      status: hit?.status ?? (hit === undefined ? 404 : 200),
      headers: Object.fromEntries(Object.entries(hit?.headers ?? {}).map(([k, v]) => [k.toLowerCase(), v])),
      body: hit === undefined ? '{}' : hit.json === undefined ? '' : JSON.stringify(hit.json),
    });
  }
}

const prefsOf = (raw: Readonly<Record<string, unknown>>): ReturnType<typeof splitLegacyPrefs> =>
  splitLegacyPrefs(raw);

const iso = (ms: number | undefined): number => {
  if (ms === undefined) throw new Error('bad date');
  return ms;
};
const at = (s: string): number => iso(parseISO(s) ?? undefined);

/** The additions of relay 6.1 that Swift's `exportState` does not carry (the golden compares the Swift-parity part). */
const parityOnly = (s: EngineState): EngineState => {
  const { etagCache: _e, notify: _n, notifiedKeys: _k, ...rest } = s;
  return rest;
};

export async function runScenario(s: GoldenScenario): Promise<GoldenOutput> {
  const http = new ScriptedHttp();
  const clock = at(s.rounds[0]?.at ?? '');
  const prefs = prefsOf(s.prefs);
  const manifest: SessionManifest = makeSessionManifest({
    sessions: s.sessions.map((x) => ({
      id: x.id,
      name: x.name,
      phase: x.phase as 'working',
      cwd: '',
      children: x.prs.map((n) => ({
        id: String(n),
        href: `https://github.com/${x.repo}/pull/${n}`,
        kind: 'pr',
      })),
      updatedAt: at(x.updatedAt),
      cliVersion: '2.1.0',
    })),
    contexts: Object.fromEntries(
      s.sessions.map((x) => {
        const [owner = '', name = ''] = x.repo.split('/');
        return [
          x.id,
          {
            repo: { owner, name },
            ...(x.branch === undefined ? {} : { branch: x.branch }),
            isWorktree: false,
          },
        ] as const;
      }),
    ),
    formatUnreadable: false,
    total: s.sessions.length,
    timeZone: 'UTC',
    updatedAt: clock,
  });
  const start = async (ports: HostPorts): Promise<Engine> => {
    const e = await createEngine(ports, {
      githubAPI: 'https://api.github.com',
      mode: 'holder',
      checkpoint: 'none',
    });
    e.setPrefs(prefs);
    e.setSources({ manifests: [manifest] });
    return e;
  };
  const fresh = (wall: number): HostPorts & { readonly clock: FakeClock } => {
    const base = fakePorts();
    base.clock.wall = wall;
    return { ...base, http };
  };
  let ports = fresh(clock);
  let engine = await start(ports);
  const rounds: GoldenRound[] = [];
  for (const round of s.rounds) {
    ports.clock.wall = at(round.at);
    if (round.handoffBefore === true) {
      const state = decodePayload(
        'handoff',
        encodePayload('handoff', payload('handoff', parityOnly(engine.exportHandoff().body))),
      );
      const wall = ports.clock.wall;
      ports = fresh(wall);
      engine = await start(ports);
      engine.importHandoff(state);
    }
    engine.setWaiters(
      (round.waiters ?? []).map((w) => decodeBody('waitRequest', JSON.stringify(w))),
      [],
    );
    http.routes = round.routes;
    http.log = [];
    const result = await engine.pollNow(round.do === 'waiters' ? 'waitersOnly' : 'board');
    const view = engine.view().body;
    const usage = engine.usage();
    rounds.push({
      at: round.at,
      requests: [...http.log].sort(),
      view: JSON.parse(encodeBody('view', view)) as unknown,
      events: result.events.map((e) => JSON.parse(encodeBody('event', e)) as unknown),
      usage: { graphqlPointsHour: usage.graphqlPointsHour, restCallsHour: usage.restCallsHour },
      nextInterval: view.nextInterval,
    });
  }
  return {
    scenario: s.name,
    rounds,
    handoff: JSON.parse(encodeBody('handoff', parityOnly(engine.exportHandoff().body))) as unknown,
  };
}
