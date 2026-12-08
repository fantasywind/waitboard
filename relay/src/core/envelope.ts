import { ENVELOPE } from './constants';
import { b32Encode, b64urlDecode } from './encoding';
import { fail } from './errors';

export interface EnvelopeHeader {
  version: number;
  type: number;
  flags: number;
  vaultEpoch: number;
  leaseEpoch: number;
  seq: number;
  sender: string;
  createdAt: number;
}

const MIN_LENGTH = ENVELOPE.headerLength + ENVELOPE.tagLength;

/** Parses the clear header of a WBE1 envelope (DESIGN 3.4). The relay never looks past it. */
export function parseEnvelope(bytes: Uint8Array): EnvelopeHeader | null {
  if (bytes.length < MIN_LENGTH) return null;
  const magic = String.fromCharCode(bytes[0] ?? 0, bytes[1] ?? 0, bytes[2] ?? 0, bytes[3] ?? 0);
  if (magic !== ENVELOPE.magic) return null;
  const v = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength);
  const u64 = (o: number): number => {
    const n = v.getBigUint64(o, false);
    return n > BigInt(Number.MAX_SAFE_INTEGER) ? -1 : Number(n);
  };
  const header: EnvelopeHeader = {
    version: v.getUint8(4),
    type: v.getUint8(5),
    flags: v.getUint8(6),
    vaultEpoch: v.getUint32(8, false),
    leaseEpoch: u64(12),
    seq: u64(20),
    sender: b32Encode(bytes.subarray(28, 44)),
    createdAt: Number(v.getBigInt64(44, false)),
  };
  return header.version === ENVELOPE.version && header.leaseEpoch >= 0 && header.seq >= 0 ? header : null;
}

export interface EnvelopeExpect {
  type: number;
  sender?: string;
  leaseEpoch?: number;
  seq?: number;
}

export function checkEnvelope(bytes: Uint8Array, expect: EnvelopeExpect): EnvelopeHeader {
  const h = parseEnvelope(bytes);
  if (!h) return fail('bad_envelope', 'not a WBE1 envelope');
  if (h.type !== expect.type) return fail('bad_envelope', `envelope type ${h.type}, expected ${expect.type}`);
  if (expect.sender !== undefined && h.sender !== expect.sender)
    return fail('bad_envelope', 'envelope sender is not the authenticated device');
  if (expect.leaseEpoch !== undefined && h.leaseEpoch !== expect.leaseEpoch)
    return fail('bad_envelope', 'envelope lease epoch does not match the request');
  if (expect.seq !== undefined && h.seq !== expect.seq)
    return fail('bad_envelope', 'envelope seq does not match the request');
  return h;
}

/** Decodes a base64url envelope field and enforces a decoded size limit (413). */
export function decodeEnv(field: string, maxBytes: number): Uint8Array {
  if (field.length > Math.ceil((maxBytes * 4) / 3) + 4)
    return fail('payload_too_large', `envelope exceeds ${maxBytes} bytes`);
  const bytes = b64urlDecode(field);
  if (!bytes) return fail('bad_request', 'invalid base64url');
  if (bytes.length > maxBytes) return fail('payload_too_large', `envelope exceeds ${maxBytes} bytes`);
  return bytes;
}
