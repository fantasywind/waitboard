// What a device with a vault key can do with the relay: seal and open objects, publish views and handoffs, send events, forward waits,
// fetch manifests (Sources/WaitBoardRelay/RelaySession.swift, DESIGN relay 3, 5, 6, 7). Requirements 2, 7, 9-11, 14, 17, 21, 22, 26.
//
// Differences from Swift, all deliberate:
// - every relay call is async (the Swift one blocks); callers serialize ticks, so there is no lock;
// - the session is agent-only (requirement 26): `carrySharedPrefs` and the shared-prefs half of `resealAfterRotation` are owner duties and
//   are not ported, and `prepareToApprove` / `completePendingRotation` / `confirmRevocation` / `rotate` do not exist;
// - the payload codec is injected (the engine owns the payload shapes, DESIGN engine 3.2); the default is `{schema, body}` JSON.
import {
  base32Encode,
  base64urlDecode,
  base64urlEncode,
  canonicalJson,
  equalBytes,
  u32be,
  utf8,
  utf8Decode,
  type JsonValue,
} from './encoding';
import {
  EnvelopeReceiver,
  HEADER_SIZE,
  MAX_SEQ_AHEAD_MS,
  ObjectType,
  openEnvelope,
  parseHeader,
  sealEnvelope,
  senderIdOf,
  type EnvelopeHeader,
  type ObjectTypeCode,
} from './envelope';
import { codeOf, fail } from './errors';
import { clampOffsetForSealing, isFuture, KEEPALIVE_EVERY_MS } from './freshness';
import { sha256Hex } from './http';
import {
  isCanonicalId,
  type DeviceIdentity,
  type DeviceKind,
  type DeviceRole,
  type KeyStore,
} from './identity';
import { parseRelayId, type DeviceMeta, type RelayIdentifier } from './pairing';
import { sha256 } from './primitives';
import { parseManifests, parseWaits } from './schema';
import { RelayApiError, type DeviceRecord, type EventPost, type HandoffRef, type RelayApi } from './relayApi';
import { loadTrustRecord, saveTrustRecord, TRUST_RECORD_VERSION, TrustChain } from './trust';
import { genesisDigest, type VaultKeyring } from './vault';

export interface RelayConfig {
  readonly relayURL: string;
  readonly relayId: string;
  readonly deviceId: string;
  readonly kind: DeviceKind;
  readonly role: DeviceRole;
}

/** Storage ids of the objects (`RelayObjectId`): they are part of every AAD, so the relay cannot swap one object for another. */
export const RelayObjectId = {
  view: 'view',
  sharedPrefs: 'sharedPrefs',
  handoff: (blobId: string): string => `handoff/${blobId}`,
  manifest: (deviceId: string): string => `manifest/${deviceId}`,
  wait: (id: string): string => `wait/${id}`,
  device: (id: string): string => `deviceMeta/${id}`,
  status: (id: string): string => `deviceStatus/${id}`,
  /** An event is stored under its event id. */
  event: (id: string): string => id,
} as const;

/** `{schema, body}` to bytes and back; a body whose schema is newer than supported reads as null (the reader ignores it, never misreads it). */
export interface PayloadCodec {
  encode(body: unknown, schema: number): Uint8Array;
  decode<T>(plaintext: Uint8Array, supportedSchema: number): T | null;
}

/**
 * The default codec: canonical JSON, which writes integers only (no fraction, no exponent; a non-integer number is refused). A host whose
 * bodies carry other numbers supplies its own `PayloadCodec` (the agent seals the engine's wire v1 text) and reads such bodies back itself.
 */
export const jsonCodec: PayloadCodec = {
  encode: (body, schema) => utf8(canonicalJson({ schema, body: body as JsonValue })),
  decode<T>(plaintext: Uint8Array, supportedSchema: number): T | null {
    let parsed: unknown;
    try {
      parsed = JSON.parse(utf8Decode(plaintext));
    } catch {
      return fail('payload');
    }
    if (
      typeof parsed !== 'object' ||
      parsed === null ||
      typeof (parsed as { schema?: unknown }).schema !== 'number'
    )
      return fail('payload');
    const o = parsed as { schema: number; body?: unknown };
    if (o.schema > supportedSchema) return null;
    // a body that is absent (or `null`, which would read as "newer schema" to the caller) is not a payload
    if (o.body === undefined || o.body === null) return fail('payload');
    return o.body as T;
  },
};

/** What an event seals: the devices it is meant for (empty: everyone) next to the event itself. A device only acts on the sealed `targets`. */
export interface EventPayload<T> {
  readonly targets: readonly string[];
  readonly event: T;
}

export interface WaitRequestBase {
  readonly id: string;
  /** Unix ms. */
  readonly expiresAt: number;
}

