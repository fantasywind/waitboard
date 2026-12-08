# Security requirements to code to tests

The 26 requirements of `docs/engine/DESIGN.md` 5.3. Swift (`Sources/WaitBoardRelay/`, `WaitBoardCore/`) is the reference; each TS symbol carries a comment with the requirement number. Test names are `describe` titles, all under `packages/relay-crypto/test/`. The conformance suite (`packages/conformance`) runs the same requirements against Swift and TS (scenario column in `packages/conformance/README.md`).

| # | Requirement | TS (`src/`) | Swift | Tests |
| --- | --- | --- | --- | --- |
| 1 | Strict Base32, Base64URL | `encoding.ts` `base32Decode`, `base64urlDecode` | `Encoding.swift` `Base32.decode`, `Base64URL.decode` | `encoding.test.ts` "req 1"; `vectors.test.ts` "base32 agrees" |
| 2 | Canonical ids | `identity.ts` `idBytesOf`, `isCanonicalId`; `session.ts` `markRevokedAll` | `Identity.swift` `idBytes(of:)`, `isCanonical`; `RelaySession.swift` `markRevoked(all:)` | `encoding.test.ts` "req 2"; `trust.test.ts` "every KeyStore error propagates" |
| 3 | Derived ids | `identity.ts` `deviceIdOf`, `fingerprintOf` | `Identity.swift` | `encoding.test.ts` "req 3"; `vectors.test.ts` "identities from the same seeds" |
| 4 | Relay id | `pairing.ts` `parseRelayId` | `Pairing.swift` `RelayIdentifier` | `encoding.test.ts` "req 4" |
| 5 | Request signing | `signing.ts` `signedString`, `canonicalPath`, `signedHeaders` | `RequestSigning.swift` | `signing.test.ts` "req 5"; `vectors.test.ts` "a signed request" |
| 6 | Clock offset, one `clock_skew` retry | `signing.ts` `ClockOffset`; `http.ts` `RelayHttpClient.send` | `RequestSigning.swift` `ClockOffset`; `RelayHTTPClient.swift` `send` | `signing.test.ts` "req 6"; `http.test.ts` "req 6" |
| 7 | Time budgets | `freshness.ts` (all); `session.ts` `relayTime`, `acceptView`, `sealedTime` | `RelaySession.swift` `ViewFreshness` | `signing.test.ts` "req 7"; `session.test.ts` "views" |
| 8 | Envelope | `envelope.ts` `sealEnvelope`, `openEnvelope`, `parseHeader`, `objectKey`; `deflate.ts` | `Envelope.swift`; `WaitBoardCore/Deflate.swift` | `envelope.test.ts` "req 8"; `vectors.test.ts` "a Swift envelope opens" |
| 9 | Current epoch only | `envelope.ts` `EnvelopeReceiver.check`, `acceptNotOlder`; `vault.ts` `VaultKeyring.keyFor` | `Envelope.swift` `EnvelopeReceiver.check`, `acceptNotOlder` | `envelope.test.ts` "req 9"; `session.test.ts` "handoff" |
| 10 | Sender rules | `envelope.ts` `EnvelopeReceiver.check` | `Envelope.swift` `EnvelopeReceiver.check` | `envelope.test.ts` "req 10"; `session.test.ts` "views" |
| 11 | Monotonicity | `envelope.ts` `EnvelopeReceiver.check`, `applied`, `acceptNotOlder` | `Envelope.swift` `EnvelopeReceiver` | `envelope.test.ts` "req 11"; `session.test.ts` "handoff", "waits, manifests, meta" |
| 12 | Counter ceiling | `envelope.ts` `MAX_COUNTER`, constructor | `Envelope.swift` `maxCounter`, `loadSlack` | `envelope.test.ts` "req 12" |
| 13 | Receiver record | `envelope.ts` `RECEIVER_RECORD_VERSION`, `applied`, `record` | `Envelope.swift` `Saved`, `persist` | `envelope.test.ts` "req 13"; `session.test.ts` "a session refuses to start" |
| 14 | Handoff lease bound | `session.ts` `downloadHandoff(ownLeaseEpoch)` | `RelaySession.swift` `downloadHandoff` | `session.test.ts` "handoff" |
| 15 | Lease epoch jumps | `lease.ts` `LeaseClient.acceptEpoch`, `LeaseTiming.maxEpochJump` | `LeaseClient.swift` `acceptEpoch` | `lease.test.ts` "req 15" |
| 16 | Lease timing | `lease.ts` `LeaseTiming.clampedTTL`, `fenceGuard`, `mayRequestGitHub` | `LeaseClient.swift` `clampedTTL`, `fenceGuard` | `lease.test.ts` "req 16" |
| 17 | Events | `session.ts` `openEvent`, `makeEvent`; `freshness.ts` `eventAge` | `RelaySession.swift` `openEvent`; `RelayRuntime.swift` `eventAge` | `session.test.ts` "events" (sealed `targets` must be a list of text, a payload needs a body); `signing.test.ts` "req 17 age"; conformance `session/events.json` |
| 18 | Vault keyring | `vault.ts` `VaultKeyring` | `Vault.swift` `VaultKeyring` | `vault.test.ts` "req 18" |
| 19 | Wrap acceptance | `enrollment.ts` `refreshVaultKey`; `vault.ts` `chainDigest`, `attestationMessage`, `verifyAttestation`, `unwrap` | `Enrollment.swift` `refreshVaultKey`; `Vault.swift` `VaultAttestation`, `VaultChain` | `vault.test.ts` "req 19"; `vectors.test.ts` "the vault attestation"; conformance `vault/hostile.json`, `vault/rotation.json` (see "Conformance lock" below) |
| 20 | Trust chain | `trust.ts` `TrustChain.update` | `Pairing.swift` `TrustChain` | `trust.test.ts` "req 20" |
| 21 | `chainRevoked` vs `relayFlagged` | `trust.ts` `TrustChain`; `session.ts` `devicesLosingTrust` | `Pairing.swift`; `RelaySession.swift` | `trust.test.ts` "req 21" |
| 22 | Trust record | `trust.ts` `loadTrustRecord`, `saveTrustRecord` | `TrustRecord.swift` | `trust.test.ts` "req 22" |
| 23 | Pairing, agent side | `pairing.ts` `parsePairingLink`, `isRelayUrlAllowed`, `makeClaim`, `finishPairing`; `enrollment.ts` `join` | `Pairing.swift` `PairingLink.parse`, `RelayURL.isAllowed`, `verifyResult`; `Enrollment.swift` `join` | `pairing.test.ts` "req 23"; `vectors.test.ts` "the approval canonicalizes" |
| 24 | Leave | `leave.ts` | `Leave.swift` | `pairing.test.ts` "req 24" |
| 25 | Relay text | `relayText.ts`; `http.ts` `decodeErrorBody` | `RelayErrorMessage.swift`; `WaitBoardCore/LogSafe.swift` | `http.test.ts` "req 25", "relay replies are checked", "every endpoint reply is checked"; conformance `malicious-relay/malformed.json` (every endpoint, TS and Swift) |
| 26 | Role limits | no owner code in `index.ts`; owner half only in `testing.ts` | `Enrollment.swift` `PairingHost`, `RelaySession` extensions (owner only) | `pairing.test.ts` "req 26" |

