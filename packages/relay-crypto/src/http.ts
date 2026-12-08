// The HTTP implementation of `RelayApi` (Sources/WaitBoardRelay/RelayHTTPClient.swift): signed requests, the clock offset, one retry on
// `401 clock_skew`, error decoding. Requirements 5, 6 and 25. The transport is injected (`fetch` on Node and Workers, a script in tests).
import { hexEncode, utf8, utf8Decode } from './encoding';
import type { DeviceIdentity } from './identity';
import { sha256 } from './primitives';
import { RelayApiError } from './relayApi';
import type {
  AcquireReply,
  DeviceRecord,
  EventPost,
  LatestView,
  LeaveDeclaration,
  RelayApi,
  RenewReply,
  StatusBody,
  StatusReply,
  StoredEvent,
  StoredManifest,
  StoredWait,
  VaultWrapReply,
  ViewPost,
} from './relayApi';
import {
  parseAcquireReply,
  parseBlobId,
  parseCursor,
  parseDevices,
  parseEvents,
  parseInfo,
  parseLatestView,
  parseManifests,
  parsePairingResult,
  parseRenewReply,
  parseSharedPrefs,
  parseStatusReply,
  parseWaits,
  parseWrapReply,
} from './schema';
import { ClockOffset, signedHeaders } from './signing';
import type { PairingClaim } from './pairing';
import type { Approval } from './relayApi';

export interface HttpRequest {
  readonly method: string;
  readonly url: string;
  readonly headers: Readonly<Record<string, string>>;
  readonly body: Uint8Array | null;
}

export interface HttpReply {
  readonly status: number;
  /** Header names lower-cased. */
  readonly headers: Readonly<Record<string, string>>;
  readonly body: Uint8Array;
}

/** Throws (any error) when nothing came back: the client reports it as `unreachable`. */
export type HttpTransport = (request: HttpRequest) => Promise<HttpReply>;

/** What the relay's `GET /v1/info` says before a device joins. */
export interface RelayInfo {
  readonly protocols: readonly number[];
  readonly initialized: boolean;
  readonly relayId?: string | null;
}

const isRecord = (v: unknown): v is Record<string, unknown> =>
  typeof v === 'object' && v !== null && !Array.isArray(v);

/** `Int64(String)`: optional minus, digits only; null when it does not fit a safe integer. */
const parseInteger = (s: string | undefined): number | null => {
  if (s === undefined || !/^-?\d+$/.test(s)) return null;
  const n = Number(s);
  return Number.isSafeInteger(n) ? n : null;
};

/** The relay accepts `[a-z_]{1,32}` (`RelayHTTPClient.reasonCode`). */
export function reasonCode(reason: string): string {
  const s = Array.from(reason.toLowerCase(), (c) => (c >= 'a' && c <= 'z' ? c : '_'))
    .slice(0, 32)
    .join('');
  return s === '' ? 'released' : s;
}

export interface SendOptions {
  readonly body?: Uint8Array;
  readonly contentType?: string;
  readonly signed?: boolean;
  readonly headers?: Readonly<Record<string, string>>;
}

export class RelayHttpClient implements RelayApi {
  readonly baseUrl: string;
  readonly clockOffset: ClockOffset;

  /** `now`: this device's unix ms clock (injectable so tests control time). */
  constructor(
    baseUrl: string,
    private readonly identity: DeviceIdentity,
    private readonly transport: HttpTransport,
    private readonly now: () => number = Date.now,
    clockOffset: ClockOffset = new ClockOffset(),
  ) {
    this.baseUrl = baseUrl.endsWith('/') ? baseUrl.slice(0, -1) : baseUrl;
    this.clockOffset = clockOffset;
  }

  get clockOffsetMs(): number {
    return this.clockOffset.milliseconds;
  }