export interface ReceivedView<T> {
  readonly view: T;
  readonly header: EnvelopeHeader;
  readonly receivedAt: number;
}

export type HandoffResult<T> =
  | { readonly kind: 'state'; readonly state: T; readonly header: EnvelopeHeader }
  | { readonly kind: 'unsupportedSchema' }
  | { readonly kind: 'unreadable' };

export const PAYLOAD_SCHEMA = 1;
export const HANDOFF_CHUNK_SIZE = 1 << 20;
export const OWN_META_NAME = 'meta.own';
export const PUBLISHED_EPOCH_NAME = 'meta.epoch';
export const PREFS_ACCEPTED_NAME = 'prefs.accepted';
/** The largest `prefsRev` (the largest JS safe integer, so no honest sequence of +1 steps reaches it). */
export const MAX_PREFS_REV = Number.MAX_SAFE_INTEGER;

/**
 * Where a shared-preferences write stands in the order every device agrees on, whoever wrote it: the vault `epoch` it was sealed under (the envelope header, signed),
 * then `rev` (the writer's newest accepted `rev` + 1; 1 again in a new epoch), then the writer's own clock `at` (ms), then the sender id. The relay's `version` is not
 * part of it: it is not signed and only serves the optimistic lock.
 */
export interface PrefsStamp {
  readonly epoch: number;
  readonly rev: number;
  readonly at: number;
  readonly sender: string;
}

export function comparePrefsStamp(a: PrefsStamp, b: PrefsStamp): number {
  if (a.epoch !== b.epoch) return a.epoch < b.epoch ? -1 : 1;
  if (a.rev !== b.rev) return a.rev < b.rev ? -1 : 1;
  if (a.at !== b.at) return a.at < b.at ? -1 : 1;
  return a.sender === b.sender ? 0 : a.sender < b.sender ? -1 : 1;
}

/** `prefsRev` and `writtenAt` of a decoded body (with the epoch and sender of its envelope), or null when either is missing or out of range. */
export function parsePrefsStamp(body: unknown, sender: string, epoch: number): PrefsStamp | null {
  if (typeof body !== 'object' || body === null) return null;
  const rev = (body as Record<string, unknown>)['prefsRev'];
  const at = (body as Record<string, unknown>)['writtenAt'];
  if (typeof rev !== 'number' || !Number.isInteger(rev) || rev < 1 || rev > MAX_PREFS_REV) return null;
  if (typeof at !== 'number' || !Number.isInteger(at) || at < 0 || at > Number.MAX_SAFE_INTEGER) return null;
  return { epoch, rev, at, sender };
}

/**
 * `ok`: strictly newer than the newest accepted (and now remembered). `notNewer`: a valid copy that is not (the same copy again, an older one replayed).
 * `rejected`: it opened but its stamp is missing, out of range or dated in the future, or it replays a counter already seen. `unreadable`: it did not open (wrong key,
 * type or object, a sender that is not a trusted owner). Neither of the last two says anything about what the relay should hold.
 */
export type SharedPrefsOpen<T> =
  | { readonly kind: 'ok'; readonly body: T; readonly stamp: PrefsStamp }
  | { readonly kind: 'notNewer'; readonly body: T; readonly stamp: PrefsStamp }
  | { readonly kind: 'rejected' }
  | { readonly kind: 'unreadable' };
const MAX_VIEW_BYTES = 1 << 20;

export interface SessionOptions {
  readonly config: RelayConfig;
  readonly identity: DeviceIdentity;
  readonly keyring: VaultKeyring;
  readonly api: RelayApi;
  readonly store: KeyStore;
  readonly trustedSeeds?: ReadonlyMap<string, DeviceRole>;
  readonly revoked?: Iterable<string>;
  readonly codec?: PayloadCodec;
  /** This device's unix ms clock. */
  readonly now?: () => number;
}

/** Code-point order, as Swift sorts the ASCII ids and keys used here. */
const byCodePoint = (a: string, b: string): number => {
  const x = Array.from(a, (c) => c.codePointAt(0) ?? 0);
  const y = Array.from(b, (c) => c.codePointAt(0) ?? 0);
  for (let i = 0; i < Math.min(x.length, y.length); i++) {
    const d = (x[i] ?? 0) - (y[i] ?? 0);
    if (d !== 0) return d;
  }
  return x.length - y.length;
};

/** DESIGN relay 7.3: `id` = base32 of the first 16 bytes of SHA-256(collapseId ‖ "|" ‖ sorted dedupe keys joined by "|"). */
export const eventId = (collapseId: string, dedupeKeys: readonly string[]): string =>
  base32Encode(sha256(utf8(`${collapseId}|${[...dedupeKeys].sort(byCodePoint).join('|')}`)).subarray(0, 16));