Completion: 26 of 26 mapped, 26 of 26 with at least one test. Requirement 26 is structural (nothing to call), checked by export and prototype inspection.

## Requirement 27: the Live Activity card for one phone's widget (relay DESIGN 7.5)

Not one of the 26 of `docs/engine/DESIGN.md` 5.3: it was added with the widget key (2026-12-07) and has its own row.

| # | Requirement | TS (`src/`) | Swift | Tests |
| --- | --- | --- | --- | --- |
| 27 | A card is sealed for ONE phone under that phone's own `liveKey` (ChaCha20-Poly1305, fresh random 12 byte nonce each time, `w` = base64url(nonce, ciphertext, tag), at most 3,072 characters), with `aad = "wb-live-v2"` and, each behind a u16be length, the target device id, the collapse id and the stage, so a relay can neither read it, nor forge one, nor hand it to another phone. The collapse id and the stage are authenticated against what the holder sealed, not against what the widget is told: the widget reads `c` and `s` from the content state the (untrusted) relay sends, so a relay that holds a genuine card of this phone (up to 8 h old) can name its `c` and `s` and offer it to any activity of the phone, and it can send a genuine `update` card in an `end` push (the widget cannot see the APNs event). Stage binding therefore only stops a card being altered, not moved. What limits the move is the widget's binding of an activity to the first `c` it accepted (below). Anything that does not verify, and any key that is not exactly 32 bytes of strict base64url in the metadata, fails closed. The key is only ever in the phone's sealed `deviceMeta` (`liveKey`) and in its app group file, never in the clear. | `live.ts` `liveAad`, `sealLiveWidget`, `openLiveWidget`, `liveKeyOf`; `pairing.ts` `DeviceMeta.liveKey`; agent `runtime.ts` `plan` (one post per phone) | `Sources/WaitBoardActivity/LiveSeal.swift`, `LiveKeyFiles.swift`; `Pairing.swift` `DeviceMeta.liveKeyBytes`; `RelaySession.swift` `makeLivePosts`, `ensureLiveKey`, `publishLiveKey` | `live.test.ts`; agent `liveInterop.test.ts` (reads `docs/relay/vectors/live-widget.json`) and `runtime.test.ts` "Live Activity events"; Swift `LiveSealTests`, `LiveStateOpenerTests`; conformance `vectors/v1/live.json` (TS and Swift drivers) |

