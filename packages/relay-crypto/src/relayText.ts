// What a device may show or log of anything the relay controls (Sources/WaitBoardRelay/RelayErrorMessage.swift, WaitBoardCore/LogSafe.swift).
// Requirement 25: the `message` of an error reply is never shown; only a known error code selects one of our own sentences, and anything
// relay-controlled is cleaned before it reaches a log line.
import { RelayError } from './errors';
import { RelayApiError } from './relayApi';

export const LOG_SAFE_MAX_LENGTH = 100;

/** `LogSafe.clean`: only `[A-Za-z0-9._:-]` survive, everything else becomes `?`; at most 100 characters (Unicode scalars, as Swift counts them). */
export function logSafe(text: string | null | undefined): string {
  if (text === null || text === undefined || text === '') return '';
  return Array.from(text)
    .slice(0, LOG_SAFE_MAX_LENGTH)
    .map((c) => (/^[A-Za-z0-9._:-]$/.test(c) ? c : '?'))
    .join('');
}

/** The relay's documented error codes and the sentence for each. */
export const RELAY_SENTENCES: Readonly<Record<string, string>> = {
  bad_request: 'The relay could not process the request.',
  bad_envelope: 'The relay refused the encrypted content.',
  unknown_device: 'The relay does not know this device.',
  revoked: 'This device has been revoked.',
  bad_signature: 'The request signature was not accepted.',
  clock_skew: "This device's clock differs too much from the relay's. Check the system time.",
  replay: 'The relay refused a repeated request.',
  bad_setup_secret: 'The setup secret is not correct.',
  not_owner: 'Only an owner device can do this.',
  not_holder: 'This device is not the one polling right now.',
  not_found: 'The relay could not find what was asked for.',
  already_initialized: 'This relay is already set up.',
  lease_held: 'Another device is polling right now.',
  not_best: 'Another device is better suited to poll.',
  lease_lost: 'This device is no longer polling.',
  stale_epoch: 'The data is out of date. Try again in a moment.',
  stale_seq: 'The data is out of date. Try again in a moment.',
  vault_conflict: 'The vault key changed or is changing. Try again in a moment.',
  version_conflict: 'The versions do not match. Update WaitBoard.',
  pairing_state: 'This pairing link cannot be used right now.',
  pairing_expired: 'The pairing link has expired. Make a new one.',
  payload_too_large: 'The data to send is too large.',
  protocol_unsupported: 'The relay speaks a protocol version this app does not support.',
  rate_limited: 'Too many requests. Try again in a moment.',
  unavailable: 'The relay is not available right now.',
  internal: 'The relay reported an internal error.',
};

/** Problems this device finds itself (no relay text involved). */
export const LOCAL_SENTENCES: Readonly<Record<string, string>> = {
  unreachable: 'Could not reach the relay.',
  generic: 'Something went wrong. Try again in a moment.',
  rotation_pending:
    'A device left or was reported revoked and the vault key is not renewed yet. Confirm or wait, then try again.',
  vault_behind: "This device is behind the relay's vault key. Try again in a moment.",
  bad_link: 'The pairing link is not valid for this relay.',
  insecure_url: 'The relay address must use https.',
  stored_state: 'The stored relay state cannot be used. Leave the relay and pair this device again.',
  timed_out: 'Timed out waiting for the relay.',
  rejected: 'The pairing was rejected.',
  unattested: 'The vault key did not come from a device this one trusts.',
};

const GENERIC = LOCAL_SENTENCES['generic'] ?? '';
const local = (name: string): string => LOCAL_SENTENCES[name] ?? GENERIC;
const own = (code: string): string =>
  Object.hasOwn(RELAY_SENTENCES, code) ? (RELAY_SENTENCES[code] ?? GENERIC) : GENERIC;

/**
 * The sentence for `error`. Never derived from relay text except through the fixed list of codes (an unknown code, or a `message`, gets
 * the generic sentence).
 */
export function relayErrorSentence(error: unknown): string {
  if (error instanceof RelayApiError)
    return error.kind === 'unreachable' ? local('unreachable') : own(error.relayCode ?? '');
  if (error instanceof RelayError) {
    switch (error.code) {
      case 'rotationPending':
        return local('rotation_pending');
      case 'vaultBehind':
        return local('vault_behind');
      case 'badLink':
      case 'wrongRelay':
      case 'badClaim':
      case 'wrongPairing':
        return local('bad_link');
      case 'insecureRelayURL':
        return local('insecure_url');
      case 'approverNotOwner':
        return own('not_owner');
      case 'legacyTrustRecord':
      case 'legacyReceiverRecord':
      case 'corruptTrustRecord':
      case 'trustRecordMismatch':
        return local('stored_state');
      case 'timedOut':
        return local('timed_out');
      case 'rejected':
        return local('rejected');
      case 'protocolUnsupported':
        return own('protocol_unsupported');
      case 'alreadyInitialized':
        return own('already_initialized');
      case 'unattested':
      case 'badWrap':
      case 'noKey':
      case 'wrongRecipient':
        return local('unattested');
      default:
        return GENERIC;
    }
  }
  return GENERIC;
}

/** An error as it may be logged: relay-supplied text is cleaned (`RelayRuntime.loggable`). */
export function loggable(error: unknown): string {
  if (error instanceof RelayApiError)
    return error.kind === 'unreachable' ? 'unreachable' : `http:${error.status}:${logSafe(error.relayCode)}`;
  if (error instanceof RelayError) return logSafe(error.code);
  return logSafe(error instanceof Error ? error.message : String(error));
}