  /**
   * Send a signed request. Requirement 6: the offset comes from `WB-Server-Time` and the round trip; a `401 clock_skew` reply carries the
   * server time and the request is repeated once. Requirement 25: the error body's `message` is dropped here, so nothing downstream can show it.
   */
  async send(method: string, path: string, opts: SendOptions = {}, retryOnSkew = true): Promise<HttpReply> {
    const signed = opts.signed ?? true;
    const body = opts.body ?? null;
    const headers: Record<string, string> = { ...(opts.headers ?? {}) };
    if (body !== null) headers['Content-Type'] = opts.contentType ?? 'application/json';
    const sentAt = this.now();
    if (signed)
      Object.assign(
        headers,
        signedHeaders(this.identity, method, path, this.clockOffset.now(sentAt), body ?? new Uint8Array(0)),
      );
    let reply: HttpReply;
    try {
      reply = await this.transport({ method, url: this.baseUrl + path, headers, body });
    } catch {
      throw new RelayApiError('unreachable');
    }
    const receivedAt = this.now();
    const st = parseInteger(reply.headers['wb-server-time']);
    if (st !== null) this.clockOffset.updateRoundTrip(st, sentAt, receivedAt);
    if (reply.status >= 200 && reply.status < 300) return reply;
    const err = decodeErrorBody(reply.body);
    if (err !== null) {
      if (err.code === 'clock_skew' && retryOnSkew && err.serverTime !== null) {
        this.clockOffset.updateFromSkew(err.serverTime, receivedAt);
        return this.send(method, path, opts, false);
      }
      throw new RelayApiError('http', reply.status, err.code);
    }
    throw new RelayApiError('http', reply.status, reply.status >= 500 ? 'unavailable' : 'bad_request');
  }

  private json<T>(reply: HttpReply): T {
    try {
      return JSON.parse(utf8Decode(reply.body)) as T;
    } catch {
      throw new RelayApiError('unreachable');
    }
  }

  private async get<T>(path: string): Promise<T> {
    return this.json<T>(await this.send('GET', path));
  }
  /** A signed POST whose reply carries no body the client reads (`204 No Content`; Swift `post` returns the reply unparsed). */
  private async post(path: string, body: unknown): Promise<void> {
    await this.send('POST', path, { body: utf8(JSON.stringify(body)) });
  }
  /** One reply, checked against its shape; a reply that does not fit is `unreachable` (Swift: "malformed reply"). */
  private async checked<T>(reply: Promise<HttpReply>, parse: (raw: unknown) => T): Promise<T> {
    return parse(this.json<unknown>(await reply));
  }

  // MARK: unsigned and pairing (agent side)

  async info(): Promise<RelayInfo> {
    return this.checked(this.send('GET', '/v1/info', { signed: false }), parseInfo);
  }
  async claimPairing(id: string, claim: PairingClaim): Promise<void> {
    await this.send('POST', `/v1/pairings/${id}/claim`, { body: utf8(JSON.stringify(claim)), signed: false });
  }
  /** Null while the approval is still pending (`202`). */
  async pairingResult(id: string): Promise<PairingResultReply | null> {
    const r = await this.send('GET', `/v1/pairings/${id}/result`);
    if (r.status === 202) return null;
    return parsePairingResult(this.json<unknown>(r));
  }

  // MARK: lease

  postStatus(status: StatusBody): Promise<StatusReply> {
    return this.checked(
      this.send('POST', '/v1/status', { body: utf8(JSON.stringify(status)) }),
      parseStatusReply,
    );
  }
  acquire(): Promise<AcquireReply> {
    return this.checked(this.send('POST', '/v1/lease/acquire', { body: utf8('{}') }), parseAcquireReply);
  }
  renew(epoch: number, status: StatusBody): Promise<RenewReply> {
    return this.checked(
      this.send('POST', '/v1/lease/renew', { body: utf8(JSON.stringify({ epoch, status })) }),
      parseRenewReply,
    );
  }
  async release(epoch: number, reason: string, handoffBlobId: string | null): Promise<void> {
    await this.send('POST', '/v1/lease/release', {
      body: utf8(
        JSON.stringify({
          epoch,
          reason: reasonCode(reason),
          ...(handoffBlobId === null ? {} : { handoffBlobId }),
        }),
      ),
    });
  }

  // MARK: blobs

  async postView(view: ViewPost): Promise<void> {
    await this.post('/v1/blobs/view', view);
  }
  async latestView(): Promise<LatestView | null> {
    try {
      return await this.checked(this.send('GET', '/v1/blobs/view/latest'), parseLatestView);
    } catch (e) {
      if (e instanceof RelayApiError && e.relayCode === 'not_found') return null;
      throw e;
    }
  }
  async createHandoff(leaseEpoch: number, size: number, chunks: number): Promise<string> {
    return this.checked(
      this.send('POST', '/v1/blobs/handoff', { body: utf8(JSON.stringify({ leaseEpoch, size, chunks })) }),
      parseBlobId,
    );
  }
  async putHandoffChunk(blobId: string, index: number, data: Uint8Array): Promise<void> {
    await this.send('PUT', `/v1/blobs/handoff/${blobId}/chunks/${index}`, {
      body: data,
      contentType: 'application/octet-stream',
    });
  }
  async commitHandoff(blobId: string, sha256Hex: string): Promise<void> {
    await this.post(`/v1/blobs/handoff/${blobId}/commit`, { sha256: sha256Hex });
  }
  async getHandoff(blobId: string): Promise<Uint8Array> {
    return (await this.send('GET', `/v1/blobs/handoff/${blobId}`)).body;
  }

