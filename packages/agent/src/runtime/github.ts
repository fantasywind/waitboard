// The engine's `HttpPort` over any `fetch` (Node, Workers): the host adds the token, the engine never sees it.
// `cache: 'no-store'` keeps a 304 to our own If-None-Match from being replaced by a cached 200.
import type { HttpFailure, HttpPort, HttpRequest, HttpResponse } from '@waitboard/engine';

export type FetchFn = (input: string, init: RequestInit) => Promise<Response>;

const TLS_CODES = /CERT|TLS|SSL|SELF_SIGNED|UNABLE_TO_VERIFY/;

/** The transport failure kinds of the engine's `HttpPort`. */
export function failureOf(e: unknown): HttpFailure {
  const name = e instanceof Error ? e.name : '';
  if (name === 'TimeoutError' || name === 'AbortError') return { kind: 'timeout' };
  const cause = e instanceof Error ? (e as Error & { cause?: unknown }).cause : undefined;
  const code =
    typeof cause === 'object' && cause !== null ? String((cause as { code?: unknown }).code ?? '') : '';
  return { kind: TLS_CODES.test(code) ? 'tls' : 'offline' };
}

export const lowerHeaders = (h: Headers): Readonly<Record<string, string>> =>
  Object.fromEntries([...h].map(([k, v]) => [k.toLowerCase(), v]));

/** GitHub: the host adds `Authorization: bearer <token>` for `auth: 'github'`; the token never enters the engine (DESIGN engine 2.2). */
export function githubHttp(token: () => string | null, fetchFn: FetchFn): HttpPort {
  return {
    async send(req: HttpRequest): Promise<HttpResponse> {
      const headers: Record<string, string> = { ...req.headers };
      const t = token();
      if (req.auth === 'github' && t !== null) headers['Authorization'] = `bearer ${t}`;
      try {
        const res = await fetchFn(req.url, {
          method: req.method,
          headers,
          ...(req.body === undefined ? {} : { body: req.body }),
          cache: 'no-store',
          // a redirect is an answer, never followed: the Authorization header must not go to a host the request did not name
          redirect: 'manual',
          signal: AbortSignal.timeout(req.timeoutMs),
        });
        return { status: res.status, headers: lowerHeaders(res.headers), body: await res.text() };
      } catch (e) {
        throw failureOf(e);
      }
    },
  };
}
