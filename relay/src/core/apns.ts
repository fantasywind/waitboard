import { b64urlEncode, utf8 } from './encoding';
import type { ApnsConfig, ApnsPush, LiveStage, PushResult, PushSender } from './ports';

/** DESIGN 7.5. Both PushSender adapters (Node http2, Workers fetch) share everything here; only `ApnsTransport` differs. */

export interface ApnsRequest {
  host: string;
  path: string;
  headers: Readonly<Record<string, string>>;
  body: string;
}

export interface ApnsResponse {
  status: number;
  body: string;
}

/** One HTTP/2 POST. Rejects on network errors (the sender maps those to `retry`). */
export interface ApnsTransport {
  post(req: ApnsRequest): Promise<ApnsResponse>;
}

type SigningKey = Awaited<ReturnType<typeof crypto.subtle.importKey>>;

/** APNs rejects payloads over 4 KB; the relay drops (and devices catch up over GET /v1/events) rather than send one. */
export const APNS_MAX_PAYLOAD = 4096;
/** APNs accepts a provider token up to 60 minutes old and refuses refreshes more often than every 20 minutes. */
export const JWT_MAX_AGE_SEC = 50 * 60;
/** Name of the iOS `ActivityAttributes` type a push-to-start names. Must equal the Swift type name. */
export const LIVE_ACTIVITY_ATTRIBUTES_TYPE = 'WaitBoardActivityAttributes';
const PUSH_TTL_SEC = 3600;
/** How long the lock screen keeps an ended activity (the iOS planner's `lingerAfterEnd`). */
const LIVE_END_LINGER_SEC = 300;
const LIVE_STALE_SEC = 8 * 3600;
/** The only text a push carries: shown when the NSE cannot decrypt, and it says nothing about the content. */
const PLACEHOLDER = { title: 'WaitBoard', body: 'CI update' } as const;

const textBytes = (s: string): number => utf8(s).length;

/** apns-collapse-id is limited to 64 bytes; cut on a character boundary. */
function collapseId(id: string): string {
  if (textBytes(id) <= 64) return id;
  let out = '';
  for (const ch of id) {
    if (textBytes(out + ch) > 64) break;
    out += ch;
  }
  return out;
}

export function apnsHeaders(p: ApnsPush, topic: string, nowSec: number): Record<string, string> {
  const live = p.live !== undefined;
  return {
    'apns-push-type': live ? 'liveactivity' : 'alert',
    'apns-priority': p.live === 'update' ? '5' : '10',
    'apns-topic': live ? `${topic}.push-type.liveactivity` : topic,
    'apns-collapse-id': collapseId(p.collapseId),
    'apns-expiration': String(nowSec + PUSH_TTL_SEC),
  };
}

export function apnsHost(p: ApnsPush): string {
  return p.environment === 'sandbox' ? 'api.sandbox.push.apple.com' : 'api.push.apple.com';
}

type Json = Record<string, unknown>;

/** The sealed part of an alert: the relay forwards `{v, id, e}` untouched and only the device (NSE) can open `e`. */
const sealed = (p: ApnsPush): Json => ({ v: 1, id: p.eventId, e: p.envelope });

/**
 * The content state of a Live Activity push: `{v: 2, id, c, s, w}`. `w` is the card the holder sealed for this one phone under the phone's own widget key
 * (the relay cannot open it); `c` (collapse id) and `s` (stage) are what the sealing bound into the authenticated data, repeated in clear so the widget can
 * rebuild it. A relay that changes any of them makes the card fail to open.
 */
const liveState = (p: ApnsPush, stage: LiveStage, widget: string): Json => ({
  v: 2,
  id: p.eventId,
  c: p.collapseId,
  s: stage,
  w: widget,
});

export function apnsPayload(p: ApnsPush, nowSec: number = 0): { aps: Json; wb?: Json } {
  if (p.live === undefined) {
    return {
      aps: { alert: { ...PLACEHOLDER }, 'mutable-content': 1, 'thread-id': 'wb' },
      wb: sealed(p),
    };
  }
  const stage: LiveStage = p.live;
  const aps: Json = {
    timestamp: nowSec,
    event: stage,
    'content-state': liveState(p, stage, p.liveWidget ?? ''),
  };
  if (stage === 'end') aps['dismissal-date'] = nowSec + LIVE_END_LINGER_SEC;
  else aps['stale-date'] = nowSec + LIVE_STALE_SEC;
  if (stage === 'start') {
    aps['attributes-type'] = LIVE_ACTIVITY_ATTRIBUTES_TYPE;
    aps['attributes'] = {};
    aps['alert'] = { ...PLACEHOLDER };
  }
  return { aps };
}

