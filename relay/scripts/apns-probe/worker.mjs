/* global fetch, Response */
// Pre-deployment probe (not part of CI, never deployed by the repository): can a Cloudflare Worker's fetch() reach APNs over HTTP/2?
// It sends one push with a made-up provider token to a made-up device token. APNs answers a request it could parse, so any JSON
// answer from APNs (403 InvalidProviderToken, 400 BadDeviceToken, 403 MissingProviderToken ...) proves the transport works.
// A thrown error, a timeout or a non-APNs answer (no `reason`) means the Worker cannot talk to APNs: use the Node relay or the push gateway.
// No .p8 and no real token are involved. See README.md in this directory.
export default {
  async fetch() {
    const results = [];
    for (const host of ['api.sandbox.push.apple.com', 'api.push.apple.com']) {
      const started = Date.now();
      try {
        const res = await fetch(`https://${host}/3/device/${'0'.repeat(64)}`, {
          method: 'POST',
          headers: {
            authorization: 'bearer ZmFrZQ.ZmFrZQ.ZmFrZQ',
            'apns-push-type': 'alert',
            'apns-topic': 'invalid.probe.example',
            'content-type': 'application/json',
          },
          body: JSON.stringify({ aps: { alert: 'probe' } }),
        });
        const text = await res.text();
        let reason = null;
        try {
          reason = JSON.parse(text).reason ?? null;
        } catch {
          // not JSON: not APNs
        }
        results.push({
          host,
          status: res.status,
          reason,
          apnsAnswered: reason !== null,
          ms: Date.now() - started,
        });
      } catch (e) {
        results.push({ host, error: String(e), apnsAnswered: false, ms: Date.now() - started });
      }
    }
    const ok = results.every((r) => r.apnsAnswered);
    return new Response(JSON.stringify({ ok, results }, null, 2), {
      status: ok ? 200 : 502,
      headers: { 'content-type': 'application/json' },
    });
  },
};
