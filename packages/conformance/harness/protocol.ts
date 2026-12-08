// The conformance case format and the comparison rule (DESIGN engine 11.3).
//
// A case file is `{ "suite": "v1", "cases": [Case] }`. A case is one or more driver commands run in order; each command has an `expect`
// that must be a subset of the driver's reply: every key in `expect` has to be present and equal (objects compare by subset, arrays and
// scalars exactly). Replies carry `ok` and, when `ok` is false, `error`, one of the fixed names below.

export interface Step {
  readonly cmd: string;
  readonly expect: Json;
  readonly [arg: string]: Json;
}

export interface Case {
  readonly name: string;
  /** The DESIGN engine 5.3 requirement numbers this case exercises. */
  readonly requirements: readonly number[];
  readonly description?: string;
  /** Drivers that can run this case (`ts`, `swift`); absent: every driver. For behaviour only one implementation has, such as `LeaseClient.resume`. */
  readonly only?: readonly string[];
  readonly steps: readonly Step[];
}

export interface CaseFile {
  readonly suite: string;
  readonly cases: readonly Case[];
}

export type Json = null | boolean | number | string | readonly Json[] | { readonly [key: string]: Json };

/** The names an implementation maps its own errors to: the Swift case names, plus `api:<relay code>` and `unreachable` for the transport. */
export const ERROR_NAMES = [
  'malformed',
  'unsupportedVersion',
  'unknownType',
  'unknownVaultEpoch',
  'authentication',
  'payload',
  'staleSequence',
  'notHolder',
  'untrustedSender',
  'wrongType',
  'futureDated',
  'notTarget',
  'outOfRange',
  'badWrap',
  'wrongRecipient',
  'noKey',
  'unattested',
  'badLink',
  'badClaim',
  'macMismatch',
  'fingerprintMismatch',
  'badApprovalSignature',
  'wrongRelay',
  'wrongPairing',
  'wrongDevice',
  'approverNotOwner',
  'missingRevocationState',
  'insecureRelayURL',
  'legacyTrustRecord',
  'corruptTrustRecord',
  'trustRecordMismatch',
  'legacyReceiverRecord',
  'notInitialized',
  'invalid',
  'unreachable',
  'storeFailure',
] as const;

const isObject = (v: Json): v is { readonly [key: string]: Json } =>
  typeof v === 'object' && v !== null && !Array.isArray(v);

/** Returns the paths where `actual` differs from `expected` (empty when `expected` is a subset of `actual`). */
export function mismatches(expected: Json, actual: Json | undefined, path = '$'): string[] {
  if (actual === undefined) return [`${path}: missing (expected ${JSON.stringify(expected)})`];
  if (isObject(expected)) {
    if (!isObject(actual)) return [`${path}: expected an object, got ${JSON.stringify(actual)}`];
    return Object.entries(expected).flatMap(([k, v]) => mismatches(v, actual[k], `${path}.${k}`));
  }
  if (Array.isArray(expected)) {
    if (!Array.isArray(actual) || actual.length !== expected.length)
      return [`${path}: expected ${JSON.stringify(expected)}, got ${JSON.stringify(actual)}`];
    return expected.flatMap((v, i) => mismatches(v, (actual as readonly Json[])[i], `${path}[${i}]`));
  }
  return expected === actual
    ? []
    : [`${path}: expected ${JSON.stringify(expected)}, got ${JSON.stringify(actual)}`];
}