/** The relay accepts at most this many events in one `POST /v1/events` (relay `types.ts`). */
export const MAX_EVENTS_PER_POST = 50;

export class RelaySession {
  readonly config: RelayConfig;
  readonly relayId: RelayIdentifier;
  readonly identity: DeviceIdentity;
  readonly keyring: VaultKeyring;
  readonly api: RelayApi;
  readonly receiver: EnvelopeReceiver;
  readonly codec: PayloadCodec;
  private readonly _trust: TrustChain;
  private readonly store: KeyStore;
  protected readonly now: () => number;
  private readonly viewSeq = new Map<number, number>();
  private lastViewHash: Uint8Array | null = null;
  private lastFullPostAt: number | null = null;
  private sealedMemo: { header: Uint8Array; createdAt: bigint } | null = null;
  private lastAppliedView: { header: Uint8Array; createdAt: bigint } | null = null;
  private handoffSeq = 0;
  private readonly counters = new Map<number, number>();
  private _missedRotation = false;
  private publishedEpochCache: number | null = null;

  /** Throws for a stored trust or receiver record that cannot be used (requirements 13 and 22): the session must not start. */
  constructor(o: SessionOptions) {
    const rid = parseRelayId(o.config.relayId);
    if (rid === null) throw fail('notInitialized');
    this.config = o.config;
    this.relayId = rid;
    this.identity = o.identity;
    this.keyring = o.keyring;
    this.api = o.api;
    this.store = o.store;
    this.codec = o.codec ?? jsonCodec;
    this.now = o.now ?? Date.now;
    this.receiver = new EnvelopeReceiver(o.store, o.config.relayId, this.now());
    // the stored record wins over what the caller passes: a device never forgets a revocation or a role it verified
    const saved = loadTrustRecord(o.store, o.config.relayId, o.config.deviceId);
    const seeds = new Map(o.trustedSeeds ?? []);
    for (const [id, role] of Object.entries(saved?.seeds ?? {})) seeds.set(id, role);
    seeds.set(o.identity.deviceId, o.config.role);
    // revoked ids are known before the chain is built, so a revoked seed never becomes trusted or gets stored again
    this._trust = new TrustChain(seeds, o.config.relayId, [...(o.revoked ?? []), ...(saved?.revoked ?? [])]);
    this.persistTrust();
  }

  get deviceId(): string {
    return this.config.deviceId;
  }
  get trust(): TrustChain {
    return this._trust;
  }

  // MARK: trust (requirements 20-22)

  /** The devices that stop being trusted when `target` is revoked: `target` itself and everything trusted only through it. Computed on a copy. */
  devicesLosingTrust(target: string, devices: readonly DeviceRecord[]): ReadonlySet<string> {
    // the relay's own `revoked` flags are left out: this answers "what follows from revoking `target`", whatever else the list claims
    const plain = devices.map((d): DeviceRecord => ({ ...d, revoked: undefined }));
    const current = this._trust.clone();
    current.update(plain);
    const after = current.clone();
    after.markRevoked([target]);
    after.update(plain);
    const lost = new Set([...current.trusted].filter((id) => !after.trusted.has(id)));
    if (current.trusted.has(target)) lost.add(target);
    return lost;
  }

  /** Who this device trusts when the relay's own `revoked` flags are left out (the chain's revocations still count). Computed on a copy. */
  trustedIgnoringRelayFlags(devices: readonly DeviceRecord[]): ReadonlySet<string> {
    const t = this._trust.clone();
    t.update(devices.map((d): DeviceRecord => ({ ...d, revoked: undefined })));
    return t.trusted;
  }

  /** `ids` and everything trusted only through them (a device merely missing from the list, or listed twice, is not part of this). */
  withSubtrees(ids: Iterable<string>, devices: readonly DeviceRecord[]): Set<string> {
    const set = new Set(ids);
    for (const id of [...set]) for (const l of this.devicesLosingTrust(id, devices)) set.add(l);
    return set;
  }

  get missedRotation(): boolean {
    return this._missedRotation;
  }
  setMissedRotation(v: boolean): void {
    this._missedRotation = v;
  }

  updateTrust(devices: readonly DeviceRecord[]): void {
    this._trust.update(devices);
    this.persistTrust();
  }

  /** Remember several revocations at once. Every id must be canonical (requirement 2), or none is taken. */
  markRevokedAll(ids: Iterable<string>): void {
    const list = [...ids];
    if (!list.every(isCanonicalId)) throw fail('unattested');
    this._trust.markRevoked(list);
    this._trust.update([]);
    this.persistTrust();
  }

