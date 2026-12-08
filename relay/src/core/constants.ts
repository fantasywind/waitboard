/** Timing and size constants, DESIGN.md 4.2, 6.3, 9.1. */
export const LEASE_TTL = 45_000;
export const STATUS_FRESH = 40_000;
export const SCORE_MARGIN = 25;
export const MIN_HOLD = 120_000;
export const OFFER_TIMEOUT_HUMAN = 10_000;
export const OFFER_TIMEOUT_AGENT = 20_000;
export const OFFER_SKIP = 60_000;
export const HANDOFF_DEADLINE = 20_000;
export const REACQUIRE_DEBOUNCE = 10_000;
export const CLOCK_SKEW_MAX = 120_000;
export const NONCE_TTL = 300_000;
export const NONCE_PURGE_EVERY = 60_000;
export const PAIRING_MAX_TTL_SEC = 300;
export const PAIRING_MAX_ATTEMPTS = 3;
export const PAIRING_OPEN_PER_HOUR = 10;
export const CLAIM_PER_MINUTE_PER_IP = 20;
export const SETUP_PER_MINUTE_PER_IP = 10;
/**
 * Failed setup, reset and claim attempts per minute across all clients, per endpoint: caps distributed guessing.
 * Only failures count, so a few addresses cannot lock the endpoint with attempts that are rejected by their own
 * per-address limit; one address adds at most 10 or 20 failures a minute, so it takes 15 or more to exhaust it.
 */
export const SECURITY_GLOBAL_FAILURES_PER_MINUTE = 300;
/** Signed requests per minute from one client address, counted before the body is read. */
export const AUTH_PER_MINUTE_PER_IP = 600;
/** Setup secret floor: DESIGN 2.2 asks for 32 random bytes. */
export const MIN_SETUP_SECRET_BYTES = 32;
export const MIN_SETUP_SECRET_DISTINCT = 8;
export const CHUNK_SIZE = 1024 * 1024;
export const MAX_BLOB = 16 * CHUNK_SIZE;
export const MAX_VIEW = CHUNK_SIZE;
export const MAX_BODY = 1.5 * 1024 * 1024;
/** Largest client-to-server WebSocket message; the only message a client may send is a 13 byte ping. */
export const WS_MAX_PAYLOAD = 256 * 1024;
export const WS_INLINE_VIEW = 64 * 1024;
export const MAX_EVENT_ENV = 16 * 1024;
/** The longest sealed Live Activity card (`liveWidget`, base64url characters) a post may carry (DESIGN 7.5). */
export const LIVE_WIDGET_MAX_CHARS = 3072;
export const MAX_SMALL_ENV = 64 * 1024;
export const MAX_MANIFEST = 256 * 1024;
export const EVENT_RETENTION_MS = 7 * 24 * 3600_000;
export const EVENT_RETENTION_COUNT = 1000;
export const PENDING_HANDOFF_TTL = 600_000;
/** Live wait requests and their stored bytes one device may hold; both bound the waits table (DESIGN 5.2). */
export const MAX_WAITS_PER_DEVICE = 100;
export const MAX_WAIT_BYTES_PER_DEVICE = 1024 * 1024;
export const MAX_WAIT_TTL = 24 * 3600_000;
export const HANDOFFS_KEPT = 2;
export const CLOUD_FREE_BEFORE_START = 5_000;
export const PROTOCOLS: readonly number[] = [1];

export const ENVELOPE = {
  magic: 'WBE1',
  headerLength: 96,
  tagLength: 16,
  version: 1,
} as const;

export const ENVELOPE_TYPE = {
  view: 1,
  handoff: 2,
  event: 3,
  manifest: 4,
  waitRequest: 5,
  sharedPrefs: 6,
  deviceMeta: 7,
  deviceStatus: 8,
  secret: 9,
} as const;
