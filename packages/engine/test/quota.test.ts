import { expect, test } from 'vitest';
import { quotaOf, quotaPercentLeft } from '../src/github';

// Swift: QuotaTests
const rest = { limit: 5000, remaining: 4000, resetAt: 1_000 } as const;
const graphql = { limit: 5000, remaining: 1000, resetAt: 2_000 } as const;

test('quotaOf is null until GitHub has answered', () => {
  expect(quotaOf(null, null, 3)).toBeNull();
});

test('quotaOf takes the tighter of the two limits and carries the hour spend', () => {
  expect(quotaOf(rest, graphql, 12)).toEqual({
    limit: 5000,
    remaining: 1000,
    resetAt: 2_000,
    usedThisHour: 12,
  });
  expect(quotaOf(rest, null, 0)).toEqual({ limit: 5000, remaining: 4000, resetAt: 1_000, usedThisHour: 0 });
});

test('quotaOf prefers GraphQL on a tie', () => {
  expect(quotaOf(rest, { ...rest, resetAt: 9 }, 1)?.resetAt).toBe(9);
});

test('quotaPercentLeft rounds down and never reports 0 while something is left', () => {
  expect(quotaPercentLeft({ limit: 5000, remaining: 4999, usedThisHour: 0 })).toBe(99);
  expect(quotaPercentLeft({ limit: 5000, remaining: 0, usedThisHour: 0 })).toBe(0);
  expect(quotaPercentLeft({ limit: 0, remaining: 0, usedThisHour: 0 })).toBe(100);
});
