import { expect, test } from 'vitest';
import { defaultPrefs } from '../src/prefs';
import { effectiveTrains, makeTrainConfig, parseTrainConfig, trainConfigFromContents } from '../src/train';

// Swift: TrainConfigTests.testParseFillsDefaults
test('testParseFillsDefaults', () => {
  const c = parseTrainConfig('{"memberLabel":"queue","maxMembers":4,"deploy":null}', 'Acme/Widget');
  expect(c?.memberLabel).toBe('queue');
  expect(c?.failedLabel).toBe('train-failed');
  expect(c?.trainTitlePrefix).toBe('train:');
  expect(c?.deployBranch, '`deploy: null` means no deploy branch').toBeUndefined();
  expect(parseTrainConfig('not json', 'Acme/Widget')).toBeNull();
});

// Swift: TrainConfigTests.testFromContentsDecodesBase64WithLineBreaks
test('testFromContentsDecodesBase64WithLineBreaks', () => {
  const b64 = btoa('{"failedLabel":"bounced"}');
  const wrapped = `${b64.slice(0, 10)}\n${b64.slice(10)}`;
  const c = trainConfigFromContents({ content: wrapped, encoding: 'base64' }, 'Acme/Widget');
  expect(c?.failedLabel).toBe('bounced');
});

// Swift: TrainConfigTests.testHandAddedEntryWinsOverDetected
test('testHandAddedEntryWinsOverDetected', () => {
  const m = effectiveTrains(
    [makeTrainConfig('Acme/Widget', { memberLabel: 'file' })],
    [makeTrainConfig('acme/widget', { memberLabel: 'hand' })],
  );
  expect(m.size).toBe(1);
  expect(m.get('acme/widget')?.memberLabel).toBe('hand');
});

// Swift: TrainConfigTests.testDefaultPrefsStartWithoutTrains
test('testDefaultPrefsStartWithoutTrains', () => {
  expect(defaultPrefs().trainRepos.map((t) => t.repo)).toEqual([]);
});