  /** The chain digest of the vault epoch held: the stored one, or the genesis digest while the vault is at epoch 1. */
  get vaultDigest(): Uint8Array | null {
    return this.keyring.digest ?? (this.keyring.epoch === 1 ? genesisDigest(this.relayId.bytes) : null);
  }
  get chainRevoked(): ReadonlySet<string> {
    return this._trust.chainRevoked;
  }
  get unconfirmedRevocations(): ReadonlySet<string> {
    return this._trust.relayFlagged;
  }
  get trustedDevices(): ReadonlySet<string> {
    return this._trust.trusted;
  }
  isTrustedOwner(id: string): boolean {
    return this._trust.isOwner(id);
  }
  get trustSeedTable(): ReadonlyMap<string, DeviceRole> {
    return this._trust.persistableSeeds;
  }

  /** Seeds and the revoked set are one record, written together; a failed write is an error. Only `chainRevoked` is stored. */
  private persistTrust(): void {
    saveTrustRecord(this.store, {
      version: TRUST_RECORD_VERSION,
      relayId: this.config.relayId,
      deviceId: this.config.deviceId,
      seeds: Object.fromEntries(this._trust.persistableSeeds),
      revoked: [...this._trust.chainRevoked].sort(),
    });
  }

  // MARK: sealing

  private counter(t: number): number {
    // a millisecond clock that never repeats: monotonic per producer and type, survives restarts
    const next = Math.max(Math.trunc(this.now()), (this.counters.get(t) ?? 0) + 1);
    this.counters.set(t, next);
    return next;
  }

  /** `ms` on the relay's clock (DESIGN relay 4.8): shifted by the measured offset, limited to the skew the relay tolerates (requirement 7). */
  relayTime(ms: number = this.now()): number {
    return ms + clampOffsetForSealing(this.api.clockOffsetMs);
  }

  seal(
    body: unknown,
    type: ObjectTypeCode,
    objectId: string,
    leaseEpoch: number = 0,
    seq?: number,
  ): Uint8Array {
    const key = this.keyring.currentKey;
    if (key === null) throw fail('noKey');
    return sealEnvelope({
      plaintext: this.codec.encode(body, PAYLOAD_SCHEMA),
      type,
      vaultEpoch: this.keyring.epoch,
      vaultKey: key,
      leaseEpoch: BigInt(leaseEpoch),
      seq: BigInt(seq ?? this.counter(type)),
      sender: this.identity.deviceIdBytes,
      createdAtMs: this.relayTime(),
      context: { relayId: this.relayId.bytes, objectId },
    });
  }

  /** Decrypt and decode; `body` is null when the schema is newer than this build understands. */
  open<T>(
    data: Uint8Array,
    objectId: string,
    expecting: ObjectTypeCode,
  ): { readonly body: T | null; readonly header: EnvelopeHeader } {
    const opened = openEnvelope(data, (e) => this.keyring.keyFor(e), {
      relayId: this.relayId.bytes,
      objectId,
    });
    if (opened.header.type !== expecting) throw fail('wrongType');
    return { body: this.codec.decode<T>(opened.plaintext, PAYLOAD_SCHEMA), header: opened.header };
  }

  // MARK: after a rotation (DESIGN relay 2.7 step 5, 6.4)

  /** This device's own name and model, kept so it can seal them again under a new vault epoch. */
  get ownMeta(): DeviceMeta | null {
    try {
      const d = this.store.read(OWN_META_NAME);
      return d === null ? null : (JSON.parse(utf8Decode(d)) as DeviceMeta);
    } catch {
      return null;
    }
  }
  rememberMeta(meta: DeviceMeta): void {
    this.store.write(OWN_META_NAME, utf8(JSON.stringify(meta)));
  }

  /**
   * The newest shared-preferences stamp this device accepted from any owner; null before the first one or when the record cannot be read. It is a floor and is never
   * dropped: a revocation brings a new vault epoch, and a copy of the new epoch is greater whatever its revision (which starts at 1 again). A record without an epoch (an
   * earlier build) counts as the current one.
   */
  get acceptedPrefsStamp(): PrefsStamp | null {
    try {
      const d = this.store.read(PREFS_ACCEPTED_NAME);
      if (d === null) return null;
      const j = JSON.parse(utf8Decode(d)) as Record<string, unknown>;
      const sender = j['sender'];
      const epoch = j['epoch'] === undefined ? this.keyring.epoch : j['epoch'];
      if (typeof sender !== 'string' || typeof epoch !== 'number') return null;
      return parsePrefsStamp({ prefsRev: j['rev'], writtenAt: j['at'] }, sender, epoch);
    } catch {
      return null;
    }
  }
  rememberPrefsStamp(stamp: PrefsStamp): void {
    this.store.write(
      PREFS_ACCEPTED_NAME,
      utf8(JSON.stringify({ rev: stamp.rev, at: stamp.at, sender: stamp.sender, epoch: stamp.epoch })),
    );
  }
  /** The `prefsRev` a write of this device carries: the newest accepted + 1 within this epoch, 1 in a new one. */
  nextPrefsRev(): number {
    const known = this.acceptedPrefsStamp;
    return known !== null && known.epoch === this.keyring.epoch ? Math.min(known.rev + 1, MAX_PREFS_REV) : 1;
  }

