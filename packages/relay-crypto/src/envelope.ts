// The encrypted object format and the receiver that orders it (Sources/WaitBoardRelay/Envelope.swift, DESIGN relay 3.4).
// Requirements 8-13.
import { deflateRaw, inflateRaw } from './deflate';
import { base32Encode, concat, readU32, readU64, u32be, u64be, utf8 } from './encoding';
import { fail, RelayError } from './errors';
import { chachaOpen, chachaSeal, hkdfSha256, randomBytes } from './primitives';
import type { KeyStore } from './identity';

export const ObjectType = {
  view: 1,
  handoff: 2,
  event: 3,
  manifest: 4,
  waitRequest: 5,
  sharedPrefs: 6,
  deviceMeta: 7,
  deviceStatus: 8,
  secret: 9,
} as const;
export type ObjectTypeCode = (typeof ObjectType)[keyof typeof ObjectType];
const KNOWN_TYPES: ReadonlySet<number> = new Set(Object.values(ObjectType));

/** Types that only the current lease holder may produce. */
export const isLeaseBound = (t: number): boolean =>
  t === ObjectType.view || t === ObjectType.handoff || t === ObjectType.event;
/** Padded to a multiple of 1 KiB so sizes reveal less. */
export const isPadded = (t: number): boolean => isLeaseBound(t);

export const HEADER_SIZE = 96;
export const TAG_SIZE = 16;
export const COMPRESS_ABOVE = 1024;
export const PAD_UNIT = 1024;
const MAGIC = utf8('WBE1');
export const FLAG_COMPRESSED = 1;
export const FLAG_PADDED = 2;

export interface EnvelopeHeader {
  readonly version: number;
  readonly type: ObjectTypeCode;
  readonly flags: number;
  readonly vaultEpoch: number;
  readonly leaseEpoch: bigint;
  readonly seq: bigint;
  /** 16 raw bytes. */
  readonly sender: Uint8Array;
  /** Unix ms, sender clock, signed 64 bit. */
  readonly createdAt: bigint;
  /** 32 bytes. */
  readonly keySalt: Uint8Array;
  /** 12 bytes. */
  readonly nonce: Uint8Array;
}

export const senderIdOf = (h: Pick<EnvelopeHeader, 'sender'>): string => base32Encode(h.sender);

export function encodeHeader(h: EnvelopeHeader): Uint8Array {
  return concat(
    MAGIC,
    Uint8Array.of(h.version, h.type, h.flags, 0),
    u32be(h.vaultEpoch),
    u64be(h.leaseEpoch),
    u64be(h.seq),
    h.sender,
    u64be(h.createdAt),
    h.keySalt,
    h.nonce,
  );
}

/** What the envelope is bound to besides the header: the relay and the object's storage id (so the relay cannot swap objects). */
export interface EnvelopeContext {
  /** 16 raw bytes. */
  readonly relayId: Uint8Array;
  readonly objectId: string;
}

export interface OpenedEnvelope {
  readonly header: EnvelopeHeader;
  readonly plaintext: Uint8Array;
}

/** Requirement 8: `HKDF-SHA256(vaultKey, keySalt, "wb/v1/obj" ‖ u8(type) ‖ relayId)`. */
export const objectKey = (
  vaultKey: Uint8Array,
  salt: Uint8Array,
  type: number,
  relayId: Uint8Array,
): Uint8Array => hkdfSha256(vaultKey, salt, concat(utf8('wb/v1/obj'), Uint8Array.of(type), relayId), 32);

/** Requirement 8: AAD = header ‖ relayId ‖ objectId. */
const aadOf = (header: Uint8Array, ctx: EnvelopeContext): Uint8Array =>
  concat(header, ctx.relayId, utf8(ctx.objectId));

export interface SealInput {
  readonly plaintext: Uint8Array;
  readonly type: ObjectTypeCode;
  readonly vaultEpoch: number;
  readonly vaultKey: Uint8Array;
  readonly leaseEpoch?: bigint;
  readonly seq?: bigint;
  readonly sender: Uint8Array;
  /** Unix ms. */
  readonly createdAtMs: number;
  readonly context: EnvelopeContext;
  /** Injectable for test vectors only. */
  readonly salt?: Uint8Array;
  readonly nonce?: Uint8Array;
}

