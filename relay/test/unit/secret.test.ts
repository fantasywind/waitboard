import { describe, expect, it } from 'vitest';
import { setupSecretProblem } from '../../src/core/secret';

describe('setupSecretProblem', () => {
  it('accepts 32+ bytes with variety, including a base64 secret from openssl rand -base64 32', () => {
    expect(setupSecretProblem('q3vK0m2xT9bY7wZpL4nR8sH1dF6gJ5aCeUoI+/XkVtM=')).toBeNull();
    expect(setupSecretProblem('test-setup-secret-0123456789abcdef0123456789')).toBeNull();
  });

  it('rejects short secrets, secrets made of few distinct characters, and counts bytes not characters', () => {
    expect(setupSecretProblem('')).toMatch(/at least 32 bytes/);
    expect(setupSecretProblem('x'.repeat(31))).toMatch(/at least 32 bytes/);
    expect(setupSecretProblem('a'.repeat(64))).toMatch(/repetitive/);
    expect(setupSecretProblem('abcabcabc'.repeat(8))).toMatch(/repetitive/);
    // ten CJK characters are 30 bytes, eleven are 33
    expect(setupSecretProblem('密碼是很長的一串字元')).toMatch(/at least 32 bytes/);
    expect(setupSecretProblem('密碼是很長的一串字元用')).toBeNull();
  });
});
