# WaitBoard relay mode: multi-device design

Status: design, not implemented. Target: WaitBoard 0.6 (phase 1), 0.7 (phase 2).

This document is the implementation spec for running WaitBoard on several devices (Macs, an iPhone, a headless Linux agent) that share one GitHub account's API quota through a relay. It is written so an implementer can build it without reopening design questions. Where a number is given, it is the number to implement; where a choice is made, the reason is next to it.

## 0. Scope

### Goals

- Several devices of one person show the same board and get the same notifications.
- At most one device polls GitHub at a time. The account's 5,000 requests per hour are shared by every tool using it, so two pollers would double WaitBoard's spend.
- The poller is chosen automatically and moves when devices sleep, wake, go to the background or lose the network. No manual "make this the poller" step.
- The relay never calls GitHub and sees only encrypted payloads plus the metadata listed in section 3.6.
- When the Mac sleeps and the iPhone is in the background, an agent (Linux, headless) keeps polling so push notifications continue.
- One GitHub polling implementation: Mac, iOS and the Linux agent all run `WaitBoardCore`.

### Non-goals

- Teams. One relay serves one GitHub user's devices. No shared boards, no per-user ACLs.
- GitHub OAuth on the relay. The relay has no GitHub identity at all.
- Writing to GitHub. Relay mode adds no write path.
- Background polling on iOS. iOS gives no reliable background execution budget; the agent covers that case.

### Invariants that must hold after this change

- **Standalone is unchanged.** With no relay configured, the Mac app makes exactly the same GitHub requests and file writes as 0.5.0. No relay code runs, no socket is opened.
- **No token leaves a device unencrypted**, except the documented Cloudflare cloud-agent case (section 8.3).
- **`waitboard wait` and `waitboard train` keep their contract** (exit codes, output, `state.json` format; only an optional field is added).

### Terms