  /** The vault epoch this device last sealed its metadata and manifest under. */
  get publishedEpoch(): number {
    if (this.publishedEpochCache !== null) return this.publishedEpochCache;
    let e = 0;
    try {
      const d = this.store.read(PUBLISHED_EPOCH_NAME);
      if (d !== null && d.length === 4) e = new DataView(d.buffer, d.byteOffset, 4).getUint32(0, false);
    } catch {
      e = 0;
    }
    this.publishedEpochCache = e;
    return e;
  }
  markPublished(): void {
    const e = this.keyring.epoch;
    this.store.write(PUBLISHED_EPOCH_NAME, u32be(e));
    this.publishedEpochCache = e;
  }

  /**
   * After a new vault epoch was installed: seal again what only this device can seal and the relay holds under the epoch before (its own
   * metadata and manifest). Does nothing when this epoch is done; a failure throws and is retried by the caller.
   */
  async resealAfterRotation(manifest: unknown): Promise<void> {
    if (this.keyring.epoch === this.publishedEpoch) return;
    const meta = this.ownMeta;
    if (meta !== null) await this.api.putMeta(this.sealMeta(meta));
    if (manifest !== null && manifest !== undefined) await this.publishManifest(manifest);
    this.markPublished();
  }

  // MARK: views (holder to followers)

  /**
   * Publish a view. An unchanged one (same plaintext hash) goes out as a bare `unchanged` post that only moves `receivedAt`, except that the
   * full envelope is posted again once `KEEPALIVE_EVERY_MS` has passed. Views over 1 MiB are not published. Returns whether a full envelope went out.
   */
  async publishView(view: unknown, leaseEpoch: number, polledAt: number = this.now()): Promise<boolean> {
    const hash = sha256(this.codec.encode(view, PAYLOAD_SCHEMA));
    const seq = (this.viewSeq.get(leaseEpoch) ?? 0) + 1;
    this.viewSeq.set(leaseEpoch, seq);
    const unchanged =
      this.lastViewHash !== null &&
      equalBytes(this.lastViewHash, hash) &&
      this.lastFullPostAt !== null &&
      polledAt - this.lastFullPostAt < KEEPALIVE_EVERY_MS;
    this.lastViewHash = hash;
    const ms = Math.trunc(this.relayTime(polledAt));
    if (unchanged) {
      await this.api.postView({ leaseEpoch, seq, polledAt: ms, unchanged: true });
      return false;
    }
    const env = this.seal(view, ObjectType.view, RelayObjectId.view, leaseEpoch, seq);
    if (env.length > MAX_VIEW_BYTES) throw new RelayApiError('http', 413, 'payload_too_large');
    await this.api.postView({ leaseEpoch, seq, polledAt: ms, viewEnv: base64urlEncode(env) });
    this.lastFullPostAt = polledAt;
    return true;
  }

  /** The last view sequence number used under `leaseEpoch` (0: none yet). A host that comes back under the same lease continues from it. */
  viewSeqOf(leaseEpoch: number): number {
    return this.viewSeq.get(leaseEpoch) ?? 0;
  }

  /** Continue the view sequence of `leaseEpoch` after a restart: followers refuse a sequence number that does not go up. */
  resumeViewSeq(leaseEpoch: number, seq: number): void {
    if (Number.isSafeInteger(seq) && seq > this.viewSeqOf(leaseEpoch)) this.viewSeq.set(leaseEpoch, seq);
  }

  /** Forget the hash (a new lease epoch must publish in full). */
  resetViewState(): void {
    this.lastViewHash = null;
    this.lastFullPostAt = null;
  }

  /** Fetch, verify and decode the latest view. Throws `staleSequence`, `notHolder` or `untrustedSender` for objects that must be dropped. */
  async fetchLatestView<T>(holder: string | null): Promise<ReceivedView<T> | null> {
    const latest = await this.api.latestView();
    const data = latest === null ? null : base64urlDecode(latest.viewEnv);
    if (latest === null || data === null) return null;
    return this.acceptView<T>(data, latest.receivedAt, holder);
  }