/** Seal a plaintext (Envelope.seal): deflate above 1 KiB, pad to 1 KiB with a trailing u32be length for types 1-3. */
export function sealEnvelope(i: SealInput): Uint8Array {
  let flags = 0;
  let body = i.plaintext;
  if (body.length > COMPRESS_ABOVE) {
    const packed = deflateRaw(body);
    if (packed.length < body.length) {
      body = packed;
      flags |= FLAG_COMPRESSED;
    }
  }
  if (isPadded(i.type)) {
    const withLength = body.length + 4;
    const total = Math.ceil(withLength / PAD_UNIT) * PAD_UNIT;
    body = concat(body, new Uint8Array(total - withLength), u32be(body.length));
    flags |= FLAG_PADDED;
  }
  const header: EnvelopeHeader = {
    version: 1,
    type: i.type,
    flags,
    vaultEpoch: i.vaultEpoch,
    leaseEpoch: i.leaseEpoch ?? 0n,
    seq: i.seq ?? 0n,
    sender: i.sender,
    createdAt: BigInt(Math.round(i.createdAtMs)),
    keySalt: i.salt ?? randomBytes(32),
    nonce: i.nonce ?? randomBytes(12),
  };
  const headerBytes = encodeHeader(header);
  const key = objectKey(i.vaultKey, header.keySalt, i.type, i.context.relayId);
  const box = chachaSeal(key, header.nonce, aadOf(headerBytes, i.context), body);
  return concat(headerBytes, box.ciphertext, box.tag);
}

/** Parse the clear header only (what the relay looks at, and what a receiver checks before decrypting). */
export function parseHeader(d: Uint8Array): EnvelopeHeader {
  if (d.length < HEADER_SIZE + TAG_SIZE || !MAGIC.every((b, i) => d[i] === b)) return fail('malformed');
  if (d[4] !== 1) return fail('unsupportedVersion');
  const type = d[5] ?? 0;
  if (!KNOWN_TYPES.has(type)) return fail('unknownType');
  if (d[7] !== 0) return fail('malformed');
  return {
    version: d[4] ?? 0,
    type: type as ObjectTypeCode,
    flags: d[6] ?? 0,
    vaultEpoch: readU32(d, 8),
    leaseEpoch: readU64(d, 12),
    seq: readU64(d, 20),
    sender: d.slice(28, 44),
    createdAt: BigInt.asIntN(64, readU64(d, 44)),
    keySalt: d.slice(52, 84),
    nonce: d.slice(84, 96),
  };
}

/** `vaultKey(epoch)` returns the key of that epoch or null (the keyring holds the current epoch only, requirement 18). */
export function openEnvelope(
  data: Uint8Array,
  vaultKey: (epoch: number) => Uint8Array | null,
  ctx: EnvelopeContext,
): OpenedEnvelope {
  const header = parseHeader(data);
  const vk = vaultKey(header.vaultEpoch);
  if (vk === null) return fail('unknownVaultEpoch', String(header.vaultEpoch));
  const key = objectKey(vk, header.keySalt, header.type, ctx.relayId);
  const cipher = data.subarray(HEADER_SIZE, data.length - TAG_SIZE);
  const tag = data.subarray(data.length - TAG_SIZE);
  let plain = chachaOpen(key, header.nonce, aadOf(data.subarray(0, HEADER_SIZE), ctx), cipher, tag);
  if (plain === null) return fail('authentication');
  if (header.flags & FLAG_PADDED) {
    if (plain.length < 4) return fail('payload');
    const n = readU32(plain, plain.length - 4);
    if (n > plain.length - 4) return fail('payload');
    plain = plain.subarray(0, n);
  }
  if (header.flags & FLAG_COMPRESSED) {
    try {
      plain = inflateRaw(plain);
    } catch {
      return fail('payload');
    }
  }
  return { header, plaintext: plain.slice() };
}