// ---- provider token (ES256 JWT) ---------------------------------------------------------------------

/** Imports a .p8 (PKCS#8 PEM). Secrets often arrive with literal `\n` sequences instead of newlines. */
export async function importP8(pem: string): Promise<SigningKey> {
  const b64 = pem
    .replace(/\\n/g, '\n')
    .replace(/-----(BEGIN|END) PRIVATE KEY-----/g, '')
    .replace(/\s+/g, '');
  const der = Uint8Array.from(atob(b64), (c) => c.charCodeAt(0));
  return crypto.subtle.importKey('pkcs8', der, { name: 'ECDSA', namedCurve: 'P-256' }, false, ['sign']);
}

/** WebCrypto ECDSA already yields the raw r||s form JWS wants. */
export async function signProviderToken(
  key: SigningKey,
  keyId: string,
  teamId: string,
  iatSec: number,
): Promise<string> {
  const head = b64urlEncode(utf8(JSON.stringify({ alg: 'ES256', kid: keyId })));
  const claims = b64urlEncode(utf8(JSON.stringify({ iss: teamId, iat: iatSec })));
  const input = `${head}.${claims}`;
  const sig = await crypto.subtle.sign({ name: 'ECDSA', hash: 'SHA-256' }, key, utf8(input));
  return `${input}.${b64urlEncode(new Uint8Array(sig))}`;
}

/** Maps an APNs answer to a PushResult. `expiredToken` asks the sender to sign a new provider token and try once more. */
export function classifyResponse(res: ApnsResponse): PushResult | 'expiredToken' {
  if (res.status === 200) return 'ok';
  let reason = '';
  try {
    const j = JSON.parse(res.body) as { reason?: unknown };
    if (typeof j.reason === 'string') reason = j.reason;
  } catch {
    // an empty or non-JSON body: the status decides
  }
  if (res.status === 410 || reason === 'Unregistered' || reason === 'BadDeviceToken') return 'unregistered';
  if (res.status === 403 && reason === 'ExpiredProviderToken') return 'expiredToken';
  if (res.status === 429 || res.status >= 500) return 'retry';
  return 'error';
}

export class ApnsSender implements PushSender {
  private key: Promise<SigningKey> | null = null;
  private cached: { jwt: string; iat: number } | null = null;
  private signing: Promise<string> | null = null;

  constructor(
    private readonly config: ApnsConfig,
    private readonly transport: ApnsTransport,
    private readonly nowMs: () => number = Date.now,
  ) {}

  async send(p: ApnsPush): Promise<PushResult> {
    const nowSec = Math.floor(this.nowMs() / 1000);
    // a live push with no sealed card would draw the placeholder at best: never sent
    if (p.live !== undefined && !p.liveWidget) return 'error';
    const body = JSON.stringify(apnsPayload(p, nowSec));
    if (textBytes(body) > APNS_MAX_PAYLOAD) {
      console.warn('APNs payload over 4 KB, dropped');
      return 'error';
    }
    const base = { host: apnsHost(p), path: `/3/device/${p.token}`, body };
    const headers = apnsHeaders(p, this.config.topic, nowSec);
    for (let attempt = 0; attempt < 2; attempt++) {
      let res: ApnsResponse;
      try {
        const jwt = await this.providerToken(attempt > 0);
        res = await this.transport.post({ ...base, headers: { ...headers, authorization: `bearer ${jwt}` } });
      } catch (e) {
        console.warn('APNs request failed', e instanceof Error ? e.message : e);
        return 'retry';
      }
      const r = classifyResponse(res);
      if (r !== 'expiredToken') {
        if (r === 'error') console.warn(`APNs refused the push: ${res.status} ${res.body.slice(0, 200)}`);
        return r;
      }
    }
    return 'error';
  }

  private providerToken(force: boolean): Promise<string> {
    const nowSec = Math.floor(this.nowMs() / 1000);
    const c = this.cached;
    if (!force && c && nowSec - c.iat < JWT_MAX_AGE_SEC) return Promise.resolve(c.jwt);
    // concurrent sends share one signing so a burst does not mint several tokens
    if (this.signing) return this.signing;
    this.key ??= importP8(this.config.keyP8);
    const signing = this.key
      .catch((e: unknown) => {
        this.key = null; // a bad key is retried on the next push instead of cached as a failure
        throw e;
      })
      .then((k) => signProviderToken(k, this.config.keyId, this.config.teamId, nowSec))
      .then((jwt) => {
        this.cached = { jwt, iat: nowSec };
        return jwt;
      })
      .finally(() => {
        this.signing = null;
      });
    this.signing = signing;
    return signing;
  }
}