  // MARK: events, manifests, waits

  async postEvents(leaseEpoch: number, events: readonly EventPost[]): Promise<number> {
    return this.checked(
      this.send('POST', '/v1/events', { body: utf8(JSON.stringify({ leaseEpoch, events })) }),
      parseCursor,
    );
  }
  async events(
    after: number,
    limit: number,
  ): Promise<{ readonly events: readonly StoredEvent[]; readonly more: boolean }> {
    return this.checked(this.send('GET', `/v1/events?after=${after}&limit=${limit}`), parseEvents);
  }
  async putManifest(envelope: Uint8Array): Promise<void> {
    await this.send('PUT', '/v1/manifests/self', { body: envelope, contentType: 'application/octet-stream' });
  }
  async manifests(): Promise<readonly StoredManifest[]> {
    return this.checked(this.send('GET', '/v1/manifests'), parseManifests);
  }
  async postWait(id: string, expiresAt: number, waitEnv: string): Promise<number> {
    return this.checked(
      this.send('POST', '/v1/waits', { body: utf8(JSON.stringify({ id, expiresAt, waitEnv })) }),
      parseCursor,
    );
  }
  /**
   * `POST /v1/devices/{id}/revoke`. A device signing itself out passes its own id and a signed `leave` declaration (`signLeave`); the relay
   * answers `{}`, which is not read.
   */
  async revokeDevice(deviceId: string, leave?: LeaveDeclaration): Promise<void> {
    await this.post(`/v1/devices/${deviceId}/revoke`, leave === undefined ? {} : { leave });
  }
  async deleteWait(id: string): Promise<void> {
    await this.send('DELETE', `/v1/waits/${id}`);
  }
  async waits(after: number): Promise<readonly StoredWait[]> {
    return this.checked(this.send('GET', `/v1/waits?after=${after}`), parseWaits);
  }

  // MARK: devices, vault, metadata

  async devices(): Promise<{ readonly vaultEpoch: number; readonly devices: readonly DeviceRecord[] }> {
    return this.checked(this.send('GET', '/v1/devices'), parseDevices);
  }
  vaultWrap(epoch: number | null): Promise<VaultWrapReply> {
    return this.checked(
      this.send('GET', `/v1/vault/wrap${epoch === null ? '' : `?epoch=${epoch}`}`),
      parseWrapReply,
    );
  }
  async putMeta(metaEnv: string): Promise<void> {
    await this.send('PUT', '/v1/devices/self/meta', { body: utf8(JSON.stringify({ metaEnv })) });
  }
  async sharedPrefs(): Promise<{ readonly version: number; readonly prefsEnv: string } | null> {
    try {
      return await this.checked(this.send('GET', '/v1/shared-prefs'), parseSharedPrefs);
    } catch (e) {
      if (e instanceof RelayApiError && e.relayCode === 'not_found') return null;
      throw e;
    }
  }
}

export interface PairingResultReply {
  readonly approval: Approval;
  readonly approvalSig: string;
  readonly approverSignPub: string;
  readonly approverKxPub: string;
}

interface DecodedError {
  readonly code: string;
  readonly serverTime: number | null;
}

/** `{error: {code, serverTime?}}`; the `message` is ignored on purpose (requirement 25). Null when the body is not that shape. */
function decodeErrorBody(body: Uint8Array): DecodedError | null {
  try {
    const parsed: unknown = JSON.parse(utf8Decode(body));
    if (!isRecord(parsed) || !isRecord(parsed['error'])) return null;
    const e = parsed['error'];
    if (typeof e['code'] !== 'string') return null;
    const st = e['serverTime'];
    return { code: e['code'], serverTime: typeof st === 'number' && Number.isSafeInteger(st) ? st : null };
  } catch {
    return null;
  }
}

/** The relay's own hash of an uploaded handoff, as the commit call carries it (hex SHA-256). */
export const sha256Hex = (data: Uint8Array): string => hexEncode(sha256(data));