  /** The same checks for a view that arrived inline on the WebSocket. */
  acceptView<T>(
    data: Uint8Array,
    receivedAt: number,
    holder: string | null,
    nowMs: number = this.now(),
  ): ReceivedView<T> | null {
    const header = parseHeader(data);
    this.receiver.check(header, holder, this.trustedDevices, this.keyring.epoch);
    const r = this.open<T>(data, RelayObjectId.view, ObjectType.view);
    // requirement 7: a sealed date ahead of the relay's clock by more than the skew the relay itself tolerates cannot be real
    if (isFuture(header.createdAt, nowMs, this.api.clockOffsetMs)) throw fail('futureDated');
    if (r.body === null) return null;
    this.receiver.applied(header);
    this.lastAppliedView = { header: data.slice(0, HEADER_SIZE), createdAt: header.createdAt };
    return { view: r.body, header, receivedAt };
  }

  /**
   * The sealed time a "nothing changed" poll may be credited with. The envelope is authenticated, comes from the trusted holder, is not
   * future-dated, and is never taken as newer than the last view applied: the older `createdAt` wins. Null when it cannot be vouched for.
   */
  sealedTime(data: Uint8Array, holder: string | null, nowMs: number = this.now()): bigint | null {
    let header: EnvelopeHeader;
    try {
      header = parseHeader(data);
    } catch {
      return null;
    }
    const sender = senderIdOf(header);
    if (
      header.type !== ObjectType.view ||
      header.vaultEpoch !== this.keyring.epoch ||
      sender !== holder ||
      !this.trustedDevices.has(sender)
    )
      return null;
    const headerBytes = data.slice(0, HEADER_SIZE);
    let offered: bigint;
    if (this.sealedMemo !== null && equalBytes(this.sealedMemo.header, headerBytes)) {
      offered = this.sealedMemo.createdAt; // the whole header was authenticated when it was stored
    } else {
      try {
        openEnvelope(data, (e) => this.keyring.keyFor(e), {
          relayId: this.relayId.bytes,
          objectId: RelayObjectId.view,
        });
      } catch {
        return null;
      }
      this.sealedMemo = { header: headerBytes, createdAt: header.createdAt };
      offered = header.createdAt;
    }
    if (isFuture(offered, nowMs, this.api.clockOffsetMs)) return null;
    const applied = this.lastAppliedView;
    if (applied !== null && !equalBytes(applied.header, headerBytes) && applied.createdAt < offered)
      offered = applied.createdAt;
    return offered;
  }

  // MARK: handoff

  /**
   * Seal `state` as a handoff and upload it in 1 MiB chunks; only a committed handoff replaces the previous one. The relay assigns the blob
   * id, which is part of the AAD, so the object is sealed twice: once to learn its size (independent of salt and nonce), then under its id.
   */
  async uploadHandoff(state: unknown, leaseEpoch: number): Promise<string> {
    this.handoffSeq += 1;
    const seq = this.handoffSeq;
    const size = this.seal(
      state,
      ObjectType.handoff,
      RelayObjectId.handoff('pending'),
      leaseEpoch,
      seq,
    ).length;
    const blobId = await this.api.createHandoff(leaseEpoch, size, Math.ceil(size / HANDOFF_CHUNK_SIZE));
    const final = this.seal(state, ObjectType.handoff, RelayObjectId.handoff(blobId), leaseEpoch, seq);
    if (final.length !== size) throw fail('payload');
    let index = 0;
    for (let offset = 0; offset < final.length; offset += HANDOFF_CHUNK_SIZE) {
      await this.api.putHandoffChunk(
        blobId,
        index++,
        final.subarray(offset, Math.min(offset + HANDOFF_CHUNK_SIZE, final.length)),
      );
    }
    await this.api.commitHandoff(blobId, sha256Hex(final));
    return blobId;
  }

  /**
   * Download and decode a handoff (requirements 9, 10, 11, 14). Refused (`unreadable`) unless its header's lease epoch is the one the relay
   * announced, it comes from a trusted device (the expected previous holder when known), its lease epoch is not beyond the one this device was
   * granted (`ownLeaseEpoch`), it is of the current vault epoch and newer than every handoff applied before.
   */
  async downloadHandoff<T>(
    ref: HandoffRef,
    expectedSender: string | null = null,
    ownLeaseEpoch: number | null = null,
  ): Promise<HandoffResult<T>> {
    const unreadable: HandoffResult<T> = { kind: 'unreadable' };
    let data: Uint8Array;
    let header: EnvelopeHeader;
    try {
      data = await this.api.getHandoff(ref.blobId);
      header = parseHeader(data);
      const sender = senderIdOf(header);
      if (header.type !== ObjectType.handoff || header.leaseEpoch !== BigInt(ref.leaseEpoch))
        return unreadable;
      if (ownLeaseEpoch !== null && header.leaseEpoch > BigInt(ownLeaseEpoch)) return unreadable;
      if (expectedSender !== null && expectedSender !== sender) return unreadable;
      this.receiver.check(header, sender, this.trustedDevices, this.keyring.epoch);
    } catch {
      return unreadable;
    }
    try {
      const r = this.open<T>(data, RelayObjectId.handoff(ref.blobId), ObjectType.handoff);
      if (r.body === null) return { kind: 'unsupportedSchema' };
      this.receiver.applied(header);
      return { kind: 'state', state: r.body, header };
    } catch {
      return unreadable;
    }
  }