The widget's own checks (`type`, version, 1 to 4 rows, `sealedAt` at most 8 h old and at most 10 min ahead, strictly increasing `updatedAt` per activity from process memory and the app's ledger, and an activity bound to the first `c` it accepted, which changes only once, from the app's own `live-local` to a holder's) are Swift only (`LiveStateOpener`, `LiveSeal.open`): no TypeScript code draws a card. Residual risk of the binding: the widget cannot write, so the binding is kept in its process memory and in the ledger the app writes while in the foreground; a widget process that restarted before the app recorded the first card has no binding and accepts the first `c` it is shown again. The relay's side (`liveWidget` validation, `{v: 2, id, c, s, w}` content state, no push without the card) is `relay/src/core/{types,events,apns,relay}.ts`, tested in `relay/test/unit/apns*.test.ts`, `live-holder.test.ts` and `relay/test/support/suite.ts`.


## Conformance lock (requirement 19)

Each check of `refreshVaultKey` is refused on its own by a hostile vector whose wrap is signed by the trusted owner and valid on every other count (`vault/hostile.json`). Verified by deleting the check and running the suite (TS driver): the case fails.

| Check | Vector |
| --- | --- |
| `w.epoch !== next` | "a validly signed wrap for epoch 3 answered to the request for epoch 2" |
| `chain.prev` equals the stored digest | "a wrap whose chain.prev lies although the signature is valid for the real chain" |
| `w.revoked` is in `revokedSet` | "a validly signed wrap that revokes an id its revokedSet does not list" |
| signer not in `chain.revokedSet` | "a signer listed in the chain revokedSet" |
| `signerId === w.revoked` | none: subsumed. The `revoked` is in `revokedSet` check forces the signer into `revokedSet`, where the check above refuses it |
| `s.chainRevoked.has(signerId)` | none: subsumed. `updateTrust` ran just before and drops a `chainRevoked` device from the trusted owners, so `isTrustedOwner` refuses it first |

The last two stay as defence in depth (Swift has them too); deleting either changes no behaviour.

Order and cleanup: "a rotation whose key cannot be stored still leaves its revoked set merged and persisted" (the flow driver takes `failWrites`, a list of store items whose writes fail, reported as `storeFailure`) fixes "merge `revokedSet`, then install the key"; "the previous epoch key is deleted from the store" uses the `keyNames` report.

## Known differences from Swift

- All relay calls are async; Swift blocks. The lease client serializes with a promise queue where Swift holds a lock.
- `RelaySession` is agent-only: `carrySharedPrefs`, the shared-prefs half of `resealAfterRotation`, `prepareToApprove`, `completePendingRotation`, `confirmRevocation` and `rotate` are owner duties (requirement 26) and are not ported.
- The payload codec is injected (`PayloadCodec`); the engine owns payload shapes. The default encodes `{schema, body}` with sorted keys and no dates.
- `eventId` sorts dedupe keys by code point and `makeEvent` cuts `collapseId` at 64 code points; Swift sorts and cuts by `String` and `Character` (grapheme clusters). Identical for ASCII, which is all the engine produces.
- `fetchWaits`, `fetchManifests`, `openMeta` and `openSharedPrefs` skip an object when the receiver cannot persist its high-water mark (Swift's `try?` does the same).
- `openStampedPrefs` (shared preferences, type 6) is `openSharedPrefs` plus the cross-sender order `(vaultEpoch, prefsRev, writtenAt, senderId)` (epoch from the signed header, the rest sealed in the body). It returns `ok` only for a stamp strictly newer than the newest accepted from any owner (persisted as `prefs.accepted`, a floor that is never cleared; a record without an epoch counts as the current one), `notNewer` for a valid older or equal copy, `rejected` for a copy that opened but has no valid stamp, a `writtenAt` more than a day ahead, or a counter equal to the newest seen from that sender, and `unreadable` for one that did not open. No revision jump is refused; revisions restart at 1 in a new vault epoch (`nextPrefsRev`). Consumers that apply preferences must use it, not `openSharedPrefs`.
- A sealed payload with no `body` (or a `null` one) is refused as `payload`; a `body` of the wrong type reaches the engine's own codec check. Event `targets` must be a list of text.
- A `vaultEpoch` outside UInt32 in `GET /v1/devices` is treated as a malformed reply (Swift fails to decode it).
