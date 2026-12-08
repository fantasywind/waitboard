# WaitBoard relay

Hono relay with two adapters: Cloudflare Worker + Durable Object (`wrangler.jsonc`) and Node 24 + SQLite (`Dockerfile`).
See `docs/relay/DESIGN.md`.

    npm ci && npm run lint && npm run typecheck && npm test && npm run test:workers
    npm run dev                      # wrangler dev; put WB_SETUP_SECRET in .dev.vars
    npm run e2e -- http://127.0.0.1:8787 <setup secret> [--fast]

## Node environment

| Variable                                   | Meaning                                                                                                                          |
| ------------------------------------------ | -------------------------------------------------------------------------------------------------------------------------------- |
| `WB_SETUP_SECRET` / `WB_SETUP_SECRET_FILE` | owner setup secret: at least 32 bytes, 8 distinct characters (`openssl rand -base64 32`); a weaker one stops the server at start |
| `WB_DATA_DIR`                              | SQLite directory, default `/data`                                                                                                |
| `PORT`                                     | default 8080                                                                                                                     |
| `TRUST_PROXY`                              | comma-separated proxy addresses or IPv4 CIDRs whose `x-forwarded-for` is believed                                                |
| `WB_ALLOW_RESET`                           | enable `POST /v1/admin/reset`                                                                                                    |

Rate limiting identifies clients by TCP peer (IPv6 by /64); on Workers by `cf-connecting-ip`. Without `TRUST_PROXY`,
forwarding headers are ignored, so behind a reverse proxy set it or all clients share the proxy's limit.

On Workers, `WB_INFO_CACHE_SECONDS` (default 5, 0 disables) sets how long the Worker answers `GET /v1/info` itself before asking the Durable Object again.