| Term | Meaning |
|---|---|
| Device | A Mac app, iOS app or agent enrolled in a relay. Has a device id and two key pairs. |
| Human device | A Mac or iPhone. |
| Agent | A headless Linux process (`waitboard-agent`): VM agent (user's Docker host) or cloud agent (Cloudflare Container). |
| Holder | The device that currently holds the polling lease. Only the holder calls GitHub. |
| Follower | Any other online device. Renders the holder's published state. |
| Lease epoch | Monotonic integer, incremented on every lease grant. Fencing token. |
| Vault key | 32-byte symmetric key shared by all enrolled devices; encrypts everything stored on the relay. |
| Vault epoch | Version of the vault key; incremented on every rotation. |
| View | Encrypted blob the holder publishes after each poll: what followers need to draw the board. |
| Handoff | Encrypted blob with the holder's full poll state (view + ETag cache + pacing + notification state) for a warm start. |
| Manifest | Encrypted per-device blob: what that device wants watched (Mac sessions), its notification preferences, its time zone. |
| Event | Encrypted notification produced by the holder and fanned out by the relay. |

## 1. Components and deployment topology

### 1.1 Topology

```
                         +-------------------------------+
                         |            RELAY              |
                         |  (Cloudflare Worker + DO, or  |
                         |   Node + SQLite in Docker)    |
                         |                               |
                         |  - devices, keys (public)     |
                         |  - lease state machine        |
                         |  - encrypted blobs + events   |
                         |  - WebSocket fan-out          |
                         |  - APNs sender                |
                         +---+--------+--------+---------+
               HTTPS+WS      |        |        |      HTTPS (heartbeat)
          +------------------+        |        +--------------------+
          |                           | HTTPS+WS                    |
   +------+-------+           +-------+------+             +--------+--------+
   |  Mac app     |           |  iOS app     |             | waitboard-agent |
   |  (+ CLI)     |           |  + NSE       |             | VM: Docker      |
   |  WaitBoard-  |           |  WaitBoard-  |             | CF: Container   |
   |  Core        |           |  Core        |             | WaitBoardCore   |
   +------+-------+           +-------+------+             +--------+--------+
          |                           |                             |
          |   only the lease holder   |                             |
          +-------------+-------------+-----------------------------+
                        |
                        v
               +-----------------+          +----------------+
               | api.github.com  |          | APNs           |
               +-----------------+          +-------+--------+
                                                    ^
                         relay -> APNs (HTTP/2) ----+---> iPhone
```

Cloudflare deployment:

```
  Internet ---> Worker "waitboard-relay" (Hono router, stateless)
                   |
                   | stub = RELAY.getByName("relay-v1")
                   v
                Durable Object RelayHub (SQLite-backed, 1 instance)
                   |  RPC: start / stop
                   v
                Durable Object AgentContainer --- Container "waitboard-agent" (lite)
                                                     |
                                                     +--> api.github.com
                                                     +--> relay public URL (as a device)
```

VM deployment:

```
  Internet ---> Caddy (TLS) ---> waitboard-relay (Node 24, Hono, better-sqlite3, /data volume)
                                 waitboard-agent (Swift, static Linux binary, /data volume)
```

### 1.2 Responsibilities

| Component | Owns | Never does |
|---|---|---|
| Worker (CF) | TLS termination, routing `/v1/*` to the single RelayHub DO, `/v1/info` | Holds state; inspects payloads |
| RelayHub DO / Node relay | Device registry, signature checks, replay cache, lease state machine, election, demand aggregation, blob/event storage, WebSocket fan-out, APNs sending, cloud agent start/stop | Calls GitHub; decrypts anything; computes scores |
| AgentContainer DO (CF only) | Starting, stopping and monitoring the cloud agent container | Business logic |
| `WaitBoardCore` (Swift) | GitHub client, Engine, RunTracker, TrainFetcher, BoardBuilder, NotifyEngine, History; state export/import | Talks to the relay; crypto |
| `WaitBoardRelay` (Swift, new) | Relay protocol client, request signing, envelope crypto, lease client state machine, score computation, view/handoff codecs | UI; platform sensors |
| Mac app | Sensors (sleep, power, network, user activity), Keychain, notifications, settings UI, pairing UI, forwarding `waitboard wait` requests, writing `state.json` | Polling while a follower |
| iOS app + Notification Service Extension | Same as Mac minus sessions and CLI; NSE decrypts pushes | Polling in the background |
| `waitboard-agent` | Headless holder of last resort; pairing from a link | Being chosen while a human device is eligible |

## 2. Identity and enrollment

### 2.1 Keys per device

Each device generates, on first relay use, and stores in the platform key store:

| Key | Algorithm | Use |
|---|---|---|
| `signKey` | Ed25519 (`Curve25519.Signing`) | Signs every relay request and pairing approvals |
| `kxKey` | X25519 (`Curve25519.KeyAgreement`) | Receives vault key wraps |

- `deviceId` = first 16 bytes of `SHA-256(signPub || kxPub)`, rendered as 26-char lowercase base32 (no padding). Derived, so the relay cannot assign a device a different key under the same id.
- `fingerprint` = first 10 bytes of the same hash, shown as five groups of four base32 characters (`k7qm-2xra-...`). Used in QR codes and UI.

> Implementation note: 10 bytes are 16 base32 characters, which is four groups of four, not five. The implementation keeps 10 bytes and shows four groups (`k7qm-2xra-b4cd-e5fg`).
- Storage: iOS Keychain (data protection keychain), `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`, not synchronizable, access group shared with the NSE. macOS: the login keychain with the same attributes, but that keychain **ignores `ThisDeviceOnly`**: the keys go with a Time Machine backup and with migration assistant, so "this device only" holds on iOS and not on the Mac (13.3). TODO: use the data protection keychain on the Mac once the release is signed with a Developer ID and a provisioning profile. Linux agent: `/data/identity.json`, mode 0600, owned by the container user. Cloud agent: see 8.3.

### 2.2 Relay setup (first device, "owner")

The relay is deployed with a setup secret `WB_SETUP_SECRET` (wrangler secret, or env var for Node; at least 32 random bytes, base64url). It is used only while the relay has no devices. The relay enforces a floor: fewer than 32 UTF-8 bytes or fewer than 8 distinct characters makes the Node process refuse to start and makes `POST /v1/setup` and `POST /v1/admin/reset` answer `503 unavailable` on every runtime (entropy itself cannot be measured; generate it with `openssl rand -base64 32`).

1. User enters relay URL + setup secret in Mac Settings → Devices → Set up relay.
2. Mac calls `GET /v1/info` (protocol negotiation, `initialized: false`).
3. Mac generates its keys, a random 32-byte vault key (vault epoch 1) and wraps it for itself (2.6).
4. `POST /v1/setup` with body `{setupSecret, device: {deviceId, signPub, kxPub, kind: "mac", role: "owner", encMeta}, vault: {epoch: 1, wraps: [{deviceId, wrap}]}}` and the normal request signature headers (signed with the new key, so the relay can verify possession).
5. Relay compares the secret in constant time, checks that zero devices exist, verifies the signature, stores the device and the wrap, generates `relayId` (16 random bytes), sets `initialized = true`. Any later `/v1/setup` returns `409 already_initialized`.

> Implementation note: the relay assigns `relayId` in step 5, but the wrap (2.6) and the metadata envelope sent in step 4 are bound to it. Both are made with `relayId` = 16 zero bytes. Nothing but the owner itself reads that wrap (it keeps the vault key locally), and the owner publishes its metadata again under the real `relayId` right after setup (`PUT /v1/devices/self/meta`).

Recovery if every device is lost: `POST /v1/admin/reset` with the setup secret and `{"confirm": "erase-everything"}` wipes the relay (DO storage `deleteAll()`, or the SQLite file). Setting `WB_ALLOW_RESET=false` disables it. The settings UI tells the user to keep the setup secret in a password manager.

### 2.3 Roles

- `owner`: every human device. May pair, revoke, rotate the vault, enable the cloud agent.
- `agent`: VM and cloud agents. May hold the lease and publish; may not pair, revoke or change settings.

Personal use means there is no reason to distinguish human devices from each other.

### 2.4 Request signing and replay protection

Every request except `GET /v1/info`, `POST /v1/setup` (signed but authorized by the secret), `POST /v1/pairings/{id}/claim` and `POST /v1/admin/reset` carries:

```
WB-Protocol:  1
WB-Device:    <deviceId>
WB-Timestamp: <unix ms, client clock corrected by server offset>
WB-Nonce:     <16 random bytes, base64url>
WB-Signature: <Ed25519 signature, base64url>
```

Signed string (UTF-8, `\n` separators, no trailing newline):

```
WB1
<METHOD>
<canonical path with query, e.g. /v1/events?after=812>
<WB-Timestamp>
<WB-Nonce>
<lowercase hex SHA-256 of the raw body; SHA-256 of empty for no body>
```

Relay checks, in order (first failure wins). Steps 1 to 5 are cheap and run before the body is read, hashed or verified:

1. `WB-Protocol` supported → else `426`. Device exists → else `401 unknown_device`. Not revoked → else `401 revoked`.
2. `|serverNow - timestamp| <= 120 s` → else `401 clock_skew` with `serverTime` in the body.
3. `WB-Nonce` is 8 to 64 base64url characters, and `(deviceId, nonce)` is not in the nonce table → else `401 replay` (a read only; nothing is written yet).
4. `WB-Signature` is present and decodes to 64 bytes → else `401 bad_signature`.
5. The client address (the rate-limit key of 9.1) is within 600 signed requests per minute → else `429 rate_limited`.
6. The body is read (at most 1.5 MiB, `413` otherwise) and hashed, and the signature verifies with WebCrypto `Ed25519` → else `401 bad_signature`.
7. After the verification, with no await in between: the device is still not revoked (`401 revoked`; a revocation that ran while the signature was being verified must win), the nonce is still unused (`401 replay`; a concurrent request may have used it), the device is within its 120 requests per minute (`429`), and only then the nonce is stored with `expiresAt = serverNow + 300 s`.

The nonce is written after the signature verified, never before, so unauthenticated traffic cannot grow the table. Timestamps are compared without arithmetic that can overflow (`ts >= serverNow - 120000 && ts <= serverNow + 120000`), and the client keeps the offset it measures only within one year and without overflow. Expired nonces are deleted at most once a minute (on request or alarm). `POST /v1/setup`, `POST /v1/admin/reset` and `POST /v1/pairings/{id}/claim` have no device yet: a per-address limit and an all-clients limit on failed attempts (300 per minute per endpoint, kept outside the evictable limiter table) run first, and only then is the body read and parsed. `setup` compares the secret before it hashes or verifies anything; `claim` checks that the pairing exists and is open before it verifies `selfSig`.

The nonce table lives in SQLite, so replay protection survives DO restarts. The 300 s retention covers the ±120 s window plus margin.

Clock offset: every response carries `WB-Server-Time` (ms). Clients keep `offset = serverTime - (sendTime + receiveTime) / 2` from the last response and sign with `localNow + offset`. On `401 clock_skew` the client updates the offset from the body and retries once.

WebSocket: the upgrade `GET /v1/ws` is signed the same way (URLSession allows headers on WebSocket requests). Messages on the socket are not individually signed; client-to-server WebSocket messages carry no mutations (section 9.3), so the socket is a downstream channel only. Just before a socket is attached the adapter checks once more that the device is still active, and revoking a device closes all of its sockets with code `4401` (the Node relay also terminates a socket whose peer ignores the close for 2 s).

> Implementation note (relay 0.1, encodings): public keys, signatures, wraps and HMACs are base64url without padding of the raw bytes (signPub and kxPub 32 bytes = 43 chars, signature 64 = 86, wrap 93 = 124, mac 32 = 43). `deviceId`, `pairingId`, `blobId` and `relayId` are lowercase RFC 4648 base32 without padding of 16 bytes (26 chars); `relayId` as used in HKDF/AAD is those 16 raw bytes. The signed path in 2.4 is the canonical form: the WHATWG URL `pathname + search` of the request target (dot segments resolved, an empty query dropped, no fragment), computed the same way for HTTP requests and for the WebSocket upgrade on both runtimes; the Node upgrade rejects targets that are not origin-form (`//host/...`) with 404. Every relay path is lowercase letters, digits, `-`, `_` and `/` with a simple numeric query, so clients that sign what they send are already canonical. `POST /v1/setup` and `GET /v1/pairings/{id}/result` are signed by the key in the request or claim (the device is not registered yet); the `WB-Device` header must equal the derived id.

### 2.5 Pairing a new device

The existing device E shows a QR code. Its content is a URL:

```
waitboard://pair?v=1&u=<relay base URL, percent-encoded>&p=<pairingId>&c=<pairing code>&f=<E fingerprint>
```

- `pairingId`: 16 random bytes, base32 (26 chars).
- `c`: pairing code, 16 random bytes, base32 (26 chars). Never sent to the relay.
- `f`: E's fingerprint, so the new device can authenticate E.
- The same URL is offered as "Copy pairing link" for devices without a camera (another Mac, the VM agent).

> Implementation note: the link also carries `r=<role of the approver>` (`owner`). The new device refuses a link whose role is not `owner`, and only an owner (`PairingHost.init` throws otherwise; the UI hides the entry for agents) shows a QR. Because the QR is out of band, this is how the new device learns that the approver may vouch for others; the approver's signed `trustedDeviceIds` and `trustedOwnerIds` are used only after that.

Message sequence (N = new device, R = relay, E = existing owner device):

```
 E                                  R                                   N
 |-- POST /v1/pairings ------------>|                                   |
 |   {pairingId, expiresInSec:300}  | store pairing(open, exp)          |
 |<-- 201 ---------------------------|                                   |
 |   show QR (u, p, c, f)           |                                   |
 |                                  |              scan QR / paste link |
 |                                  |              gen signKey, kxKey   |
 |                                  |<-- POST /v1/pairings/p/claim -----|
 |                                  |   {signPub, kxPub, kind,          |
 |                                  |    encMeta, mac, selfSig}         |
 |                                  | check open, not expired,          |
 |                                  | attempts<3, selfSig valid;        |
 |                                  | store claim, state=claimed        |
 |<-- WS {t:"pairing", id:p} -------|-- 202 {pollAfterMs:2000} -------->|
 |-- GET /v1/pairings/p ----------->|                                   |
 |<-- claim ------------------------|                                   |
 | verify mac = HMAC(c, transcript) |                                   |
 | ask user: "Add <name>?"          |                                   |
 | wrap vault key for N.kxPub       |                                   |
 | approval = {N keys, role, wraps, |                                   |
 |   relayId, pairingId}, signed E  |                                   |
 |-- POST /v1/pairings/p/approve -->|                                   |
 |                                  | verify E sig, register N,         |
 |                                  | store wrap, state=approved        |
 |<-- 200 --------------------------|                                   |
 |                                  |<-- GET /v1/pairings/p/result -----|
 |                                  |   (signed by N.signKey)           |
 |                                  |-- 200 {approval, E signPub} ----->|
 |                                  |              check fp(E) == f,    |
 |                                  |              verify E sig,        |
 |                                  |              unwrap vault key     |
```

Details:

- `transcript = "WBPAIR1" || pairingId || N.signPub || N.kxPub || kind`. `mac = HMAC-SHA256(key: c, transcript)`. The relay never sees `c`, so a malicious relay cannot swap N's keys for its own: E's HMAC check would fail.
- `selfSig` = N's Ed25519 signature over `transcript`, proving N owns `signPub`.
- E's approval signature covers the canonical JSON of the approval (sorted keys, no whitespace). N verifies it with the `signPub` returned by the relay, and checks that the fingerprint of `(E.signPub, E.kxPub)` equals `f` from the QR. A malicious relay cannot impersonate E toward N.
- A wrong `mac` on E: E shows "This pairing attempt did not come from your QR code", calls `POST /v1/pairings/p/cancel`, and the user starts over.
- Limits: pairing expires after 300 s (`410 pairing_expired`); 3 claim attempts per pairing; 10 open pairings per hour per relay; claim endpoint rate-limited to 20 requests per minute per IP, and to 300 failed attempts per minute across all addresses (successful and per-address-limited attempts do not count, so a few addresses cannot lock it).
- Agents: `waitboard-agent pair '<link>'` or `WB_PAIRING_LINK` (8.4). The Mac shows the same confirmation dialog with kind "Agent (VM)".
- Device trust chain: the relay stores every approval with its signature and returns them in `GET /v1/devices`. Each device keeps its own list of trusted device ids. The list starts with itself, plus the approver whose fingerprint it checked when it paired. A device is added only if its approval is signed by a device already on the list. A revocation is taken from the relay's list, and the relay can only remove devices, never add them. Views, handoffs and events from a `senderDeviceId` outside the trusted list are dropped, and the Devices page marks the device as "Not verified". Trust also runs upward along the chain: a device's approver is trusted when the device's approval verifies, and the approver's approver after that, and so on. As a result every device reaches the setup owner and everything approved below it. The cloud agent registration (8.3) carries an owner-signed approval of the same form.
- `encMeta` is an envelope (3.4, type `deviceMeta`) holding the device name and model (an iPhone later adds its widget key `liveKey` to the sealed metadata it publishes under the vault key, 7.5; never to the claim). Since N has no vault key at claim time, the claim's `encMeta` is sealed to E's `kxPub` instead (same wrap construction as 2.6); after approval N republishes it under the vault key.

> Implementation note (relay 0.1, pairing bytes): `transcript = utf8("WBPAIR1") || utf8(pairingId) || signPub (32 raw) || kxPub (32 raw) || utf8(kind)`; `mac` and `selfSig` cover exactly these bytes (the relay verifies `selfSig` and the 3-attempt limit counts every claim call). Claim body fields: `signPub, kxPub, kind (mac|ios|agent-vm), encMetaForApprover, mac, selfSig`. `agent-cf` devices are only created through `POST /v1/agent/cloud`. Approval JSON (canonical form: keys sorted recursively, no whitespace, ASCII strings and integers only so no escaping differences arise): `{v:1, pairingId, relayId, approverDeviceId, device:{deviceId, signPub, kxPub, kind}, role, vaultEpoch, wraps:[{deviceId, wrap}], trustedDeviceIds, trustedOwnerIds, revokedDeviceIds, vaultDigest, vaultIssuer}`; the last five are signed too (`revokedDeviceIds` is the approver's `localRevoked`, `vaultDigest` the chain digest of `vaultEpoch` as base64url, `vaultIssuer` the owner that issued that epoch, see 3.2). A new device refuses an approval without `revokedDeviceIds` and `vaultDigest`: it would start with no revocation history. It seeds its own revoked set from `revokedDeviceIds` (persisted in the trust record), so a relay that later drops a revocation from its list cannot get that device trusted again by anyone who joined after it. The relay checks it against the claim, the relay id, the current vault epoch (including the `epoch` of the wrap entry when one is given) and the approver's signature, then stores the canonical string and returns it parsed in `GET /v1/devices` and `.../result`. The cloud agent registration uses the same form with any `pairingId` and `kind: "agent-cf"`.

> Implementation note (Swift 0.1, pairing metadata): N only knows E's fingerprint at claim time, not E's `kxPub`, so it cannot seal to E. `encMetaForApprover` is instead ChaCha20-Poly1305 under `HKDF-SHA256(ikm: c, info: "wb/v1/pairmeta")` with the claim transcript as AAD. The relay never sees `c`, so it cannot read the name, and E authenticates it with the same code. In the transcript, `pairingId` and `kind` are their UTF-8 text and `c` is used as its 16 decoded bytes (HMAC key).

> Implementation note (catch up before approving): `PairingHost.approve` first runs `refreshVaultKey` and refreshes the trust list (`RelaySession.prepareToApprove`), because the approval hands the new device this device's key and its roots. It refuses (`vaultBehind`) when the relay's epoch is not the one this device holds afterwards, and refuses (`rotationPending`) when the list shows a revoked device that the vault chain this device follows does not account for: either a rotation is pending, or the relay is hiding one. The relay refuses `approve` during a pending rotation as well (2.7 notes); this is the check that does not rest on the relay. An approval also needs the chain digest of the current epoch: from epoch 2 on, a device without one refuses to approve (`missingVaultDigest`) instead of signing the genesis digest.

> Implementation note (trust propagates from approver to child only): the trust list of 2.5 is computed forward along approval edges: a device is added only when its approval is signed by a device already in the list. It is never extended backwards from child to approver, because the relay could invent a record "evil approved <trusted device>" signed with evil's own key and get evil trusted. A new device's seeds are itself, the approver whose fingerprint it checked against the QR, and the `trustedDeviceIds` the approver put in the approval it signed. That list holds the approver's own enrollment roots (its seeds) and never a device the approver only trusts through an approval chain: the new device works those out itself from the signed approvals on the relay's list, so trust that rests on a device disappears with it. A chain it cannot work out (an approval record missing from the list) leaves that device untrusted (fail closed). Test: `TrustTests.testForgedReverseEdgeDoesNotTrustTheApprover`.

> Implementation note (authorization rests on signed roles only): the `role` field of the device list is the relay's claim and is never used to decide anything. A device's role is the one in the approval an already trusted owner signed (`verifiedRoles`), or, for the seeds, the role stored locally with the seed when it was made (the device itself: its enrollment role; the approver at pairing: owner; ids listed in the approval's `trustedOwnerIds`: owner; other listed ids: not owner). Only a verified owner's approval extends trust; a seed without a known role cannot vouch. Revoked devices are removed first. A device id that appears twice in the list is ignored entirely. Approvals must name this relay and agree with the record's kind. The same rule applies to who may sign a vault wrap (`isTrustedOwner`). Tests: `RoleForgeryTests`.

### 2.6 Vault key wraps

`wrap(vaultKey, recipient kxPub, recipientId, epoch)`:

```
eph       = new X25519 key pair
shared    = X25519(eph.priv, recipient.kxPub)
key       = HKDF-SHA256(ikm: shared,
                        salt: eph.pub || recipient.kxPub,
                        info: "wb/v1/wrap" || relayId || recipientId || u32be(epoch),
                        length: 32)
nonce     = 12 random bytes
sealed    = ChaChaPoly.seal(vaultKey, key, nonce, aad: "wb/v1/wrap" || relayId || recipientId || u32be(epoch))
wrap      = 0x01 || eph.pub (32) || nonce (12) || ciphertext (32) || tag (16)    // 93 bytes
```

This is ECIES done by hand because CryptoKit's HPKE needs macOS 14 and the app supports macOS 13.

> Implementation note: `recipientId` and every device id inside an AAD or HKDF info (here, and `senderDeviceId`/`relayId` in 3.4) are the raw 16 bytes, not the base32 text. `relayId` is accepted in the relay's own text form (base32 or base64url of 16 bytes). Padding in 3.4: zero bytes, then `u32be(length of the data before padding)`, so that the total is a multiple of 1,024; compression happens before padding.

### 2.7 Revocation

Any owner device can revoke any other device (including agents), or itself ("Sign out this device").

1. Owner generates a new vault key, epoch `k+1`, wraps it for every remaining non-revoked device (including enabled agents).
2. `POST /v1/devices/{id}/revoke` with `{vault: {epoch: k+1, wraps: [...]}}`. The relay rejects it with `409 vault_conflict` if `epoch != current + 1` or if the wraps do not cover exactly the remaining devices.
3. Relay, in one transaction: mark the device revoked, delete its APNs token, nonces, manifest, wait requests, uploaded handoff blobs, event queue and (for the cloud agent) the sealed agent bundle, close its WebSockets, store the new wraps, set `vaultEpoch = k+1`. If the revoked device held the lease: lease goes FREE with `epoch + 1`, election runs.
4. Relay broadcasts `{t:"vault", epoch:k+1}` and `{t:"devices"}`. Devices fetch their new wrap (`GET /v1/vault/wrap`).
5. A device deletes the epoch-`k` key as soon as it installs `k+1`, and refuses every object that is not sealed under the epoch it holds, a handoff and a wait request included. The envelope is only symmetrically authenticated, so `senderId` can be forged by anyone who holds the key: a device revoked in this very rotation still has the epoch-`k` key and would otherwise be able to seal a handoff "from the previous holder" for the first holder of `k+1`, which then imports invented CI and PR state and re-seals it for everyone under `k+1`. The price is that the first holder after a rotation always cold-starts (6.4). The old key has no other use: every receiver check requires the current epoch. What each device keeps on the relay under the epoch before (its metadata, its manifest, the owners' shared preferences) is therefore sealed again under `k+1` as soon as the device has installed it: every device puts its own name and model (kept locally for the purpose) and publishes its manifest at once, and an owner seals the shared preferences again from the plaintext it read just before the key changed (`409 version_conflict` on the second owner is ignored). Until a device's new manifest arrives, the one a receiver read before stays in use for a device it still trusts (at most a week old), so the union of sessions has no gap; a name that cannot be opened yet is shown from the last one read.

Revoking an approver also revokes its subtree: every device that is trusted only through an approval chain that runs through the revoked device stops being trusted, gets no wrap of the new key, and is added to the chain's `revokedSet` (3.2) together with the revoked device itself, so devices that have not seen the relay's list learn of it from the rotation. Only what a device can account for starts this: a revocation this owner carries out itself, a revoked set in a signed rotation (3.2), or a sign-out the leaving device signed (below). The relay's own `revoked` flag is not that. A device the list marks revoked without one of those is held in a separate set, `relayFlagged`, which is recomputed from every list, never stored and never written to the chain; the device and everything that hangs below it are untrusted and get no wrap while the list says so, and are trusted again as soon as it stops. A device that is missing from the list or listed twice is treated the same way. The set the device stores, `chainRevoked`, is only ever extended by the chain or by this device's own revocation, and every authorisation decision (who may sign a rotation, whom to approve for, which wraps to accept, the subtree of a revocation) uses it, with the relay's flags added only where "who is trusted right now" is computed. What a relay can still do is deny: it can make a device and its subtree untrusted for as long as it keeps saying so, and a rotation made in that time leaves them without a key (the relay would refuse their wraps in any case); they pair again. It cannot get a legitimate device into the chain, which is what makes a revocation permanent and spreads it to every device. The revoke dialog lists the devices that lose access with it. Limit: a root that the revoked device only vouched for in an approval it signed (a seed, not a derived device) cannot be told apart from any other root on the device that holds it; only devices that took part in the chain can be removed this way.

Signing out. A device that signs itself out sends, with `POST /v1/devices/{self}/revoke`, a declaration `leave = {vaultEpoch, timestamp, sig}`; `sig` is an Ed25519 signature by its own signing key over `"WBLEAVE1" || relayId (16) || deviceId (16) || u32be(vaultEpoch) || u64be(timestamp ms)`. The epoch is the one the device holds: it catches up with the vault first (`refreshVaultKey`) and signs `keyring.epoch`, never a number the relay reports, and sends no declaration when it cannot catch up. The device forgets its identity whether or not the relay took the declaration. An owner acts on a declaration only when it is at most 7 days old; an older one is handled like a bare flag (listed for the owner to confirm). The relay stores it with the device and lists it verbatim as `leave` on a revoked device in `GET /v1/devices` (relay schema migration 4, nullable column); it does not look at it, and it keeps one only for a self-revocation. An owner that hears `rotationPending` acts only on a device whose declaration verifies: the device is marked revoked in the list, is not in `chainRevoked`, is trusted when the relay's flags are left out (an owner, an agent or a device derived through an approval), its id hashes from the listed keys, `sig` verifies, the epoch named is the epoch this owner holds after catching up, the relay id is this one and the time is plausible. Then the device and its subtree go into the chain and the new key is made for the rest, as for any revocation. A declaration of an earlier epoch (a copy kept from before a rotation), for another relay or device, with a wrong key or an altered field is refused; so is one by a device nobody here trusts. Without a valid declaration the flag is only the relay's claim: no rotation, nothing in the chain, nothing stored. The Devices page lists such a device as "The relay reports this device as revoked, not confirmed" with a button; confirming it is the ordinary owner revocation (its subtree to the chain, a rotation when the relay waits for one, otherwise the chain carries the ids with the next rotation). Until it is confirmed or the relay stops saying it, an owner does not approve new devices (the key it would hand out is not the one the relay's list suggests is safe). A client that signs out without a declaration (an older build) is treated the same way: the owners are asked to confirm. A declaration is only good for one vault epoch: if another rotation happens between the sign-out and the owner's rotation, the declaration no longer matches and the confirm step covers it.

Missed rotation. A device the relay gave no wrap for (the relay is at a newer vault epoch and answers `GET /v1/vault/wrap?epoch=n` with `404 not_found`: the device was left out of a rotation, or a relay that flagged it dropped it) cannot catch up by itself. It does not fail silently: the Mac shows "Missed a key update. Pair this device again." (zh-Hant: 錯過金鑰更新，請重新配對) in the Devices page, the agent writes a log line, and the state clears once the device holds the relay's epoch. The only way back is pairing again.

What revocation does not do: it cannot revoke the GitHub token stored on a stolen device. The revoke dialog says so and links to <https://github.com/settings/applications> (for the `gh` OAuth token) or the PAT page.

> Implementation note (relay 0.1, revocation and rotation): a device that revokes itself (`POST /v1/devices/{self}/revoke`, body `vault` ignored) is only marked revoked; the relay sets `pendingRotation`, sends `{t:"rotationPending"}` to owner sockets and reports `pendingRotation: true` in `POST /v1/status` replies and `hello`. Any other owner completes it with `POST /v1/vault/rotate {vault:{epoch, wraps}}` (`409 vault_conflict` if nothing is pending, the epoch is not current+1 or the wraps do not cover exactly the active devices). Revoking someone else still carries the rotation in the revoke body, and `DELETE /v1/agent/cloud` likewise. Rule: the relay never installs wraps supplied by the device being revoked. Every wrap in a rotation body (and every reply of `GET /v1/vault/wrap`) is `{deviceId, epoch, wrap, signer?, sig?, revoked?, chain?}`; `epoch` in an entry must match the rotation, and `signer` (device id), `sig` (base64url, at most 1 KiB), `revoked` (device id of the removed device) and `chain` (`{prev, revokedSet}`, 3.2) are stored per (device, epoch) and returned verbatim, never verified. The Swift signature covers `"WBVAULT2" || relayId(16) || u32be(epoch) || recipientId(16) || SHA-256(wrap) || chainDigest(32)` (3.2). All epochs are kept (at most 64 wraps per rotation), so `GET /v1/vault/wrap?epoch=n` returns the caller's wrap of generation n (`404 not_found` if none, `400` if `n` is not a positive integer) and without `epoch` the latest. Device ids and relay ids are canonical lowercase base32 on output; any other spelling in a path, body or approval is rejected with `400`. The pairing link parameter `r=owner` lives only in the QR payload and never reaches the relay.

> Implementation note (relay 0.1 + Swift 0.1, who rotates): the last owner device cannot sign itself out (`400 bad_request`): nobody could rotate afterwards. While `pendingRotation` is set the relay refuses `approve` (`409 vault_conflict`, with `vaultEpoch`), because the new device would receive a wrap of the epoch the revoked device still holds. An owner finishes the rotation with `POST /v1/vault/rotate` or, equivalently, `POST /v1/devices/{revoked}/revoke` with a `vault` body for a device that is already revoked. Swift owners do it on `rotationPending` (socket), on `pendingRotation: true` in `hello` or a status reply: they refetch the device list, bring their own keyring up to the relay's epoch, act only on a device whose signed `leave` declaration verifies (no declaration: no rotation, the flag is shown for confirmation), make the new key for every device they trust that is still active (the revoked ids and their subtrees are marked revoked in the trust chain first, so a device that was trusted only through a revoked one gets nothing), sign each wrap with `revoked` set to the device that left and the chain link to the epoch before (3.2), and `POST` it. `409 vault_conflict` means another owner was first; the loser fetches the winner's wrap. Agents never rotate. The device that leaves sends no wraps and installs no key.

## 3. End-to-end encryption

### 3.1 Algorithms

- Key agreement: X25519. Signing: Ed25519. AEAD: ChaCha20-Poly1305. KDF: HKDF-SHA256.
- Swift: `import Crypto` from `swift-crypto` on every platform. On Apple platforms it re-exports CryptoKit, so it is the same code path as CryptoKit; on Linux it is BoringSSL-backed.
- Relay (TypeScript): only Ed25519 signature verification (WebCrypto `crypto.subtle.verify({name: "Ed25519"}, ...)`, available in Workers and Node 24), SHA-256 for the body hash, and AES-GCM for sealing the cloud agent bundle (8.3). The relay never encrypts or decrypts user data and never holds the vault key.

### 3.2 Vault key lifecycle

| Event | Action |
|---|---|
| Setup | Owner creates key, epoch 1, wraps to itself |
| Pairing | Approving device wraps the current key to the new device and signs its revoked set and the chain digest |
| Revocation | New key, epoch +1, wrapped to every remaining device (2.7) |
| Scheduled rotation | None. Rotation happens only on revocation. |
| Device restart | Fetches `GET /v1/vault/wrap` if its stored epoch is behind `vaultEpoch` in `/v1/devices` |

> Implementation note (attested wraps): a wrap from the relay is installed only when a trusted owner device signed it. Each wrap entry in a rotation (revoke, cloud agent disable) carries `signer` (deviceId), `sig` and `chain`. `sig` is Ed25519 over `"WBVAULT2" || relayId (16) || u32be(epoch) || recipientId (16) || SHA-256(wrap) || chainDigest (32)`. The relay stores them and returns them in `GET /v1/vault/wrap` as `{epoch, wrap, signer, sig, revoked, chain}`. The device checks that `signer` is in its trust chain, has role owner and is not revoked, that its keys hash to its id, and that the signature verifies; an unsigned or unverifiable wrap is refused, as is any epoch not above the stored one. Without this a relay could wrap a key it knows under a device's public key and read what the device then seals. Pairing wraps are covered by the approval signature (2.5). Rotation recipients are chosen from the device's own trust chain, not from the relay's list.

> Implementation note (the vault chain, revocations travel with the epochs): every epoch has a digest, `chainDigest(e) = SHA-256("WBCHAIN1" || relayId (16) || u32be(e) || chainDigest(e-1) (32) || revokedId (16, zeros when none) || u32be(n) || the n revoked ids, sorted, 16 bytes each)`, where the ids are the cumulative revoked set the signer knew of when it made epoch `e` and `revokedId` is the device whose revocation caused it. Epoch 1 has no signer: its digest is `chainDigest(1)` with a zero previous digest, no revoked id and an empty set (`genesis`), which every device can compute. A rotation wrap carries `chain = {prev: base64url(chainDigest(e-1)), revokedSet: [ids]}`; the signature covers the digest, so neither the link nor the set can be edited. A device accepts epoch `e` only when `chain.prev` equals the digest it stored for `e-1`, the digest recomputed from `chain` and `revoked` is the one signed, the signer is not in the chain's `revokedSet`, and `revoked` (when present) is in it. It then merges the whole `revokedSet` into `localRevoked` (persisted) before it installs the key, and stores the digest and the signer of the new epoch. A device that was offline walks every epoch in turn (the relay keeps the history), so it cannot be shown a history that left a revocation out or forked from what it knew. A device that joins takes the digest and issuer of its epoch from the approval (2.5) and follows the chain from there. Upgrading from a build without the chain is not supported: pair again.

> Limit (a long offline catch-up can stick; known, not fixed): when a device walks the epochs it missed, it checks each epoch's signer against the trust it holds now. A signer that signed epoch `e` while it was an owner and was revoked in a later epoch is already revoked in the device's own state by the time the walk reaches `e` (the relay's `revoked` flag is merged into `localRevoked` for good), so epoch `e` is refused and the device stays at its old epoch. Judging `e` by the state at the time of `e` would need the revocation epoch of each device, which is not stored, and the obvious shortcut (ignore the relay's flag for the signer of the epoch being walked) is unsafe: a thief holding a revoked owner's keys, together with the relay, could then sign an epoch while the rotation that revokes it is still pending, and the device would install a key the thief knows. A safe version looks ahead through the whole chain and accepts the signer of `e` only when a later epoch signed by a trusted owner links to `e`'s digest and revokes it; that is future work. What the user does today: a device that stays behind (the Devices page shows an old vault epoch, or the code differs from the other devices') leaves the relay and pairs again; it is not a security risk, only a loss of the device's local settings.

> Implementation note (limit of the chain): a relay that hides every revocation, and a device that is offline for the whole time, are indistinguishable from "nothing happened": the device keeps its old epoch and its old key and cannot tell. It learns of a revocation only from the next epoch it is given, the revocations in an approval it signs for others, or the relay's `revoked` flag. The Devices page therefore shows the vault epoch, the owner that issued it and a short code of the chain digest; owners compare the code across their devices (13.1).

> Implementation note (rotations, revoked signers, epochs in order): a wrap is accepted only for exactly `epoch + 1` of the stored epoch, so a device that was offline fetches every epoch in turn (`GET /v1/vault/wrap?epoch=n`; the relay keeps the rotation history, one wrap per device and epoch, with its `signer`, `sig`, `revoked` and `chain`). The signer must be a verified owner (signed role, 2.5 note) that is not in the device's local revoked set and is not the device the rotation revokes. Every revocation a device sees or performs, including the `revokedSet` of an accepted rotation, is stored locally (`localRevoked`) and overrides whatever the relay lists later.

> Implementation note (canonical ids, persisted trust): ids and codes are compared and signed as bytes, so each byte string has one accepted spelling: Base32 decoding is strict (lowercase, whole bytes, zero padding bits) and a device id must re-encode to itself; the relay should only ever emit that form. A `revoked` field that is present but invalid fails the whole reply. The `KeyStore` is required; the device persists one `trust` record (verified roles and the locally revoked set), every read or write error propagates, and an unreadable record stops the session.

> Implementation note (what is persisted as trust): only enrollment roots are stored (this device, the approver whose fingerprint was checked, the ids it vouched for) plus the revoked set, in one record bound to `relayId` and `deviceId`. Trust derived from approvals is recomputed on every list and never promoted to a root, neither on this device nor in an approval it signs for another one (otherwise a device a stolen owner approved would become a root of a new device and stay trusted after that owner is revoked), so revoking an approver removes its children, on every device, also after a restart. Seeds are filtered by the revoked set before the chain is built. A record of the first format, for another relay or device, or unreadable stops the session (pair again); `setUp` and `join` remove any old record first.

### 3.3 Object types

| Type id | Name | Producer | Consumer |
|---|---|---|---|
| 1 | `view` | holder | followers |
| 2 | `handoff` | holder | next holder |
| 3 | `event` | holder | devices listed in its targets |
| 4 | `manifest` | each device | holder, followers (session names) |
| 5 | `waitRequest` | Mac (forwarding the CLI) | holder |
| 6 | `sharedPrefs` | any owner | all |
| 7 | `deviceMeta` | each device | all (names, models; an iPhone's widget key `liveKey`, 7.5) |
| 8 | `deviceStatus` | each device | all (UI: why a device is or is not polling) |
| 9 | `secret` | owner | iOS, agents (shared GitHub token, 8.3 / section 15, decision 1) |

> Implementation note: decision 1 is settled as Option B. No device shares its GitHub token with another: the `secret` type is reserved and unused, and nothing in the implementation moves a `gh` token off the Mac. Token sources are one interface in Core, `GitHubTokenProvider`, with `GhCLIToken` (Mac, unchanged), `PATTokenProvider` (agent, phase 1: `GH_TOKEN`, `GH_TOKEN_FILE` or a pasted token) and `GitHubAppDeviceFlow` (iPhone and agents, phase 2, a stub until then). The GitHub App uses the device flow with read-only permissions (metadata, actions, checks, pull requests, contents: read). In phase 1 the agent still takes a pasted fine-grained PAT.

### 3.4 Envelope format

Binary, big-endian. Sent as `application/octet-stream` bodies, or base64url inside JSON.

```
offset size  field
0      4     magic "WBE1"
4      1     envelope version = 1
5      1     type (3.3)
6      1     flags: bit0 = deflate-compressed, bit1 = padded
7      1     reserved = 0
8      4     vaultEpoch (u32)
12     8     leaseEpoch (u64; 0 for types that are not lease-bound)
20     8     seq (u64; producer counter per type, monotonic)
28     16    senderDeviceId (raw 16 bytes)
44     8     createdAt (i64, unix ms, sender clock)
52     32    keySalt (random)
84     12    nonce (random)
96     ...   ciphertext
end-16 16    Poly1305 tag
```

- Per-object key: `HKDF-SHA256(ikm: vaultKey[vaultEpoch], salt: keySalt, info: "wb/v1/obj" || u8(type) || relayId, length: 32)`. A fresh key per object removes any practical nonce-reuse risk even with random nonces across many devices.
- AAD = bytes `0..<96` (the whole header) `|| relayId (16) || objectId`. `objectId` is the relay-side identifier the object is stored under (`"view"`, `"handoff/<blobId>"`, the event id, the wait id, `"manifest/<deviceId>"`, `"sharedPrefs"`). Binding it stops the relay from presenting a wait request as a manifest, or one device's manifest as another's.
- Plaintext: JSON (`WaitJSON.encoder`: ISO 8601 dates, sorted keys) of a versioned Codable struct `{schema: Int, body: ...}`. Compressed with raw deflate when larger than 1 KiB (flag bit0). Padded to a multiple of 1 KiB with a trailing length field (flag bit1) for `view`, `handoff` and `event`, so sizes reveal less (see 12.2 on compression).
- Receivers check, besides the tag: `vaultEpoch` is the epoch the receiver holds, for every type with no exception (a handoff sealed just before a rotation is not read after it, 6.4); for `view` and `handoff`, `(vaultEpoch, leaseEpoch, seq)` strictly greater than the last applied triple of that type (one record per type, across epochs); for a handoff, a `leaseEpoch` that is not beyond the one this device was granted; for `manifest`, `deviceMeta` and `sharedPrefs`, which use a millisecond clock as `seq`, a `seq` not more than one day ahead of the receiver's clock (refused before anything is recorded) and not below the highest one seen from that sender in the same vault epoch; `senderDeviceId` equals the relay's `holder` for lease-bound types. A failure drops the object and logs it; it is never shown.


> Implementation note (counters cannot be poisoned by an old epoch): a revoked device keeps the keys of the epochs it was in. If receivers accepted its objects under those keys, it could forge a view or handoff from the current holder with `leaseEpoch` and `seq` of `2^64-1`, or a manifest, deviceMeta or sharedPrefs with that `seq`, and the persisted high-water mark would then refuse every honest object. The rules that close this: objects of every type, handoffs and wait requests included, must be sealed under the current vault epoch (an earlier rule let a handoff through from the epoch before for a window; a device revoked in that rotation could forge the previous holder as `sender` and feed the next holder a made-up state, so it was removed); views and handoffs are ordered by `(vaultEpoch, leaseEpoch, seq)`, so an old object can never be replayed after a newer one was applied; a handoff's `leaseEpoch` may not exceed the one this device holds (the relay's announcement alone is not believed); and a clock-based `seq` over `now + 1 day` is refused before anything is recorded. The persisted receiver record is versioned and, like the trust record, not migrated: one of another version or format (an older one has no vault epoch), and the device pairs again. Carrying old values over would keep a poisoned maximum alive, and dropping them would allow one rollback. Values are judged twice, with different limits on purpose. A lease epoch or counter `seq` above 2^40 (`maxCounter`) is refused when received and never written, and a record that holds one stops the session on load: no honest receiver writes such a value and the limit has nothing to do with a clock, so refusing it is safe. A clock-based `seq` (manifest, deviceMeta, sharedPrefs) is refused when received if it is more than a day ahead of the device's clock (`maxSeqAhead`, `futureDated`), but a stored floor is only treated as corrupt on load when it is more than 30 days ahead (`loadSlack`): a clock that was set back, even by days, must not keep the session from starting, and a floor that is high only makes the rollback check stricter. The record version is 3; one written by an earlier version predates the limits on what is recorded and is not trusted. Known limit: if a trusted sender's clock and this device's clock were both far ahead when a floor was recorded, and this device's clock is later corrected backwards by more than about 29 days, the floor is judged corrupt and the device must pair again. It needs two clock faults at once and fails closed, so it is accepted.

> Implementation note (Swift 0.1, receiving events): a view or handoff is accepted only when its sender is the holder the receiver knows and is a trusted device. An event (type 3) needs only a trusted sender: a follower reads events by cursor, often after the lease has moved on (catch-up, 7.6), so no "current holder" exists to compare with, and the relay has already refused the post unless the sender held the lease. Freshness uses the `createdAt` sealed in the header, never the relay's `receivedAt`: older than 10 minutes counts toward the "while you were away" summary, dated more than 120 s ahead (the clock skew of 4.8) is refused, and an event is applied once per `(sender, event id)`.

### 3.5 Who can read what

Every enrolled, non-revoked device holds the vault key and can read every object. There is no per-device confidentiality between a person's own devices.

### 3.6 Metadata visible to the relay

The relay (and anyone operating it) can see:

- Device ids, public keys, kind (`mac`, `ios`, `agent-vm`, `agent-cf`), role, enrollment and revocation times, last-seen times, IP addresses and user agents.
- Per device status, sent in clear for election: `eligible`, `score`, `tier`, `viewing`, `ineligibleReason` code, protocol and schema versions. These reveal when a device is awake, in the foreground or being looked at, and coarse power/network state through the score.
- Lease history: who held it, when, for how long, why it was released.
- Size, time and count of views, handoffs, events, manifests, wait requests (with `expiresAt`). Event count and timing reveal when CI activity happens, not what or where.
- Event routing lists (which devices to notify) and APNs device tokens.
- Whether the cloud agent is enabled and running.

It cannot see: repo names, branches, PR numbers, session names, CI results, check names, device names, preferences, GitHub logins or tokens (except with the cloud agent, 8.3).

## 4. Lease protocol

### 4.1 Lease record (relay)

```sql
CREATE TABLE lease (
  id INTEGER PRIMARY KEY CHECK (id = 1),
  state TEXT NOT NULL,            -- FREE | HELD | HANDOFF
  holder TEXT,                    -- deviceId
  epoch INTEGER NOT NULL,         -- fencing token, never decreases
  granted_at INTEGER,             -- server ms
  expires_at INTEGER,             -- server ms
  successor TEXT,                 -- HANDOFF only
  handoff_deadline INTEGER,       -- HANDOFF only
  offered_to TEXT,                -- FREE only: device invited to acquire
  offer_expires_at INTEGER,
  last_release_reason TEXT
);
```

### 4.2 Timing constants

| Constant | Value | Reason |
|---|---|---|
| `LEASE_TTL` | 45 s | Three renewal intervals: two lost renewals in a row are tolerated. Longer delays takeover after a silent holder loss; shorter makes a flaky phone network cause churn. |
| `RENEW_EVERY` | 15 s | Matches the active poll interval; one renewal per poll. |
| `FENCE_MARGIN` | 15 s | Holder stops starting GitHub requests at `lastRenewSentAt + TTL - 15 s` (30 s after its last successful renewal). 15 s = GitHub request timeout (10 s) + 5 s clock-rate margin, so an in-flight request ends before the relay can grant the lease to anyone else. |
| `STATUS_FRESH` | 40 s | A device's status older than this makes it ineligible for election. |
| `STATUS_EVERY` | 15 s while eligible, 60 s otherwise, and immediately on any change of `eligible`, `score` bucket, or `viewing` | Keeps the eligible set accurate without waking the DO needlessly. |
| `SCORE_MARGIN` | 25 points | Hysteresis: a challenger must beat the holder by this much. |
| `MIN_HOLD` | 120 s | A holder keeps the lease at least this long against a better challenger (not against losing eligibility). |
| `OFFER_TIMEOUT` | 10 s for devices with a WebSocket, 20 s for heartbeat-only agents | Then the next candidate is offered. A device whose offer timed out is skipped for 60 s. |
| `HANDOFF_DEADLINE` | 20 s | Time a yielding holder has to upload a handoff and release. |
| `HANDOFF_PERIODIC` | 300 s | Holder uploads a handoff this often, so a crash loses at most 5 minutes of warm state. |
| `DEGRADED_AFTER` | 120 s | Relay unreachable this long → degraded standalone (4.9). |

### 4.3 Relay state machine

```
                 acquire(d) [d == offered_to, or d is best eligible]
        +-------------------------------------------------------------+
        |                                                             v
   +----+----+   alarm(expires_at) / release(holder,e) / revoke   +---+-----+
   |  FREE   |<---------------------------------------------------+  HELD   |
   +----+----+                                                    +-+-+--+--+
        ^                                                           | |  ^
        |                                     renew(holder,e) -------+ |  |
        |                                     (expires_at = now+TTL)   |  |
        |                                                              |  |
        |       better challenger: score >= holder+25 and held >= 120s |  |
        |       (or agent holder and any human eligible)               |  |
        |                                                              v  |
        |                                                        +-----+--+-+
        +--- alarm(expires_at) / revoke(holder) ----------------+ HANDOFF  |
                                                                 +-----+----+
                                  release(holder, e, handoffId) |
                                  -> HELD(successor, e+1) via offer to successor
```

Transitions (all executed inside one DO request or alarm; SQLite writes in one `transactionSync`):

| From | Trigger | Guard | To | Side effects |
|---|---|---|---|---|
| FREE | `acquire(d)` | d eligible, fresh, and d == `offered_to` or d is the best candidate (4.5) | HELD(d, epoch+1, now+TTL) | Broadcast `lease`; reply with epoch, ttl, latest handoff id |
| FREE | `acquire(d)` | guard fails | FREE | `409 not_best` with `{best}` |
| FREE | election tick | best candidate exists | FREE, `offered_to = best` | Send `offer` (WS, or in the next heartbeat reply) |
| FREE | election tick | no human eligible, VM agent online | FREE, `offered_to = vmAgent` | as above |
| FREE | election tick | no human, no VM agent, cloud agent enabled | FREE | Start cloud agent (8.3) |
| HELD | `renew(d, e)` | d == holder, e == epoch, now < expires_at | HELD, expires_at = now+TTL | Reply `{ttlMs, yield:false, demand}` |
| HELD | `renew(d, e)` | otherwise | unchanged | `409 lease_lost` |
| HELD | `release(d, e)` | d == holder, e == epoch | FREE | election tick |
| HELD | status from holder with `eligible=false` | | FREE | election tick (holder is expected to release too) |
| HELD | challenger condition | see guard in diagram | HANDOFF(successor, deadline now+20 s) | `yield` to holder |
| HELD/HANDOFF | alarm at `expires_at` | | FREE | `last_release_reason = "expired"`, election tick |
| HANDOFF | `renew(holder, e)` | | HANDOFF | Reply `yield:true` again |
| HANDOFF | `release(holder, e, handoffId)` | | FREE, `offered_to = successor` | successor acquires → HELD(successor, e+1) |
| HANDOFF | `handoff_deadline` passes | | HELD (unchanged holder) | Successor waits for expiry; holder probably dead |
| HANDOFF | successor loses eligibility | | HELD | Cancel yield (`{t:"lease"}` broadcast) |
| any | revoke(holder) | | FREE, epoch+1 | election tick |

The DO keeps one alarm set to the earliest of `expires_at`, `offer_expires_at`, `handoff_deadline`, the next nonce purge, the next wait expiry and the cloud agent schedule.

Election tick runs after every status update, release, expiry, offer timeout, device revocation and pairing.

> Implementation note (relay 0.1, lease details): (1) A status or renewal from the holder with `eligible=false` frees the lease at once, so a holder that wants to hand over must upload its handoff and call `release` first; a `release` after the lease was already freed returns `409 lease_lost` and clients treat it as done. (2) `release.reason` is `[a-z_]{1,32}`; `yield`, `idle` and `shutdown` leave eligibility alone, every other reason also sets the 10 s re-acquire debounce, and `ineligible` marks the device ineligible until its next status. Except for `yield`, the releaser is skipped for offers for 60 s (it must not be offered the lease it just gave up). (3) After a `HANDOFF` deadline passes without release the holder is not asked to yield again within the same epoch. (4) `409 not_best` carries `best` (device id or null) inside `error`; `409 lease_held` and `lease_lost` carry `epoch`. (5) Offers are re-evaluated on every request and timer, an offer to a device that is no longer eligible is withdrawn. (6) `tier` in a status must match the device role (`owner` is `human`, `agent` is `agent`), otherwise `400`. (7) `eventsCursor`, `waitsCursor` and `viewSeq` in status replies are the relay-wide maxima.

### 4.4 Device-side lease client

States: `standalone` (relay not configured), `connecting`, `follower`, `acquiring`, `holder`, `yielding`, `degraded`.

```
 connecting --hello ok--> follower --offer / best--> acquiring --200--> holder
     ^                       ^  ^                        |                |
     |                       |  +------409---------------+                |
     |                       +---- release done / lease_lost / fence -----+
     |                       |                                            |
     |                       +---- yielding <------- yield ---------------+
     |                                (upload handoff, release)
     +--- relay back ---- degraded <--- relay unreachable >= 120 s --- any
```

Holder rules:

- Uses `ContinuousClock` (keeps counting during sleep on Darwin; boot-time clock on Linux) for every lease deadline. Wall-clock time is never used for lease decisions.
- `deadline = lastSuccessfulRenewSentAt + TTL - FENCE_MARGIN`. Before each GitHub request batch (each `Engine.poll` phase and each `pollWaiters`) the holder checks `now < deadline - 2 s`; otherwise it aborts the poll and goes to `follower` (self-fencing).
- Renews every 15 s. On `409 lease_lost`, stops immediately and discards unpublished results.
- Releases at once (`POST /v1/lease/release`) when it becomes ineligible: Mac `willSleep`, iOS scene enters background (inside a `beginBackgroundTask` window), user turns off "Poll from this device", account mismatch, token failure. Release carries a handoff id when one could be uploaded within 3 s; otherwise it releases without one (the last periodic handoff is used).
- Publishes a view after every poll and a handoff every 300 s and on yield/release.
- Believes a lease epoch the relay announces (acquire reply, `lease` message, status reply) only when it is at most 1000, plus 0.2 per second since the highest one seen, above that highest one (the first epoch seen is the baseline; after a restart the baseline is the highest lease epoch the receiver persisted for a view or handoff under the current vault epoch, so a restarted device cannot be handed a huge epoch as a fresh baseline), and not above `2^40`. The relay raises the epoch once per takeover and a takeover takes more than 10 s (offer timeout), so the allowance is faster than any honest relay; an announcement beyond it is dropped with one log line (`lease epoch refused`), and an acquire reply with such an epoch does not make the device the holder (the grant runs out on its own). Without the limit a relay could announce an epoch near the receivers' range limit (3.4), so that the views and handoffs of a holder using it exhaust the counters. Known limit: a relay that raises the epoch by exactly the allowance each time still gets through; that is as fast as honest takeovers can go, and the receivers' own bound (`2^40`) is far above what it can reach this way.

### 4.5 Device status and scoring

Scoring runs on the device (`LeaseScore.compute` in `WaitBoardRelay`, one implementation shared by all platforms). The relay receives only `eligible`, `score`, `tier`, `viewing` and `ineligibleReason`, and compares numbers. The raw inputs go into the encrypted `deviceStatus` object for the UI.

Inputs (`DeviceConditions`):

| Input | Mac source | iOS source | Agent |
|---|---|---|---|
| `available` | not asleep (`NSWorkspace.willSleep/didWake`) | scene phase `.active` | process running |
| `power` | IOKit `IOPSCopyPowerSourcesInfo`: AC / battery % | `UIDevice.batteryState/Level` | AC |
| `lowPower` | `ProcessInfo.isLowPowerModeEnabled` (macOS 12+) | same | false |
| `thermalCritical` | `ProcessInfo.thermalState == .critical` | same | false |
| `network` | `NWPathMonitor`: satisfied, interface type, `isExpensive`, `isConstrained` | same | satisfied |
| `userActive` | `CGEventSource.secondsSinceLastEventType(.combinedSessionState, ...)` < 120 s | foreground and unlocked | false |
| `viewing` | panel open | foreground | false |
| `canRunInBackground` | true | false | true |
| `githubOK` | a GitHub token is stored on this device, the last GitHub request was authenticated, and `viewer.login` equals the relay's `ownerLogin` (in `sharedPrefs`) | same | same (an agent does not start without a token) |
| `userAllowsPolling` | setting "Poll GitHub from this device" (default on) | same, default on | n/a |

Eligibility gates (all must hold, otherwise `eligible=false` with the first failing reason code):

A device without a usable token (none stored, or `userAllowsPolling` off) never sends `acquire`, and a holder that loses its token or its setting releases the lease at its next tick (with a handoff when one can be uploaded in time). The decision uses local state only; nothing the relay returns can say a device has a token. A device with no token reports `github_auth`.

| Gate | Reason code |
|---|---|
| `available` | `asleep` / `background` |
| `githubOK` | `github_auth` / `account_mismatch` |
| network satisfied | `offline` |
| not `thermalCritical` | `thermal` |
| battery ≥ 10% or charging | `battery` |
| iOS: not `isConstrained` (Low Data Mode) unless allowed | `low_data` |
| `userAllowsPolling` | `disabled` |
| protocol supported by relay | `protocol` (set by relay) |

Score for human devices (tier `human`):

| Component | Points |
|---|---|
| Kind: Mac | +60 |
| Kind: iPhone | +35 |
| Power: on AC / charging | +40 |
| Power: battery ≥ 50% | +15 |
| Power: battery 20–49% | +5 |
| Power: battery < 20% | −30 |
| Low Power Mode | −30 |
| Network: Wi-Fi or Ethernet | +20 |
| Network: `isExpensive` (cellular, hotspot) | −10 |
| `userActive` | +15 |
| `canRunInBackground` | +20 |

Examples: Mac on AC, Wi-Fi, in use = 155; same Mac, user away = 140; iPhone in foreground, Wi-Fi, 80% = 85; iPhone charging on Wi-Fi = 110; Mac on battery at 15% = 85.

Agents (tier `agent`): VM agent score 20, cloud agent score 10. Tiers compare first: an eligible human always beats an agent. The VM agent beats the cloud agent because it keeps end-to-end encryption and costs nothing extra.

Best candidate: highest `(tier, score)`, ties broken by smaller `deviceId`. Only devices with `eligible=true` and a status younger than `STATUS_FRESH` count.

### 4.6 Hand-over rules

1. **Loss of eligibility**: the holder releases immediately. No minimum hold.
2. **Agent to human**: an agent holder yields as soon as any human device is eligible (no margin, no minimum hold).
3. **Human to human**: a challenger triggers HANDOFF only when `challenger.score >= holder.score + 25` and the holder has held the lease for ≥ 120 s. Both values are re-checked when the yield completes.
4. **Cloud to VM agent**: like rule 3 with margin 0 and minimum hold 120 s.
5. A device that released because of ineligibility may not acquire again for 10 s after it becomes eligible again (debounces lid open/close and quick app switches).

### 4.7 Fencing

- `POST /v1/blobs/view`, `PUT /v1/blobs/handoff/...`, `POST /v1/events` carry `leaseEpoch` in the body and the envelope. The relay accepts them only if the sender is `holder`, `leaseEpoch == epoch`, state is HELD or HANDOFF, and `serverNow < expires_at`. Otherwise `409 stale_epoch`, and the device moves to `follower`.
- Views also need `seq > lastViewSeq` for the same epoch (`409 stale_seq`).
- Followers apply a view only if `(leaseEpoch, seq)` is greater than the last applied pair (3.4), which protects against a relay replaying old blobs.
- Waits and manifests are not lease-bound (any device may write its own).

### 4.8 Clock skew

- Lease expiry and every timeout are decided on the relay's clock only.
- The relay returns durations (`ttlMs`, `retryAfterMs`), never absolute deadlines, to devices. Devices convert them with `ContinuousClock`.
- The holder's fence is computed from the send time of its renewal, which is earlier than the relay's receive time. So the holder's local deadline is always earlier than the relay's `expires_at - FENCE_MARGIN`, whatever the wall clocks say.
- Freshness shown in the UI and written to `state.json` ("last updated") is the older of two times, both converted to the local clock with the device's measured offset: the relay's `receivedAt`, and the `createdAt` the holder sealed into the view envelope (header, authenticated). A view sealed more than 120 s ahead of the relay's clock is refused. After a bare "nothing changed" post, the sealed time is that of the last full envelope and only vouches for the keep-alive period plus a poll (5.4), so a relay cannot keep an old view looking fresh by going on posting `viewAlive`.
- A device seals `createdAt` (and the `polledAt` it posts) on the relay's clock: its local time plus the measured offset, limited to ±60 s (`ViewFreshness.holderOffsetBudgetMs`); a follower limits the offset it applies when it reads a sealed time to ±60 s as well (`followerOffsetBudgetMs`). Both offsets are the relay's claim, so the budgets add up to the 120 s tolerance and no more: a relay cannot move a time by more than the skew it is allowed anyway, and an honest view is never refused because of what the relay reported. A holder whose own clock is off by up to 60 s still produces views that followers accept; a larger error is refused rather than corrected.
- Request timestamps tolerate ±120 s (2.4).

### 4.9 Relay outage, restart and eviction

- All relay state (devices, lease, nonces, blobs, events, waits) is in SQLite. A DO eviction, deploy or machine move loses only in-memory caches and open WebSockets. The constructor runs `ctx.blockConcurrencyWhile` to run migrations and load the lease row; the alarm survives.
- Hibernation (`ctx.acceptWebSocket`) keeps sockets across hibernation without holding the DO in memory. A deploy closes them; clients reconnect with exponential backoff 1, 2, 4 ... 30 s with ±30% jitter.
- During an outage the holder's renewals fail; it self-fences after 30 s. If the relay returns before `expires_at`, renewals succeed and nothing changes. If it returns after, the alarm fires (or the next request finds the lease expired) and an election runs.
- Node relay: identical, with `setTimeout` instead of alarms; on start it recomputes the next alarm from the tables.

### 4.10 Degraded standalone and rejoin

When a device has not reached the relay for `DEGRADED_AFTER` (120 s), it enters `degraded`:

- It polls GitHub only for **local demand**: the Mac has live `waitboard wait` request files, or the user is `viewing` this device (panel open, iPhone foreground). Without local demand it polls nothing and shows the last view with a banner "Relay unreachable. Showing data from 4 min ago."
- Intervals: the standalone `PollPolicy` result, but at least 60 s for the board, at least 30 s for wait targets (the CLI's own fallback rate), and nothing at all when the account's remaining fraction is ≤ 30%.
- Agents never enter degraded mode. Without the relay they stop polling.
- It runs its own local `NotifyEngine` with its own `History.notified` keys; events carry deterministic ids (7.5), so a later duplicate from the relay is dropped on this device.
- Rejoin: as soon as any relay request succeeds, the device finishes the in-flight poll, stops degraded polling, sends its status, then follows the normal client flow. If it becomes holder and the relay's latest handoff is older than its own local state, it publishes from its local state; otherwise it imports the relay's handoff. If someone else holds the lease it discards its poll state and applies the next view.

Two devices that both lost the relay can poll at the same time in degraded mode. That is bounded by the rules above (local demand only, slow intervals, quota floor) and is the price of staying useful during a relay outage.

### 4.11 Quota protection across devices

- The authority is GitHub's response headers (`x-ratelimit-remaining`, `-limit`, `-reset`, `-resource`), per resource (core and graphql), which are account-wide.
- Every view and handoff carries the holder's last `RateInfo` for both resources with the relay receive time. A new holder seeds `GitHubClient` with the handed-over values (if `resetAt` is still in the future) before its first request, so `PollPolicy` starts at the right interval instead of 15 s.
- The self-imposed budget (`usedThisHour > 650` → 300 s) counts WaitBoard's spend across holders: the handoff carries the usage events of the last 2 hours (aggregated per minute and category), which the new holder imports into its `UsageMeter`.
- Degraded spend on other devices is not merged (bounded by 4.10); the account headers still reflect it.
- When the account fraction is ≤ 10%, the holder sets `quotaLow` in its view; devices show the existing rate-limited banner, and the cloud agent is not started for idle sweeps (8.3).

### 4.12 Edge cases (each is a test)

Test levels: **R** relay unit/contract test with a fake clock; **S** Swift unit test of the lease client with fake transport and clock; **E** end-to-end harness (section 14, phase 1a item 7) with the Node relay, simulated devices and a fake GitHub that records which device made each request.

| # | Scenario | Expected behaviour | Level |
|---|---|---|---|
| L1 | Mac holder, lid closed | `willSleep` → handoff upload (≤ 3 s) and release; iPhone (if foreground) or VM agent offered within 1 s; fake GitHub sees no Mac request after the release | S, E |
| L2 | Mac asleep, iPhone holder goes to background | iPhone releases in its background task; VM agent acquires within 20 s; or cloud agent started, acquires within 60 s | E |
| L3 | Two devices call acquire in the same millisecond | DO serializes; exactly one 200 (the best by `(tier, score, id)`), the other `409 not_best` or `409 lease_held` | R |
| L4 | Holder loses network but can still reach GitHub (relay path broken) | Holder stops GitHub requests no later than 30 s after its last successful renewal; relay grants the lease no earlier than 45 s after it; fake GitHub shows no overlap | S, E |
| L5 | Upload with an old epoch after takeover | `409 stale_epoch`; sender becomes follower; followers never see the blob | R, E |
| L6 | Mac wakes while iPhone (score 85) has held the lease for 60 s | No change until iPhone has held 120 s; then HANDOFF, iPhone uploads handoff and releases, Mac acquires epoch+1 with warm state | R, E |
| L7 | Mac wakes while the cloud agent holds the lease | Agent yields at once (rule 2); Mac holds within 5 s; DO stops the container after the 5 min linger | R, E |

> Implementation note (L7): the agent has no WebSocket, so it learns of the yield from its next renew reply, at most `RENEW_EVERY` (15 s) later. "Within 5 s" holds for agents only if the relay also answers a heartbeat early; the implemented bound is 16 s.
| L8 | Cloud agent cold start | From "no eligible device" to first GitHub request ≤ 60 s; lease FREE during start; no device polls meanwhile | E (CF) |
| L9 | Relay unreachable for everyone for 10 min | Holder stops after 30 s; after 120 s devices with local demand poll at degraded rates; agents stop; after recovery exactly one holder within 20 s and degraded polling stops | S, E |
| L10 | DO restarts (deploy) while a lease is held | Lease row persists; holder renews over HTTP while its WebSocket reconnects; no epoch change, no new grant | R (pool-workers) |
| L11 | Holder crashes without releasing | Lease expires 45 s after the last renewal; next candidate acquires, imports the periodic handoff (≤ 5 min old) | R, E |
| L12 | Yield requested but holder dies before releasing | HANDOFF deadline (20 s) passes; state returns to HELD until expiry; successor acquires after expiry | R |
| L13 | Holder revoked | Lease FREE, epoch+1 immediately; revoked device's next request `401 revoked`; its uploads rejected | R |
| L14 | Device clock 10 min fast | First request `401 clock_skew`; retry with offset succeeds; lease behaviour unaffected | S, R |
| L15 | Replayed signed request | Second copy `401 replay` | R |
| L16 | iPhone flaps foreground/background every 3 s | Releases each time; 10 s re-acquire debounce prevents it holding again until stable; holder elsewhere keeps the lease | R, S |
| L17 | Offered device does not acquire (app suspended) | After 10 s (20 s for agents) the next candidate is offered; skipped device ignored for 60 s | R |
| L18 | Account quota ≤ 10% at hand-over | New holder's first interval is 300 s (seeded `RateInfo`), not 15 s | S |
| L19 | Two devices with different GitHub accounts | The mismatching device reports `account_mismatch`, is never elected; UI explains | S |
| L20 | Handoff blob from a newer schema | Older device ignores it and cold-starts; no crash, no duplicate notifications for failures older than 120 s | S |


> Test map (integration, relay 0.1 + Swift 0.1). Swift names are in `Tests/WaitBoardRelayTests/LeaseScenarioTests.swift` (`testLn_...`, in-process fake relay); TS names are scenario titles in `relay/test/support/suite.ts`, which runs on Node + better-sqlite3, Node + node:sqlite and workerd. "e2e" is `scripts/relay-e2e.sh` (real Worker, Mac app, agent; the agent runs natively on the Mac by default and in a container with `--docker`, which is for release checks). Linux unit tests run on the home server with `scripts/linux-test-remote.sh`; `scripts/linux-test.sh` (local Docker) is for release checks only.

| # | Swift test | TS test (title starts with) | e2e |
|---|---|---|---|
| L1 | `testL1_macLidClosedHandsOverWithinASecondAndStopsPolling` | `L1 (relay side)` | hand-over 1 (simulated sleep) |
| L2 | `testL2_phoneToBackgroundThenVMAgentTakesOverWithin20Seconds` | `L2 (relay side)` | n/a (iOS) |
| L3 | `testL3_simultaneousAcquireGivesExactlyOneWinner` | `L3` | |
| L4 | `testL4_holderStopsGitHubBefore30sAndRelayGrantsNoEarlierThan45s` | `L4 (relay side)` | |
| L5 | `testL5_uploadWithOldEpochAfterTakeoverIsRejected` | `L5` | |
| L6 | `testL6_betterDeviceWaitsForTheMinimumHoldThenTakesOverWithHandoff` | `L6` | hand-over 2 (Mac takes the lease back) |
| L7 | `testL7_macWakingTakesTheLeaseFromTheCloudAgentAtOnce` | `L7` | |
| L8 | `testL8_cloudAgentColdStartReachesGitHubWithin60sWhileNobodyElsePolls` | `L8 (relay side)` | n/a (cloud) |
| L9 | `testL9_relayOutageStopsHolderThenDegradedLocalDemandThenOneHolder` | `L9` | |
| L10 | `testL10_relayRestartKeepsTheLeaseWithoutANewEpoch` | `L10` (also in the workerd pool) | |
| L11 | `testL11_holderCrashLeaseExpiresAt45sAndNextImportsTheLatestHandoff` | `L11` | |
| L12 | `testL12_yieldRequestedButHolderDiesHeldUntilExpiryThenSuccessorAcquires` | `L12` | |
| L13 | `testL13_revokedHolderFreesLeaseAndItsRequestsAreRefused` | `L13` | revocation (the agent leaves) |
| L14 | `testL14_deviceClockTenMinutesFastRetriesWithTheMeasuredOffset` | `L14` | |
| L15 | `testL15_replayedSignedRequestIsRejected` | `L15` | |
| L16 | `testL16_flappingPhoneNeverRegainsTheLeaseWithinTheDebounce` | `L16` (two scenarios) | |
| L17 | `testL17_offeredDeviceThatDoesNotAcquireIsSkippedAndTheNextOneIsOffered` | `L17` (two scenarios) | |
| L18 | none yet (quota at hand-over is engine behaviour: `P14` in Core tests covers the 304 accounting only) | none (client-side rule) | |
| L19 | `testL19_accountMismatchNeverGetsElected` | `L19` | |
| L20 | `testL20_handoffFromANewerSchemaIsIgnoredAndColdStarts` | `schema.test.ts` (relay stores the blob, never reads it) | |

## 5. Demand signals

### 5.1 Viewers

- A device sets `viewing=true` in its status when the panel opens (Mac) or the app enters the foreground (iOS), and `false` on close/background. Status is sent immediately on change.
- The relay keeps `demand = {viewers: count of fresh statuses with viewing, waits: count of unexpired waits, changedAt}` and pushes `{t:"demand", ...}` to the holder over WebSocket on change, and includes it in every renew reply (agents have no socket; they see it within 15 s).
- Holder behaviour: `viewers` going 0→≥1 triggers an immediate poll if the last one is older than 5 s (same rule as `Controller.pollNow`). While `viewers > 0`, `Engine` treats the board as active for `PollPolicy` (active interval, still capped by quota rules). This is a new `Engine.externalDemand` input; in standalone mode it stays false, so standalone behaviour is unchanged.

> Implementation note (relay 0.1, views): the stored view keeps the `seq` of the latest publication and the `envSeq` of the envelope it carries. An `unchanged` post (valid only after a changed view of the same lease epoch) advances `seq` and `receivedAt` but not `envSeq`; `GET /v1/blobs/view/latest` returns `{leaseEpoch, seq, envSeq, receivedAt, viewEnv}`, so followers compare `(leaseEpoch, seq)` for freshness and the envelope header for decryption.

### 5.2 Wait requests across devices

Flow when `waitboard wait` runs on a Mac that is not the holder:

1. CLI writes `wait-requests/<id>.json` and posts the distributed notification (unchanged).
2. The Mac app (follower) sees the new file and forwards it: `POST /v1/waits {id, expiresAt, envelope(type waitRequest, objectId "wait/<id>")}`. On 200 it adds `{id, status: "tracking"}` to the `waits` acks it writes into `state.json`, so the CLI's "app did not pick up the request within 45 s" rule is satisfied by the relay hand-over, not by the holder's first poll.
3. Relay stores it and pushes `{t:"wait", id}` to the holder; agents see `waitsCursor` advance in the renew reply.
4. Holder fetches `GET /v1/waits?after=<cursor>`, decrypts, appends to `Engine.waiters`, runs `pollWaiters` at once. The 30 s fast lane applies as today. Each wait goes through the same receiver as every other object: sealed under the current vault epoch, sender a trusted device, the `seq` (a millisecond clock) not ahead of this device's clock by more than a day and not below the newest one seen from that sender (a replayed older wait is dropped); a wait read again is deduplicated by id.
5. Holder's views include `runs`, `prs` and `acks` for the waited targets (the `WaitState` content).
6. The Mac app writes `state.json` from each applied view (5.3). The CLI reads it as before.

Storage bounds: a device may hold at most 100 live wait requests (`429 rate_limited` with `retryAfterMs` until the oldest expires) and 1 MiB of their envelopes (`413 payload_too_large`); refreshing an existing id costs nothing. Waits expire after at most 24 h, are purged on every request or alarm, and a revoked device's waits are deleted at once (2.7). The other tables are bounded by construction: one view, one prefs record, one manifest per device, 2 committed plus one pending handoff per holder, at most 1000 events (7 days), nonces only after a verified signature and at most 5 minutes of the device's request budget, pairings purged an hour after expiry.
7. When the request file disappears (CLI ended) or expires, the Mac app calls `DELETE /v1/waits/<id>`. The relay deletes expired waits on its alarm anyway.

If the Mac is the holder, nothing goes through the relay for its own CLI: it reads the files as today, and also publishes the waits so that a later holder continues them after a hand-over (waits are part of the handoff and of the relay's `waits` table).

### 5.3 `state.json` in relay mode

- Holder: written as today after each poll.
- Follower: written after each applied view, from the view's `waitState` part. `updatedAt` = view `receivedAt` converted to local time; `pollInterval` = holder's interval; `pid` = this app's pid. The holder sends a small `viewAlive` (5.4) after a poll whose view did not change, so `updatedAt` keeps moving and the CLI does not think the app is stuck.
- New optional field (schema stays `version: 1`; older CLIs ignore it):

```json
"source": {"mode": "relay", "holder": "iPhone", "holderKind": "ios", "degraded": false}
```

`mode` is `local` in standalone and degraded modes. Device names come from decrypted `deviceMeta`.

### 5.4 Unchanged views

The holder hashes the view plaintext. If the hash equals the last published one, it sends `POST /v1/blobs/view` with `{leaseEpoch, seq, unchanged: true, polledAt}` and no envelope. The relay updates `receivedAt` and broadcasts `{t:"viewAlive", seq, receivedAt}`.

> Implementation note (Swift 0.1, keep-alive): the relay only learns `receivedAt` from a bare post, and that is its own claim. So the holder posts the full envelope again (new `seq`, new sealed `createdAt`) when 60 s have passed since the last full one, even if the view did not change; the bare post is used in between. The follower reads the sealed time from the envelope it already has (authenticated, memoized per header) and shows `min(receivedAt, createdAt + 90 s)` for a bare post (`ViewFreshness`). No relay field is needed for this.

## 6. Hand-over state

### 6.1 What moves

Every type below gets `Codable` conformance in Core (today most are only `Equatable`): `CheckItem`, `CheckTarget`, `TrainComment`, `CheckSnapshot`, `ActionJob`, `ActionRunner`, `QueueSnapshot`, `TrainData` and its members, `TrainConfig`, `GitHubFailure`, `RateInfo`, `GanttJob`, `RunnerCountSample`.

View (`EngineView`, type 1):

| Part | Source |
|---|---|
| `snapshots`, `closedPRs`, `trainSnapshots` | `Engine` |
| `trainData`, `discoveredTrains` (configs only) | `Engine` |
| `queue`, `runnerOrgsDenied`, `knownArchs` | `Engine` |
| `failure`, `lastOK`, `polledAt`, `nextInterval` | `Engine` |
| `waitState` (runs, prs, acks, trains, rate) | `Engine.waitState()` |
| `rate` (rest, graphql) | `GitHubClient` |
| `historyDelta`: job samples, run samples, runner counts written since the previous view | `History` (new `changes(since:)`) |
| `quotaLow` | derived |

Handoff (`EngineState`, type 2) = view plus:

| Part | Source |
|---|---|
| ETag cache: `[path: {etag, body}]` with bodies pruned (6.2) | `GitHubClient` |
| Usage events, last 2 h, aggregated per minute and category | `UsageMeter` |
| Pacing: `trainAskedAt`, `queueAskedAt`, `runnersAskedAt`, `listedAt` (Engine and RunTracker), `waiterPolledAt`, `backfilledAt`, `pendingRuns` | `Engine`, `RunTracker` |
| RunTracker: `runs`, `failedJobs`, `prSnapshots`, `acks`, `firstSeen` | `RunTracker` |
| `knownJobs`, `deadRepos`, `runnerOrgsGone`, `lastCounts` | `Engine` |
| `waiters` | `Engine` |
| Notification state: `lastOutcome`, `recent`, `runnerAlerted`, `trainAlerted`, notified keys of the last 48 h, per-device mute summaries | `NotifyEngine`, `History.notified`, `DeliveryPlanner` |
| `historyTail`: job samples, run samples and runner counts of the last 24 h | `History` |

New Core API (all on the engine queue, not thread-safe, like the rest of `Engine`):

```swift
public struct EngineView: Codable { public static let schema = 1; ... }
public struct EngineState: Codable { public static let schema = 1; public var view: EngineView; ... }

extension Engine {
    public func exportView(since: History.Cursor?) -> (EngineView, History.Cursor)
    public func applyView(_ v: EngineView)          // follower: replaces observable state, ingests historyDelta
    public func exportState() -> EngineState        // holder: for handoff
    public func importState(_ s: EngineState)       // new holder: warm start
}
extension GitHubClient {
    public func exportCache(prune: (String, Any) -> Any) -> [CachedResponse]
    public func importCache(_ entries: [CachedResponse])
    public func seedRates(rest: RateInfo?, graphql: RateInfo?)
}
```

### 6.2 Size estimate and pruning

Raw GitHub bodies in the ETag cache are large, mostly because of nested repository objects and `*_url` fields:

| Cache entry | Count (typical / max) | Raw each | Pruned each |
|---|---|---|---|
| `actions/runs?per_page=30` (RunTracker) | 12 / 12 | ~240 KB | ~18 KB |
| `actions/runs?status=queued|in_progress` | 24 / 24 | 0–50 KB | 0–4 KB |
| `actions/runs/{id}/jobs` | 10 / 30 | ~20 KB | ~3 KB |
| `orgs/{org}/actions/runners?per_page=100` | 2 / 6 | ~50 KB | ~10 KB |
| `pulls?state=open&base=...` (train) | 2 / 6 pages | ~600 KB | ~25 KB |
| `contents/.github/merge-train.json` | 12 / 12 | ~3 KB | ~2 KB |

Raw total: about 4–6 MB. Pruned: 300–600 KB. After deflate (JSON with repeated keys compresses about 5×): **60–150 KB typical, under 1 MB worst case**. View alone: 50–150 KB raw, **10–30 KB compressed**.

Pruning is a per-endpoint whitelist of the keys the parsers read (`RunTracker.parseRun`, `ActionsParser`, `TrainFetcher`, `RepoDiscovery`). Rule for the implementer: for each endpoint family there is a fixture test asserting `parser(prune(body)) == parser(body)`. Endpoints without a whitelist are not exported (their next request is a charged 200). Backfill listings (`created=>=...`) are never exported: their query changes over time.

### 6.3 Compression and chunking

- Deflate before encryption (flag bit0). Darwin's `Compression` framework and `NSData.compressed` do not exist on Linux, so Core gets a `CZlib` system-library target (module map linking `z`; zlib ships with macOS, iOS and every Linux image used here).
- Limits: SQLite-backed DO rows and values are capped at 8 MB; WebSocket messages the DO receives are capped at 32 MiB. The relay stores blobs in chunks of at most **1 MiB** (rows in `blob_chunks`), and rejects blobs over **16 MiB** (`413`). Views over 1 MiB are an error on the holder side (logged, not published) because a view that large means a bug.
- Upload: views ≤ 1 MiB in one `POST`. Handoffs: `POST /v1/blobs/handoff` returns a `blobId`; `PUT .../chunks/{n}` for each 1 MiB piece; `POST .../commit {chunks, sha256}`. Only a committed handoff replaces the previous one. The relay keeps the latest 2 handoffs and the latest view.
- WebSocket delivery: the `view` message carries the envelope inline when it is ≤ 64 KiB; otherwise just `{seq, size}` and followers `GET /v1/blobs/view/latest`.

### 6.4 After a vault rotation

A handoff is sealed under the vault epoch of its holder and a receiver reads only the epoch it holds (3.4), so a handoff that was uploaded before a rotation cannot be imported after it, even one the previous holder sealed a second before. The first holder of epoch `k+1` therefore always cold-starts: it polls GitHub from nothing, rebuilds the quota interval and loses the run and PR history that was in the handoff, until it uploads its own periodic handoff under `k+1`. Followers lose nothing they cannot rebuild: the next view arrives under `k+1`. This is the price of not trusting the sender field of an envelope that a revoked device can seal (2.7 step 5); revocations are rare, a cold start costs one polling round, and the alternative would let a revoked device choose the state of the next holder.

## 7. Live updates and push

### 7.1 WebSocket

- DO side: `ctx.acceptWebSocket(server, [deviceId])`, `serializeAttachment({deviceId, kind, connectedAt})`, handlers `webSocketMessage`, `webSocketClose`, `webSocketError`. `ctx.setWebSocketAutoResponse(new WebSocketRequestResponsePair('{"t":"ping"}', '{"t":"pong"}'))` so keep-alives do not wake the DO.
- Clients send `{"t":"ping"}` every 30 s and reconnect when 2 pongs are missed.
- On connect the server sends `hello` with the current lease, demand, latest view seq, vault epoch and events cursor. Clients then fetch anything newer over HTTP.
- Apple clients use `URLSessionWebSocketTask`. The Linux agent does not open a WebSocket (heartbeats only), which keeps it off the uncertain `URLSessionWebSocketTask` support in swift-corelibs-foundation.

### 7.2 Events

Notifications are produced by the holder only.

- `NotifyEngine` is changed to emit `NoticeEvent` values (structured, locale-independent) instead of finished strings: kind, row key, entries (label, short, failed, failed names, check count, duration, session name, URLs), counts. A `NoticeRenderer` in Core turns a `NoticeEvent` into today's `Notice` text with `L()`/`LF()`. Rendering happens on the receiving device, in its language. A regression test asserts `NoticeRenderer.render(event)` equals the current `Notice` for every fixture in `NotifyTests`.
- In relay mode the holder runs `NotifyEngine` with all notification kinds on, no quiet hours and no mute, so it finds every candidate. Then `DeliveryPlanner` (new, Core) applies each device's own preferences from its manifest (`notifyCIFailed`, `notifyCIDone`, `notifyRunnerQueue`, `notifyTrainStall`, `ciScope`, quiet hours in that device's time zone, `mutedUntil`) and decides the target list. `Prefs.inQuietHours` gets a `timeZone` parameter. Per-device mute summaries ("While paused: ...") are computed by the planner and kept in the handoff.
- `POST /v1/events {leaseEpoch, events: [{id, collapseId, targets: [deviceId], envelope, live?, liveWidget?}]}`. `live` (`start`, `update` or `end`) marks a Live Activity stage (7.5). `liveWidget` is the card sealed for the one target phone (base64url, 38 to 3,072 characters, only with `live` and exactly one target, else `400`); the relay puts it into the push's content state and cannot open it. The relay stores each event (kept 7 days or the newest 1,000) and fans it out to each target: WebSocket if the target has an open socket, otherwise APNs if the target is iOS with a token, otherwise nothing (the device fetches `GET /v1/events?after=<cursor>` when it reconnects).

### 7.3 Event ids

- `collapseId` = the notice id (`Notice.id`; a merged CI notice keeps its id while it grows). Used as the local notification identifier on Mac and iOS and as `apns-collapse-id`, so an updated notice replaces the earlier banner instead of adding one.
- `id` (unique) = base32 of the first 16 bytes of `SHA-256(collapseId || "|" || sorted underlying dedupe keys)`, where the dedupe keys are the existing `History.notified` keys (`"<row>:<sha>:fail"`). Two holders that report the same failure (for example during degraded overlap) produce the same id.
- Every device keeps `delivered_events(id PRIMARY KEY, at)` in its History database (iOS: in the app group container so the NSE shares it), pruned after 7 days, and never shows an id twice.
- A device that receives events older than 10 minutes (after waking, after reconnecting) does not raise banners for them. It counts them into one summary notice ("While you were away: 2 failed, 3 passed"), using the same summary composer as the mute summary.

### 7.4 Routing policy

Holder-side, per event:

- Setting "Notify on" (shared, default **the device you are using**): if any human device reports `userActive` (Mac input within 120 s, or iPhone in the foreground), only those devices are targeted. If none is active, all human devices that allow the kind are targeted.
- Alternative value **all devices**: every device whose own preferences allow the kind.
- Agents are never targets.

> Implementation note (the audience is sealed): the relay routes and pushes by the clear `targets` of the post, but the event body is `{targets, event}` sealed under the vault key. A device that opens an event whose sealed `targets` are not empty and do not include its own id refuses it (`notTarget`), so a relay cannot redirect an event to a device the holder did not choose; empty means broadcast. This changes the plaintext of type 3 (the body gained a level); there is no migration, events are short lived.

### 7.5 APNs

- Credentials (Cloudflare): Worker secrets `APNS_KEY_P8` (the .p8 contents), `APNS_KEY_ID`, `APNS_TEAM_ID`, `APNS_TOPIC` (iOS bundle id). Node: the same as env vars or files (`APNS_KEY_P8_FILE`). Never stored in SQLite.
- JWT: ES256 over `{iss: TEAM_ID, iat}` with header `{alg: ES256, kid: KEY_ID}`, signed with WebCrypto ECDSA P-256 (PKCS#8 import of the .p8). Cached in memory and in the DO for 50 minutes (APNs accepts tokens up to 60 minutes old and rejects refreshing more often than every 20 minutes).
- Device registration: iOS calls `PUT /v1/devices/self/push {token, environment: "sandbox"|"production"}` after `didRegisterForRemoteNotificationsWithDeviceToken`. Relay stores it in clear (it must).
- Request: `POST https://api.push.apple.com/3/device/<token>` (sandbox host for `environment = sandbox`), headers `apns-push-type: alert`, `apns-priority: 10`, `apns-topic`, `apns-collapse-id: <collapseId>` (≤ 64 bytes), `apns-expiration: now + 1 h`.
- Payload (must stay ≤ 4 KB; the envelope of one event is 0.5–1.5 KB):

```json
{
  "aps": {"alert": {"title": "WaitBoard", "body": "CI update"}, "mutable-content": 1, "thread-id": "wb"},
  "wb": {"v": 1, "id": "<event id>", "e": "<envelope, base64url>"}
}
```

  The placeholder text is what the user sees if decryption fails; it says nothing about the content. Every push uses the same priority and placeholder, so the relay does not reveal failure versus success.
- Notification Service Extension: reads the vault keys from the shared Keychain access group and `delivered_events` from the app group; decrypts; renders with `NoticeRenderer` in the device language; sets `title`, `body`, `sound` (only for failures, as on the Mac), `interruptionLevel` (`.active` for failures, `.passive` for passes) and `threadIdentifier` (the row key); marks the id delivered. If the id was already delivered, it replaces the content with the same rendered text under the same collapse id (iOS cannot drop a notification from an NSE without the filtering entitlement; the collapse id makes it replace, not duplicate).
- Responses: `410 Unregistered` or `400 BadDeviceToken` → delete the token. `429`/`5xx` → retry once after 1 s, then drop (the device catches up from `GET /v1/events`).
- Transport: APNs accepts only HTTP/2. The relay code splits into a shared core (`core/apns.ts`: provider token, payloads, headers, response mapping, `ApnsSender`) and an `ApnsTransport` (one HTTP/2 POST). Node uses `node:http2`, one session per APNs host, reused and reopened after a close or GOAWAY (`node/apns-http2.ts`).
- Workers transport: the Cloudflare relay sends with plain `fetch()` (`cloudflare/apns-fetch.ts`, an `ApnsTransport` under the same `ApnsSender`). Basis: the Workers port of apns2, `@fivesheepco/cloudflare-apns2` v13, sends to APNs with `fetch()` alone (`dist/apns.js`, `send`), which implies a Worker's fetch negotiates HTTP/2 with APNs; Cloudflare's own documentation does not state it (its only remark on outbound protocol, Workers changelog 2019-09-19, says HTTP/1.1 to origins, and is old). This is indirect evidence. **Verify before relying on it**: `relay/scripts/apns-probe/` is a throw-away Worker that sends a made-up provider token to a made-up device token; an APNs JSON answer (`InvalidProviderToken`, `BadDeviceToken`, ...) proves the transport and needs no `.p8`. Only if the probe fails, push from the Node relay or the push gateway (section 15, decision 3). Enabling: `APNS_ENABLED=true` plus the secrets `APNS_KEY_P8`, `APNS_KEY_ID`, `APNS_TEAM_ID`, `APNS_TOPIC`; without all of them APNs is off (`features.apns` false).
- Responses (`ApnsSender`): `410` or `Unregistered` or `400 BadDeviceToken` → `unregistered` (the relay deletes the token); `403 ExpiredProviderToken` → sign a new provider token and try once more; `429` and `5xx` and network errors → `retry` (the relay retries once after 1 s, then drops); anything else → `error` (logged, dropped). A payload over 4 KB is dropped without a request.
- Environment: the host follows the `environment` the device registered with.

#### Live Activity push

The user decided that a Live Activity starts automatically when "notify me when done" is on. The holder posts an event with `live: "start" | "update" | "end"` (7.2); the relay delivers it like any event (WebSocket when the target has a socket, which is when the app is in the foreground and drives the activity itself) and otherwise sends a `liveactivity` push, not an alert:

- Registration: `PUT /v1/devices/self/push {token, environment, liveActivityStartToken?, liveActivityToken?}`. The start token is the iOS 17.2 push-to-start token; `liveActivityToken` is the update token of the running activity. The PUT replaces the whole registration, so omitting a token clears it. The app sends it again whenever either token changes.
- Routing: `start` → push-to-start token; `update` and `end` → the activity token. No token, no push. After a successful `end`, or on `410`/`BadDeviceToken`, the relay forgets that activity token (only if it is still the same value).
- Headers: `apns-push-type: liveactivity`, `apns-topic: <bundle>.push-type.liveactivity`, priority 5 for `update` and 10 for `start` and `end`, same collapse id and expiration as an alert.
- Payload: `aps: {timestamp, event, "content-state": {v: 2, id, c, s, w}}`, plus `stale-date` (8 h) for `start` and `update` and `dismissal-date` (5 min, the lock screen linger) for `end`. `start` also carries `attributes-type` (`WaitBoardActivityAttributes`, must equal the Swift type name), empty `attributes` and the same placeholder alert as a regular push (iOS requires an alert on a push-to-start). The relay builds the content state from the post: `id` is the event id, `c` its `collapseId`, `s` its `live` stage and `w` its `liveWidget`, all untouched. A `live` post without `liveWidget` (an older holder) is stored and delivered over the socket but never pushed, and `ApnsSender` refuses one. The vault-sealed `e` of the event is not in the push: the widget cannot read the keychain, so it could not open it. The Swift `ContentState` is `{v, id, c, s, w}` (`LiveActivityWire`); a content state of an older build (`{v: 1, id, e}`) decodes to an empty one and draws the placeholder.
- Why a key of its own (decided 2026-12-07, found on a device): while a Live Activity renders, `SecItemCopyMatching` fails with `errSecNotAvailable` (-25291), and neither the app group defaults nor the ledger can be written, but the app group defaults and the files of the app group container can be read, also while the phone is locked. Each iPhone therefore has a widget key, `liveKey` (32 random bytes), and the card is sealed for that phone alone under it.
- The widget key: made by the app when the phone enrolls (a phone that enrolled before gets one at its first start after the update). Kept in a file of the app group container (`<group>/WaitBoard/live/live-key.bin`), file protection `completeUntilFirstUserAuthentication` (readable while locked, not before the first unlock after a restart; the widget then draws the placeholder), written by the app only, and the `live/` directory and both files are excluded from backups (`isExcludedFromBackup`, set again after every write), so the key is not copied into an iCloud or computer backup. Beside it a non-secret `device-id` file holds this device's relay id (the target). It is deleted on leave and on revocation, and made again (a new key, published again) when the vault epoch changes (a revoked device keeps the old vault key and could read the old metadata) and when the files belong to another device. After a rotation the phone seals its metadata again (`resealAfterRotation`) without the old `liveKey`: a key that the old vault key could read is never published under the new epoch, and the key made for the new epoch is published by the next round. Until then the holders see no key and send that phone no card. The key is never logged, never in an error text and never leaves the phone except inside its own sealed `deviceMeta` (`PUT /v1/devices/self/meta`, vault key, so every device of the vault can read it, which is what the holders need), as `liveKey` (base64url, 43 characters). A phone publishes it with its own name (kept locally; with no name known yet it waits). The relay sees neither the key nor a card.
- Key changes and running cards (decided 2026-12-07: no grace period for the old key). A new key is made in three cases: there is none, the files belong to another device (a new enrollment), and the vault epoch changed. The vault only rotates after a revocation, and a revoked device keeps the old vault key and can read the old `deviceMeta` of every phone, so the old key of every remaining phone is exposed to it (and to a relay that colludes with it). Keeping the old key for a grace period would keep exactly the key the rotation is meant to retire, and the first two cases leave no old key worth keeping. A card that was sealed under the old key therefore draws the placeholder until the next card, sealed by a holder under the new key, arrives (the phone publishes the key on its next 30 s round and a holder reads it on its next device list, so about a minute at worst). The cost is accepted. A two-key window (`live-key.prev`) would only make sense for a key change that is not security driven, and none exists yet; if one is added, the revocation case must still drop the old key at once.
- The card: `w = base64url(nonce || ChaCha20-Poly1305(liveKey, nonce, aad, plaintext) || tag)` with a fresh random 12 byte nonce for every seal (never reused), `aad = "wb-live-v2" || (u16be length || utf8)` for the target device id, the collapse id and the stage, so a relay cannot hand a card to another phone, and cannot alter the collapse id or stage a card was sealed with. This is what the seal guarantees and no more: the widget takes `c` and `s` from the content state, which the relay writes, and it cannot see the APNs event type, so the seal does not stop a relay from moving a genuine card of this phone to another activity or sending an `update` card with an `end` push (see Binding and replay). The plaintext is `{"sealedAt": <ms>, "state": <LiveActivityState>}` (canonical JSON, dates as in the wire format of the state), `sealedAt` being the holder's relay-corrected clock. `w` is at most 3,072 characters (the relay refuses more); four rows of worst-case text measure up to about 2,400 characters of `w` and 2,740 bytes as a whole push-to-start payload (4,096 allowed; `LiveStateOpenerTests` measures it). `packages/relay-crypto/src/live.ts` and `Sources/WaitBoardActivity/LiveSeal.swift` are twins; `docs/relay/vectors/live-widget.json` and the conformance vectors `vectors/v1/live.json` (requirement 27) keep them byte for byte the same.
- Mixed versions: a holder sends a live stage only to a phone whose metadata has a valid `liveKey`. A phone of an older build has none and is not a target at all (it could not have drawn the card: its widget could not read the keychain), so the planner's memory never counts a `start` it did not get. An older holder posts `live` without `liveWidget`: the new relay does not push it. A phone that updated before the holder did shows the placeholder for a card of the old kind.

Holder planning (decided 2026-12-06; `packages/engine/src/live.ts` `LivePlanner` for the Node agent and the cloud agent, `Sources/WaitBoardActivity/LiveStagePlanner.swift` for the Mac, the iPhone and the Swift agent; `packages/engine/test/live/scenarios.json` drives both):
- One activity at a time, for the first CI row with "notify me when done" on that is running or queued. `start` when there is none and such a row appears (a CI that is already over when first seen starts nothing); `end` when the row reaches a final state (`passed`, or `failed` as soon as one job has failed), or has left the board (the result list tells how it ended, otherwise it closes as passed). A failure lists only the names of the failed jobs.
- `update` only when the content changed (phase, counts, the running/queued line, title, failed names; not the clock) and at least `LIVE_UPDATE_MIN_MS` = 60 s after the previous push, the start included. A held-back change is not lost: the next round compares against what was last pushed. `start` and `end` are never held back. `updatedAt` always moves forward by at least one whole second (the wire keeps seconds, the widget refuses an equal or older one).
- Targets: the user's iPhones that have `notifyCIDone` on, are not muted and published a widget key, never the holder itself (a phone that holds draws its own activity), never an agent or a Mac. Quiet hours and the "notify on" routing do not apply (the activity makes no sound, and the lock screen is where one looks). With no target nothing is planned and the planner's memory stays as it is (the device list may simply not be loaded yet); a CI that started while no phone wanted it has no memory, so a phone that turns the switch on later gets a `start` for what still runs.
- Clear fields of the post: `live` (the stage), `targets` (one phone), `collapseId` = `live-` + start time in base 36 (opaque; the same for every stage of one activity), `id` from the collapse id and `<collapseId>:<stage>:<updatedAt ms>` and the target (the relay stores an event id once, so each phone's post needs its own), `liveWidget` (the card for that phone, above). No row id, repo or ref anywhere in clear. The card is the `LiveActivityState` (`"type":"live"`); the event envelope of the post (vault key, for the socket and catch-up) carries the same state and is skipped by every notice reader. `line` in English from a TS holder and in the holder's language from a Swift one, `eta` absent (the long explanation sentence of the board row is not a lock screen text).
- The planner's memory travels in the handoff (type 2 body, `liveSummary`, a relay 6.1 addition written by every holder: `{track?: {liveId, pushedAt, state, tracked, started?}}`; `tracked` is every CI the holder follows, the ones beyond the card's four rows included; `started` is the sorted list of phones that were sent this activity's `start`, absent when not known, which counts every phone as started). The single-CI planner of an older build used `live` with another track shape; a holder of that build would fail to read a track of this shape, so it is a new key and `live` is never written: the old build sees no memory (not known), and this build ignores `live`. A new holder takes it over and sends only `update` or `end` for an activity that was started, never a second `start`. A handoff without `liveSummary` (an older build) means not known: the first row the new holder sees with a phone to tell is continued with an `update` (a push to the registered activity token only, so a phone that has no activity of that CI gets nothing, and the first update of a CI that was never started is lost; the next CI starts normally), and a holder that does not know either hands on without `liveSummary`. A holder that starts cold (no handoff at all) knows there is nothing. A holder that dies without a handoff leaves nothing to take over: a second `start` is then possible, which the phone closes (below). The cloud agent additionally keeps the memory in its runtime snapshot, which wins over the engine checkpoint because the checkpoint is taken before the round's stages are posted.
- iPhone: when a second activity with the same `rowId` is on screen (a push-to-start does not know the row, so the app learns it by opening the sealed state), the app ends the older one and keeps the one that started later (`LiveActivityDedupe`); it runs when the app comes to the foreground and when an activity appears.
- A phone that joins the activity later (it turned "notify me when done" on, or published its widget key, while the activity ran) never got the `start`, and an `update` goes only to a phone that has an activity. The planner therefore remembers which phones were sent the start (`started`, carried in the handoff, the same in the TypeScript and Swift planners: `LivePlanner.deliveries`, `LiveStagePlanner.deliveries`, driven by `scenarios.json`): a phone not in it is sent the current card as a `start` in the next round, instead of the planned `update` or, when nothing is planned, on its own. An `end` goes to every target. A holder after a handoff that did not say (`started` absent) counts every phone as started and records the phones of its first round.
- Rollback (the same in the Node and cloud agent and in the Swift holders): when no card of a round could be sealed, or the posts did not reach the relay, the planner's memory (the track, `started` included) is restored to what it was before the round, so the stage is planned again on the next round. An event that cannot be sealed is skipped. The relay refuses more than 50 events in one post and a live round is one post per phone, so a holder posts in batches of at most 50 (`RelaySession.postEvents`, in Swift and in TypeScript) and stops at the first batch that fails; the batches that went through are posted again on the retry, which is harmless because the relay stores an event id once.

Binding and replay (iOS):
- The card is bound to its phone, its activity and its stage by the authenticated data of the seal (above). The widget takes the target from the `device-id` file, `c` and `s` from the content state. A card for another phone, or one whose `c` or `s` differs from what was sealed, does not open, so the relay can neither read a card, nor write one, nor give A's card to B. It can, however, name the `c` and `s` of any genuine card of the same phone (up to 8 h old), so the seal alone does not keep a card in its activity or its stage: stage binding only protects against alteration, not transfer (the widget sees no APNs event, so a genuine `update` card can also arrive in an `end` push and end the card early on the lock screen's own timer). What limits the transfer is the activity binding below. The sealed body of the event envelope is still a `LiveActivityState` with `"type":"live"`: receivers that read notifications (`RelaySession.openNotice`) skip such a body without a log line; the clear `live` field of a post is the relay's and is never what decides.
- What the widget checks, in order, failing closed to the neutral placeholder (it draws nothing about any CI, never a remembered card): the content state's `v` is 2; the key file is exactly 32 bytes and the `device-id` file is there (no keychain, no `Enrollment.restore`, no network); the seal opens; `type` is `live`, `v` is 2 and 1 to 4 rows; `sealedAt` is not older than 8 h (the `stale-date` horizon) and not more than 10 min ahead of the phone's clock (the holder seals with the relay-corrected time; a phone whose clock runs behind by more than that refuses every holder card and draws the placeholder). Any failure, a missing file included, is the placeholder; nothing here throws or logs the card. A debug build shows which step refused (`LiveStateOpener.diagnose`, without any of the card).
- Activity binding: an activity is bound to the collapse id `c` of the first card it accepted. A card with another `c` is refused (the activity keeps the card it has) even though it opens. The one change allowed is from `live-local` (the app's own card) to a holder's `c`, once; a holder's `c`, once accepted, is fixed for the life of the activity. The binding is read from the same two places as the replay floor (the widget process memory and the app's ledger, which the app fills while in the foreground and whenever it starts or updates its own card) and does not expire with the card's age. Residual risk: a widget process that restarted before the app recorded the first card has no binding and takes the first `c` it is shown, and a relay that is first to show a genuine card of this phone under a wrong `c` to an activity that has no binding yet can place it there; the first transfer from `live-local` is also open. Content a holder did not seal for this phone is never drawn.
- Replay: the widget cannot persist anything, so the floor of what an activity drew last is (a) a table in the memory of the widget process, per activity id, and (b) the ledger in the app group defaults, which only the app writes: whenever it is in the foreground (and when it starts or updates its own card) it opens what each activity shows and records the newest. A new card is drawn only if its `updatedAt` is strictly greater than that floor; an older or equal one keeps the card as it is (while it is within 8 h). There is one summary card, so a newer card of any start follows: the app's own card and a holder's updates, or a push-to-start card beside an app card, follow each other and `updatedAt` keeps an older one out. Residual risk: a relay (or anyone who holds an old push) can replay a genuine, older card of the same phone and activity within 8 hours of its `sealedAt`. When the widget process was restarted and the app has not been in the foreground since the newer card arrived, the floor is lower than what was drawn, so the card can briefly show older content. It can never show content the holder did not seal for this phone, activity and stage, and after 8 hours nothing is drawn. The accepted cost of a widget that cannot write.
- `WaitBoardActivityAttributes` carries no row: a push-to-start sends empty `attributes` (the relay cannot know the row; decided 2026-12-06: it would tell the relay which CI is followed), and one activity is one summary card. The ledger and the key files are deleted on leave and on revocation, and the ledger when its activity ends.

### 7.6 Avoiding duplicates on the Mac

- The Mac never receives APNs (the relay pushes APNs only to `ios` devices).
- When the Mac is the holder, it delivers its own targeted events locally right after `POST /v1/events` returns, marks them delivered, and ignores the WebSocket echo by id.
- When the Mac is a follower, it delivers events from the WebSocket (or from the catch-up fetch, with the 10-minute rule).
- In degraded mode it uses its local `NotifyEngine`; ids are deterministic (7.3), so the same notice arriving later from the relay is dropped.

## 8. Agents

### 8.1 Binary and entry point

New executable target `waitboard-agent` (Linux and macOS; built for Linux in Docker). Depends on `WaitBoardCore` and `WaitBoardRelay`.

```
waitboard-agent run                 # default; reads env, pairs on first start if WB_PAIRING_LINK is set
waitboard-agent pair '<link>'       # pair interactively, wait up to 5 min for approval, then exit
waitboard-agent status              # print identity, relay, lease state, last poll
waitboard-agent run --simulate mac|ios --github-api <url>   # e2e harness only (section 14, phase 1a item 7)
```

Configuration (env):

| Variable | Default | Meaning |
|---|---|---|
| `GH_TOKEN` / `GH_TOKEN_FILE` | required (VM) | GitHub token. A fine-grained PAT with read-only Actions, Checks, Contents, Metadata, Pull requests, and org Self-hosted runners (read) is recommended |
| `WB_DATA_DIR` | `/data` | Identity, History SQLite, last handoff |
| `WB_PAIRING_LINK` | none | `waitboard://pair?...`; used only when no identity exists |
| `WB_AGENT_NAME` | hostname | Shown on other devices |
| `WB_AGENT_BUNDLE` | none | Cloud agent only (8.3) |
| `WB_GITHUB_API` | `https://api.github.com` | Tests only |
| `WB_LOG` | `info` | `debug` logs every request path (never headers) |

Loop: heartbeat `POST /v1/status` every 15 s (the reply carries `offer`, lease, demand, waits cursor); acquire when offered; while holder, poll on `Engine.nextInterval()` with renewals every 15 s; release on SIGTERM (handoff first, 5 s budget). It has no sessions of its own: what to watch comes from the merged manifests of the Macs (8.5).

### 8.2 VM agent (Docker)

One line:

```bash
docker run -d --name waitboard-agent --restart unless-stopped \
  -v waitboard-agent:/data \
  -e GH_TOKEN=github_pat_xxx \
  -e WB_PAIRING_LINK='waitboard://pair?v=1&u=https%3A%2F%2Frelay.example.com&p=...&c=...&f=...' \
  ghcr.io/fantasywind/waitboard-agent:1
```

Then approve "Agent (VM)" on the Mac within 5 minutes.

Compose, relay and agent on the same VM, with Caddy for TLS:

```yaml
services:
  relay:
    image: ghcr.io/fantasywind/waitboard-relay:1
    restart: unless-stopped
    environment:
      WB_SETUP_SECRET_FILE: /run/secrets/wb_setup_secret
      WB_PUBLIC_URL: https://relay.example.com
    volumes: [relay-data:/data]
    secrets: [wb_setup_secret]
  agent:
    image: ghcr.io/fantasywind/waitboard-agent:1
    restart: unless-stopped
    environment:
      GH_TOKEN_FILE: /run/secrets/gh_token
      WB_PAIRING_LINK: ${WB_PAIRING_LINK:-}
    volumes: [agent-data:/data]
    secrets: [gh_token]
    depends_on: [relay]
  caddy:
    image: caddy:2
    restart: unless-stopped
    ports: ["443:443", "80:80"]
    command: caddy reverse-proxy --from relay.example.com --to relay:8080
    volumes: [caddy-data:/data]
volumes: {relay-data: {}, agent-data: {}, caddy-data: {}}
secrets:
  wb_setup_secret: {file: ./wb_setup_secret.txt}
  gh_token: {file: ./gh_token.txt}
```

Image: built with the Swift Static Linux SDK (`swift build -c release --swift-sdk x86_64-swift-linux-musl`, and `aarch64` for arm64), so the binary needs no Swift runtime, libcurl or libsqlite at run time beyond what is linked in; runtime base `gcr.io/distroless/static-debian12:nonroot` plus CA certificates. Target size under 60 MB. If the static SDK fails on `FoundationNetworking` or sqlite, fall back to `swift:<ver>-noble` build + `ubuntu:noble` runtime with `libsqlite3-0 libcurl4 ca-certificates`. Multi-arch `linux/amd64,linux/arm64`, published to GHCR by the release workflow.

Trust: the VM agent is an ordinary paired device. Its keys and token stay on the VM. The relay operator learns nothing more than from any other device. End-to-end encryption is intact.

### 8.3 Cloud agent (Cloudflare Durable Object)

The cloud agent is the `CloudAgent` Durable Object of the relay Worker (`relay/src/cloudflare/cloud-agent.ts`, binding `AGENT`, instance `getByName("agent")`, SQLite-backed, migration `v2`). It runs the same portable `AgentRuntime` and engine as the VM agent (engine DESIGN 6); there is no container.

**Trust statement (shown verbatim in the enable dialog and in the README):** "The cloud agent runs inside your Cloudflare account, as part of your relay Worker. To poll GitHub and publish your board, it holds your WaitBoard vault key, its own device keys and a GitHub token. Cloudflare, and anyone with access to your Cloudflare account, can technically read them, and through them your board contents and the GitHub data the token can read. End-to-end encryption does not apply to a relay that runs the cloud agent. Use a VM agent instead if that matters to you. Use a read-only fine-grained token."

Enrollment (owner device, Settings → Devices → Cloud agent → Enable):

1. Device generates the agent's `signKey` and `kxKey` locally and computes its `deviceId`.
2. User pastes a GitHub token (fine-grained PAT, read-only, as in 8.1). The Mac does not reuse its `gh` OAuth token here, because that token is broader.
3. Device registers the agent like a paired device (`POST /v1/agent/cloud` with the agent's public keys, role `agent`, kind `agent-cf`, a vault wrap for it, owner-signed) and sends the **agent bundle** `{deviceId, signPriv, kxPriv, githubToken}` in the same request body.
4. Relay seals the bundle with AES-256-GCM under the Worker secret `AGENT_SEAL_KEY` (32 bytes, base64) and stores it in `agent_bundle`; `CloudAgent.start(bundle)` stores it sealed again in its own SQLite. Sealing keeps the plaintext out of storage; it does not keep it from Cloudflare.
5. On its first alarm the agent enrolls itself as an ordinary device (`join`, as in 2.5): it reads its own owner-signed approval and the approver's keys from the signed `GET /v1/devices`, pins the approver's fingerprint from that list (there is no QR code to scan), and keeps the vault key, trust list, receiver records and counters in SQLite through the `KeyStore` adapter, each row sealed the same way (name as AAD). The GitHub token is held by the host and attached by its `http` port; the engine never sees it.
6. Disable deletes the bundle, revokes the agent device (with vault rotation, 2.7) and calls `CloudAgent.stop()`, which runs `deleteAlarm()` and `deleteAll()`. The same happens whenever the agent device is revoked by any other route (an owner's `POST /v1/devices/{id}/revoke`, or the agent signing itself out) or the relay is reset. An agent that sees a `revoked` reply from the relay wipes itself even if the stop call never arrived. The start decision, the alarm and the start itself require a bundle whose device is still enrolled and not revoked, so a revoked agent never runs, not even from an alarm that was already scheduled.

> Implementation note (Mac app): Settings → Devices → Cloud agent shows the relay's `features.cloudAgent` and `GET /v1/agent/cloud` (`state`: off, starting, running, linger, stopping, failed; the relay's `lastError` text is never shown). Enable opens a dialog with the trust statement in full (no scrolling), a confirmation box and a secure field for the token; nothing is generated until both are done. `RelaySession.enableCloudAgent` (`Sources/WaitBoardRelay/CloudAgent.swift`) is owner-only, refuses a relay address that is not the paired one or not https (loopback may use http), asks `/v1/info` first so the token never goes to a relay that does not run the agent, catches up with the vault like a pairing approval (`prepareToApprove`), makes the agent keys in memory only, wraps the current vault key for the agent, signs the approval (`pairingId` `cloud`, role `agent`, kind `agent-cf`, the approver's own trust roots and revoked set, the chain digest and issuer) and posts approval, wrap and bundle in one signed request over a transport that follows no redirect. The token and the private keys are in no store, no defaults entry and no log line (`CloudAgentBundle` and the request print a placeholder); the app's error sentences come from the error code only. Disable (`RelaySession.disableCloudAgent`) finds the one active trusted `agent-cf` device and sends `DELETE /v1/agent/cloud` with the same signed rotation as revoking a device (`revokeOther`). `scripts/cloud-mac-e2e.sh` runs the real app through enable, take-over and disable against `wrangler dev --local`; the app's scripted flags for it are `--relay-enable-cloud <token file> --relay-accept-cloud-trust` and `--relay-disable-cloud-on <file>`.

Lifecycle (RelayHub decides, `CloudAgent` runs one `AgentRuntime.tick()` per alarm):

| State | Enter when | Action |
|---|---|---|
| OFF | default | no alarm, no storage beyond the sealed enrollment |
| STARTING | lease FREE for ≥ 5 s, no eligible human device, no VM agent online, cloud agent enabled, and (demand within the last 30 min, or idle sweep due, or a wait request exists) | `AGENT.getByName("agent").start(bundle)`; first alarm at once |
| RUNNING | the agent holds the lease | alarm every 10 s (holder) or 15 s (follower); each alarm opens the sealed state, restores the runtime snapshot, runs one tick, saves the snapshot and schedules the next |
| LINGER | agent lost the lease to a human device or VM agent | keep alarming for 60 s (a phone glance should not cost a cold start), then go OFF keeping its keys |
| STOPPING | linger over, agent released with reason `idle`, or disabled | release with handoff, then OFF; disable and revoke wipe |
| FAILED | the start or a step fails | retry after 1, 5, 15 min; then stay OFF and show "Cloud agent failed to start" on devices |

- The instance is evicted between alarms. The runtime snapshot (cursors, timers, the held lease and its view sequence) is saved in `ca_state` after each tick; a new instance takes a held lease back as long as the self-fence deadline of the last renewal has not passed (`LeaseClient.resume`, 28 s after the last renewal) and its epoch is not below the highest known one. A resumed lease is not believed until its first renewal succeeds: until then it may not request GitHub, and any failure of that renewal drops it. The new instance acquires in the same alarm if the lease is free, and reads manifests and the device list again before its first poll. The snapshot is written after the idle-stop decision, and the next view sequence number is written before each publish. An agent that gets `revoked` or `unknown_device` from the relay (or whose lease client the relay refused) wipes itself; the relay repeats a stop call that was not acknowledged. The engine checkpoint (`everyRound`) and history are stored in SQLite, unsealed (they hold no secret).
- Idle stop: the agent releases with reason `idle` after 30 min with the engine's next interval ≥ 60 s, no viewers and no waits. Idle sweep: while OFF and no device is eligible, RelayHub starts the agent every 30 min for one poll round, so CI started elsewhere is noticed within 30 min. Not during `quotaLow`.
- Egress: Workers `fetch` to `api.github.com` and the relay itself (through the stub); there is no egress control to configure. `WB_GITHUB_API` may point the agent at a fake API on this machine for tests (http to localhost only; anything else falls back to `api.github.com`). GitHub Enterprise Server needs the separate `WB_GITHUB_ENTERPRISE_API` (https). Redirects are never followed, so the token cannot be sent to another host.
- `limits.cpu_ms = 2000` is a runaway cap, not a budget.

**CPU (本機估計, local estimate; Workers measurements have not been done).** `packages/agent/bench/cpu.ts` replays rounds through the real `AgentRuntime` (real engine, real sealing and signing, in-memory relay) on Node 24 and records `process.cpuUsage()` per step. One step is one `tick()`, which is what one alarm runs. Populations: the 10 golden scenarios (anonymous, committed), and 38 shadow tapes recorded on a Mac (local only, never committed). The engine starts every round cold. Times in ms of CPU per poll step, warm = after three runs, 30 runs per round, Apple Silicon:

| Population | n | p50 | p95 | p99 | max | parse | logic | crypto | other |
|---|---|---|---|---|---|---|---|---|---|
| golden, warm | 837 | 0.20 | 0.48 | 1.69 | 4.13 | 0.01 | 0.08 | 0.07 | 0.04 |
| golden, first run (cold JIT) | 31 | 0.69 | 2.12 | 3.51 | 3.51 | 0.01 | 0.29 | 0.20 | 0.07 |
| real tapes, warm | 1026 | 0.21 | 4.26 | 7.42 | 9.03 | 0.62 | 0.22 | 0.09 | 0.05 |
| real tapes, first run (cold JIT) | 38 | 0.72 | 6.47 | 6.60 | 6.60 | 0.64 | 0.30 | 0.14 | 0.11 |
| idle step (lease renewal only), warm | 1026 | 0.01 | 0.01 | 0.01 | 1.82 | 0.00 | 0.00 | 0.00 | 0.00 |

parse, logic, crypto and other are mean ms. Signed relay requests are not in the in-memory relay: 0.16 ms each (Ed25519 and SHA-256), about 5 per step. The heaviest recorded rounds (3–4 MB of replies) take 3.5–4.4 ms at p50.

Limits of this estimate: Node, not workerd; the tapes hold what a warm Swift client asked, so 88% of what the cold TypeScript engine asked (repository discovery, backfill, runner lists) was not on a tape and was answered offline, which leaves cold-start work out; the rounds are a few hours of one user's repositories.

Decision rule of engine 6.4 (p99 of a whole round, plus the signed requests, under 8 ms means the Free plan could work): golden 2.5 ms (under), real tapes 8.2 ms warm (over) and 7.4 ms cold (under, but the sample is 38 rounds). The result is at the line, the maximum is 9.0 ms before signing, and the tapes understate cold starts. **Plan on Workers Paid** (as engine 6.3 already advised) and treat Free as unproven until the staging measurement of engine 6.4 step 3 is done. Monthly cost: the $5 Workers Paid plan; a Durable Object that alarms every 10 s while running makes about 8.6k requests per day around the clock (2.9k at 8 h/day), and its duration only counts while an alarm runs (about a second per step, mostly waiting on `fetch`), so at 8 h/day it stays inside the included amounts (Durable Object requests: 1M/month and duration: 400k GB-s/month, as of the Workers pricing page, to be checked at deploy time). The container cost table of the earlier design is gone with the container.

### 8.4 Pairing a VM agent

`WB_PAIRING_LINK` on first start (or `waitboard-agent pair`) runs the normal pairing (2.5) with kind `agent-vm`, role `agent`. After approval the agent stores identity and wrap in `/data`, and ignores the link on later starts.

### 8.5 What the agent and iPhone watch

`Engine` today derives targets from local sessions (`SessionLoader`, `~/.claude/jobs`) and local git files (`RepoResolver`). Neither exists on iOS or Linux. New Core protocol:

```swift
public protocol WatchSource {
    func load() -> SessionLoadResult
    func contexts(for sessions: [Session]) -> [String: GitContext]
}
public struct LocalWatchSource: WatchSource { ... }      // today's behaviour
public struct ManifestWatchSource: WatchSource { ... }   // union of Mac manifests
```

Mac manifest (type 4) content: sessions (`id, name, phase, cwd` dropped, `children`, `updatedAt`, `lastTerminalAt`, `cliVersion`), the resolved `GitContext` per session, `formatUnreadable`, plus the device's `DevicePrefs` and `TimeZone` identifier. Macs publish it on session change (debounced 2 s) and every 5 min. iPhone and agent publish manifests with only `DevicePrefs` and time zone. The holder uses `LocalWatchSource ∪ ManifestWatchSource` when it is a Mac (union by session id), `ManifestWatchSource` otherwise. Manifests older than 7 days are ignored.

Shared preferences (type 6, `sharedPrefs`, last writer wins with a version check: `PUT /v1/shared-prefs` with `If-Match: <version>`, `409 version_conflict` → refetch, reapply the one changed field, retry): `extraRepos`, `removedRepos`, `trainRepos`, `runnerQueueMinutes`, `trainStallMinutes`, `activePollSeconds`, `idlePollSeconds`, `historyDays`, `markedTargets`, `hiddenRunnerOrgs`, `hiddenRunnerArchs`, `notifyOn` (7.4), `ownerLogin`. Device-local (`DevicePrefs`): `ciScope`, `notifyCIFailed`, `notifyCIDone`, `notifyRunnerQueue`, `notifyTrainStall`, quiet hours, `mutedUntil`, "Poll from this device". On joining a relay, a Mac's current values become the shared values only if the relay has none yet; otherwise the relay's values win and the Mac keeps a local backup to restore on leaving relay mode.

> Implementation note (shared preferences sync): writes are owner-only (`PUT` answers `403 not_owner` to an agent), so the Mac and the iPhone upload on every local change and the Node, Swift and cloud agents only read. After a successful `PUT` the relay broadcasts `{t:"prefs", version}`; a device with a socket reads at once on it, and every device (holder or follower) reads every 20 s anyway (agents have no socket). A write is sent as the one changed field laid over the latest relay value (`409 version_conflict` → refetch, lay the still-unsent fields over the newer value again, at most 4 attempts, back-off 5 s per failure up to 60 s), so two devices changing different fields do not overwrite each other. A received object is opened like any type 6 envelope (trusted owner sender, current vault epoch, per-sender `seq` floor, not more than a day ahead) and anything that fails is ignored and the current values stay. Decoding is lenient per field and never throws: a field of the wrong type or outside its limits is dropped and the device keeps its own value for it (repos 500, `trainRepos` 50, `markedTargets` 500, org list 100, arch list 200, text 200 characters (targets 300), minutes 1...1440, active poll 10...3600 s, idle poll 30...3600 s, history 1...365 days; repository names must be `owner/name` without `.` or `..` segments, targets `owner/name#N` or `@branch`, `ownerLogin` `[A-Za-z0-9-]{1,39}`; a train must pass the same check as a locally entered one). Both implementations share the cases in `packages/engine/test/wire/shared-prefs-cases.json`. Set-like lists (all but `extraRepos` and `trainRepos`) compare without order so two devices that sort differently do not ping-pong. Freshness is not the relay's `version` (it is not signed, so a relay could pair an older envelope with a bigger one; it only serves the `If-Match` lock) but a stamp sealed in the body next to the fields: `prefsRev` (a whole number 1...2^53-1: the writer's newest accepted `prefsRev` in this vault epoch + 1, or 1 in a new epoch) and `writtenAt` (the writer's clock in ms, 0...2^53-1). Threat model: the relay is untrusted (it replays and misreports versions); trusted owner devices are trusted (a compromised owner can already approve devices and read everything, so a denial of service by it is out of scope). Receivers order copies by `(vaultEpoch, prefsRev, writtenAt, senderId)` across all senders, where `vaultEpoch` is the one in the signed envelope header, keep the newest stamp they accepted in their store (`prefs.accepted`, so it holds across restarts) and take a copy only when its stamp is strictly greater; anything else (the same copy again, an older envelope of another owner replayed with whatever version) is `notNewer` and changes nothing. Only the current vault epoch opens at all, so an old epoch cannot be replayed. The accepted stamp is a floor and is never cleared, not even on a revocation: a revocation rotates the vault, a copy of the new epoch is greater whatever its revision, and revisions start at 1 again there, so nothing can lock the others out. No jump in `prefsRev` is refused (a device that was offline must take the newest copy however many writes it missed), and a record written by an earlier build without an epoch counts as the current epoch. A copy is `rejected` (the values in use stay, the relay's copy is not treated as unreadable and is never replaced on a timer) when its stamp is missing or out of range, its `writtenAt` is more than a day ahead of the receiver's clock (the envelope `seq` skew rule), or its counter equals the newest one seen from that sender (a replay, also when no stamp is known yet). Only a copy that does not open at all (wrong key, type, object or sender) is `unreadable`, which keeps the 120 s grace described above. Two writers that read the same base are normally separated by `If-Match`; if they still land on the same `prefsRev`, the later `writtenAt` wins and then the larger sender id, so every device reaches the same conclusion. A write over a copy that is not the newest accepted (a replay or a rejected one) is built on this device's own accepted values, never on the replayed ones, and a rotation does not seal an older copy again. `packages/conformance/scenarios/session/shared-prefs.json` pins the order (cross-sender replay, ties, restart, bad stamps, offline jumps, rotation) for the TypeScript and Swift drivers. On joining, the relay's value wins; a device whose values differ from the defaults uploads them only when the relay has none (defaults are never uploaded as an initial value), and a relay that cannot be read for 120 s after a local change lets that change through on top of the last known value. `ownerLogin` is never cleared by sync (an empty value is not propagated). The Mac keeps its previous local values in `relay.prefsBackup` (defaults) while in relay mode and restores them on leaving; a backup left by a crash is restored at the next start. The holder replans notices with the merged values (`markedTargets`, `notifyOn`, and the per-device `DevicePrefs` from the manifests it now refreshes every 60 s, which the Swift holder did not do before). Logs carry field names only, never repository names or values. Known limit: a change made while the relay is unreachable and followed by a restart is lost, the unsent set is in memory only. `scripts/relay-e2e.sh` covers the cross-device path: a follower ticks one of two pull requests, the holder (Swift and Node agent) sends the "passed" notice for that one only.

### 8.6 Departure log snapshot (merge trains)

The departure log (every merge train that left a repo: when, who rode, how it ended, how long it ran) is fetched from GitHub only by the device that holds the lease (`standalone` or `holder`; a follower or a degraded device never asks) and is shared in two places: the holder's `DeviceManifest.trainLog` (type 4, published every 5 minutes, only while holding) and the handoff state (`EngineState.trainLog`). Both are optional and absent from older builds; decoders ignore a key they do not know, so the TypeScript codecs need no change until the engine ports the log. A follower merges the snapshot in the manifest of the device that currently holds the lease (a holder merges none: it trusts what it read from GitHub itself; a manifest dated more than a day ahead is ignored) into its own store, so a device that takes the lease later continues with an increment instead of a backfill. The Swift reference is `Sources/WaitBoardCore/TrainLogSnapshot.swift` and `TrainLog.swift`; the shared fixtures are `test/trainlog/*.json` (Swift reads them in `TrainLogFixtureTests`; the TypeScript port reads the same files).

**Wire format** (`TrainLogSnapshot`, schema 1; dates ISO 8601 UTC without fractions like every other wire date; absent key for nil):

```
{ "schema": 1, "generatedAt": date,
  "repos": [ { "repo": "acme/widget",            // lowercased
               "runs": [ Run, ... ] } ] }         // newest first (startedAt, then number)
Run    = { "number": int, "title": str<=80, "url"?: str, "startedAt": date, "endedAt"?: date,
           "outcome": "onTheRoad" | "landed" | "failed" | "voided" | "unknown", "author"?: str,
           "members": [ Member ], "removed"?: [int], "reason"?: str<=160, "resolved": bool }
Member = { "number": int, "title": str<=80, "author"?: str, "url"?: str, "merged": bool }
```

`url` is left out when it is `https://github.com/<repo>/pull/<number>` and rebuilt from that when absent. `removed` is left out when empty. Lengths count Unicode scalars (code points; not grapheme clusters, not UTF-16 units): a title or reason over its limit is cut to limit-1 scalars plus `…`. A reader must never fail on what it cannot read: a snapshot of another `schema`, or of the wrong shape, reads as empty, an element that cannot be read (a run, a member, a repo) is dropped, and an unknown `outcome` reads as `unknown` (`sanitize.json`). The window is the last 30 days. `author` is the train PR's author (the integrator).

**Rules** (all pure functions, covered by the fixtures):

- Outcome of a closed train (`classify.json`): from the text after `🚂 Train closed:` of the integrator's last 🚂 comment on the train PR. `All members merged` is landed; `#N was removed (reason)` (reason = the outermost parentheses), `CI failed...` and `🚂 #N merge failed` are failed; `Members ... changed`, `... advanced from a direct merge`, `#N changed`, `Meta is not trustworthy` are voided; anything else is unknown (landed when the train PR itself was merged). Only a comment whose author is the train PR's author counts, compared without regard to case; with no such comment, or an unknown PR author, the outcome is unknown (`closing.json`).
- Asking GitHub (`incremental.json`): a repo with no finished train and no backfill mark is backfilled once (closed PRs of the base branch, newest created first, 5 pages or 30 days at most; a train recorded as on the road is not history; a 404 or 403 on the first page also sets the mark). After that only the closed list newest updated first is read (at most 3 pages), skipping settled trains and stopping at the first PR not updated after `latestClosedAt`, the newest close this device itself read from GitHub (never one from a snapshot, never in the future). A train that ended and is settled is never fetched again. A train PR that was merged is landed without reading comments. The comments of a train are read page by page (100 each, at most 5) until a short page; the last 🚂 comment by the train PR's author counts; a train whose comments do not end within 5 pages stays unsettled. Before each request the device checks it may still ask (holder with a valid lease fence, or standalone; never follower or degraded). The trigger is the open train disappearing, or the log being opened and the last refresh being 15 minutes old; never a timer.
- Validation (`sanitize.json`), before any merge: over 64 KiB or another schema: empty; at most 50 repos, 2000 runs per repo, 100 members and 100 `removed` per run; only repos this device knows as train repos (configured or discovered, lowercase) with a valid `owner/name`; `author` (run and member) must match `[A-Za-z0-9-]{1,39}`, else absent; `url` must be https on github.com or a configured host, else absent (the usual URL); `startedAt` within [now-90 d, now+1 d], `endedAt` not before it nor after now+1 d, `onTheRoad` only without `endedAt`, numbers above 0, no repeated number; `generatedAt` capped at now+1 d. A run that fails is dropped on its own.
- Merge (`merge.json`): key (repo without regard to case, number). Rank: ended and `resolved` = 3, ended = 2, `onTheRoad` = 1, missing = 0. Take an incoming run only when its rank is strictly higher and it differs from the local one; one that replaces a local run is saved `resolved: false` (only a run with no local counterpart arrives settled); a number more than 500 above the highest local number of its repo is refused. After a merge the 90 day retention is applied.
- Size (`trim.json`): at most 64 KiB of canonical JSON (compact, keys sorted, slashes not escaped, UTF-8). Over the limit, the oldest runs over all repos are dropped first (newest first by `startedAt`, then `number`) until it fits; a repo left empty is dropped.
- Statistics (`stats.json`, `build.json`): range filter `startedAt` in [now - days, now + 60 s]; average interval = mean gap between consecutive departures; median duration over runs that ended; carried PRs = distinct member numbers; daily counts over calendar days of a time zone, oldest first.

## 9. HTTP and WebSocket API

### 9.1 Conventions

- Base path `/v1`. JSON bodies `application/json` unless stated. Binary envelopes `application/octet-stream`, or base64url strings in JSON (field names end in `Env`).
- Version negotiation: clients send `WB-Protocol: 1`. `GET /v1/info` lists `protocols: [1]`. A request with an unsupported protocol gets `426 protocol_unsupported` with `{supported: [1]}`. A new incompatible protocol gets a new path prefix (`/v2`); a relay serves both for at least one minor release. Payload schemas inside envelopes are versioned separately (`schema`), and readers ignore unknown fields.
- Errors:

```json
{"error": {"code": "stale_epoch", "message": "lease epoch 41 is not current (42)", "retryAfterMs": null, "serverTime": 1764900000000}}
```

| HTTP | Codes |
|---|---|
| 400 | `bad_request`, `bad_envelope` |
| 401 | `unknown_device`, `revoked`, `bad_signature`, `clock_skew`, `replay`, `bad_setup_secret` |
| 403 | `not_owner`, `not_holder` |
| 404 | `not_found` |
| 409 | `already_initialized`, `lease_held`, `not_best`, `lease_lost`, `stale_epoch`, `stale_seq`, `vault_conflict`, `version_conflict`, `pairing_state` |
| 410 | `pairing_expired` |
| 413 | `payload_too_large` |
| 426 | `protocol_unsupported` |
| 429 | `rate_limited` (with `retryAfterMs`) |
| 503 | `unavailable` |

Per-device rate limit: 120 requests per minute (`429`); per client address 600 signed requests per minute, checked before the body is read (2.4). Body limit: 1.5 MiB per request.

### 9.2 Endpoints

| Method and path | Auth | Request | Response |
|---|---|---|---|
| `GET /v1/info` | none | | `{protocols:[1], relayVersion, initialized, relayId?, features:{apns, cloudAgent}}` |
| `POST /v1/setup` | setup secret + signature | 2.2 | `201 {relayId, deviceId}` |
| `POST /v1/admin/reset` | setup secret | `{setupSecret, confirm}` | `204` |
| `POST /v1/pairings` | owner | `{pairingId, expiresInSec}` | `201 {expiresInSec}` |
| `POST /v1/pairings/{id}/claim` | none (rate-limited) | `{signPub, kxPub, kind, encMetaForApprover, mac, selfSig}` | `202 {pollAfterMs}` |
| `GET /v1/pairings/{id}` | owner | | `{state, claim?}` |
| `POST /v1/pairings/{id}/approve` | owner | `{approval, approvalSig}` | `200` |
| `POST /v1/pairings/{id}/cancel` | owner | | `204` |
| `GET /v1/pairings/{id}/result` | claimant (signed with its new key) | | `200 {approval, approvalSig, approverSignPub, approverKxPub}`, `202` while pending |
| `GET /v1/devices` | any | | `{vaultEpoch, devices:[{deviceId, kind, role, signPub, kxPub, approval, approvalSig, approvedBy, metaEnv, statusEnv, eligible, score, tier, viewing, lastSeenMs, revoked}]}` |
| `POST /v1/devices/{id}/revoke` | owner (or self) | `{vault?:{epoch, wraps:[{deviceId, wrap}]}, leave?:{vaultEpoch, timestamp, sig}}` (`leave` only kept for a self-revocation, 2.7) | `200` |
| `PUT /v1/devices/self/meta` | any | `{metaEnv}` | `204` |
| `PUT /v1/devices/self/push` | ios | `{token, environment, liveActivityStartToken?, liveActivityToken?}` | `204` |
| `GET /v1/vault/wrap` | any | | `{epoch, wrap}` |
| `POST /v1/status` | any | `{eligible, score, tier, viewing, ineligibleReason?, protocol, schema, statusEnv}` | `{lease, offer:bool, demand, waitsCursor, eventsCursor, viewSeq, vaultEpoch}` |
| `POST /v1/lease/acquire` | any | `{}` | `200 {epoch, ttlMs, handoff:{blobId, size, leaseEpoch}?}` |
| `POST /v1/lease/renew` | holder | `{epoch, status}` (status as above) | `200 {ttlMs, yield, demand, waitsCursor}` |
| `POST /v1/lease/release` | holder | `{epoch, reason, handoffBlobId?}` | `204` |
| `POST /v1/blobs/view` | holder | `{leaseEpoch, seq, polledAt, unchanged?, viewEnv?}` | `204` |
| `GET /v1/blobs/view/latest` | any | | `{leaseEpoch, seq, receivedAt, viewEnv}` |
| `POST /v1/blobs/handoff` | holder | `{leaseEpoch, size, chunks}` | `201 {blobId}` |
| `PUT /v1/blobs/handoff/{blobId}/chunks/{n}` | holder | octet-stream | `204` |
| `POST /v1/blobs/handoff/{blobId}/commit` | holder | `{sha256}` | `204` |
| `GET /v1/blobs/handoff/{blobId}` | any | | octet-stream (whole envelope) |
| `POST /v1/events` | holder | `{leaseEpoch, events:[{id, collapseId, targets, eventEnv, live?}]}` | `200 {cursor}` |
| `GET /v1/events?after={cursor}&limit=100` | any | | `{events:[{cursor, id, collapseId, receivedAt, eventEnv}], more}` (only events targeting the caller) |
| `PUT /v1/manifests/self` | any | octet-stream | `204` |
| `GET /v1/manifests` | any | | `{manifests:[{deviceId, receivedAt, manifestEnv}]}` |
| `POST /v1/waits` | any | `{id, expiresAt, waitEnv}` | `201 {cursor}` |
| `DELETE /v1/waits/{id}` | creator or holder | | `204` |
| `GET /v1/waits?after={cursor}` | any | | `{waits:[{cursor, id, expiresAt, creator, waitEnv}]}` |
| `GET /v1/shared-prefs` | any | | `{version, prefsEnv}` |
| `PUT /v1/shared-prefs` | owner, `If-Match` | octet-stream | `200 {version}` |
| `POST /v1/agent/cloud` | owner | `{device, vaultWrap, bundle}` | `201` |
| `DELETE /v1/agent/cloud` | owner | `{vault}` (rotation) | `204` |
| `GET /v1/agent/cloud` | any | | `{enabled, state, lastStartMs, lastError?}` |
| `GET /v1/ws` | any (signed upgrade) | | `101` |

`status`, `lease` and `demand` objects:

```json
{"lease": {"state": "HELD", "holder": "<deviceId>", "epoch": 42, "heldForMs": 61000},
 "demand": {"viewers": 1, "waits": 2}}
```

> Implementation note (relay 0.1, API details): `GET /v1/info` needs `initialized` and `relayId`, which live in the Durable Object, so the Worker answers it from a per-isolate cache for `WB_INFO_CACHE_SECONDS` (default 5, 0 disables) and only a miss reaches the Durable Object; a `POST /v1/setup` or `/v1/admin/reset` passing through the Worker clears that isolate's copy at once, other isolates may serve an answer up to the TTL old. The shared HTTP app (Node server and Durable Object alike) keeps the same 5 s body too, and the core answers `info` as a plain read of the stored meta (no transaction, no timers settled, no election tick), so an anonymous caller cannot make the relay write by calling it in a loop. The relay validates the clear header of every envelope it stores: magic `WBE1`, version 1, the expected type, `senderDeviceId` equal to the authenticated device, and for lease-bound objects `leaseEpoch` and (views) `seq` equal to the request body. Envelope object ids for types without a listed one are `deviceMeta/<deviceId>` and `deviceStatus/<deviceId>`. Size limits: view 1 MiB, event envelope 16 KiB, wait/prefs 64 KiB, manifest 256 KiB, request body 1.5 MiB counted on streamed bytes. `waits.expiresAt` is unix ms on the relay clock (clients use their offset-corrected clock), at most 24 h ahead; `GET /v1/waits` also returns the relay-wide `cursor`. Event posts are idempotent per event `id`. `GET /v1/devices` includes revoked rows (`revoked: true`) and `createdAtMs`. Revoking a device closes its sockets with code 4401. Rate limiting identifies clients by TCP peer (Node), `cf-connecting-ip` (Workers), or `x-forwarded-for` only behind proxies listed in `TRUST_PROXY`. Release, status, error and message shapes added by relay 0.1: `pendingRotation` (status reply, `hello`), `{t:"rotationPending"}`, per-wrap `signer`/`sig`/`revoked`.

### 9.3 WebSocket messages (server to client)

The only client-to-server message is `{"t":"ping"}`. A message over 256 KiB closes the socket with `1009` (the Node relay refuses the frame before buffering it; the Durable Object closes on delivery), any other message with `4400`.

| `t` | Fields | Sent to |
|---|---|---|
| `hello` | `serverTime, protocol, lease, demand, viewSeq, eventsCursor, vaultEpoch` | connecting device |
| `lease` | `lease` | all |
| `offer` | `epochAfter` | offered device |
| `yield` | `successor` | holder |
| `demand` | `viewers, waits` | holder |
| `wait` | `id, cursor` | holder |
| `view` | `leaseEpoch, seq, receivedAt, viewEnv?` or `size` | followers |
| `viewAlive` | `seq, receivedAt` | followers |
| `event` | `cursor, id, collapseId, eventEnv` | targets |
| `devices` | (refetch) | all |
| `vault` | `epoch` | all |
| `pairing` | `id, state` | owners |
| `pong` | | auto-response |

Client to server: only `{"t":"ping"}`. Anything else closes the socket with code 4400.

## 10. Relay code structure

### 10.1 Layout

```
relay/
  package.json            # "type": "module"; scripts: build, test, test:workers, dev, dev:node
  tsconfig.json
  src/
    core/
      ports.ts            # Sql, Clock, Scheduler, Fanout, PushSender, AgentControl, Secrets
      schema.ts           # CREATE TABLE ..., migrations by user_version
      auth.ts             # signature, nonce, clock checks
      devices.ts          # registry, revoke, vault wraps
      pairing.ts
      lease.ts            # state machine (pure functions over a LeaseRow + inputs)
      election.ts         # best candidate, offers, cloud agent decisions
      blobs.ts, events.ts, waits.ts, manifests.ts, prefs.ts
      relay.ts            # RelayCore: wires the above, one method per endpoint
      errors.ts, types.ts # zod schemas for every request body
    http/
      app.ts              # createApp(core): Hono routes -> RelayCore
    cloudflare/
      worker.ts           # Hono: /v1/info locally, everything else -> RelayHub stub
      relay-hub.ts        # DurableObject: Sql over ctx.storage.sql, alarms, hibernating WS
      agent-container.ts  # DurableObject wrapping ctx.container
      apns-fetch.ts       # PushSender over fetch
    node/
      server.ts           # @hono/node-server + ws upgrade
      sqlite.ts           # Sql over better-sqlite3 (WAL)
      scheduler.ts        # Scheduler over setTimeout
      apns-http2.ts       # PushSender over node:http2
  test/
    contract/*.test.ts    # run against both Sql adapters
    workers/*.test.ts     # @cloudflare/vitest-pool-workers
  wrangler.jsonc
  wrangler.agent.jsonc
  Dockerfile
  vitest.config.ts
  vitest.workers.config.ts
```

### 10.2 Ports

```ts
export interface Sql {
  all<T>(sql: string, ...params: SqlValue[]): T[];
  run(sql: string, ...params: SqlValue[]): { changes: number };
  tx<T>(fn: () => T): T;                       // DO: ctx.storage.transactionSync; Node: db.transaction
}
export interface Clock { now(): number }      // server ms
export interface Scheduler { setNextWake(atMs: number | null): void }   // DO: setAlarm; Node: setTimeout
export interface Fanout {
  send(deviceId: string, msg: ServerMessage): boolean;   // false: no open socket
  broadcast(msg: ServerMessage, filter?: (d: DeviceRow) => boolean): void;
  close(deviceId: string, code: number): void;
}
export interface PushSender { send(p: ApnsPush): Promise<'ok' | 'unregistered' | 'retry' | 'error'> }
export interface AgentControl { start(bundle: string): Promise<void>; stop(): Promise<void>; state(): Promise<AgentRunState> }
```

Both adapters run the same SQL (SQLite dialect). `RelayCore` is synchronous apart from push and agent calls, which matches the DO's single-threaded model; on Node a single `RelayCore` instance handles requests one at a time per event-loop turn, and all mutations are inside `sql.tx`.

DO specifics: one instance, `env.RELAY.getByName("relay-v1")`. A deployment serves one person; a multi-person hosting later would map a relay id in the path to `getByName(relayId)` without changing `RelayCore`. D1 is not used: everything belongs to one person, fits one DO's 10 GB, and needs the DO's serialized execution for the lease. D1 would only be needed for a directory across many relays.

### 10.3 Tests

- `test/contract`: vitest with a fake `Clock`, fake `Fanout` and `PushSender`, run twice (better-sqlite3 `:memory:` and node:sqlite or a second better-sqlite3 instance via the same adapter used by the DO tests). Covers 2.4, 2.5, 2.7, 4.3, 4.7, 4.12 (R items), 9.1 error codes.
- `test/workers`: `@cloudflare/vitest-pool-workers` with `runInDurableObject` and `runDurableObjectAlarm`: storage persistence across `abort` (simulated eviction, L10), alarm-driven expiry, hibernating WebSocket accept and auto-response, the Worker-to-DO routing.
- Cross-language vectors: `docs/relay/vectors/*.json` generated by a Swift test (signed requests, pairing transcripts and approvals, envelopes with fixed keys and nonces). The TS tests verify signatures and transcript bytes from those files; the Swift tests decrypt and verify the same files. A change to either side that breaks the other fails CI.

### 10.4 `wrangler.jsonc` (relay only; Free plan works)

```jsonc
{
  "$schema": "node_modules/wrangler/config-schema.json",
  "name": "waitboard-relay",
  "main": "src/cloudflare/worker.ts",
  "compatibility_date": "2026-11-01",
  "compatibility_flags": ["nodejs_compat"],
  "observability": { "enabled": true },
  "durable_objects": {
    "bindings": [{ "name": "RELAY", "class_name": "RelayHub" }]
  },
  "migrations": [{ "tag": "v1", "new_sqlite_classes": ["RelayHub"] }],
  "vars": { "WB_CLOUD_AGENT": "off", "WB_ALLOW_RESET": "true" }
  // secrets: WB_SETUP_SECRET; optional APNS_KEY_P8, APNS_KEY_ID, APNS_TEAM_ID, APNS_TOPIC
}
```

`wrangler.agent.jsonc` (Workers Paid; needs Docker at deploy time for the image build):

```jsonc
{
  "$schema": "node_modules/wrangler/config-schema.json",
  "name": "waitboard-relay",
  "main": "src/cloudflare/worker.ts",
  "compatibility_date": "2026-11-01",
  "compatibility_flags": ["nodejs_compat"],
  "observability": { "enabled": true },
  "durable_objects": {
    "bindings": [
      { "name": "RELAY", "class_name": "RelayHub" },
      { "name": "AGENT", "class_name": "CloudAgent" }
    ]
  },
  "migrations": [
    { "tag": "v1", "new_sqlite_classes": ["RelayHub"] },
    { "tag": "v2", "new_sqlite_classes": ["CloudAgent"] }
  ],
  "limits": { "cpu_ms": 2000 },
  "vars": { "WB_CLOUD_AGENT": "off", "WB_ALLOW_RESET": "true" }
  // secrets as above plus AGENT_SEAL_KEY (WB_CLOUD_AGENT is switched on when the cloud agent is wanted)
}
```

`scripts/relay-deploy.sh` generates `WB_SETUP_SECRET` and `AGENT_SEAL_KEY` with `openssl rand -base64 32`, runs `wrangler secret put` for each, deploys, and prints the URL and setup secret once.

### 10.5 Docker image for the VM relay: Node, not workerd

Chosen: **Node 24 LTS** (`node:24-bookworm-slim`), Hono with `@hono/node-server`, `ws` for WebSockets, `better-sqlite3` for storage, `node:http2` for APNs.

| | Node | workerd |
|---|---|---|
| Same code as Cloudflare | `RelayCore` + Hono shared; only adapters differ | DO class runs unchanged |
| Storage | better-sqlite3 on a volume, plain SQLite file, easy to back up | Local DO storage directory; format is workerd-internal |
| APNs HTTP/2 | `node:http2`, known to work | Same open question as Workers `fetch` |
| WebSocket hibernation semantics | Emulated (plain sockets) | Native |
| Operations | Familiar; small image (~70 MB) | Less documentation for self-hosting; Cloudflare describes workerd as not a hardened sandbox |

The deciding points are APNs (Node removes the HTTP/2 uncertainty for self-hosters) and a plain SQLite file users can back up. The cost is that DO-only behaviour (hibernation, alarms) is emulated on Node, which the contract tests cover through the ports.

## 11. Swift changes

### 11.1 Package

```swift
// swift-tools-version:5.9
platforms: [.macOS(.v13), .iOS(.v17)]
dependencies: [.package(url: "https://github.com/apple/swift-crypto.git", from: "3.0.0")]
targets:
  .systemLibrary(name: "CSQLite", path: "Sources/CSQLite")          // module.modulemap: link "sqlite3"; used on Linux only
  .systemLibrary(name: "CZlib", path: "Sources/CZlib")              // link "z"
  .target(name: "WaitBoardCore", dependencies: ["CSQLite", "CZlib"]) // portable
  .target(name: "WaitBoardRelay", dependencies: ["WaitBoardCore", .product(name: "Crypto", package: "swift-crypto")])
  .target(name: "WaitBoardHost", dependencies: ["WaitBoardCore"])    // macOS + Linux: CLI, gh, processes
  .executableTarget(name: "WaitBoard", dependencies: ["WaitBoardCore", "WaitBoardRelay", "WaitBoardHost"])
  .executableTarget(name: "waitboard-agent", dependencies: ["WaitBoardCore", "WaitBoardRelay", "WaitBoardHost"])
  .testTarget(name: "WaitBoardCoreTests", ...), .testTarget(name: "WaitBoardRelayTests", ...)
```

This is the package's first external dependency. On Apple platforms `Crypto` is a thin re-export of CryptoKit.

The iOS app lives in `ios/WaitBoard.xcodeproj` (app + Notification Service Extension), depending on the package's `WaitBoardCore` and `WaitBoardRelay` products.

### 11.2 Portability of WaitBoardCore (checked against the 0.5.0 sources)

Core imports only `Foundation` and `SQLite3`; it has no AppKit. The problems are below. "Linux" means swift-corelibs-foundation / swift-foundation on Ubuntu or the static musl SDK.

| # | Where | Problem | Linux | iOS | Change |
|---|---|---|---|---|---|
| P1 | `History.swift` `import SQLite3` | No `SQLite3` module on Linux | breaks | ok | `#if canImport(SQLite3) import SQLite3 #else import CSQLite #endif`; keep `linkedLibrary("sqlite3")` |
| P2 | `GitHub.swift` `URLRequest`, `URLSession`, `HTTPURLResponse` | Live in `FoundationNetworking` on Linux | breaks | ok | `#if canImport(FoundationNetworking) import FoundationNetworking #endif` in every file using them |
| P3 | `GitHub.swift` `Shell` (`Process`, `$SHELL -lc`, default `/bin/zsh`) | `Process` unavailable on iOS; zsh absent on Linux | `/bin/zsh` missing | breaks | Move `Shell` and `GitHubClient.ghToken` to `WaitBoardHost`; `GitHubClient.init` takes `tokenSource` without a default. Mac passes `GhCLIToken`, iOS a Keychain token, agent `GH_TOKEN` |
| P4 | `GitHub.swift` hard-coded `https://api.github.com` | Needed for the fake GitHub in tests | | | `GitHubClient(baseURL:)`, default unchanged |
| P5 | `WaitCLI.swift` `DistributedNotificationCenter` | macOS only | breaks | breaks | Move `WaitCLI`, `CLIProcess`, `GHFallback`, `TrainCLI`, `CLIMain`, `UsageReport` to `WaitBoardHost`; wrap the notification in `#if os(macOS)` |
| P6 | `WaitCLI.swift`, `TrainCLI.swift` `kill`, `errno`, `ESRCH`, `signal`; `WaitModel.swift` `rename` | Need `Glibc`/`Musl` on Linux | verify | ok | `#if canImport(Glibc) import Glibc #elseif canImport(Musl) import Musl #endif` |
| P7 | `Util.swift` `FileManager.default.homeDirectoryForCurrentUser` | macOS-only API | ok | breaks | `NSHomeDirectory()` |
| P8 | `WaitFiles`, `History.defaultPath`, `UsageLog.defaultPath` hard-code `~/Library/...` | Wrong on Linux and iOS | | | New `Paths` with `dataDir`/`logDir`: macOS unchanged; iOS app group container; Linux `WB_DATA_DIR` (default `/data`) |
| P9 | `Loc.swift` `Bundle.main` `.lproj` | SwiftPM executables on Linux have no lproj, so `L("list.separator")` returns the key itself | wrong text | ok (app bundle) | Notices rendered on devices (7.2); additionally bundle `en.lproj` as a resource of `WaitBoardCore` (`Bundle.module`) and pin to it on Linux so logs and board labels read correctly |
| P10 | `String(format:)` with `%@` in `LF` (~90 call sites) | Historically unreliable for Swift `String` arguments on Linux | verify | ok | Linux CI runs `LocalizationTests`, `PanelTextTests`, `NotifyTests`; if `%@` fails, `LF` maps `String` arguments to `NSString` |
| P11 | `JSONSerialization` + `as? Int` / `as? Bool` in parsers | Number bridging differs on corelibs | verify | ok | Parser fixture tests run on Linux CI |
| P12 | `DateFormatter "HH:mm"`, `Calendar.current` in `BoardBuilder`, `Gantt`, `TrainStatus`, `Prefs.inQuietHours` | Agent runs in UTC; holder must judge quiet hours in each device's zone | wrong zone | ok | Pass `TimeZone` explicitly to `inQuietHours`; time-of-day strings are rendered on devices only |
| P13 | `CLIMain` `Bundle.main.infoDictionary` version | nil on Linux | "dev" | ok | Generated `WaitBoardVersion.swift` from `VERSION` at build |
| P14 | `URLSessionTransport` (ephemeral session, `urlCache = nil`, semaphore) | Works on corelibs (libcurl) | verify | ok | Add a Linux test that a 304 returns the cached body and is counted as cached |
| P15 | Compression for handoff | `Compression` framework / `NSData.compressed` are Darwin-only | breaks | ok | `CZlib` (6.3) |

Verify-items (P6, P10, P11, P14) get a Linux CI job (`swift test` in `swift:<ver>-noble`) in phase 1 week 1; the outcome decides the fallback in the table.

### 11.3 What stays out of Core, and why

| Concern | Lives in | Reason |
|---|---|---|
| Keychain, key storage | App (Mac/iOS), agent file store | Security framework is Apple-only; the agent uses files. A `KeyStore` protocol is in `WaitBoardRelay`. |
| Sleep/wake, power, thermal, network path, user idle time | App | AppKit/UIKit/IOKit/Network/CoreGraphics; the agent's conditions are constant. They feed `DeviceConditions`, which is in `WaitBoardRelay`. |
| Notification delivery | App, NSE | UserNotifications. Core produces `NoticeEvent` and renders text. |
| WebSocket transport | App | `URLSessionWebSocketTask` on Apple; the agent uses heartbeats only (7.1). |
| Relay protocol, crypto, lease client, scoring | `WaitBoardRelay` | Shared by all three platforms but kept out of Core so Core has no crypto dependency and standalone builds do not change behaviour. |
| CLI, `gh` subprocesses | `WaitBoardHost` | Needs `Process`, absent on iOS. |

### 11.4 Engine modes

`Engine` gains `mode: EngineMode` = `.standalone | .holder | .follower | .degraded`, set only by the app's `RelayController` (Mac) / `RelayCoordinator` (iOS) / agent main loop:

- `.standalone`: today's code path, untouched.
- `.holder`: `poll()` as today, guarded by a `fence: () -> Bool` closure checked before each request batch; after a poll the controller exports and publishes a view (and handoff on schedule).
- `.follower`: `poll()` and `pollWaiters()` return immediately; `applyView` updates state; `board()` works as today from the applied state.
- `.degraded`: `poll()` runs only for local demand (4.10).

## 12. Mac app and CLI

### 12.1 Settings

New page **Devices** (fourth tab), strings added to `docs/ui-copy.md` and both `Localizable.strings`:

- Mode: **This Mac only** (default) / **Sync with other devices**.
- Not configured: buttons **Set up a relay** (URL + setup secret) and **Join with a pairing link** (paste link; a Mac has no camera).
- Configured:
  - Status line: "Polling GitHub: this Mac" / "Polling GitHub: iPhone" / "Polling GitHub: Agent (VM)" / "Relay unreachable · polling locally for your requests only".
  - Device list (Section-style list): name, kind, state (Polling, Standby, Asleep, In background, Offline), last seen, reason when not eligible ("On battery below 10%"), and a **Revoke** action.
  - **Add device**: QR (rendered with `CIFilter.qrCodeGenerator`), the same link with Copy, the 5:00 countdown, and fingerprint `k7qm-2xra-...`. On claim, a confirmation sheet "Add 'iPhone 16'? Kind: iPhone. Fingerprint: ...", buttons Add / Reject.
  - **Poll GitHub from this device** toggle.
  - **Notify on**: The device you are using / All devices.
  - **Cloud agent** section (only when `/v1/info` reports `cloudAgent: true`): Enable (with the trust statement and a token field), state, last error, Disable.
  - **Leave relay**: revokes this device, deletes keys, restores the local preference backup, returns to standalone.
- Panel footer gets a one-line source indicator in relay mode ("via iPhone · 12 s ago").

Mac app code: `Sources/WaitBoard/Relay/RelayController.swift` (lease client wiring, view publishing/applying, waits forwarding, `state.json` writing), `Sensors.swift` (sleep, power, network, idle), `KeychainKeyStore.swift`, `DevicesPage.swift`, `PairingSheet.swift`. `Controller.schedulePoll` asks `RelayController` whether to poll; in standalone `RelayController` is nil and the code path is today's.

### 12.2 CLI

- `waitboard wait`: unchanged code. Works in relay mode because the Mac app forwards the request and writes `state.json` from views (5.2, 5.3). If the Mac app is not running, it falls back to `gh` as today. One new stderr note when `state.json` says `source.mode = relay` and the holder is another device: `waitboard: following CI through iPhone (relay)`.
- `waitboard train`: unchanged; trains come from the view.
- New `waitboard relay status [--json]`: mode, this device, holder, lease epoch, last view age, relay URL, degraded or not. Reads `state.json` plus a small `relay.json` the app writes next to it (no secrets). No network call.

## 13. Threat model

### 13.1 Relay operator (Cloudflare, VM host, or someone with the Cloudflare account)

| Can | Cannot | Mitigation |
|---|---|---|
| See the metadata in 3.6 | Read board contents, repo names, notifications, tokens (without cloud agent) | E2E envelopes; device names and statuses encrypted; scores instead of raw sensor data |
| Withhold, delay or drop views, events, waits; stop the service | Make devices show stale data as fresh | `(epoch, seq)` monotonic checks; the UI ages from the older of the relay's `receivedAt` and the `createdAt` the holder sealed (5.3, 5.4), future-dated views are refused, with a stale banner after 2 poll intervals; degraded mode after 120 s |
| Replay old encrypted blobs | Get them accepted | AAD binds type, object id, epochs, sender; receivers require increasing `(epoch, seq)` |
| Swap keys during pairing | Succeed | HMAC with the QR code the relay never sees; fingerprint check of the approver |
| Register a rogue device directly in its database | Give it the vault key | Vault key only arrives as a wrap made by an owner device. A rogue device could hold the lease and receive nothing decryptable; devices drop objects from senders outside their own trusted device list (2.5, trust chain) |

| Claim that an honest device signed itself out (flag `revoked` on it, announce `pendingRotation`) to get it, and everything approved through it, revoked everywhere | Make it permanent, make an owner rotate for it, or put it in the chain | Only a declaration signed by the device itself (2.7) or an owner's confirmation on the Devices page does that; a bare flag makes the device untrusted for as long as the list says so, is never stored, and blocks approvals meanwhile. Denial remains: the device and its subtree get no key from a rotation made in that time and pair again |
| Hide a revocation (drop `revoked` from the device list, or from a rotation) so that a revoked owner is trusted again or signs a wrap | Succeed on a device that follows the chain, or on one that joined after the revocation | Revoked sets are signed into approvals (2.5) and into the vault chain (3.2); a device keeps its own `chainRevoked`, which only the chain, its own revocations and a verified sign-out can extend; the relay's `revoked` flags make a device untrusted for the moment (`relayFlagged`) and nothing more. A relay that hides every revocation from a device that stays offline for good is not detected: the device keeps its old epoch. The Devices page shows epoch, issuer and chain code so owners can compare |

| Forge an approval record that names a rogue key as the approver of a device the victim already trusts | Get the rogue device trusted or wrapped | Trust flows from approver to child only (2.5 note); the approver of a device is known from the fingerprint-checked pairing and the approver's signed `trustedDeviceIds`, never from the relay's records |
| Read everything when the cloud agent is enabled | | Stated in 8.3; VM agent recommended; read-only fine-grained token |
| Send pushes with placeholder text | Choose their content | NSE renders only from decrypted envelopes; failed decryption shows the generic placeholder |

> Implementation note (log lines): every string a relay controls (an event id, a holder id, the code and message of an error reply, a URL in a view) goes through `LogSafe.clean` before it is logged: only `[A-Za-z0-9._:-]` survive, the rest becomes `?`, at most 100 characters. A relay therefore cannot forge a log line or hide one with a newline or an escape sequence. The free text of an error reply is not logged at all (`RelayAPIError.logText`). `SafeURL` uses the same function.

> Limit (signing out is relayed): a device that signs itself out (`POST /v1/devices/{self}/revoke`) tells the relay only (and signs a declaration the relay hands on, 2.7); the relay then asks an owner to rotate (`pendingRotation`). A malicious relay can hide the request and the declaration, delay the rotation indefinitely or never tell the owners, and in the meantime the device that left still holds the current vault key and can read what is sealed under it. Signing out is therefore a convenience, not a security boundary: for a lost or stolen device an owner revokes it from another device (2.7), which rotates the key in the same step, and the owners compare the vault code (3.2).

### 13.2 Network attacker

| Can | Cannot | Mitigation |
|---|---|---|
| Observe traffic timing and sizes to the relay | Read or alter requests | TLS (Workers, Caddy); 1 KiB padding of envelopes |
| Replay captured requests | Get them accepted | Timestamp window + nonce table (2.4) |
| Block the relay | Cause double polling beyond the bounded degraded mode | Self-fencing (4.4), degraded rules (4.10) |
| Try to claim pairings | Pair without the QR | HMAC check on the approver; 3 attempts; 5 min expiry; rate limits |
| Use deflate size as a side channel (CRIME-style) | Extract secrets | Envelopes contain no tokens; attacker-influenced strings (branch names) do not share a blob with a secret worth guessing; padding |

### 13.3 Someone who steals one device

| Can | Cannot | Mitigation |
|---|---|---|
| Use the device's keys to read everything until revoked | Keep reading after revocation | Revoke from any other device: new vault epoch, relay refuses the device's signatures at once |
| Use the GitHub token stored on it | | Revoke dialog links to token revocation; iOS/agent use read-only tokens |
| Pair a new device from it before revocation | Hide that | Pairing shows on every owner device as a new entry; device list shows enrollment time |
| Take over the lease and publish fake views | Survive revocation | Revocation bumps the lease epoch; uploads with old epochs fail |
| Read keys from a locked device | | Keychain `AfterFirstUnlockThisDeviceOnly` on iOS (data protection keychain and its access group; not in backups or iCloud Keychain). On macOS the keys are in the login keychain, which ignores `ThisDeviceOnly` and does not stop a Time Machine backup or a migration assistant from carrying them to another Mac: whoever restores such a backup holds the device's keys. Mitigation: revoke from another device if a backup may have leaked; full-disk encryption protects the backup at rest. The data protection keychain needs a provisioning profile (`SecItemAdd` returns -34018 without one); **TODO**: move to it once the release is signed with a Developer ID and a provisioning profile |
| Read the setup secret | It is not stored on devices | The secret is entered once and not saved |

## 14. Phases and acceptance

### Phase 1a: relay, Mac, VM agent (local and VM)

Work:
1. Linux CI job for `WaitBoardCore` (P1–P15 decisions settled).
2. Core refactors: `WatchSource`, `Codable` state, `exportView/applyView/exportState/importState`, `NoticeEvent` + `NoticeRenderer`, `DeliveryPlanner`, `GitHubClient(baseURL:)`, `CZlib`, `Paths`, `WaitBoardHost` split.
3. `WaitBoardRelay`: signing, envelopes, wraps, pairing, lease client, scoring, codecs.
4. Relay (`relay/`): core, Hono app, Node adapter, contract tests.
5. Mac app relay mode, Devices page, pairing, waits forwarding, `state.json` from views.
6. `waitboard-agent` + Docker image (amd64, arm64).
7. E2E harness `scripts/relay-e2e.sh`: Node relay, fake GitHub (`relay/test/fake-github.ts`, serves fixtures with ETags, logs `(deviceId-token, path, time)`), two simulated devices and one agent via `waitboard-agent run --simulate`.


> Implementation note (Swift 0.1, steps 2, 3 and 5 to 7): **Engine modes.** `Engine.mode` is `standalone | holder | follower | degraded` (`EngineMode`). `standalone` is 0.5.0 behaviour. A `holder` polls and may call GitHub only while `fence()` is true (the lease client's `mayRequestGitHub`, 4.4). A `follower` never calls GitHub: it applies the holder's view (`applyView`) and writes `state.json` with `source.holder`. `degraded` is a Mac that lost the relay for 120 s and polls for local demand only. `exportView`, `exportState` and `importState` are the view (type 1) and handoff (type 2) payloads. **WatchSource.** `LocalWatchSource` is today's `~/.claude/jobs` plus the local repos; `ManifestWatchSource` serves the sessions other Macs publish in their device manifest (`SessionManifest`, `cwd` blanked before it leaves the Mac). The agent runs with an empty manifest list, so it polls what the manifests and wait requests name. **Mac app.** Settings has a Devices page (set up the first owner with relay URL and setup secret, join with a pairing link, show the QR for another device, approve or reject a claim, revoke another device, leave, sync on/off, "poll on this Mac", notify on). `RelayManager` owns the session and a `RelayRuntime`; the app writes `relay.json` next to `state.json`. Keys live in the Keychain, or in `<data dir>/relay-identity.json` with `WB_KEYSTORE=file` (e2e only). Scripted runs: `--relay-setup <url> <secret>`, `--relay-join <link>`, `--relay-add-device <file>`; `WB_DATA_DIR` isolates every file, `WB_GITHUB_API` points the client at a fake GitHub and `WB_SIM_ASLEEP_FILE` makes the Mac report `asleep` while the file exists. **CLI.** `waitboard relay status [--json]` reads `relay.json` and `state.json` (no network); `waitboard wait` is unchanged, the Mac forwards the request to the relay (5.2) and the holder tracks it. **Agent.** `waitboard-agent run | pair '<link>' | leave | status`; `leave` signs the agent out (no rotation is sent, see 2.7) and wipes its identity. The Linux image is `docker/Dockerfile.agent` (Swift image to build, Ubuntu to run, libsqlite3, libcurl and CA certificates at run time), data in `/data`.

Acceptance:
- [ ] With relay off, a 30-minute run of 0.6 against the fake GitHub makes the same request sequence as 0.5.0 (same paths, same counts ±1 per category), and no connection to anything but GitHub (checked with `nettop` or Little Snitch).
- [ ] `swift test` passes on macOS and in the Linux CI job; vitest contract tests pass on Node.
- [ ] E2E: every R/S/E item in 4.12 except L2 (iOS) and L8 (cloud) passes; the fake GitHub's log shows no two devices with overlapping requests outside degraded mode.
- [ ] Pairing a second Mac and a VM agent by link works; a tampered claim (relay test hook swapping keys) is rejected by the approver.
- [ ] Revoking the agent: its next request gets `401 revoked`; other devices are on vault epoch +1 within 5 s.
- [ ] Real setup on a VM (compose file in 8.2): closing the MacBook lid hands polling to the VM agent within 20 s; opening it hands it back within 20 s; `waitboard wait` on the Mac completes with the agent as holder.
- [ ] Handoff size measured on the author's real watch set and recorded in this document; under 1 MiB compressed.

### Phase 1b: Cloudflare relay and cloud agent

Work: `cloudflare/` adapters, `wrangler.jsonc`, `@cloudflare/vitest-pool-workers` tests, deploy script, AgentContainer, cloud agent enrollment UI.

Acceptance:
- [ ] Workers tests pass, including L10 (eviction during a lease) and alarm-driven expiry.
- [ ] `scripts/relay-deploy.sh` deploys a working relay from a clean Cloudflare account in under 10 minutes following the README.
- [ ] Mac + VM agent setup from phase 1a passes the lid test against the Cloudflare relay.
- [ ] Cloud agent: with the Mac asleep and no VM agent, an event (fake failure via a test repo) reaches the second Mac within 90 s of the Mac sleeping (L8); container stops 5 min after the Mac wakes and takes the lease back; idle stop after 30 min idle works.
- [ ] Measured container hours and cost for one week recorded here.
- [ ] Enabling the cloud agent shows the trust statement; disabling rotates the vault and deletes the bundle (verified in DO storage).

### Phase 2: iPhone app, APNs, TestFlight

Work:
1. **Spike first**: send an APNs push from a Worker with `fetch` (HTTP/2). If it fails, decide between sending from the Node relay and the push gateway (section 15, decision 3) before building the rest.
2. iOS app: SwiftUI board (read-only port of the panel), Devices screen, QR scanner (`DataScannerViewController`), foreground polling as holder, background release, Keychain group, app group.
3. NSE: decrypt, render, dedupe.
4. Relay `PushSender` for Cloudflare and Node.
5. TestFlight build via the release workflow.

> Implementation note: decided by the user (2026-12-06), from the iPhone design draft. (a) Five bottom tabs, as in the draft. (b) Live Activity starts automatically when "Notify me when done" is on for a run and ends at its final state; the relay `PushSender` adds the `liveactivity` push type (encrypted content, same envelope rules as alerts). (c) CI failure summary in v1 is the failed job names only; no log excerpts, so no extra API calls and no extra ciphertext.

Acceptance:
- [ ] iPhone pairs by scanning the Mac's QR; the fingerprint check fails visibly with a tampered QR.
- [ ] iPhone alone (Mac quit, no agent): polls only in the foreground; nothing after it goes to the background (fake GitHub log).
- [ ] L2: Mac asleep, iPhone foreground holder → background: agent takes over within 20 s (VM) / 60 s (cloud); a CI failure afterwards arrives as a push with real text, in the phone's language.
- [ ] Push payloads captured at the relay contain only the placeholder and the envelope.
- [ ] No duplicate banners when the iPhone is in the foreground (WebSocket) and the same event is pushed; collapse ids replace merged notices.
- [ ] "Notify on: the device you are using": with the Mac in use, a failure notifies the Mac only; with the Mac idle for 3 minutes, both.
- [ ] TestFlight build installed on the author's iPhone and used for one week without a missed or duplicated failure notification (compared against GitHub's run history).

### Phase 3: what remains

Recommendation: **move the Cloudflare Containers agent into phase 1 as milestone 1b** (above). Reasons: the container runs the same `waitboard-agent` image that phase 1a builds and tests on a VM; the extra work is the AgentContainer wrapper, the start/stop policy and the enrollment UI, about a fifth of phase 1. Doing it early proves the Cloudflare-first path end to end before the iPhone work, and it is off by default, so the trust cost only applies to users who enable it. The risk (Containers behaviour: cold start, egress controls) is contained in 1b's acceptance list and does not block 1a.

Phase 3 then holds: the APNs push gateway for public App Store users (section 15, decision 3), GitHub App device-flow login on iOS (section 15, decision 1), egress restriction of the cloud agent once the interception API is confirmed, and README/privacy updates for the public release. Each item gets its own acceptance list when scheduled.

## 15. Decisions

> Implementation note: decided by the user. (1) GitHub tokens: Option B, GitHub App with device flow, read-only, per device; no token sharing; phase 1 agents paste a fine-grained PAT. (2) Cloudflare deployments use the maintainer's own account; the account id is not written into the repository. (3) APNs, phase 2: the key lives in the user's own relay and pushes go only to the user's own devices; the push gateway comes before any public release.

1. **How the iPhone and agents get a GitHub token.** Option A (recommended for phase 2): the Mac shares its `gh` token to the iPhone through the vault (type `secret`, end-to-end encrypted), with an option to paste a fine-grained PAT instead. Simple, no GitHub app registration, but the `gh` OAuth token is broad (it can write) and now lives on the phone too. Option B: register a GitHub App and use the device flow on iOS: read-only, per-device, revocable tokens, but an app registration and token refresh logic (phase 3). Agents always use a PAT you paste.
2. **Cloud agent scope and default.** Recommended: build it in phase 1b, off by default, requiring Workers Paid ($5/month plus roughly $0.40–$2/month of container time), with the trust statement in 8.3. Alternative: keep it in phase 3 and ship phase 1 with the VM agent only.
3. **APNs for people other than you.** Pushes to an App Store/TestFlight build need the publisher's APNs key. Recommended: phase 2 uses the key directly in your own relay (only your devices). Before a public App Store release, add a small push gateway run by you that holds the key and accepts encrypted payloads from any relay (it sees device tokens and timing, not content). Alternative: no public iOS app; others build it with their own Apple team.