  // MARK: events

  makeEvent(
    body: unknown,
    collapseId: string,
    dedupeKeys: readonly string[],
    targets: readonly string[],
    leaseEpoch: number,
    live?: 'start' | 'update' | 'end',
  ): EventPost {
    const id = eventId(collapseId, dedupeKeys);
    const payload: EventPayload<unknown> = { targets: [...targets].sort(byCodePoint), event: body };
    const env = this.seal(payload, ObjectType.event, RelayObjectId.event(id), leaseEpoch);
    return {
      id,
      collapseId: Array.from(collapseId).slice(0, 64).join(''),
      targets,
      eventEnv: base64urlEncode(env),
      ...(live === undefined ? {} : { live }),
    };
  }

  /**
   * Posts `events` in batches of at most `MAX_EVENTS_PER_POST` (the relay refuses more per post; a live stage is one post per phone, so a holder can have more).
   * Stops at the first batch that fails (the error is thrown, the earlier batches are in: the relay stores an id once, so posting all again is safe). Returns
   * the cursor of the last batch.
   */
  async postEvents(events: readonly EventPost[], leaseEpoch: number): Promise<number> {
    if (events.length <= MAX_EVENTS_PER_POST) return this.api.postEvents(leaseEpoch, events);
    let cursor = 0;
    for (let i = 0; i < events.length; i += MAX_EVENTS_PER_POST) {
      cursor = await this.api.postEvents(leaseEpoch, events.slice(i, i + MAX_EVENTS_PER_POST));
    }
    return cursor;
  }

  /**
   * Decrypt an event received over the socket or the catch-up fetch. Only the sender has to be trusted (a view or handoff must come from the
   * holder, an event may outlive its holder). Requirement 17: sealed `targets` non-empty and without this device means `notTarget`. Age
   * (`eventAge`) and once-only application are the runtime's.
   */
  openEvent<T>(id: string, envelope: string): { readonly event: T; readonly header: EnvelopeHeader } | null {
    const data = base64urlDecode(envelope);
    if (data === null) throw fail('malformed');
    const header = parseHeader(data);
    this.receiver.check(header, null, this.trustedDevices, this.keyring.epoch);
    const r = this.open<EventPayload<T>>(data, RelayObjectId.event(id), ObjectType.event);
    // the audience is sealed with the event, so a relay that delivers it to someone else gets it refused there
    if (r.body === null) return null;
    const { targets } = r.body as { readonly targets: unknown };
    if (!Array.isArray(targets) || !targets.every((t): boolean => typeof t === 'string'))
      return fail('payload');
    if (targets.length > 0 && !targets.includes(this.deviceId)) throw fail('notTarget');
    return { event: r.body.event, header };
  }

  // MARK: waits

  async forwardWait(request: WaitRequestBase): Promise<number> {
    const env = this.seal(request, ObjectType.waitRequest, RelayObjectId.wait(request.id));
    return this.api.postWait(request.id, request.expiresAt, base64urlEncode(env));
  }

  /**
   * New waits since `cursor`. Like every other object a wait must be sealed under the current vault epoch by a trusted device, open under its
   * own id and not be older than the newest one seen from that sender. Entries that fail any of this are skipped (Swift `try?` skips them all,
   * a failed receiver write included).
   */
  async fetchWaits<T>(
    after: number,
    nowMs: number = this.now(),
  ): Promise<{ readonly waits: readonly T[]; readonly cursor: number }> {
    // the transport has checked its reply, but `RelayApi` is an interface: shape first, then the cursor arithmetic
    const stored = parseWaits({ waits: await this.api.waits(after) });
    const out: T[] = [];
    for (const w of stored) {
      try {
        const data = base64urlDecode(w.waitEnv);
        if (data === null) continue;
        const header = parseHeader(data);
        if (header.type !== ObjectType.waitRequest) continue;
        this.receiver.check(header, null, this.trustedDevices, this.keyring.epoch);
        const r = this.open<T>(data, RelayObjectId.wait(w.id), ObjectType.waitRequest);
        if (r.body === null) continue;
        this.receiver.acceptNotOlder(header, this.keyring.epoch, nowMs);
        out.push(r.body);
      } catch {
        continue;
      }
    }
    return { waits: out, cursor: stored.reduce((m, w) => Math.max(m, w.cursor), after) };
  }

  async cancelWait(id: string): Promise<void> {
    try {
      await this.api.deleteWait(id);
    } catch {
      // best effort (`try?`)
    }
  }

  // MARK: manifests and device meta

