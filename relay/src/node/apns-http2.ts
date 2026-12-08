import { connect } from 'node:http2';
import type { ClientHttp2Session, SecureClientSessionOptions } from 'node:http2';
import type { ApnsRequest, ApnsResponse, ApnsTransport } from '../core/apns';
import { ApnsSender } from '../core/apns';
import type { ApnsConfig, PushSender } from '../core/ports';

const REQUEST_TIMEOUT_MS = 10_000;
/** APNs closes idle connections itself; closing first avoids sending into a half-dead session. */
const IDLE_CLOSE_MS = 10 * 60_000;

export interface Http2TransportOptions {
  /** Maps an APNs host name to the origin to connect to. Tests point it at a local server. */
  origin?: (host: string) => string;
  /** Extra connect options (tests: `ca` for a self-signed certificate). */
  connectOptions?: SecureClientSessionOptions;
}

/** ApnsTransport over node:http2: one session per APNs host, reused across requests and dropped when it closes. */
export class Http2Transport implements ApnsTransport {
  private readonly sessions = new Map<string, ClientHttp2Session>();
  private readonly idle = new Map<string, NodeJS.Timeout>();

  constructor(private readonly opts: Http2TransportOptions = {}) {}

  post(req: ApnsRequest): Promise<ApnsResponse> {
    return new Promise<ApnsResponse>((resolve, reject) => {
      let session: ClientHttp2Session;
      try {
        session = this.session(req.host);
      } catch (e) {
        reject(e instanceof Error ? e : new Error('connect failed'));
        return;
      }
      const stream = session.request({ ':method': 'POST', ':path': req.path, ...req.headers });
      const chunks: Buffer[] = [];
      let status = 0;
      stream.setTimeout(REQUEST_TIMEOUT_MS, () => stream.close());
      stream.on('response', (h) => {
        status = Number(h[':status'] ?? 0);
      });
      stream.on('data', (c: Buffer) => chunks.push(c));
      stream.on('end', () => resolve({ status, body: Buffer.concat(chunks).toString('utf8') }));
      stream.on('error', reject);
      stream.on('close', () => {
        if (status === 0) reject(new Error('stream closed without a response'));
      });
      stream.end(req.body);
    });
  }

  close(): void {
    for (const t of this.idle.values()) clearTimeout(t);
    this.idle.clear();
    for (const s of this.sessions.values()) s.close();
    this.sessions.clear();
  }

  private session(host: string): ClientHttp2Session {
    const existing = this.sessions.get(host);
    if (existing && !existing.closed && !existing.destroyed) {
      this.touch(host, existing);
      return existing;
    }
    const origin = this.opts.origin?.(host) ?? `https://${host}`;
    const s = connect(origin, this.opts.connectOptions);
    s.unref();
    const drop = (): void => {
      if (this.sessions.get(host) === s) this.sessions.delete(host);
      const t = this.idle.get(host);
      if (t) clearTimeout(t);
      this.idle.delete(host);
    };
    s.on('error', drop);
    s.on('close', drop);
    s.on('goaway', () => {
      drop();
      s.close();
    });
    this.sessions.set(host, s);
    this.touch(host, s);
    return s;
  }

  private touch(host: string, s: ClientHttp2Session): void {
    const old = this.idle.get(host);
    if (old) clearTimeout(old);
    const t = setTimeout(() => s.close(), IDLE_CLOSE_MS);
    t.unref();
    this.idle.set(host, t);
  }
}

export const createHttp2ApnsSender = (config: ApnsConfig, opts?: Http2TransportOptions): PushSender =>
  new ApnsSender(config, new Http2Transport(opts));