// MARK: receiver

/** How far a clock-based `seq` may run ahead of this device's clock (requirement 11). */
export const MAX_SEQ_AHEAD_MS = 86_400_000;
/** How far ahead of the clock a stored floor may be on load; much more than `MAX_SEQ_AHEAD_MS` (the clock may have been set back). */
export const LOAD_SLACK_MS = 30 * 86_400_000;
/** Requirement 12: a lease epoch and a counter `seq` above this are not from an honest device and are never recorded. */
export const MAX_COUNTER = 1n << 40n;
/** Requirement 13: the stored format. A record of any other version is refused (no migration: pair again). */
export const RECEIVER_RECORD_VERSION = 3;
export const RECEIVER_STORE_NAME = 'receiver';

interface Mark {
  readonly epoch: number;
  readonly lease: bigint;
  readonly seq: bigint;
}

const markLess = (a: Mark, b: Mark): boolean =>
  a.epoch !== b.epoch ? a.epoch < b.epoch : a.lease !== b.lease ? a.lease < b.lease : a.seq < b.seq;

interface SavedReceiver {
  version?: number;
  relayId: string;
  last?: Record<string, number[]>;
  floor?: Record<string, number>;
}

const maxClockSeq = (nowMs: number, plusMs: number): bigint =>
  BigInt(Math.max(0, Math.trunc(nowMs + plusMs)));

/**
 * What a receiver checks besides the tag: newer than the last applied `(vaultEpoch, leaseEpoch, seq)`, sent by the holder, from a trusted
 * device, under the current vault epoch only (requirements 9-13). With a store the last applied values survive a restart.
 */
export class EnvelopeReceiver {
  private readonly last = new Map<number, Mark>();
  private readonly floor = new Map<string, bigint>();

  /** `now`: unix ms. A record that is there but unreadable stops the session; one for another relay is ignored. */
  constructor(
    private readonly store: KeyStore | null = null,
    private readonly relayId: string = '',
    now: number = Date.now(),
  ) {
    const data = store?.read(RECEIVER_STORE_NAME) ?? null;
    if (data === null) return;
    let saved: SavedReceiver;
    try {
      const parsed: unknown = JSON.parse(new TextDecoder().decode(data));
      if (
        typeof parsed !== 'object' ||
        parsed === null ||
        typeof (parsed as SavedReceiver).relayId !== 'string'
      )
        throw new Error();
      saved = parsed as SavedReceiver;
    } catch {
      return fail('corruptTrustRecord');
    }
    if (saved.relayId !== relayId) return;
    if (saved.version !== RECEIVER_RECORD_VERSION) return fail('legacyReceiverRecord');
    const floorLimit = maxClockSeq(now, LOAD_SLACK_MS);
    for (const [k, v] of Object.entries(saved.last ?? {})) {
      const t = /^\d+$/.test(k) ? Number(k) : -1;
      if (
        !KNOWN_TYPES.has(t) ||
        !Array.isArray(v) ||
        v.length !== 3 ||
        !v.every((x) => Number.isInteger(x) && x >= 0)
      )
        return fail('legacyReceiverRecord');
      const [epoch, lease, seq] = v as [number, number, number];
      if (epoch > 0xffffffff || BigInt(lease) > MAX_COUNTER || BigInt(seq) > MAX_COUNTER)
        return fail('legacyReceiverRecord');
      this.last.set(t, { epoch, lease: BigInt(lease), seq: BigInt(seq) });
    }
    for (const [k, v] of Object.entries(saved.floor ?? {})) {
      if (k.split(':').length < 3 || !Number.isInteger(v) || v < 0 || BigInt(v) > floorLimit)
        return fail('legacyReceiverRecord');
      this.floor.set(k, BigInt(v));
    }
  }

