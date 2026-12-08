export type ErrorCode =
  | 'bad_request'
  | 'bad_envelope'
  | 'unknown_device'
  | 'revoked'
  | 'bad_signature'
  | 'clock_skew'
  | 'replay'
  | 'bad_setup_secret'
  | 'not_owner'
  | 'not_holder'
  | 'not_found'
  | 'already_initialized'
  | 'lease_held'
  | 'not_best'
  | 'lease_lost'
  | 'stale_epoch'
  | 'stale_seq'
  | 'vault_conflict'
  | 'version_conflict'
  | 'pairing_state'
  | 'pairing_expired'
  | 'payload_too_large'
  | 'protocol_unsupported'
  | 'rate_limited'
  | 'unavailable'
  | 'internal';

const STATUS: Record<ErrorCode, number> = {
  bad_request: 400,
  bad_envelope: 400,
  unknown_device: 401,
  revoked: 401,
  bad_signature: 401,
  clock_skew: 401,
  replay: 401,
  bad_setup_secret: 401,
  not_owner: 403,
  not_holder: 403,
  not_found: 404,
  already_initialized: 409,
  lease_held: 409,
  not_best: 409,
  lease_lost: 409,
  stale_epoch: 409,
  stale_seq: 409,
  vault_conflict: 409,
  version_conflict: 409,
  pairing_state: 409,
  pairing_expired: 410,
  payload_too_large: 413,
  protocol_unsupported: 426,
  rate_limited: 429,
  unavailable: 503,
  internal: 500,
};

export class RelayError extends Error {
  readonly status: number;
  constructor(
    readonly code: ErrorCode,
    message: string,
    readonly extra: Record<string, unknown> = {},
  ) {
    super(message);
    this.status = STATUS[code];
  }
}

export const fail = (code: ErrorCode, message: string, extra: Record<string, unknown> = {}): never => {
  throw new RelayError(code, message, extra);
};
