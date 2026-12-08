import type { ApnsRequest, ApnsResponse, ApnsTransport } from '../core/apns';
import { ApnsSender } from '../core/apns';
import type { ApnsConfig, PushSender } from '../core/ports';

/**
 * ApnsTransport over the Workers `fetch`. APNs speaks only HTTP/2, so this works if the Workers runtime negotiates h2 to
 * api.push.apple.com. Evidence is indirect (the Workers port of apns2 sends with plain fetch); it is proven before a
 * deployment is trusted with `scripts/apns-probe.ts` (DESIGN 7.5). `fetchFn` is injectable for tests.
 */
export class FetchTransport implements ApnsTransport {
  constructor(private readonly fetchFn: typeof fetch = (...a) => fetch(...a)) {}

  async post(req: ApnsRequest): Promise<ApnsResponse> {
    const res = await this.fetchFn(`https://${req.host}${req.path}`, {
      method: 'POST',
      headers: req.headers,
      body: req.body,
    });
    return { status: res.status, body: await res.text() };
  }
}

export const createFetchApnsSender = (config: ApnsConfig, fetchFn?: typeof fetch): PushSender =>
  new ApnsSender(config, new FetchTransport(fetchFn));
