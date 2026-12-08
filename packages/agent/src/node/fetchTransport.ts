// The Node transports: GitHub for the engine (`HttpPort`) and the relay for `RelayHttpClient` (`HttpTransport`), both on `fetch`.
// undici has no HTTP cache, but `cache: 'no-store'` says it anyway: a 304 to our own If-None-Match must reach the engine as a 304.
import type { HttpReply, HttpRequest as RelayRequest, HttpTransport } from '@waitboard/relay-crypto';

import type { HttpPort } from '@waitboard/engine';
import { failureOf, githubHttp as portableGithubHttp, lowerHeaders, type FetchFn } from '../runtime/github';

export { failureOf, type FetchFn };

/** GitHub over Node's `fetch` (see `src/runtime/github.ts`). */
export const githubHttp = (token: () => string | null, fetchFn: FetchFn = fetch): HttpPort =>
  portableGithubHttp(token, fetchFn);

/** The relay: signed requests are built by relay-crypto; any error here is reported by the client as `unreachable`. */
export function relayTransport(timeoutMs: number = 10_000, fetchFn: FetchFn = fetch): HttpTransport {
  return async (req: RelayRequest): Promise<HttpReply> => {
    const res = await fetchFn(req.url, {
      method: req.method,
      headers: { ...req.headers },
      ...(req.body === null ? {} : { body: req.body }),
      cache: 'no-store',
      signal: AbortSignal.timeout(timeoutMs),
    });
    return {
      status: res.status,
      headers: lowerHeaders(res.headers),
      body: new Uint8Array(await res.arrayBuffer()),
    };
  };
}
