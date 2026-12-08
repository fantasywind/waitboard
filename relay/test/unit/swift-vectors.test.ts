import { readFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import { describe, expect, it } from 'vitest';
import { deriveDeviceId } from '../../src/core/devices';
import {
  b32Encode,
  b64urlDecode,
  b64urlEncode,
  canonicalJson,
  concat,
  hex,
  sha256,
  sha256Hex,
  u32be,
  utf8,
} from '../../src/core/encoding';
import { parseEnvelope } from '../../src/core/envelope';
import { verifyEd25519 } from '../../src/core/sig';
import { b32Decode } from '../support/sim';

/**
 * Cross-language vectors (DESIGN 10.3) produced by the Swift client (docs/relay/vectors/swift-vectors.json).
 * CryptoKit signs Ed25519 with random nonces, so signatures are verified here, never compared byte for byte.
 */
interface Vectors {
  base32: { hex: string; text: string }[];
  owner: { signPub: string; kxPub: string; deviceId: string };
  phone: { signPub: string; kxPub: string; deviceId: string };
  signedRequest: {
    method: string;
    path: string;
    body: string;
    headers: Record<string, string>;
    signedString: string;
  };
  vaultAttestation: {
    relayId: string;
    epoch: number;
    recipientId: string;
    revoked: string;
    revokedSet: string[];
    wrap: string;
    genesisDigest: string;
    digest: string;
    signature: string;
    message: string;
  };
  approval: { canonicalJSON: string; signature: string };
  envelope: { envelope: string; objectId: string; plaintext: string; relayId: string };
}

const v = JSON.parse(
  readFileSync(
    fileURLToPath(new URL('../../../docs/relay/vectors/swift-vectors.json', import.meta.url)),
    'utf8',
  ),
) as Vectors;

const fromHex = (h: string): Uint8Array => Uint8Array.from(h.match(/../g) ?? [], (b) => parseInt(b, 16));
const key = (s: string): Uint8Array => b64urlDecode(s) ?? new Uint8Array();

describe('Swift vectors', () => {
  it('base32 agrees in both directions', () => {
    for (const { hex: h, text } of v.base32) {
      expect(b32Encode(fromHex(h))).toBe(text);
      expect(hex(b32Decode(text))).toBe(h);
    }
  });

  it('device ids are derived from the same key bytes', async () => {
    expect(await deriveDeviceId(v.owner.signPub, v.owner.kxPub)).toBe(v.owner.deviceId);
    expect(await deriveDeviceId(v.phone.signPub, v.phone.kxPub)).toBe(v.phone.deviceId);
  });

  it('a Swift signed request has the string the relay rebuilds and verifies', async () => {
    const r = v.signedRequest;
    const h = r.headers;
    const bodyHash = await sha256Hex(utf8(r.body));
    const rebuilt = `WB1\n${r.method}\n${r.path}\n${h['WB-Timestamp']}\n${h['WB-Nonce']}\n${bodyHash}`;
    expect(rebuilt).toBe(r.signedString);
    expect(h['WB-Device']).toBe(v.owner.deviceId);
    expect(await verifyEd25519(key(v.owner.signPub), utf8(rebuilt), key(h['WB-Signature'] ?? ''))).toBe(true);
    expect(await verifyEd25519(key(v.owner.signPub), utf8(`${rebuilt}x`), key(h['WB-Signature'] ?? ''))).toBe(
      false,
    );
  });

  it('an approval canonicalizes to the same bytes and its signature verifies', async () => {
    const a = v.approval;
    expect(canonicalJson(JSON.parse(a.canonicalJSON))).toBe(a.canonicalJSON);
    expect(await verifyEd25519(key(v.owner.signPub), utf8(a.canonicalJSON), key(a.signature))).toBe(true);
    const tampered = a.canonicalJSON.replace('"role":"owner"', '"role":"agent"');
    expect(await verifyEd25519(key(v.owner.signPub), utf8(tampered), key(a.signature))).toBe(false);
  });

  it('a vault attestation message and its chain digest are built and signed the way DESIGN 2.7 says', async () => {
    const a = v.vaultAttestation;
    const relayId = fromHex(a.relayId);
    // SHA-256("WBCHAIN1" || relayId || u32be(epoch) || prev || revokedId (zeros when none) || u32be(n) || sorted ids)
    const chainDigest = async (
      epoch: number,
      prev: Uint8Array,
      revoked: string | null,
      set: string[],
    ): Promise<Uint8Array> =>
      sha256(
        concat(
          utf8('WBCHAIN1'),
          relayId,
          u32be(epoch),
          prev,
          revoked ? b32Decode(revoked) : new Uint8Array(16),
          u32be(set.length),
          ...[...set].sort().map((id) => b32Decode(id)),
        ),
      );
    const genesis = await chainDigest(1, new Uint8Array(32), null, []);
    expect(hex(genesis)).toBe(a.genesisDigest);
    const digest = await chainDigest(a.epoch, genesis, a.revoked, a.revokedSet);
    expect(hex(digest)).toBe(a.digest);
    const message = concat(
      utf8('WBVAULT2'),
      relayId,
      u32be(a.epoch),
      b32Decode(a.recipientId),
      await sha256(fromHex(a.wrap)),
      digest,
    );
    expect(hex(message)).toBe(a.message);
    expect(await verifyEd25519(key(v.owner.signPub), message, key(a.signature))).toBe(true);
    // dropping the revocation from the signed set changes the digest, so the signature no longer matches
    const without = await chainDigest(a.epoch, genesis, null, []);
    const other = concat(
      utf8('WBVAULT2'),
      relayId,
      u32be(a.epoch),
      b32Decode(a.recipientId),
      await sha256(fromHex(a.wrap)),
      without,
    );
    expect(await verifyEd25519(key(v.owner.signPub), other, key(a.signature))).toBe(false);
  });

  it('a Swift envelope has the header the relay parses', () => {
    const bytes = b64urlDecode(v.envelope.envelope) ?? new Uint8Array();
    expect(b64urlEncode(bytes)).toBe(v.envelope.envelope);
    expect(parseEnvelope(bytes)).toMatchObject({
      version: 1,
      type: 1,
      vaultEpoch: 1,
      leaseEpoch: 3,
      seq: 4,
      sender: v.owner.deviceId,
    });
  });
});
