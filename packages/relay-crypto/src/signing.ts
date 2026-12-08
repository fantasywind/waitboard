// Signed requests and replay protection (Sources/WaitBoardRelay/RequestSigning.swift, DESIGN relay 2.4).
import { base64urlDecode, base64urlEncode, hexEncode, utf8 } from './encoding';
import type { DeviceIdentity } from './identity';
import { ed25519Sign, ed25519Verify, randomBytes, sha256 } from './primitives';

export const PROTOCOL_VERSION = '1';
export const MAX_SKEW_MS = 120_000;
export const NONCE_RETENTION_MS = 300_000;
const OFFSET_LIMIT_MS = 365 * 86_400 * 1000;

/**
 * Server clock offset measured from `WB-Server-Time`, applied to every signed timestamp. Requirement 6: `offset = serverTime − (send +
 * receive)/2`, kept only within one year and without overflow, so a hostile value cannot crash a signer.
 */
export class ClockOffset {
  private offset = 0;
  get milliseconds(): number {
    return this.offset;
  }

  /** All values unix ms. */
  updateRoundTrip(serverTime: number, sentAt: number, receivedAt: number): void {
    const sum = sentAt + receivedAt;
    this.set(
      Number.isSafeInteger(sum) && Number.isSafeInteger(serverTime) ? serverTime - Math.trunc(sum / 2) : null,
    );
  }

  /** After `401 clock_skew` the body carries the server time but no usable round trip. */
  updateFromSkew(serverTime: number, now: number): void {
    this.set(Number.isSafeInteger(serverTime) && Number.isSafeInteger(now) ? serverTime - now : null);
  }

  private set(value: number | null): void {
    if (value === null || !Number.isSafeInteger(value) || value < -OFFSET_LIMIT_MS || value > OFFSET_LIMIT_MS)
      return;
    this.offset = value;
  }

  now(localMs: number): number {
    const t = Math.round(localMs) + this.offset;
    return Number.isSafeInteger(t) ? t : Math.round(localMs);
  }
}

/**
 * Requirement 5: the path the relay signs, the WHATWG `pathname + search` of the request target, with no fragment and no empty query.
 */
export function canonicalPath(target: string): string {
  let t = target;
  const hash = t.indexOf('#');
  if (hash >= 0) t = t.slice(0, hash);
  if (t.endsWith('?')) t = t.slice(0, -1);
  return t;
}

/** Requirement 5: `WB1\nMETHOD\npath\ntimestamp\nnonce\nsha256hex(body)` with no trailing newline. */
export const signedString = (
  method: string,
  path: string,
  timestamp: string,
  nonce: string,
  body: Uint8Array,
): string => ['WB1', method, path, timestamp, nonce, hexEncode(sha256(body))].join('\n');

/** The `WB-*` headers of a request. `nonce` (16 bytes) is injectable for test vectors only. */
export function signedHeaders(
  identity: DeviceIdentity,
  method: string,
  rawPath: string,
  timestamp: number,
  body: Uint8Array = new Uint8Array(0),
  nonce?: Uint8Array,
): Readonly<Record<string, string>> {
  const path = canonicalPath(rawPath);
  const n = base64urlEncode(nonce ?? randomBytes(16));
  const ts = String(timestamp);
  const sig = ed25519Sign(identity.signKey, utf8(signedString(method, path, ts, n, body)));
  return {
    'WB-Protocol': PROTOCOL_VERSION,
    'WB-Device': identity.deviceId,
    'WB-Timestamp': ts,
    'WB-Nonce': n,
    'WB-Signature': base64urlEncode(sig),
  };
}

export function verifySignature(
  signPub: Uint8Array,
  method: string,
  path: string,
  headers: Readonly<Record<string, string>>,
  body: Uint8Array,
): boolean {
  const ts = headers['WB-Timestamp'];
  const n = headers['WB-Nonce'];
  const s = headers['WB-Signature'];
  if (ts === undefined || n === undefined || s === undefined) return false;
  const sig = base64urlDecode(s);
  if (sig === null) return false;
  return ed25519Verify(signPub, utf8(signedString(method, path, ts, n, body)), sig);
}