  async publishManifest(manifest: unknown): Promise<void> {
    await this.api.putManifest(
      this.seal(manifest, ObjectType.manifest, RelayObjectId.manifest(this.deviceId)),
    );
  }

  /** Manifests of the other devices (older than `maxAgeMs` are ignored). */
  async fetchManifests<T>(
    maxAgeMs: number = 7 * 86_400_000,
    nowMs: number = this.now(),
  ): Promise<ReadonlyMap<string, T>> {
    const out = new Map<string, T>();
    for (const m of parseManifests({ manifests: await this.api.manifests() })) {
      try {
        if (nowMs - m.receivedAt > maxAgeMs) continue;
        const data = base64urlDecode(m.manifestEnv);
        if (data === null) continue;
        const header = parseHeader(data);
        if (senderIdOf(header) !== m.deviceId || !this.trustedDevices.has(m.deviceId)) continue;
        const r = this.open<T>(data, RelayObjectId.manifest(m.deviceId), ObjectType.manifest);
        if (r.body === null) continue;
        this.receiver.acceptNotOlder(header, this.keyring.epoch, nowMs);
        out.set(m.deviceId, r.body);
      } catch {
        continue;
      }
    }
    return out;
  }

  sealMeta(meta: DeviceMeta): string {
    return base64urlEncode(this.seal(meta, ObjectType.deviceMeta, RelayObjectId.device(this.deviceId)));
  }

  /** A device's own metadata: sealed by that device (sender must be the record's id and trusted), not older than one already read. */
  openMeta(
    record: DeviceRecord,
    trusted: ReadonlySet<string> = this.trustedDevices,
    nowMs: number = this.now(),
  ): DeviceMeta | null {
    try {
      const d = record.metaEnv === undefined ? null : base64urlDecode(record.metaEnv);
      if (d === null) return null;
      const header = parseHeader(d);
      if (
        header.type !== ObjectType.deviceMeta ||
        senderIdOf(header) !== record.deviceId ||
        !trusted.has(senderIdOf(header))
      )
        return null;
      const r = this.open<DeviceMeta>(d, RelayObjectId.device(record.deviceId), ObjectType.deviceMeta);
      if (r.body === null) return null;
      this.receiver.acceptNotOlder(header, this.keyring.epoch, nowMs);
      return r.body;
    } catch {
      return null;
    }
  }

  /** The preferences the owners share (type 6): sealed by a trusted owner, not older than the newest one seen from that owner. */
  openSharedPrefs<T>(data: Uint8Array, nowMs: number = this.now()): T | null {
    try {
      const header = parseHeader(data);
      if (header.type !== ObjectType.sharedPrefs || !this.isTrustedOwner(senderIdOf(header))) return null;
      const r = this.open<T>(data, RelayObjectId.sharedPrefs, ObjectType.sharedPrefs);
      if (r.body === null) return null;
      this.receiver.acceptNotOlder(header, this.keyring.epoch, nowMs);
      return r.body;
    } catch {
      return null;
    }
  }

  /**
   * `openSharedPrefs` plus the order every device agrees on (see `PrefsStamp`). Only a copy strictly newer than the newest accepted from any owner is `ok`, and it is
   * remembered (so it also holds after a restart); an older envelope of another owner, which the relay can hand back with a bigger `version`, is `notNewer` and changes
   * nothing. No jump in the revision is refused: owners are trusted, and a device that was offline must take the newest copy however many writes it missed.
   */
  openStampedPrefs<T>(data: Uint8Array, nowMs: number = this.now()): SharedPrefsOpen<T> {
    try {
      const header = parseHeader(data);
      const sender = senderIdOf(header);
      if (header.type !== ObjectType.sharedPrefs || !this.isTrustedOwner(sender))
        return { kind: 'unreadable' };
      const r = this.open<T>(data, RelayObjectId.sharedPrefs, ObjectType.sharedPrefs);
      if (r.body === null) return { kind: 'unreadable' };
      const stamp = parsePrefsStamp(r.body, sender, header.vaultEpoch);
      if (stamp === null || stamp.at > nowMs + MAX_SEQ_AHEAD_MS) return { kind: 'rejected' };
      const known = this.acceptedPrefsStamp;
      if (known !== null && comparePrefsStamp(stamp, known) <= 0)
        return { kind: 'notNewer', body: r.body, stamp };
      // a fresh copy needs a counter above the floor: the same counter again is a replay (also when no stamp is known)
      this.receiver.acceptNotOlder(header, this.keyring.epoch, nowMs, true);
      this.rememberPrefsStamp(stamp);
      return { kind: 'ok', body: r.body, stamp };
    } catch (e) {
      return { kind: ['staleSequence', 'futureDated'].includes(codeOf(e)) ? 'rejected' : 'unreadable' };
    }
  }
}
