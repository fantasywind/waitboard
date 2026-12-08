# APNs transport probe

Proves, before a Cloudflare relay is trusted with push, that a Worker's `fetch()` can talk to APNs (HTTP/2 only). It needs no
Apple key: it sends a made-up provider token to a made-up device token and reads APNs' answer.

Run it from this directory, on the account the relay uses (deployment is a manual step of the owner):

```sh
npx wrangler deploy          # deploys the throw-away Worker waitboard-apns-probe
curl -s https://waitboard-apns-probe.<your-subdomain>.workers.dev/
npx wrangler delete          # remove it afterwards
```

`npx wrangler dev --remote` runs it on Cloudflare's edge without a permanent deployment. Plain `wrangler dev` (local workerd) is not proof for production.

Reading the result:

- `ok: true`, each host with `apnsAnswered: true` and a `reason` such as `InvalidProviderToken`, `BadDeviceToken` or `MissingProviderToken` (HTTP 400 or 403):
  the Worker reached APNs, so the Cloudflare relay can push.
- `ok: false` with `error` set, or an answer without `reason`: the transport does not work from Workers. Send pushes from the Node relay or the push gateway (DESIGN 7.5, 15).