  /**
   * `currentEpoch`: the vault epoch this device holds. When given, every type must be sealed under it (requirement 9). Requirement 10:
   * sender trusted; views and handoffs from the current holder; events need only a trusted sender.
   */
  check(
    header: EnvelopeHeader,
    holder: string | null,
    trusted: ReadonlySet<string>,
    currentEpoch?: number,
  ): void {
    const sender = senderIdOf(header);
    if (!trusted.has(sender)) fail('untrustedSender');
    if ((header.type === ObjectType.view || header.type === ObjectType.handoff) && sender !== holder)
      fail('notHolder');
    if (currentEpoch !== undefined && header.vaultEpoch !== currentEpoch)
      fail('unknownVaultEpoch', String(header.vaultEpoch));
    if (header.type !== ObjectType.view && header.type !== ObjectType.handoff) return;
    if (header.leaseEpoch > MAX_COUNTER || header.seq > MAX_COUNTER) fail('outOfRange');
    const l = this.last.get(header.type);
    // requirement 11: strictly increasing in (vaultEpoch, leaseEpoch, seq)
    if (
      l !== undefined &&
      !markLess(l, { epoch: header.vaultEpoch, lease: header.leaseEpoch, seq: header.seq })
    )
      fail('staleSequence');
  }

  /** The highest lease epoch recorded for a view or handoff of `vaultEpoch`; null when there is none. */
  leaseEpochFloor(vaultEpoch: number): bigint | null {
    const marks = [ObjectType.view, ObjectType.handoff]
      .map((t) => this.last.get(t))
      .filter((m): m is Mark => m !== undefined && m.epoch === vaultEpoch);
    return marks.length === 0 ? null : marks.reduce((a, m) => (m.lease > a ? m.lease : a), 0n);
  }

  /** Record an applied view or handoff. A failed write throws, rolls the in-memory value back and records nothing (requirement 13). */
  applied(header: EnvelopeHeader): void {
    if (header.leaseEpoch > MAX_COUNTER || header.seq > MAX_COUNTER) fail('outOfRange');
    const before = this.last.get(header.type);
    this.last.set(header.type, { epoch: header.vaultEpoch, lease: header.leaseEpoch, seq: header.seq });
    try {
      this.persist();
    } catch (e) {
      if (before === undefined) this.last.delete(header.type);
      else this.last.set(header.type, before);
      throw e;
    }
  }

  /**
   * Manifest, deviceMeta, sharedPrefs (and waitRequest): current vault epoch, a `seq` not more than a day ahead of the clock (refused before
   * anything is recorded), and not older than the newest one seen from this sender (requirement 11). `rejectEqual`: a counter equal to the newest one seen is refused too.
   */
  acceptNotOlder(
    header: EnvelopeHeader,
    currentEpoch: number | undefined,
    nowMs: number,
    rejectEqual = false,
  ): void {
    if (currentEpoch !== undefined && header.vaultEpoch !== currentEpoch)
      fail('unknownVaultEpoch', String(header.vaultEpoch));
    if (header.seq > maxClockSeq(nowMs, MAX_SEQ_AHEAD_MS)) fail('futureDated');
    const key = `${header.vaultEpoch}:${header.type}:${senderIdOf(header)}`;
    const before = this.floor.get(key);
    if (before !== undefined && (header.seq < before || (rejectEqual && header.seq === before)))
      fail('staleSequence');
    if (before === header.seq) return;
    this.floor.set(key, header.seq);
    try {
      this.persist();
    } catch (e) {
      if (before === undefined) this.floor.delete(key);
      else this.floor.set(key, before);
      throw e;
    }
  }

  /** The persisted record in its wire form (Swift `Saved`), also what the conformance suite compares. */
  record(): SavedReceiver {
    const last: Record<string, number[]> = {};
    for (const [t, m] of this.last) last[String(t)] = [m.epoch, Number(m.lease), Number(m.seq)];
    const floor: Record<string, number> = {};
    for (const [k, v] of this.floor) floor[k] = Number(v);
    return { version: RECEIVER_RECORD_VERSION, relayId: this.relayId, last, floor };
  }

  private persist(): void {
    if (this.store === null) return;
    this.store.write(RECEIVER_STORE_NAME, utf8(JSON.stringify(this.record())));
  }
}

export { RelayError };
