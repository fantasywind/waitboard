import { expect, test } from 'vitest';
import { parsePRRef, parseSession, sessionPRRefs } from '../src/session';
import { repoA } from './support/builders';

const sample = `{"state":"blocked","detail":"waiting","tempo":"blocked","inFlight":{"tasks":0,"queued":0,"kinds":["session_cron"]},
 "children":[{"id":"6","href":"https://github.com/Acme/Widget/pull/6","kind":"pr"},
             {"id":"7","href":"https://github.com/Acme/Widget/pull/6","kind":"pr"},
             {"id":"index.html","href":"https://claude.ai/artifact/x","kind":"frame","title":"t"}],
 "needs":"pick one","needsAsk":{"id":"ask-1","text":"pick one"},"name":"Widget","cwd":"/tmp/w",
 "createdAt":"2026-11-21T16:49:29.626Z","updatedAt":"2026-12-02T21:13:15.374Z","cliVersion":"2.1.334"}`;

// Swift: SessionTests.testParsesRealShape
test('testParsesRealShape', () => {
  const r = parseSession(sample, 'abc');
  if (!r.ok) throw new Error('expected a session');
  expect(r.session.phase).toBe('blocked');
  expect(r.session.name).toBe('Widget');
  expect(sessionPRRefs(r.session), 'duplicate PR hrefs collapse; non-PR children are ignored').toEqual([
    { repo: repoA, number: 6 },
  ]);
  expect(r.session.cliVersion).toBe('2.1.334');
});

// Swift: SessionTests.testUnreadableFormats
test('testUnreadableFormats', () => {
  expect(parseSession('nope', 'x')).toEqual({ ok: false, failure: 'notJSON' });
  expect(parseSession('[1]', 'x')).toEqual({ ok: false, failure: 'notObject' });
  expect(parseSession('{"status":"working"}', 'x')).toEqual({ ok: false, failure: 'missingState' });
});

// Swift: SessionTests.testUnknownStateIsOther
test('testUnknownStateIsOther', () => {
  const r = parseSession('{"state":"hibernating"}', 'x');
  expect(r.ok && r.session.phase).toBe('other');
});

// Swift: SessionTests.testPRRef
test('testPRRef', () => {
  expect(parsePRRef('https://github.com/a/b/pull/12')?.number).toBe(12);
  expect(parsePRRef('https://github.com/a/b/issues/12')).toBeNull();
  expect(parsePRRef('https://example.com/a/b/pull/1')).toBeNull();
});
