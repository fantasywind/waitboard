// Writes vectors/v1/*.json and scenarios/**/*.json. Inputs (keys, signatures, envelopes) are built with fixed seeds and a deterministic random
// source so the files are byte-stable; every `expect` is written here by hand from DESIGN engine 5.3 and docs/relay/vectors/swift-vectors.json,
// never taken from running an implementation. `--check` fails when a file on disk differs (CI).
import { createCipheriv, createHash } from 'node:crypto';
import { mkdirSync, readFileSync, writeFileSync, existsSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';
import {
  ObjectType,
  base32Encode,
  base64urlEncode,
  chainDigest,
  genesisDigest,
  hexEncode,
  identityFrom,
  jsonCodec,
  makeClaim,
  sealEnvelope,
  sealWrap,
  signAttestation,
  setRandomSource,
  signLeave,
  type DeviceIdentity,
  type DeviceKind,
  type DeviceRole,
  deviceIdOf,
  type ObjectTypeCode,
  type PairingLink,
} from '../../relay-crypto/src/index';
import {
  approvePairing,
  deviceRecord,
  newPairingLink,
  rotateVault,
  signApproval,
  wrapReplyOf,
} from '../../relay-crypto/src/testing';
import type { Case, CaseFile, Json, Step } from '../harness/protocol';

const root = join(dirname(fileURLToPath(import.meta.url)), '..');
const check = process.argv.includes('--check');

// deterministic randomness: SHA-256 in counter mode
let counter = 0;
/** Runs `f` and puts the counter back, so cases added in the middle of the file do not shift the randomness of the ones after them. */
const isolated = <T>(f: () => T): T => {
  const saved = counter;
  try {
    return f();
  } finally {
    counter = saved;
  }
};
setRandomSource((n) => {
  const out = new Uint8Array(n);
  for (let i = 0; i < n; i += 32) {
    const block = createHash('sha256').update(`wb-conformance-v1/${counter++}`).digest();
    out.set(block.subarray(0, Math.min(32, n - i)), i);
  }
  return out;
});

const fill = (n: number, len = 32): Uint8Array => new Uint8Array(len).fill(n);
const hex = hexEncode;
const ID = (n: number): DeviceIdentity => identityFrom(fill(n), fill(n + 0x80));
const spec = (n: number): Json => ({ signSeed: hex(fill(n)), kxSeed: hex(fill(n + 0x80)) });

const NOW = 1_800_000_000_000;
const DAY = 86_400_000;
const RELAY_BYTES = fill(7, 16);
const RELAY = base32Encode(RELAY_BYTES);
const VAULT_KEY = fill(5);
const owner = ID(1);
const me = ID(3);
const peer = ID(4);
const evil = ID(9);
const stranger = ID(10);

interface Swift {
  base32: { hex: string; text: string }[];
  owner: { signPub: string; kxPub: string; deviceId: string; fingerprint: string };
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
    message: string;
  };
  approval: { canonicalJSON: string; signature: string };
  envelope: { envelope: string; objectId: string; plaintext: string; relayId: string; vaultKey: string };
}
const swift = JSON.parse(
  readFileSync(join(root, '../../docs/relay/vectors/swift-vectors.json'), 'utf8'),
) as Swift;

const step = (cmd: string, args: Record<string, Json>, expect: Json): Step => ({ cmd, ...args, expect });
const one = (
  name: string,
  requirements: number[],
  cmd: string,
  args: Record<string, Json>,
  expect: Json,
): Case => ({ name, requirements, steps: [step(cmd, args, expect)] });
const bad = (
  name: string,
  requirements: number[],
  cmd: string,
  args: Record<string, Json>,
  error: string,
): Case => one(name, requirements, cmd, args, { ok: false, error });

const files = new Map<string, CaseFile>();
const put = (path: string, cases: Case[]): void => void files.set(path, { suite: 'v1', cases });

// MARK: vectors/v1/primitives.json

const b32 = (h: string, text: string, req = [1]): Case =>
  one(`base32 ${text === '' ? '(empty)' : text}`, req, 'base32.encode', { hex: h }, { ok: true, text });
const utf8hex = (s: string): string => hex(new TextEncoder().encode(s));

put('vectors/v1/primitives.json', [
  ...swift.base32.flatMap((v) => [
    b32(v.hex, v.text),
    one(`base32 decode ${v.text}`, [1], 'base32.decode', { text: v.text }, { ok: true, hex: v.hex }),
  ]),
  ...[
    ['', ''],
    ['66', 'my'],
    ['666f', 'mzxq'],
    ['666f6f', 'mzxw6'],
    ['666f6f62', 'mzxw6yq'],
    ['666f6f6261', 'mzxw6ytb'],
    ['666f6f626172', 'mzxw6ytboi'],
  ].flatMap(([h, t]) => [
    b32(h ?? '', t ?? ''),
    one(`base32 decode ${t}`, [1], 'base32.decode', { text: t ?? '' }, { ok: true, hex: h ?? '' }),
  ]),
  ...[
    ['uppercase', 'MZXW6'],
    ['padding', 'mzxw6==='],
    ['non-zero padding bits', 'mz'],
    ['non-zero padding bits (last of 26)', swift.owner.deviceId.slice(0, 25) + 'b'],
    ['length that is not whole bytes', 'mzx'],
    ['one character', 'm'],
    ['digit 1', 'mzxw1'],
    ['digit 8', 'mzxw8'],
    ['whitespace', 'mzxw 6'],
    ['newline', 'mzxw6\n'],
    ['non-ASCII', 'mzxw٣'],
  ].map(([n, t]) => bad(`base32 refuses ${n}`, [1], 'base32.decode', { text: t ?? '' }, 'invalid')),
  one(
    'base64url decodes the URL alphabet',
    [1],
    'base64url.decode',
    { text: '-_8' },
    { ok: true, hex: 'fbff' },
  ),
  one('base64url decodes nothing to nothing', [1], 'base64url.decode', { text: '' }, { ok: true, hex: '' }),
  ...[
    ['padding', 'AQI='],
    ['standard alphabet plus', 'AQ+/'],
    ['standard alphabet slash', 'AQ/A'],
    ['length 1 mod 4', 'AQIDB'],
    ['space', 'AQ ID'],
    ['newline', 'AQ\nID'],
  ].map(([n, t]) => bad(`base64url refuses ${n}`, [1], 'base64url.decode', { text: t ?? '' }, 'invalid')),
  one('a canonical id passes', [2], 'id.check', { text: swift.owner.deviceId }, { ok: true }),
  ...[
    ['uppercase', swift.owner.deviceId.toUpperCase()],
    ['too short', swift.owner.deviceId.slice(0, 20)],
    ['too long', swift.owner.deviceId + 'aa'],
    ['empty', ''],
    ['non-zero spare bits', swift.owner.deviceId.slice(0, 25) + 'b'],
    ['padding', swift.owner.deviceId + '='],
  ].map(([n, t]) => bad(`an id with ${n} is refused`, [2], 'id.check', { text: t ?? '' }, 'invalid')),
  one(
    'owner device id and fingerprint derive from the keys',
    [3],
    'id.derive',
    { signPub: swift.owner.signPub, kxPub: swift.owner.kxPub },
    { ok: true, deviceId: swift.owner.deviceId, fingerprint: swift.owner.fingerprint },
  ),
  one(
    'phone device id derives from the keys',
    [3],
    'id.derive',
    { signPub: swift.phone.signPub, kxPub: swift.phone.kxPub },
    { ok: true, deviceId: swift.phone.deviceId },
  ),
  one('relay id as base32', [4], 'relayId.parse', { text: RELAY }, { ok: true, bytes: hex(RELAY_BYTES) }),
  one(
    'relay id as base64url',
    [4],
    'relayId.parse',
    { text: base64urlEncode(RELAY_BYTES) },
    { ok: true, bytes: hex(RELAY_BYTES) },
  ),
  bad('relay id of 15 bytes', [4], 'relayId.parse', { text: base32Encode(fill(7, 15)) }, 'invalid'),
  bad('relay id of 17 bytes', [4], 'relayId.parse', { text: base64urlEncode(fill(7, 17)) }, 'invalid'),
]);

// MARK: vectors/v1/signing.json

const sr = swift.signedRequest;
put('vectors/v1/signing.json', [
  one(
    'the signed string of the Swift request',
    [5],
    'signing.string',
    {
      method: sr.method,
      path: sr.path,
      timestamp: sr.headers['WB-Timestamp'] ?? '',
      nonce: sr.headers['WB-Nonce'] ?? '',
      body: utf8hex(sr.body),
    },
    { ok: true, string: sr.signedString, path: sr.path },
  ),
  one(
    'the fragment is stripped from the signed path',
    [5],
    'signing.string',
    { method: 'GET', path: '/v1/events?after=1&limit=2#x', timestamp: '1', nonce: 'n', body: '' },
    { path: '/v1/events?after=1&limit=2' },
  ),
  one(
    'an empty query is stripped',
    [5],
    'signing.string',
    { method: 'GET', path: '/v1/events?', timestamp: '1', nonce: 'n', body: '' },
    { path: '/v1/events' },
  ),
  one(
    'a question mark after the fragment is part of the fragment',
    [5],
    'signing.string',
    { method: 'GET', path: '/v1/events#frag?', timestamp: '1', nonce: 'n', body: '' },
    { path: '/v1/events' },
  ),
  one(
    'the body hash is over the exact bytes and there is no trailing newline',
    [5],
    'signing.string',
    { method: 'PUT', path: '/v1/x', timestamp: '5', nonce: 'N', body: '00ff' },
    {
      string: `WB1\nPUT\n/v1/x\n5\nN\n${createHash('sha256').update(Buffer.from('00ff', 'hex')).digest('hex')}`,
    },
  ),
]);

// MARK: vectors/v1/time.json

put('vectors/v1/time.json', [
  one(
    '2020-01-01 is the earliest plausible time',
    [7],
    'time.plausible',
    { ms: 1_577_836_800_000, now: NOW },
    { plausible: true },
  ),
  one(
    'one ms earlier is not plausible',
    [7],
    'time.plausible',
    { ms: 1_577_836_799_999, now: NOW },
    { plausible: false },
  ),
  one(
    'now plus one year is plausible',
    [7],
    'time.plausible',
    { ms: NOW + 365 * DAY, now: NOW },
    { plausible: true },
  ),
  one(
    'one ms later is not',
    [7],
    'time.plausible',
    { ms: NOW + 365 * DAY + 1, now: NOW },
    { plausible: false },
  ),
  one(
    '120 s ahead is not future',
    [7],
    'time.isFuture',
    { createdAt: NOW + 120_000, now: NOW, offsetMs: 0 },
    { future: false },
  ),
  one(
    '121 s ahead is future',
    [7],
    'time.isFuture',
    { createdAt: NOW + 120_001, now: NOW, offsetMs: 0 },
    { future: true },
  ),
  one(
    'a +60 s relay offset moves the limit',
    [7],
    'time.isFuture',
    { createdAt: NOW + 180_000, now: NOW, offsetMs: 60_000 },
    { future: false },
  ),
  one(
    'a relay offset beyond 60 s is clamped to 60 s',
    [7],
    'time.isFuture',
    { createdAt: NOW + 180_001, now: NOW, offsetMs: 10_000_000_000 },
    { future: true },
  ),
  one(
    'an implausible sealed time is future',
    [7],
    'time.isFuture',
    { createdAt: 0, now: NOW, offsetMs: 0 },
    { future: true },
  ),
  one(
    'updatedAt is the older of sealed and received',
    [7],
    'time.updatedAt',
    { sealedAt: NOW - 10_000, receivedAt: NOW - 20_000, alive: false, offsetMs: 0, now: NOW },
    { ms: NOW - 20_000 },
  ),
  one(
    'updatedAt never passes the sealed time without grace',
    [7],
    'time.updatedAt',
    { sealedAt: NOW - 10_000, receivedAt: NOW, alive: false, offsetMs: 0, now: NOW },
    { ms: NOW - 10_000 },
  ),
  one(
    'updatedAt allows 90 s grace after an unchanged post, never past now',
    [7],
    'time.updatedAt',
    { sealedAt: NOW - 100_000, receivedAt: NOW, alive: true, offsetMs: 0, now: NOW },
    { ms: NOW - 10_000 },
  ),
  one(
    'updatedAt is null for an implausible sealed time',
    [7],
    'time.updatedAt',
    { sealedAt: 5, receivedAt: NOW, alive: false, offsetMs: 0, now: NOW },
    { ms: null },
  ),
  one(
    'updatedAt is null for an implausible receivedAt',
    [7],
    'time.updatedAt',
    { sealedAt: NOW, receivedAt: 5, alive: false, offsetMs: 0, now: NOW },
    { ms: null },
  ),
]);

// MARK: vectors/v1/text.json

put('vectors/v1/text.json', [
  one(
    'only [A-Za-z0-9._:-] survive logging',
    [25],
    'text.logSafe',
    { text: 'ok.code_1:x-y' },
    { text: 'ok.code_1:x-y' },
  ),
  one(
    'a newline and an escape sequence become ?',
    [25],
    'text.logSafe',
    { text: 'a\nb\u001b[31mc d%0a' },
    { text: 'a?b??31mc?d?0a' },
  ),
  one('at most 100 characters', [25], 'text.logSafe', { text: 'x'.repeat(150) }, { text: 'x'.repeat(100) }),
  one('empty stays empty', [25], 'text.logSafe', { text: '' }, { text: '' }),
]);

// MARK: vectors/v1/envelope.json

const sealArgs = (o: Record<string, Json> = {}): Record<string, Json> => ({
  key: hex(VAULT_KEY),
  relayId: hex(RELAY_BYTES),
  objectId: 'view',
  type: 1,
  vaultEpoch: 1,
  leaseEpoch: 3,
  seq: 4,
  sender: owner.deviceId,
  createdAt: NOW,
  plaintext: utf8hex('{"hello":"world"}'),
  salt: hex(fill(0x11)),
  nonce: hex(fill(0x22, 12)),
  ...o,
});
const envOf = (o: Record<string, Json> = {}): string => {
  const a = sealArgs(o);
  return hex(
    sealEnvelope({
      plaintext: Buffer.from(String(a['plaintext']), 'hex'),
      type: a['type'] as ObjectTypeCode,
      vaultEpoch: a['vaultEpoch'] as number,
      vaultKey: Buffer.from(String(a['key']), 'hex'),
      leaseEpoch: BigInt(a['leaseEpoch'] as number),
      seq: BigInt(a['seq'] as number),
      sender: owner.deviceIdBytes,
      createdAtMs: a['createdAt'] as number,
      context: { relayId: RELAY_BYTES, objectId: String(a['objectId']) },
      salt: Buffer.from(String(a['salt']), 'hex'),
      nonce: Buffer.from(String(a['nonce']), 'hex'),
    }),
  );
};
const openArgs = (data: string, o: Record<string, Json> = {}): Record<string, Json> => ({
  key: hex(VAULT_KEY),
  keyEpoch: 1,
  relayId: hex(RELAY_BYTES),
  objectId: 'view',
  data,
  ...o,
});
const flip = (h: string, byte: number): string =>
  h.slice(0, byte * 2) +
  (parseInt(h.slice(byte * 2, byte * 2 + 2), 16) ^ 1).toString(16).padStart(2, '0') +
  h.slice(byte * 2 + 2);
const sealed = envOf();
const swiftEnv = Buffer.from(
  swift.envelope.envelope.replace(/-/g, '+').replace(/_/g, '/'),
  'base64',
).toString('hex');

put('vectors/v1/envelope.json', [
  one(
    'the Swift envelope opens',
    [8],
    'envelope.open',
    {
      key: swift.envelope.vaultKey,
      keyEpoch: 1,
      relayId: swift.envelope.relayId,
      objectId: swift.envelope.objectId,
      data: swiftEnv,
    },
    {
      ok: true,
      plaintext: utf8hex(swift.envelope.plaintext),
      type: 1,
      vaultEpoch: 1,
      leaseEpoch: 3,
      seq: 4,
      sender: swift.owner.deviceId,
    },
  ),
  one('sealing with a fixed salt and nonce gives these exact bytes', [8], 'envelope.seal', sealArgs(), {
    ok: true,
    hex: sealed,
  }),
  one('the sealed envelope opens', [8], 'envelope.open', openArgs(sealed), {
    ok: true,
    plaintext: utf8hex('{"hello":"world"}'),
    leaseEpoch: 3,
    seq: 4,
    sender: owner.deviceId,
  }),
  one(
    'a padded type (view) seals to a multiple of 1 KiB plus header and tag',
    [8],
    'envelope.seal',
    sealArgs({ plaintext: utf8hex('{}') }),
    { ok: true, hex: envOf({ plaintext: utf8hex('{}') }) },
  ),
  bad(
    'another object id fails authentication',
    [8],
    'envelope.open',
    openArgs(sealed, { objectId: 'manifest/x' }),
    'authentication',
  ),
  bad(
    'another relay id fails authentication',
    [8],
    'envelope.open',
    openArgs(sealed, { relayId: hex(fill(8, 16)) }),
    'authentication',
  ),
  bad(
    'a flipped sender byte fails authentication',
    [8],
    'envelope.open',
    openArgs(flip(sealed, 30)),
    'authentication',
  ),
  bad(
    'a flipped lease epoch byte fails authentication',
    [8],
    'envelope.open',
    openArgs(flip(sealed, 19)),
    'authentication',
  ),
  bad(
    'a flipped tag byte fails authentication',
    [8],
    'envelope.open',
    openArgs(flip(sealed, sealed.length / 2 - 1)),
    'authentication',
  ),
  bad(
    'a flipped ciphertext byte fails authentication',
    [8],
    'envelope.open',
    openArgs(flip(sealed, 100)),
    'authentication',
  ),
  bad(
    'a key for another epoch is not used',
    [9],
    'envelope.open',
    openArgs(sealed, { keyEpoch: 2 }),
    'unknownVaultEpoch',
  ),
  bad('a truncated envelope is malformed', [8], 'envelope.open', openArgs(sealed.slice(0, 100)), 'malformed'),
  bad('the wrong magic is malformed', [8], 'envelope.open', openArgs(flip(sealed, 0)), 'malformed'),
  bad(
    'version 2 is unsupported',
    [8],
    'envelope.open',
    openArgs(sealed.slice(0, 8) + '02' + sealed.slice(10)),
    'unsupportedVersion',
  ),
  bad(
    'an unknown type is refused',
    [8],
    'envelope.open',
    openArgs(sealed.slice(0, 10) + '63' + sealed.slice(12)),
    'unknownType',
  ),
  bad(
    'a non-zero reserved byte is malformed',
    [8],
    'envelope.open',
    openArgs(sealed.slice(0, 14) + '01' + sealed.slice(16)),
    'malformed',
  ),
  one(
    'a body above 1 KiB is compressed and opens again',
    [8],
    'envelope.open',
    openArgs(envOf({ plaintext: utf8hex('x'.repeat(5000)), objectId: 'view' })),
    { ok: true, plaintext: utf8hex('x'.repeat(5000)) },
  ),
  bad(
    'an inflate beyond 32 MiB is refused',
    [8],
    'envelope.open',
    openArgs(envOf({ type: 4, objectId: 'view', plaintext: hex(new Uint8Array(40 << 20)) })),
    'payload',
  ),
]);

// MARK: vectors/v1/vault.json

const va = swift.vaultAttestation;
const recipient = ID(3);
const wrapBytes = sealWrap(
  VAULT_KEY,
  recipient.kxPub,
  recipient.deviceIdBytes,
  2,
  RELAY_BYTES,
  fill(0x33),
  fill(0x44, 12),
);
const wrapHex = hex(wrapBytes);
const unwrapArgs = (w: string, o: Record<string, Json> = {}): Record<string, Json> => ({
  identity: spec(3),
  relayId: hex(RELAY_BYTES),
  epoch: 2,
  wrap: w,
  ...o,
});

put('vectors/v1/vault.json', [
  one(
    'the genesis digest',
    [19],
    'vault.digest',
    { relayId: va.relayId, epoch: 1, prev: hex(new Uint8Array(32)), revoked: null, revokedSet: [] },
    { ok: true, hex: va.genesisDigest },
  ),
  one(
    'the digest of a rotation that revokes a device',
    [19],
    'vault.digest',
    {
      relayId: va.relayId,
      epoch: va.epoch,
      prev: va.genesisDigest,
      revoked: va.revoked,
      revokedSet: va.revokedSet,
    },
    { ok: true, hex: va.digest },
  ),
  one(
    'the revoked set is sorted and de-duplicated before it is hashed',
    [19],
    'vault.digest',
    {
      relayId: va.relayId,
      epoch: va.epoch,
      prev: va.genesisDigest,
      revoked: va.revoked,
      revokedSet: [...va.revokedSet, ...va.revokedSet].reverse(),
    },
    { ok: true, hex: va.digest },
  ),
  bad(
    'a previous digest of 31 bytes is refused',
    [19],
    'vault.digest',
    { relayId: va.relayId, epoch: 2, prev: hex(new Uint8Array(31)), revoked: null, revokedSet: [] },
    'unattested',
  ),
  bad(
    'a revoked id that is not canonical is refused',
    [19],
    'vault.digest',
    { relayId: va.relayId, epoch: 2, prev: va.genesisDigest, revoked: 'NOT-AN-ID', revokedSet: [] },
    'unattested',
  ),
  bad(
    'a revoked set with a non-canonical id is refused',
    [19],
    'vault.digest',
    { relayId: va.relayId, epoch: 2, prev: va.genesisDigest, revoked: null, revokedSet: ['zz'] },
    'unattested',
  ),
  one(
    'the attestation message of the Swift rotation',
    [19],
    'vault.attestation',
    { relayId: va.relayId, epoch: va.epoch, recipientId: va.recipientId, digest: va.digest, wrap: va.wrap },
    { ok: true, hex: va.message },
  ),
  bad(
    'an attestation over a digest of 31 bytes is refused',
    [19],
    'vault.attestation',
    {
      relayId: va.relayId,
      epoch: va.epoch,
      recipientId: va.recipientId,
      digest: va.digest.slice(2),
      wrap: va.wrap,
    },
    'unattested',
  ),
  one('a 93 byte wrap opens for its recipient', [19], 'vault.unwrap', unwrapArgs(wrapHex), {
    ok: true,
    key: hex(VAULT_KEY),
  }),
  bad(
    'a wrap for another epoch does not open',
    [19],
    'vault.unwrap',
    unwrapArgs(wrapHex, { epoch: 3 }),
    'wrongRecipient',
  ),
  bad(
    'a wrap for another relay does not open',
    [19],
    'vault.unwrap',
    unwrapArgs(wrapHex, { relayId: hex(fill(8, 16)) }),
    'wrongRecipient',
  ),
  bad(
    'a wrap for another recipient does not open',
    [19],
    'vault.unwrap',
    unwrapArgs(wrapHex, { identity: spec(4) }),
    'wrongRecipient',
  ),
  bad('a wrap of 92 bytes is badWrap', [19], 'vault.unwrap', unwrapArgs(wrapHex.slice(0, 184)), 'badWrap'),
  bad('a wrap of 94 bytes is badWrap', [19], 'vault.unwrap', unwrapArgs(wrapHex + '00'), 'badWrap'),
  bad(
    'a flipped wrap byte does not open',
    [19],
    'vault.unwrap',
    unwrapArgs(flip(wrapHex, 60)),
    'wrongRecipient',
  ),
  bad(
    'a wrap with the wrong version byte is not a wrap',
    [19],
    'vault.unwrap',
    unwrapArgs('02' + wrapHex.slice(2)),
    'badWrap',
  ),
]);

// MARK: vectors/v1/leave.json

const leaveSig = signLeave(me, RELAY_BYTES, 2, NOW);
const IDENTITY_POINT = Uint8Array.from([1, ...new Array<number>(31).fill(0)]);
const IDENTITY_SIG = Uint8Array.from([1, ...new Array<number>(63).fill(0)]);
const GROUP_ORDER = (1n << 252n) + 27742317777372353535851937790883648493n;
/** `S + L`: the same signature with a non-canonical scalar, which strict verification refuses. */
const malleated = (sig: string): Uint8Array => {
  const b = Buffer.from(sig, 'base64url');
  const s = [...b.subarray(32)].reduceRight((n, x) => (n << 8n) | BigInt(x), 0n) + GROUP_ORDER;
  const out = Uint8Array.from(b);
  for (let i = 0; i < 32; i += 1) out[32 + i] = Number((s >> BigInt(8 * i)) & 0xffn);
  return out;
};
const leaveArgs = (o: Record<string, Json> = {}): Record<string, Json> => ({
  leave: { vaultEpoch: 2, timestamp: NOW, sig: leaveSig.sig },
  deviceId: me.deviceId,
  signPub: base64urlEncode(me.signPub),
  kxPub: base64urlEncode(me.kxPub),
  relayId: hex(RELAY_BYTES),
  now: NOW,
  ...o,
});
put('vectors/v1/leave.json', [
  one(
    'the leave message layout',
    [24],
    'leave.message',
    { relayId: hex(RELAY_BYTES), deviceId: me.deviceId, epoch: 2, ms: NOW },
    {
      ok: true,
      hex: hex(
        Buffer.concat([
          Buffer.from('WBLEAVE1'),
          RELAY_BYTES,
          me.deviceIdBytes,
          Buffer.from('00000002', 'hex'),
          Buffer.from(NOW.toString(16).padStart(16, '0'), 'hex'),
        ]),
      ),
    },
  ),
  one('a signed declaration verifies', [24], 'leave.verify', leaveArgs(), { valid: true }),
  one('another relay does not verify', [24], 'leave.verify', leaveArgs({ relayId: hex(fill(8, 16)) }), {
    valid: false,
  }),
  one(
    'another epoch does not verify',
    [24],
    'leave.verify',
    leaveArgs({ leave: { vaultEpoch: 1, timestamp: NOW, sig: leaveSig.sig } }),
    { valid: false },
  ),
  one(
    'another time does not verify',
    [24],
    'leave.verify',
    leaveArgs({ leave: { vaultEpoch: 2, timestamp: NOW + 1, sig: leaveSig.sig } }),
    { valid: false },
  ),
  one('another device id does not verify', [24], 'leave.verify', leaveArgs({ deviceId: peer.deviceId }), {
    valid: false,
  }),
  one(
    'an implausible time does not verify',
    [24],
    'leave.verify',
    leaveArgs({ now: 5, leave: { vaultEpoch: 2, timestamp: 1_000, sig: leaveSig.sig } }),
    { valid: false },
  ),
  one(
    'an epoch that only equals the signed one modulo 2^32 does not verify',
    [24],
    'leave.verify',
    leaveArgs({ leave: { vaultEpoch: 2 + 2 ** 32, timestamp: NOW, sig: leaveSig.sig } }),
    { valid: false },
  ),
  one(
    'a negative epoch does not verify',
    [24],
    'leave.verify',
    leaveArgs({ leave: { vaultEpoch: -2, timestamp: NOW, sig: leaveSig.sig } }),
    { valid: false },
  ),
  one(
    'a signature whose S is not reduced (S + L, malleated) does not verify (strict RFC 8032)',
    [24, 3],
    'leave.verify',
    leaveArgs({ leave: { vaultEpoch: 2, timestamp: NOW, sig: base64urlEncode(malleated(leaveSig.sig)) } }),
    { valid: false },
  ),
  one(
    'the identity point as the signing key with R = identity and S = 0 does not verify',
    [24, 3],
    'leave.verify',
    leaveArgs({
      deviceId: deviceIdOf(IDENTITY_POINT, me.kxPub),
      signPub: base64urlEncode(IDENTITY_POINT),
      kxPub: base64urlEncode(me.kxPub),
      leave: { vaultEpoch: 2, timestamp: NOW, sig: base64urlEncode(IDENTITY_SIG) },
    }),
    { valid: false },
  ),
]);

// MARK: vectors/v1/pairing.json

const baseLink = newPairingLink('https://relay.example', owner);
const linkUrl = (o: Partial<Record<string, string>> = {}): string => {
  const p: Record<string, string> = {
    v: '1',
    u: 'https://relay.example',
    p: baseLink.pairingId,
    c: baseLink.code,
    f: baseLink.approverFingerprint,
    r: 'owner',
    ...o,
  };
  return `waitboard://pair?${Object.entries(p)
    .filter(([, v]) => v !== '')
    .map(([k, v]) => `${k}=${encodeURIComponent(v)}`)
    .join('&')}`;
};
const parseCase = (name: string, text: string, error: string | null, allow: string[] = []): Case =>
  error === null
    ? one(
        name,
        [23],
        'pairing.parseLink',
        { text, allowHttpHosts: allow },
        { ok: true, pairingId: baseLink.pairingId, approverRole: 'owner' },
      )
    : bad(name, [23], 'pairing.parseLink', { text, allowHttpHosts: allow }, error);
const aHost = (h: string): string => linkUrl({ u: h });

const linkOf = (l: PairingLink): Json => ({
  relayURL: l.relayURL,
  pairingId: l.pairingId,
  code: l.code,
  approverFingerprint: l.approverFingerprint,
});

interface Admit {
  readonly approval: Json;
  readonly sig: string;
}
function approvalFor(
  link: PairingLink,
  joiner: DeviceIdentity,
  o: {
    epoch?: number;
    revoked?: string[];
    digest?: Uint8Array | null;
    role?: DeviceRole;
    kind?: DeviceKind;
  } = {},
): Admit & { raw: ReturnType<typeof approvePairing> } {
  const claim = makeClaim(link, joiner, o.kind ?? 'agent-vm', { name: 'n', model: 'm' });
  const raw = approvePairing({
    link,
    claim,
    approver: owner,
    relay: { text: RELAY, bytes: RELAY_BYTES },
    vaultKey: VAULT_KEY,
    vaultEpoch: o.epoch ?? 1,
    vaultDigest: o.digest === undefined ? genesisDigest(RELAY_BYTES) : o.digest,
    role: o.role ?? 'agent',
    trusted: [owner.deviceId],
    trustedOwners: [owner.deviceId],
    revoked: o.revoked ?? [],
  });
  return { approval: raw.approval as unknown as Json, sig: raw.signature, raw };
}
const resultArgs = (link: PairingLink, a: Admit, o: Record<string, Json> = {}): Record<string, Json> => ({
  link: linkOf(link),
  identity: spec(3),
  approval: a.approval,
  sig: a.sig,
  approverSignPub: base64urlEncode(owner.signPub),
  approverKxPub: base64urlEncode(owner.kxPub),
  relayId: RELAY,
  ...o,
});
const good = approvalFor(baseLink, me, { revoked: [peer.deviceId] });
type MutableApproval = { -readonly [K in keyof Approval2]: Approval2[K] };
type Approval2 = ReturnType<typeof approvePairing>['approval'];
const resigned = (mutate: (a: MutableApproval) => void): Admit => {
  const a = JSON.parse(JSON.stringify(good.raw.approval)) as MutableApproval;
  mutate(a);
  return { approval: a as unknown as Json, sig: signApproval(a, owner) };
};

put('vectors/v1/pairing.json', [
  parseCase('a valid link', linkUrl(), null),
  parseCase('v is not 1', linkUrl({ v: '2' }), 'insecureRelayURL'),
  parseCase('v is missing', linkUrl({ v: '' }), 'insecureRelayURL'),
  parseCase('r is agent', linkUrl({ r: 'agent' }), 'approverNotOwner'),
  parseCase('r is missing', linkUrl({ r: '' }), 'insecureRelayURL'),
  parseCase('r is unknown', linkUrl({ r: 'admin' }), 'insecureRelayURL'),
  parseCase('p is 25 characters', linkUrl({ p: baseLink.pairingId.slice(1) }), 'insecureRelayURL'),
  parseCase('p is not base32', linkUrl({ p: 'A'.repeat(26) }), 'insecureRelayURL'),
  parseCase('c has non-zero padding bits', linkUrl({ c: 'a'.repeat(25) + 'b' }), 'insecureRelayURL'),
  parseCase('c is 25 characters', linkUrl({ c: baseLink.code.slice(1) }), 'insecureRelayURL'),
  parseCase('relay is http on a public host', aHost('http://relay.example'), 'insecureRelayURL'),
  parseCase('relay has credentials', aHost('https://user:pw@relay.example'), 'insecureRelayURL'),
  parseCase('relay is ftp', aHost('ftp://relay.example'), 'insecureRelayURL'),
  parseCase('relay has no scheme', aHost('relay.example'), 'insecureRelayURL'),
  parseCase('http on localhost is allowed', aHost('http://localhost:8787'), null),
  parseCase('http on 127.0.0.1 is allowed', aHost('http://127.0.0.1:8787'), null),
  parseCase('http on [::1] is allowed', aHost('http://[::1]:8787'), null),
  parseCase('http on a .localhost name is allowed', aHost('http://relay.localhost'), null),
  parseCase(
    '127.0.0.1 as a prefix of another host is not loopback',
    aHost('http://127.0.0.1.evil.example'),
    'insecureRelayURL',
  ),
  parseCase('http on a host from WB_ALLOW_HTTP_HOSTS is allowed', aHost('http://relay.lan'), null, [
    'relay.lan',
  ]),
  parseCase(
    'http on another host is still refused when one is listed',
    aHost('http://other.lan'),
    'insecureRelayURL',
    ['relay.lan'],
  ),
  parseCase('the host must be pair', linkUrl().replace('//pair', '//other'), 'badLink'),
  parseCase('the scheme must be waitboard', linkUrl().replace('waitboard:', 'https:'), 'badLink'),
  one(
    'the pairing transcript',
    [23],
    'pairing.transcript',
    {
      pairingId: baseLink.pairingId,
      signPub: base64urlEncode(me.signPub),
      kxPub: base64urlEncode(me.kxPub),
      kind: 'agent-vm',
    },
    {
      ok: true,
      hex: hex(
        Buffer.concat([
          Buffer.from('WBPAIR1' + baseLink.pairingId),
          me.signPub,
          me.kxPub,
          Buffer.from('agent-vm'),
        ]),
      ),
    },
  ),
  one(
    'the Swift approval canonicalizes to the same bytes',
    [23],
    'approval.canonical',
    { approval: JSON.parse(swift.approval.canonicalJSON) as Json },
    { ok: true, json: swift.approval.canonicalJSON },
  ),
  one(
    'the Swift approval signature verifies',
    [23],
    'approval.verify',
    {
      approval: JSON.parse(swift.approval.canonicalJSON) as Json,
      sig: swift.approval.signature,
      signPub: swift.owner.signPub,
    },
    { valid: true },
  ),
  one(
    'a changed role does not verify',
    [23],
    'approval.verify',
    {
      approval: JSON.parse(swift.approval.canonicalJSON.replace('"role":"owner"', '"role":"agent"')) as Json,
      sig: swift.approval.signature,
      signPub: swift.owner.signPub,
    },
    { valid: false },
  ),
  one('a valid result unwraps the vault key', [23], 'pairing.verifyResult', resultArgs(baseLink, good), {
    ok: true,
    epoch: 1,
    issuer: owner.deviceId,
    key: hex(VAULT_KEY),
    revoked: [peer.deviceId],
  }),
  bad(
    'a swapped approver key fails the fingerprint',
    [23],
    'pairing.verifyResult',
    resultArgs(baseLink, good, {
      approverSignPub: base64urlEncode(evil.signPub),
      approverKxPub: base64urlEncode(evil.kxPub),
    }),
    'fingerprintMismatch',
  ),
  bad(
    'a bad signature',
    [23],
    'pairing.verifyResult',
    resultArgs(baseLink, { ...good, sig: good.sig.slice(0, 5) + 'AAAA' + good.sig.slice(9) }),
    'badApprovalSignature',
  ),
  bad(
    'another relay id',
    [23],
    'pairing.verifyResult',
    resultArgs(
      baseLink,
      resigned((a) => void (a.relayId = base64urlEncode(fill(9, 16)))),
    ),
    'wrongRelay',
  ),
  bad(
    'another pairing id',
    [23],
    'pairing.verifyResult',
    resultArgs(
      baseLink,
      resigned((a) => void (a.pairingId = 'x'.repeat(26))),
    ),
    'wrongPairing',
  ),
  bad(
    'another device',
    [23],
    'pairing.verifyResult',
    resultArgs(baseLink, good, { identity: spec(4) }),
    'wrongDevice',
  ),
  bad(
    'no wrap for this device',
    [23],
    'pairing.verifyResult',
    resultArgs(
      baseLink,
      resigned((a) => void (a.wraps = [])),
    ),
    'wrongDevice',
  ),
  bad(
    'revokedDeviceIds missing',
    [23],
    'pairing.verifyResult',
    resultArgs(
      baseLink,
      resigned((a) => void delete (a as { revokedDeviceIds?: unknown }).revokedDeviceIds),
    ),
    'missingRevocationState',
  ),
  bad(
    'revokedDeviceIds with a non-canonical id',
    [23],
    'pairing.verifyResult',
    resultArgs(
      baseLink,
      resigned((a) => void (a.revokedDeviceIds = ['bad'])),
    ),
    'missingRevocationState',
  ),
  bad(
    'revokedDeviceIds with the approver',
    [23],
    'pairing.verifyResult',
    resultArgs(
      baseLink,
      resigned((a) => void (a.revokedDeviceIds = [owner.deviceId])),
    ),
    'missingRevocationState',
  ),
  bad(
    'revokedDeviceIds with this device',
    [23],
    'pairing.verifyResult',
    resultArgs(
      baseLink,
      resigned((a) => void (a.revokedDeviceIds = [me.deviceId])),
    ),
    'missingRevocationState',
  ),
  bad(
    'vaultDigest missing',
    [23],
    'pairing.verifyResult',
    resultArgs(
      baseLink,
      resigned((a) => void delete (a as { vaultDigest?: unknown }).vaultDigest),
    ),
    'missingRevocationState',
  ),
  bad(
    'vaultDigest not equal to genesis for epoch 1',
    [23],
    'pairing.verifyResult',
    resultArgs(
      baseLink,
      resigned((a) => void (a.vaultDigest = base64urlEncode(fill(1)))),
    ),
    'missingRevocationState',
  ),
  bad(
    'a wrap that is not 93 bytes',
    [23],
    'pairing.verifyResult',
    resultArgs(
      baseLink,
      resigned((a) => void (a.wraps = [{ deviceId: me.deviceId, wrap: base64urlEncode(fill(1, 40)) }])),
    ),
    'badWrap',
  ),
]);

// MARK: scenarios (flows)

const sealObject = (
  signer: DeviceIdentity,
  type: ObjectTypeCode,
  objectId: string,
  o: {
    leaseEpoch?: number;
    seq?: number;
    vaultEpoch?: number;
    createdAt?: number;
    n?: number;
    payload?: unknown;
    raw?: string;
    key?: Uint8Array;
  } = {},
): string =>
  hex(
    sealEnvelope({
      plaintext:
        o.raw !== undefined
          ? new TextEncoder().encode(o.raw)
          : jsonCodec.encode(o.payload ?? { n: o.n ?? 1 }, 1),
      type,
      vaultEpoch: o.vaultEpoch ?? 1,
      vaultKey: o.key ?? VAULT_KEY,
      leaseEpoch: BigInt(o.leaseEpoch ?? 1),
      seq: BigInt(o.seq ?? 1),
      sender: signer.deviceIdBytes,
      createdAtMs: o.createdAt ?? NOW,
      context: { relayId: RELAY_BYTES, objectId },
    }),
  );
const view = (o: Parameters<typeof sealObject>[3] = {}, signer = owner): string =>
  sealObject(signer, ObjectType.view, 'view', o);
const handoff = (blobId: string, o: Parameters<typeof sealObject>[3] = {}, signer = owner): string =>
  sealObject(signer, ObjectType.handoff, `handoff/${blobId}`, o);

const flowBase = (relay: Json = {}, o: Record<string, Json> = {}): Record<string, Json> => ({
  relayId: RELAY,
  identity: spec(3),
  role: 'agent',
  kind: 'agent-vm',
  now: NOW,
  keyring: { epoch: 1, key: hex(VAULT_KEY), digest: hex(genesisDigest(RELAY_BYTES)), issuer: owner.deviceId },
  seeds: { [owner.deviceId]: 'owner' },
  revoked: [],
  relay,
  ...o,
});
type Pair = readonly [Record<string, Json>, Json];
const flow = (
  name: string,
  requirements: number[],
  description: string,
  args: Record<string, Json>,
  pairs: readonly Pair[],
): Case => ({
  name,
  requirements,
  description,
  steps: [
    step(
      'flow.run',
      { ...args, steps: pairs.map((p) => p[0]) },
      { ok: true, results: pairs.map((p) => p[1]) },
    ),
  ],
});
const flowFails = (
  name: string,
  requirements: number[],
  description: string,
  args: Record<string, Json>,
  error: string,
): Case => ({
  name,
  requirements,
  description,
  steps: [step('flow.run', { ...args, steps: [] }, { ok: false, error })],
});
const ok = (o: Record<string, Json> = {}): Json => ({ ok: true, ...o });
const err = (error: string, o: Record<string, Json> = {}): Json => ({ ok: false, error, ...o });
const acceptView = (data: string, extra: Record<string, Json> = {}): Record<string, Json> => ({
  op: 'acceptView',
  data,
  receivedAt: NOW,
  holder: owner.deviceId,
  ...extra,
});

// receiver
const hdr = (type: number, o: Record<string, Json> = {}): Json => ({
  type,
  vaultEpoch: 1,
  leaseEpoch: 1,
  seq: 1,
  sender: owner.deviceId,
  ...o,
});
const chk = (
  type: number,
  o: Record<string, Json> = {},
  extra: Record<string, Json> = {},
): Record<string, Json> => ({
  op: 'check',
  header: hdr(type, o),
  holder: owner.deviceId,
  trusted: [owner.deviceId],
  epoch: 1,
  ...extra,
});
const app = (type: number, o: Record<string, Json> = {}): Record<string, Json> => ({
  op: 'applied',
  header: hdr(type, o),
});
const notOlder = (
  type: number,
  o: Record<string, Json> = {},
  extra: Record<string, Json> = {},
): Record<string, Json> => ({ op: 'acceptNotOlder', header: hdr(type, o), epoch: 1, ...extra });
const REPORT_RECORD = { report: ['receiverRecord'] };
const rec = (last: Record<string, Json>, floor: Record<string, Json> = {}): Json => ({
  version: 3,
  relayId: RELAY,
  last,
  floor,
});
const MAXC = 2 ** 40;

put('scenarios/receiver/ordering.json', [
  flow(
    'views are strictly increasing in (vaultEpoch, leaseEpoch, seq), one record per type',
    [11],
    'equal and lower marks are stale; a handoff has its own record',
    flowBase(),
    [
      [chk(1, { leaseEpoch: 2, seq: 5 }), ok()],
      [app(1, { leaseEpoch: 2, seq: 5 }), ok()],
      [chk(1, { leaseEpoch: 2, seq: 5 }), err('staleSequence')],
      [chk(1, { leaseEpoch: 2, seq: 4 }), err('staleSequence')],
      [chk(1, { leaseEpoch: 1, seq: 99 }), err('staleSequence')],
      [chk(1, { leaseEpoch: 2, seq: 6 }), ok()],
      [chk(1, { leaseEpoch: 3, seq: 1 }), ok()],
      [chk(2, { leaseEpoch: 1, seq: 1 }), ok()],
    ],
  ),
  flow(
    'clock based seq: refused more than one day ahead before anything is recorded, never below the persisted floor',
    [11],
    'manifest (4) and deviceMeta (7) keep a floor per (epoch, type, sender)',
    flowBase(),
    [
      [notOlder(4, { seq: NOW + DAY + 1 }), err('futureDated', {})],
      [{ op: 'report', ...REPORT_RECORD }, ok({ receiverRecord: null })],
      [notOlder(4, { seq: NOW + DAY }), ok()],
      [notOlder(4, { seq: NOW + DAY - 1 }), err('staleSequence')],
      [notOlder(4, { seq: NOW + DAY }), ok()],
      [notOlder(7, { seq: NOW }), ok()],
      [
        { op: 'report', ...REPORT_RECORD },
        ok({
          receiverRecord: rec({}, { [`1:4:${owner.deviceId}`]: NOW + DAY, [`1:7:${owner.deviceId}`]: NOW }),
        }),
      ],
    ],
  ),
  flow(
    'every type must carry the vault epoch the device holds',
    [9],
    'both an older and a newer epoch are refused, for every object type',
    flowBase(),
    [1, 2, 3, 4, 5, 6, 7].flatMap((t): Pair[] => [
      [chk(t, { vaultEpoch: 2 }), err('unknownVaultEpoch')],
      [chk(t, { vaultEpoch: 0 }), err('unknownVaultEpoch')],
    ]),
  ),
  flow(
    'sender rules: trusted sender, current holder for views and handoffs, any trusted sender for events',
    [10],
    'the check order is sender, holder, epoch',
    flowBase(),
    [
      [chk(1, {}, { trusted: [] }), err('untrustedSender')],
      [chk(1, {}, { holder: peer.deviceId }), err('notHolder')],
      [chk(1, {}, { holder: null }), err('notHolder')],
      [chk(2, {}, { holder: peer.deviceId }), err('notHolder')],
      [chk(3, {}, { holder: null }), ok()],
      [chk(3, {}, { holder: peer.deviceId }), ok()],
      [chk(3, {}, { trusted: [] }), err('untrustedSender')],
      [chk(1), ok()],
    ],
  ),
  flow(
    'counter ceiling: a leaseEpoch or counter seq above 2^40 is refused and never written',
    [12],
    'exactly 2^40 is still accepted',
    flowBase(),
    [
      [chk(1, { leaseEpoch: MAXC + 1 }), err('outOfRange')],
      [chk(1, { seq: MAXC + 1 }), err('outOfRange')],
      [app(1, { leaseEpoch: MAXC + 1 }), err('outOfRange')],
      [app(2, { seq: MAXC + 1 }), err('outOfRange')],
      [{ op: 'report', ...REPORT_RECORD }, ok({ receiverRecord: null })],
      [chk(1, { leaseEpoch: MAXC, seq: MAXC }), ok()],
    ],
  ),
  flow(
    'the receiver record is version 3, bound to the relay, and survives a restart',
    [13],
    'the wire form is compared, which pins storage compatibility',
    flowBase(),
    [
      [app(1, { leaseEpoch: 2, seq: 5 }), ok({ ...{} })],
      [{ op: 'report', ...REPORT_RECORD }, ok({ receiverRecord: rec({ '1': [1, 2, 5] }) })],
      [{ op: 'restart' }, ok()],
      [chk(1, { leaseEpoch: 2, seq: 5 }), err('staleSequence')],
      [chk(1, { leaseEpoch: 2, seq: 6 }), ok()],
      [app(2, { leaseEpoch: 3, seq: 1 }), ok()],
      [{ op: 'report', ...REPORT_RECORD }, ok({ receiverRecord: rec({ '1': [1, 2, 5], '2': [1, 3, 1] }) })],
    ],
  ),
]);

const store = (name: string, value: Json): Record<string, Json> => ({ storeInit: { [name]: value } });
put('scenarios/receiver/stored-record.json', [
  flowFails(
    'a record of another version stops the session',
    [13],
    'no migration: pair again',
    flowBase({}, store('receiver', { version: 2, relayId: RELAY, last: {}, floor: {} })),
    'legacyReceiverRecord',
  ),
  flowFails(
    'a record without a version stops the session',
    [13],
    'the format before the ceilings were recorded',
    flowBase({}, store('receiver', { relayId: RELAY, last: {}, floor: {} })),
    'legacyReceiverRecord',
  ),
  flowFails(
    'a record that is not JSON stops the session',
    [13],
    'the receiver would start with nothing to compare',
    { ...flowBase(), storeInitRaw: { receiver: 'not json' } },
    'corruptTrustRecord',
  ),
  flowFails(
    'a stored lease epoch above 2^40 stops the session',
    [12],
    'no honest receiver wrote it',
    flowBase(
      {},
      store('receiver', { version: 3, relayId: RELAY, last: { '1': [1, MAXC * 2, 1] }, floor: {} }),
    ),
    'legacyReceiverRecord',
  ),
  flowFails(
    'a stored counter above 2^40 stops the session',
    [12],
    'no honest receiver wrote it',
    flowBase(
      {},
      store('receiver', { version: 3, relayId: RELAY, last: { '1': [1, 1, MAXC * 2] }, floor: {} }),
    ),
    'legacyReceiverRecord',
  ),
  flowFails(
    'a stored clock floor far beyond the clock plus 30 days stops the session',
    [12],
    'loadSlack is 30 days; the floor is year 2096 so the case does not depend on the wall clock of the machine',
    flowBase(
      {},
      store('receiver', {
        version: 3,
        relayId: RELAY,
        last: {},
        floor: { [`1:4:${owner.deviceId}`]: 4_000_000_000_000 },
      }),
    ),
    'legacyReceiverRecord',
  ),
  flow(
    'a stored clock floor in the past is kept',
    [12, 13],
    'a clock that was set back never lowers the floor',
    flowBase(
      {},
      store('receiver', {
        version: 3,
        relayId: RELAY,
        last: {},
        floor: { [`1:4:${owner.deviceId}`]: NOW - 300 * DAY },
      }),
    ),
    [
      [notOlder(4, { seq: NOW - 310 * DAY }), err('staleSequence')],
      [notOlder(4, { seq: NOW - 300 * DAY }), ok()],
    ],
  ),
  flow(
    'a record for another relay is ignored',
    [13],
    'the receiver starts empty',
    flowBase({}, store('receiver', { version: 3, relayId: 'other', last: { '1': [1, 9, 9] }, floor: {} })),
    [[chk(1, { leaseEpoch: 1, seq: 1 }), ok()]],
  ),
]);

// MARK: trust

const adm = (
  approver: DeviceIdentity,
  child: DeviceIdentity,
  kind: DeviceKind,
  role: DeviceRole,
  trusted: string[] = [approver.deviceId],
): { record: Record<string, Json>; approval: Json; sig: string } => {
  const link = newPairingLink('https://relay.example', approver);
  const claim = makeClaim(link, child, kind, { name: 'n', model: 'm' });
  const a = approvePairing({
    link,
    claim,
    approver,
    relay: { text: RELAY, bytes: RELAY_BYTES },
    vaultKey: VAULT_KEY,
    vaultEpoch: 1,
    vaultDigest: genesisDigest(RELAY_BYTES),
    role,
    trusted,
    trustedOwners: [approver.deviceId],
    revoked: [],
  });
  return {
    record: deviceRecord(child, kind, role, a) as unknown as Record<string, Json>,
    approval: a.approval as unknown as Json,
    sig: a.signature,
  };
};
const withoutApproval = (r: Record<string, Json>): Record<string, Json> =>
  Object.fromEntries(
    Object.entries(r).filter(([k]) => k !== 'approval' && k !== 'approvalSig' && k !== 'approvedBy'),
  );
const ownerRec = deviceRecord(owner, 'mac', 'owner') as unknown as Record<string, Json>;
const devices = (...d: Record<string, Json>[]): Json => ({ vaultEpoch: 1, devices: d });
const trustReport = (...what: string[]): Record<string, Json> => ({
  op: 'updateTrust',
  report: what.length === 0 ? ['trusted', 'owners', 'relayFlagged', 'chainRevoked'] : what,
});
const ids = (...d: DeviceIdentity[]): string[] => d.map((x) => x.deviceId).sort();
const meAsOwner = adm(owner, me, 'mac', 'owner');
const peerViaMe = adm(me, peer, 'agent-vm', 'agent', [me.deviceId]);

// the flow session belongs to a third identity so that `me` can be a listed device
const observer = ID(20);
const obsBase = (devs: Json, o: Record<string, Json> = {}): Record<string, Json> => ({
  ...flowBase({ devices: devs }, o),
  identity: spec(20),
});
const idsO = (...d: DeviceIdentity[]): string[] => ids(...d, observer);

put('scenarios/trust/chain.json', [
  flow(
    'trust propagates from a trusted owner to the devices it approved, and on through owners it approved',
    [20],
    'an agent in the middle cannot vouch',
    obsBase(devices(ownerRec, meAsOwner.record, peerViaMe.record)),
    [
      [
        trustReport(),
        ok({ trusted: idsO(owner, me, peer), owners: ids(owner, me), relayFlagged: [], chainRevoked: [] }),
      ],
    ],
  ),
  flow(
    'an agent cannot vouch for anyone',
    [20, 26],
    'a device approved by an agent stays untrusted',
    obsBase(
      devices(
        ownerRec,
        adm(owner, me, 'agent-vm', 'agent').record,
        adm(me, peer, 'agent-vm', 'agent', [me.deviceId]).record,
      ),
    ),
    [[trustReport('trusted', 'owners'), ok({ trusted: idsO(owner, me), owners: [owner.deviceId] })]],
  ),
  flow(
    'a forged "evil approved the trusted owner" edge adds nothing and removes nothing',
    [20],
    'trust never runs backwards',
    obsBase(
      devices(deviceRecord(evil, 'mac', 'owner') as unknown as Record<string, Json>, {
        ...ownerRec,
        ...(adm(evil, owner, 'mac', 'owner').record as Record<string, Json>),
      }),
    ),
    [[trustReport('trusted', 'owners'), ok({ trusted: idsO(owner), owners: [owner.deviceId] })]],
  ),
  flow(
    'the relay role claim is ignored: an agent listed as owner stays an agent',
    [20],
    'roles come only from signed approvals or stored seeds',
    obsBase(devices(ownerRec, { ...adm(owner, me, 'agent-vm', 'agent').record, role: 'owner' })),
    [[trustReport('trusted', 'owners'), ok({ trusted: idsO(owner, me), owners: [owner.deviceId] })]],
  ),
  flow(
    'a device id listed twice is ignored entirely',
    [20],
    'neither listing is believed',
    obsBase(devices(ownerRec, meAsOwner.record, { ...meAsOwner.record })),
    [[trustReport('trusted'), ok({ trusted: idsO(owner) })]],
  ),
  flow(
    'a missing approval leaves the device untrusted',
    [20],
    'the list entry alone proves nothing',
    obsBase(devices(ownerRec, withoutApproval(meAsOwner.record))),
    [[trustReport('trusted'), ok({ trusted: idsO(owner) })]],
  ),
  flow(
    'an approval for another relay is not believed',
    [20],
    'approvals must name this relay',
    obsBase(devices(ownerRec, relayLie())),
    [[trustReport('trusted'), ok({ trusted: idsO(owner) })]],
  ),
  flow(
    'an approval whose device kind disagrees with the record is not believed',
    [20],
    'agrees with the record kind',
    obsBase(devices(ownerRec, { ...meAsOwner.record, kind: 'ios' })),
    [[trustReport('trusted'), ok({ trusted: idsO(owner) })]],
  ),
  flow(
    'listed keys that do not hash to the device id are not believed',
    [2, 20],
    'the relay cannot slip its own key in under a name',
    obsBase(devices(ownerRec, { ...meAsOwner.record, kxPub: base64urlEncode(evil.kxPub) })),
    [[trustReport('trusted'), ok({ trusted: idsO(owner) })]],
  ),
  flow(
    'a non-canonical device id in the list is ignored',
    [2, 20],
    'ids are canonical or nothing',
    obsBase(
      devices(ownerRec, {
        ...meAsOwner.record,
        deviceId:
          meAsOwner.record['deviceId'] === undefined
            ? 'x'
            : String(meAsOwner.record['deviceId']).toUpperCase(),
      }),
    ),
    [[trustReport('trusted'), ok({ trusted: idsO(owner) })]],
  ),
]);

function relayLie(): Record<string, Json> {
  const link = newPairingLink('https://relay.example', owner);
  const claim = makeClaim(link, me, 'mac', { name: 'n', model: 'm' });
  const a = approvePairing({
    link,
    claim,
    approver: owner,
    relay: { text: RELAY, bytes: RELAY_BYTES },
    vaultKey: VAULT_KEY,
    vaultEpoch: 1,
    vaultDigest: genesisDigest(RELAY_BYTES),
    role: 'owner',
    trusted: [owner.deviceId],
    trustedOwners: [owner.deviceId],
    revoked: [],
  });
  const other = { ...a.approval, relayId: base64urlEncode(fill(1, 16)) };
  return deviceRecord(me, 'mac', 'owner', {
    approval: other,
    signature: signApproval(other, owner),
  }) as unknown as Record<string, Json>;
}

const flagged = (r: Record<string, Json>): Record<string, Json> => ({ ...r, revoked: true });
put('scenarios/trust/revocation.json', [
  flow(
    'a device the relay flags is untrusted with its subtree only while the relay says so, and is never stored',
    [21],
    'relayFlagged is recomputed from every list',
    obsBase(devices(ownerRec, meAsOwner.record, peerViaMe.record)),
    [
      [trustReport(), ok({ trusted: idsO(owner, me, peer), relayFlagged: [], chainRevoked: [] })],
      [
        {
          op: 'setRelay',
          relay: { devices: devices(ownerRec, flagged(meAsOwner.record), peerViaMe.record) },
        },
        ok(),
      ],
      [trustReport(), ok({ trusted: idsO(owner), relayFlagged: [me.deviceId], chainRevoked: [] })],
      [{ op: 'report', report: ['trustRecord'] }, ok({ trustRecord: { revoked: [] } })],
      [{ op: 'setRelay', relay: { devices: devices(ownerRec, meAsOwner.record, peerViaMe.record) } }, ok()],
      [trustReport(), ok({ trusted: idsO(owner, me, peer), relayFlagged: [], chainRevoked: [] })],
    ],
  ),
  flow(
    'chainRevoked only grows and a revoked id stays out whatever the list says',
    [21],
    'own revocations are permanent and persisted',
    obsBase(devices(ownerRec, meAsOwner.record, peerViaMe.record)),
    [
      [trustReport(), ok({ trusted: idsO(owner, me, peer) })],
      [
        { op: 'markRevoked', ids: [me.deviceId], report: ['chainRevoked', 'trusted'] },
        ok({ chainRevoked: [me.deviceId], trusted: idsO(owner) }),
      ],
      [trustReport(), ok({ trusted: idsO(owner), chainRevoked: [me.deviceId] })],
      [
        {
          op: 'setRelay',
          relay: { devices: devices(ownerRec, flagged(meAsOwner.record), peerViaMe.record) },
        },
        ok(),
      ],
      [trustReport(), ok({ relayFlagged: [], chainRevoked: [me.deviceId] })],
      [{ op: 'restart' }, ok()],
      [{ op: 'report', report: ['chainRevoked', 'trusted'] }, ok({ chainRevoked: [me.deviceId] })],
    ],
  ),
  flow(
    'a restart handed the revoked owner as a root again does not take the revocation back',
    [21, 22],
    'the stored record wins over what the caller passes',
    obsBase(devices(ownerRec)),
    [
      [
        { op: 'markRevoked', ids: [owner.deviceId], report: ['trusted', 'chainRevoked'] },
        ok({ trusted: idsO(), chainRevoked: [owner.deviceId] }),
      ],
      [{ op: 'restart' }, ok()],
      [
        { op: 'report', report: ['trusted', 'chainRevoked'] },
        ok({ trusted: idsO(), chainRevoked: [owner.deviceId] }),
      ],
    ],
  ),
  flow(
    'markRevoked refuses the whole set when one id is not canonical',
    [2, 21],
    'nothing is taken',
    obsBase(devices(ownerRec)),
    [
      [
        { op: 'markRevoked', ids: [me.deviceId, 'NOT-AN-ID'], report: ['chainRevoked'] },
        err('unattested', { chainRevoked: [] }),
      ],
    ],
  ),
]);

put('scenarios/trust/record.json', [
  flowFails(
    'a legacy trust record (plain id to role table) stops the session',
    [22],
    'unreadable or of another format stops the session',
    flowBase({}, store('trust', { [owner.deviceId]: 'owner' })),
    'legacyTrustRecord',
  ),
  flowFails(
    'a trust record of another version stops the session',
    [22],
    'one format only',
    flowBase(
      {},
      store('trust', { version: 1, relayId: RELAY, deviceId: me.deviceId, seeds: {}, revoked: [] }),
    ),
    'legacyTrustRecord',
  ),
  flowFails(
    'a trust record bound to another relay stops the session',
    [22],
    'bound to relayId',
    flowBase(
      {},
      store('trust', { version: 2, relayId: 'other', deviceId: me.deviceId, seeds: {}, revoked: [] }),
    ),
    'trustRecordMismatch',
  ),
  flowFails(
    'a trust record bound to another device stops the session',
    [22],
    'bound to deviceId',
    flowBase(
      {},
      store('trust', { version: 2, relayId: RELAY, deviceId: peer.deviceId, seeds: {}, revoked: [] }),
    ),
    'trustRecordMismatch',
  ),
  flowFails(
    'a trust record that is not JSON stops the session',
    [22],
    'corrupt',
    { ...flowBase(), storeInitRaw: { trust: '{nope' } },
    'corruptTrustRecord',
  ),
  flowFails(
    'a trust record with an unknown role stops the session',
    [22],
    'roles are owner or agent',
    flowBase(
      {},
      store('trust', {
        version: 2,
        relayId: RELAY,
        deviceId: me.deviceId,
        seeds: { [owner.deviceId]: 'admin' },
        revoked: [],
      }),
    ),
    'corruptTrustRecord',
  ),
  flow(
    'the session writes only the roots and the chain revoked set',
    [21, 22],
    'derived trust is never stored',
    obsBase(devices(ownerRec, meAsOwner.record)),
    [
      [trustReport('trusted'), ok({ trusted: idsO(owner, me) })],
      [
        { op: 'report', report: ['trustRecord'] },
        ok({
          trustRecord: {
            version: 2,
            relayId: RELAY,
            deviceId: observer.deviceId,
            seeds: { [owner.deviceId]: 'owner', [observer.deviceId]: 'agent' },
            revoked: [],
          },
        }),
      ],
    ],
  ),
  flow(
    'a stored root outlives the caller: roots from the record are kept',
    [22],
    'the stored record wins over the argument',
    obsBase(devices(ownerRec), {
      seeds: {},
      ...store('trust', {
        version: 2,
        relayId: RELAY,
        deviceId: observer.deviceId,
        seeds: { [owner.deviceId]: 'owner' },
        revoked: [],
      }),
    }),
    [
      [
        { op: 'report', report: ['trusted', 'owners'] },
        ok({ trusted: idsO(owner), owners: [owner.deviceId] }),
      ],
    ],
  ),
]);

// MARK: vault rotations

const agentRecord = adm(owner, me, 'agent-vm', 'agent').record;
const meKeys = [{ deviceId: me.deviceId, kxPub: me.kxPub }];
const rot = (
  o: {
    signer?: DeviceIdentity;
    revoked?: string | null;
    revokedSet?: string[];
    prev?: Uint8Array;
    epoch?: number;
  } = {},
): ReturnType<typeof rotateVault> =>
  rotateVault(
    o.epoch ?? 1,
    o.prev ?? genesisDigest(RELAY_BYTES),
    meKeys,
    RELAY_BYTES,
    o.signer ?? owner,
    o.revoked ?? null,
    o.revokedSet ?? [],
  );
const wrapOf = (r: ReturnType<typeof rotateVault>): Json =>
  wrapReplyOf(r.rotation, me.deviceId) as unknown as Json;
const devAt = (epoch: number, ...d: Record<string, Json>[]): Json => ({ vaultEpoch: epoch, devices: d });
const refresh = (...what: string[]): Record<string, Json> => ({ op: 'refreshVault', report: what });
const relayAt = (epoch: number, wraps: Record<string, Json>, extra: Record<string, Json>[] = []): Json => ({
  devices: devAt(epoch, ownerRec, agentRecord, ...extra),
  wraps,
});
const unchangedKey = { epoch: 1, key: hex(VAULT_KEY), chainRevoked: [] as string[] };

const r2 = rot({ revoked: peer.deviceId });
const r2plain = rot();
const r3 = rotateVault(2, r2plain.digest, meKeys, RELAY_BYTES, owner);

put('scenarios/vault/rotation.json', [
  flow(
    'a wrap for the next epoch signed by a trusted owner is installed, with its chain digest and issuer',
    [19],
    'the key, digest and issuer are those of the rotation',
    flowBase(relayAt(2, { '2': wrapOf(r2) })),
    [
      [
        refresh('epoch', 'key', 'digest', 'issuer', 'chainRevoked'),
        ok({
          epoch: 2,
          key: hex(r2.key),
          digest: hex(r2.digest),
          issuer: owner.deviceId,
          chainRevoked: [peer.deviceId],
        }),
      ],
      [{ op: 'report', report: ['trustRecord'] }, ok({ trustRecord: { revoked: [peer.deviceId] } })],
    ],
  ),
  flow(
    'a device that was offline catches up one epoch at a time',
    [19],
    'each wrap chains to the digest of the epoch before',
    {
      ...flowBase(relayAt(3, { '2': wrapOf(r2plain), '3': wrapOf(r3) }, [])),
      seeds: { [owner.deviceId]: 'owner' },
    },
    [[refresh('epoch', 'key'), ok({ epoch: 3, key: hex(r3.key) })]],
  ),
  flow(
    'the previous epoch key is deleted from the store once the new one is installed',
    [18, 19],
    'only the current epoch key is kept, also after a restart',
    flowBase(relayAt(2, { '2': wrapOf(r2plain) })),
    [
      [{ op: 'report', report: ['keyNames'] }, ok({ keyNames: ['vault.key.1'] })],
      [refresh('epoch', 'keyNames'), ok({ epoch: 2, keyNames: ['vault.key.2'] })],
      [{ op: 'restart' }, ok()],
      [{ op: 'report', report: ['epoch', 'keyNames'] }, ok({ epoch: 2, keyNames: ['vault.key.2'] })],
    ],
  ),
  flow(
    'nothing happens when the relay is at the epoch the device holds',
    [19],
    'no wrap is asked for',
    flowBase(relayAt(1, {})),
    [[refresh('epoch', 'missedRotation'), ok({ epoch: 1, missedRotation: false })]],
  ),
]);

const attack = (
  name: string,
  description: string,
  wrap: Json,
  expectErr: string,
  extra: Record<string, Json>[] = [],
  req = [19],
): Case =>
  flow(name, req, description, flowBase(relayAt(2, { '2': wrap }, extra)), [
    [refresh('epoch', 'key', 'chainRevoked'), err(expectErr, unchangedKey)],
  ]);

const w2 = wrapOf(r2plain) as Record<string, Json>;
const flipB64 = (s: string): string => s.slice(0, 10) + (s[10] === 'A' ? 'B' : 'A') + s.slice(11);

put('scenarios/vault/hostile.json', [
  attack(
    'a wrap that skips an epoch (the relay answers epoch 3 when 2 was asked)',
    'only epoch = current + 1',
    wrapOf(r3),
    'unattested',
  ),
  attack(
    'a signer that is not an owner',
    'the signer must be a trusted owner by signed role',
    wrapOf(rot({ signer: me })),
    'unattested',
  ),
  attack(
    'a signer the device does not trust at all',
    'a stranger cannot sign a rotation',
    wrapOf(rot({ signer: stranger })),
    'unattested',
  ),
  attack(
    'a forked chain: prev is not the stored digest',
    'chain.prev must equal the digest of the epoch held',
    wrapOf(rot({ prev: fill(9) })),
    'unattested',
  ),
  attack(
    'a rotation that revokes its own signer',
    'not the device the rotation revokes',
    wrapOf(rot({ revoked: owner.deviceId })),
    'unattested',
  ),
  attack(
    'a signer listed in the chain revokedSet',
    'not in the chain revoked set',
    wrapOf(rot({ revoked: peer.deviceId, revokedSet: [owner.deviceId] })),
    'unattested',
  ),
  attack(
    'a revokedSet that hides the revoked id',
    'revoked must be in revokedSet',
    {
      ...(wrapOf(r2) as Record<string, Json>),
      chain: { prev: (wrapOf(r2) as { chain: { prev: string } }).chain.prev, revokedSet: [] },
    },
    'unattested',
  ),
  attack(
    'a revokedSet with a non-canonical id',
    'every id is canonical or the wrap is refused',
    {
      ...(wrapOf(r2) as Record<string, Json>),
      chain: {
        prev: (wrapOf(r2) as { chain: { prev: string } }).chain.prev,
        revokedSet: [peer.deviceId, 'NOT-AN-ID'],
      },
    },
    'unattested',
  ),
  attack(
    'a tampered wrap',
    'the attestation covers SHA-256 of the wrap',
    { ...w2, wrap: flipB64(String(w2['wrap'])) },
    'unattested',
  ),
  attack(
    'a tampered signature',
    'the signature must verify',
    { ...w2, sig: flipB64(String(w2['sig'])) },
    'unattested',
  ),
  attack('a missing signature', 'unsigned wraps are never installed', { ...w2, sig: null }, 'unattested'),
  attack('a missing signer', 'unsigned wraps are never installed', { ...w2, signer: null }, 'unattested'),
  attack(
    'a missing chain',
    'the chain digest is part of the attestation',
    { epoch: 2, wrap: w2['wrap'] ?? '', signer: owner.deviceId, sig: w2['sig'] ?? '' },
    'unattested',
  ),
  attack(
    'a wrap sealed for another recipient',
    'only this device can open it',
    {
      ...w2,
      wrap: base64urlEncode(
        Buffer.from(sealWrap(r2plain.key, peer.kxPub, peer.deviceIdBytes, 2, RELAY_BYTES)),
      ),
    },
    'unattested',
  ),
  flow(
    'a signer whose listed keys do not hash to its id',
    [2, 19],
    'the relay cannot swap in its own key under the owner id',
    flowBase({
      devices: devAt(2, { ...ownerRec, kxPub: base64urlEncode(evil.kxPub) }, agentRecord),
      wraps: { '2': wrapOf(r2plain) },
    }),
    [[refresh('epoch', 'key', 'chainRevoked'), err('unattested', unchangedKey)]],
  ),
  flow(
    'a signer already in chainRevoked',
    [19, 21],
    'a revoked owner cannot sign once more',
    flowBase(relayAt(2, { '2': wrapOf(r2plain) })),
    [
      [{ op: 'markRevoked', ids: [owner.deviceId] }, ok()],
      [refresh('epoch'), err('unattested', { epoch: 1 })],
    ],
  ),
  flow(
    'a relay with no wrap for this device marks the rotation missed',
    [19],
    'the device must be paired again',
    flowBase(relayAt(2, {})),
    [[refresh('epoch', 'missedRotation'), err('api:not_found', { epoch: 1, missedRotation: true })]],
  ),
  flow(
    'the revoked set and its subtree are in chainRevoked and persisted with the key installed',
    [19, 21],
    'a device trusted only through a revoked owner goes with it',
    {
      ...flowBase(
        relayAt(2, { '2': wrapOf(rot({ revoked: peer.deviceId })) }, [
          adm(owner, peer, 'mac', 'owner').record,
          adm(peer, evil, 'agent-vm', 'agent', [peer.deviceId]).record,
        ]),
      ),
    },
    [
      [refresh('epoch', 'chainRevoked'), ok({ epoch: 2, chainRevoked: ids(peer, evil) })],
      [
        { op: 'report', report: ['trustRecord', 'trusted'] },
        ok({ trustRecord: { revoked: ids(peer, evil) } }),
      ],
    ],
  ),
  // The cases below are signed by the trusted owner and valid on every other count, so that exactly one check refuses each of them.
  attack(
    'a validly signed wrap for epoch 3 answered to the request for epoch 2',
    'the wrap must be for exactly the next epoch, whatever its signature says',
    isolated(() => wrapOf(rot({ epoch: 2 }))),
    'unattested',
  ),
  attack(
    'a wrap whose chain.prev lies although the signature is valid for the real chain',
    'chain.prev must equal the stored digest on its own, not only through the signature',
    { ...w2, chain: { prev: base64urlEncode(fill(9)), revokedSet: [] } },
    'unattested',
  ),
  isolated(() => {
    const chainPrev = genesisDigest(RELAY_BYTES);
    const key = fill(7);
    const wrap = sealWrap(key, me.kxPub, me.deviceIdBytes, 2, RELAY_BYTES);
    const digest = chainDigest(RELAY_BYTES, 2, chainPrev, peer.deviceId, []);
    return attack(
      'a validly signed wrap that revokes an id its revokedSet does not list',
      'revoked must be in revokedSet on its own',
      {
        epoch: 2,
        wrap: base64urlEncode(wrap),
        signer: owner.deviceId,
        sig: signAttestation(owner, RELAY_BYTES, 2, me.deviceIdBytes, digest, wrap),
        revoked: peer.deviceId,
        chain: { prev: base64urlEncode(chainPrev), revokedSet: [] },
      },
      'unattested',
    );
  }),
  flow(
    'a rotation whose key cannot be stored still leaves its revoked set merged and persisted',
    [19, 21],
    'the revoked set is merged and written before the key is installed, so a failed install cannot lose a revocation',
    flowBase(relayAt(2, { '2': wrapOf(r2) }), { failWrites: ['vault.key.2'] }),
    [
      [
        refresh('epoch', 'key', 'chainRevoked', 'keyNames'),
        err('storeFailure', {
          epoch: 1,
          key: hex(VAULT_KEY),
          chainRevoked: [peer.deviceId],
          keyNames: ['vault.key.1'],
        }),
      ],
      [{ op: 'restart' }, ok()],
      [
        { op: 'report', report: ['epoch', 'chainRevoked', 'trustRecord'] },
        ok({ epoch: 1, chainRevoked: [peer.deviceId], trustRecord: { revoked: [peer.deviceId] } }),
      ],
    ],
  ),
]);

// MARK: views, handoffs, events

const VIEW_OFFSET = (ms: number): Json => ({ clockOffsetMs: ms });
const accepted = (n: number): Json => ok({ accepted: true, n });
const evt = (o: Parameters<typeof sealObject>[3] = {}, id = 'ev1', signer = owner): string =>
  Buffer.from(sealObject(signer, ObjectType.event, id, o), 'hex').toString('base64url');
const evPayload = (targets: string[], n = 1): Json => ({ event: { n }, targets });
const OTHER_KEY = fill(6);

put('scenarios/session/views.json', [
  flow(
    'a view from the current holder is accepted once; the same envelope again is stale',
    [7, 9, 10, 11],
    'a replay of the newest view is refused',
    flowBase(),
    [
      [acceptView(view()), accepted(1)],
      [acceptView(view()), err('staleSequence')],
      [acceptView(view({ seq: 2, n: 2 })), accepted(2)],
      [acceptView(view({ seq: 1, n: 9 })), err('staleSequence')],
    ],
  ),
  flow(
    'a view from a trusted device that is not the holder is refused, and so is one with no holder',
    [10],
    'only the device the relay names as holder, and only if trusted',
    flowBase(),
    [
      [acceptView(view(), { holder: peer.deviceId }), err('notHolder')],
      [acceptView(view(), { holder: null }), err('notHolder')],
    ],
  ),
  flow(
    'a view signed by a device that is not trusted is refused even when the relay names it as holder',
    [10, 20],
    'trust comes from the chain, not from the relay',
    flowBase(),
    [[acceptView(view({}, stranger), { holder: stranger.deviceId }), err('untrustedSender')]],
  ),
  flow(
    'a view sealed under another vault epoch is refused, older and newer',
    [9],
    'only the epoch the device holds',
    flowBase(),
    [
      [acceptView(view({ vaultEpoch: 2 })), err('unknownVaultEpoch')],
      [acceptView(view({ vaultEpoch: 0 })), err('unknownVaultEpoch')],
    ],
  ),
  flow(
    'a view sealed under another key does not authenticate',
    [8],
    'the relay cannot forge a view',
    flowBase(),
    [[acceptView(view({ key: OTHER_KEY })), err('authentication')]],
  ),
  flow(
    'a view moved under another object id does not authenticate',
    [8],
    'the object id is in the AAD',
    flowBase(),
    [[acceptView(sealObject(owner, ObjectType.view, 'handoff/b1')), err('authentication')]],
  ),
  flow(
    'a handoff envelope offered as a view is refused',
    [8],
    'the type is checked against the one expected',
    flowBase(),
    [[acceptView(sealObject(owner, ObjectType.handoff, 'view')), err('wrongType')]],
  ),
  flow(
    'a view sealed more than 120 s ahead is refused, 119 s ahead is accepted',
    [7],
    'relay offset 0',
    flowBase(),
    [
      [acceptView(view({ createdAt: NOW + 121_000 })), err('futureDated')],
      [acceptView(view({ createdAt: NOW + 119_000, seq: 3 })), accepted(1)],
    ],
  ),
  flow('a view sealed before 2020 is refused', [7], 'implausible time', flowBase(), [
    [acceptView(view({ createdAt: 1_000_000 })), err('futureDated')],
  ]),
  flow(
    'the relay clock offset moves the limit by at most 60 s however large it claims to be',
    [7],
    'offset 10 minutes counts as 60 s',
    flowBase(VIEW_OFFSET(600_000)),
    [
      [acceptView(view({ createdAt: NOW + 181_000 })), err('futureDated')],
      [acceptView(view({ createdAt: NOW + 179_000, seq: 2 })), accepted(1)],
    ],
  ),
  flow(
    'a view sealed more than a year ahead is refused whatever the offset says',
    [7],
    'far future bound',
    flowBase(VIEW_OFFSET(600_000)),
    [[acceptView(view({ createdAt: NOW + 366 * DAY })), err('futureDated')]],
  ),
  flow('a truncated envelope is malformed', [8], 'header is 96 bytes', flowBase(), [
    [acceptView(view().slice(0, 100)), err('malformed')],
  ]),
  flow(
    'sealedTime credits only a current-epoch view from the holder',
    [7, 10],
    'null otherwise',
    flowBase(),
    [
      [{ op: 'sealedTime', data: view(), holder: owner.deviceId }, ok({ sealedTime: NOW })],
      [{ op: 'sealedTime', data: view(), holder: peer.deviceId }, ok({ sealedTime: null })],
      [{ op: 'sealedTime', data: view({ vaultEpoch: 2 }), holder: owner.deviceId }, ok({ sealedTime: null })],
      [{ op: 'sealedTime', data: view({}, stranger), holder: stranger.deviceId }, ok({ sealedTime: null })],
      [{ op: 'sealedTime', data: view().slice(0, 40), holder: owner.deviceId }, ok({ sealedTime: null })],
    ],
  ),
  flow(
    'sealedTime refuses an envelope whose tag does not verify',
    [7, 8],
    'a fresh session opens the whole envelope',
    flowBase(),
    [
      [
        { op: 'sealedTime', data: view({ key: OTHER_KEY }), holder: owner.deviceId },
        ok({ sealedTime: null }),
      ],
    ],
  ),
  flow('sealedTime is never newer than the last view applied', [7], 'the older createdAt wins', flowBase(), [
    [acceptView(view({ createdAt: NOW - 5_000 })), accepted(1)],
    [
      { op: 'sealedTime', data: view({ createdAt: NOW, seq: 2 }), holder: owner.deviceId },
      ok({ sealedTime: NOW - 5_000 }),
    ],
  ]),
]);

const hrel = (blobs: Record<string, string>): Json => ({ handoffs: blobs });
const dl = (blobId: string, leaseEpoch: number, extra: Record<string, Json> = {}): Record<string, Json> => ({
  op: 'downloadHandoff',
  blobId,
  leaseEpoch,
  ...extra,
});
const state = (n: number): Json => ok({ result: 'state', n });
const unreadable = ok({ result: 'unreadable' });

put('scenarios/session/handoff.json', [
  flow(
    'a handoff from a trusted device reads back',
    [14, 10],
    'ownLeaseEpoch equal to the header epoch is enough',
    flowBase(hrel({ b1: handoff('b1', { leaseEpoch: 3 }) })),
    [[dl('b1', 3, { expectedSender: owner.deviceId, ownLeaseEpoch: 3 }), state(1)]],
  ),
  flow(
    'a handoff above the lease epoch this device was granted is unreadable',
    [14],
    'a successor cannot be handed state from the future',
    flowBase(hrel({ b1: handoff('b1', { leaseEpoch: 7 }) })),
    [
      [dl('b1', 7, { ownLeaseEpoch: 6 }), unreadable],
      [dl('b1', 7, { ownLeaseEpoch: 7 }), state(1)],
    ],
  ),
  flow(
    'the lease epoch the relay announced must be the one in the header',
    [14],
    'a relay swapping an older handoff in is caught',
    flowBase(hrel({ b1: handoff('b1', { leaseEpoch: 7 }) })),
    [[dl('b1', 8, { ownLeaseEpoch: 99 }), unreadable]],
  ),
  flow(
    'an unexpected sender, then a repeat of the same handoff',
    [10, 11],
    'a replay is refused',
    flowBase(hrel({ b1: handoff('b1', { leaseEpoch: 2 }) })),
    [
      [dl('b1', 2, { expectedSender: peer.deviceId }), unreadable],
      [dl('b1', 2, { expectedSender: owner.deviceId }), state(1)],
      [dl('b1', 2, { expectedSender: owner.deviceId }), unreadable],
    ],
  ),
  flow(
    'an older handoff is refused once a newer one was read',
    [11],
    'per (type, sender) monotonic marks',
    flowBase(
      hrel({ b1: handoff('b1', { leaseEpoch: 5, seq: 1 }), b2: handoff('b2', { leaseEpoch: 4, seq: 9 }) }),
    ),
    [
      [dl('b1', 5), state(1)],
      [dl('b2', 4), unreadable],
    ],
  ),
  flow(
    'a handoff sealed under another vault epoch is unreadable',
    [9],
    'only the current epoch',
    flowBase(
      hrel({
        b1: handoff('b1', { leaseEpoch: 2, vaultEpoch: 2 }),
        b0: handoff('b0', { leaseEpoch: 2, vaultEpoch: 0 }),
      }),
    ),
    [
      [dl('b1', 2), unreadable],
      [dl('b0', 2), unreadable],
    ],
  ),
  flow(
    'a handoff from a device that is not trusted is unreadable',
    [10],
    'sender must be trusted',
    flowBase(hrel({ b1: handoff('b1', { leaseEpoch: 2 }, stranger) })),
    [[dl('b1', 2), unreadable]],
  ),
  flow(
    'a handoff moved under another blob id is unreadable',
    [8],
    'the blob id is in the AAD',
    flowBase(hrel({ b2: handoff('b1', { leaseEpoch: 2 }) })),
    [[dl('b2', 2), unreadable]],
  ),
  flow(
    'a handoff sealed under another key is unreadable',
    [8],
    'authentication fails',
    flowBase(hrel({ b1: handoff('b1', { leaseEpoch: 2, key: OTHER_KEY }) })),
    [[dl('b1', 2), unreadable]],
  ),
  flow(
    'a view envelope offered as a handoff is unreadable',
    [8],
    'the type must be a handoff',
    flowBase(hrel({ b1: sealObject(owner, ObjectType.view, 'handoff/b1', { leaseEpoch: 2 }) })),
    [[dl('b1', 2), unreadable]],
  ),
  flow(
    'a payload with a newer schema is unsupportedSchema and a failed fetch is unreadable',
    [8],
    'a cold start, never a misread',
    flowBase(hrel({ b1: handoff('b1', { leaseEpoch: 2, raw: '{"schema":2,"body":{}}' }) })),
    [
      [dl('b1', 2), ok({ result: 'unsupportedSchema' })],
      [dl('missing', 2), unreadable],
    ],
  ),
  flow(
    'a handoff counter above 2^40 is unreadable',
    [12],
    'ceiling',
    flowBase(hrel({ b1: handoff('b1', { leaseEpoch: 2, seq: MAXC + 1 }) })),
    [[dl('b1', 2), unreadable]],
  ),
]);

const open = (id: string, envelope: string): Record<string, Json> => ({ op: 'openEvent', id, envelope });
put('scenarios/session/events.json', [
  flow(
    'an event whose sealed audience excludes this device is refused, an empty audience or one that includes it is accepted',
    [17],
    'the audience is sealed with the event',
    flowBase(),
    [
      [open('ev1', evt({ payload: evPayload([peer.deviceId]) })), err('notTarget')],
      [open('ev2', evt({ payload: evPayload([]), seq: 2 }, 'ev2')), ok({ accepted: true, n: 1 })],
      [
        open('ev3', evt({ payload: evPayload([me.deviceId, peer.deviceId]), seq: 3 }, 'ev3')),
        ok({ accepted: true, n: 1 }),
      ],
    ],
  ),
  flow(
    'an event redirected under another event id does not authenticate',
    [17, 8],
    'the id is in the AAD',
    flowBase(),
    [[open('other', evt({ payload: evPayload([]) })), err('authentication')]],
  ),
  flow(
    'an event from a device that is not trusted is refused',
    [17, 10],
    'any trusted sender is enough, no more',
    flowBase(),
    [[open('ev1', evt({ payload: evPayload([]) }, 'ev1', stranger)), err('untrustedSender')]],
  ),
  flow('an event that is not valid base64url is malformed', [17, 1], 'strict decoding', flowBase(), [
    [open('ev1', '***'), err('malformed')],
  ]),
  flow('an event sealed under another vault epoch is refused', [17, 9], 'current epoch only', flowBase(), [
    [open('ev1', evt({ payload: evPayload([]), vaultEpoch: 2 })), err('unknownVaultEpoch')],
  ]),
  flow(
    'events carry no counter ordering: an older seq from the same sender is accepted',
    [17, 11],
    'the engine dedupes by event id; only views and handoffs are ordered',
    flowBase(),
    [
      [open('ev1', evt({ payload: evPayload([]), seq: 5 })), ok({ accepted: true, n: 1 })],
      [open('ev2', evt({ payload: evPayload([]), seq: 4 }, 'ev2')), ok({ accepted: true, n: 1 })],
    ],
  ),
]);

// shared preferences (type 6): the order every owner device agrees on, across senders
const prefsEnv = (
  signer: DeviceIdentity,
  stamp: { prefsRev?: number; writtenAt?: number },
  seq = 1,
  n = 1,
  o: { objectId?: string; raw?: string; vaultEpoch?: number; key?: Uint8Array } = {},
): string =>
  Buffer.from(
    sealObject(signer, ObjectType.sharedPrefs, o.objectId ?? 'sharedPrefs', {
      seq,
      ...(o.vaultEpoch === undefined ? {} : { vaultEpoch: o.vaultEpoch }),
      ...(o.key === undefined ? {} : { key: o.key }),
      ...(o.raw === undefined ? { payload: { n, ...stamp } } : { raw: o.raw }),
    }),
    'hex',
  ).toString('base64url');
const openPrefs = (envelope: string): Record<string, Json> => ({ op: 'openStampedPrefs', envelope });
const twoOwners = (): Record<string, Json> => ({
  seeds: { [owner.deviceId]: 'owner', [peer.deviceId]: 'owner' },
});
const [lowSender, highSender] = owner.deviceId < peer.deviceId ? [owner, peer] : [peer, owner];
const prefsOk = (n: number, rev: number, sender: DeviceIdentity): Json =>
  ok({ result: 'ok', n, rev, epoch: 1, sender: sender.deviceId });
const prefsOld = (n: number, rev: number, sender: DeviceIdentity): Json =>
  ok({ result: 'notNewer', n, rev, epoch: 1, sender: sender.deviceId });

put('scenarios/session/shared-prefs.json', [
  flow(
    'the first stamped copy is taken and remembered',
    [9, 10],
    "the stamp is sealed in the body: revision, the writer's time, and the sender is the envelope's",
    flowBase({}, twoOwners()),
    [[openPrefs(prefsEnv(owner, { prefsRev: 1, writtenAt: 100 })), prefsOk(1, 1, owner)]],
  ),
  flow(
    'an older envelope of another owner is not taken back, with whatever relay version it comes',
    [9, 10, 11],
    "freshness is the sealed stamp across senders; the per-sender counter alone would let A's old copy overwrite B's newer one",
    flowBase({}, twoOwners()),
    [
      [openPrefs(prefsEnv(owner, { prefsRev: 1, writtenAt: 100 }, 1, 1)), prefsOk(1, 1, owner)],
      [openPrefs(prefsEnv(peer, { prefsRev: 2, writtenAt: 200 }, 1, 2)), prefsOk(2, 2, peer)],
      [openPrefs(prefsEnv(owner, { prefsRev: 1, writtenAt: 100 }, 1, 1)), prefsOld(1, 2, peer)],
      [openPrefs(prefsEnv(owner, { prefsRev: 1, writtenAt: 300 }, 5, 3)), prefsOld(3, 2, peer)],
      [openPrefs(prefsEnv(owner, { prefsRev: 3, writtenAt: 400 }, 6, 4)), prefsOk(4, 3, owner)],
    ],
  ),
  flow(
    "the same revision is settled by the writer's time, so every device reaches the same conclusion",
    [9, 10, 11],
    'later time wins; an earlier one afterwards changes nothing',
    flowBase({}, twoOwners()),
    [
      [openPrefs(prefsEnv(owner, { prefsRev: 4, writtenAt: 100 }, 1, 1)), prefsOk(1, 4, owner)],
      [openPrefs(prefsEnv(peer, { prefsRev: 4, writtenAt: 200 }, 1, 2)), prefsOk(2, 4, peer)],
      [openPrefs(prefsEnv(owner, { prefsRev: 4, writtenAt: 150 }, 2, 3)), prefsOld(3, 4, peer)],
    ],
  ),
  flow(
    'the same revision and time is settled by the sender id',
    [9, 10, 11],
    'the larger sender id wins, whichever arrives first',
    flowBase({}, twoOwners()),
    [
      [openPrefs(prefsEnv(lowSender, { prefsRev: 5, writtenAt: 100 }, 1, 1)), prefsOk(1, 5, lowSender)],
      [openPrefs(prefsEnv(highSender, { prefsRev: 5, writtenAt: 100 }, 1, 2)), prefsOk(2, 5, highSender)],
      [openPrefs(prefsEnv(lowSender, { prefsRev: 5, writtenAt: 100 }, 2, 3)), prefsOld(3, 5, highSender)],
    ],
  ),
  flow(
    'the newest stamp survives a restart: an older revision stays refused and a newer one is taken',
    [9, 12, 13],
    'the accepted stamp is persisted',
    flowBase({}, twoOwners()),
    [
      [openPrefs(prefsEnv(owner, { prefsRev: 7, writtenAt: 100 }, 1, 1)), prefsOk(1, 7, owner)],
      [{ op: 'restart' }, ok()],
      [openPrefs(prefsEnv(peer, { prefsRev: 6, writtenAt: 900 }, 1, 2)), prefsOld(2, 7, owner)],
      [openPrefs(prefsEnv(peer, { prefsRev: 8, writtenAt: 50 }, 2, 3)), prefsOk(3, 8, peer)],
    ],
  ),
  flow(
    'a copy without a usable stamp is refused and nothing is remembered',
    [9, 10],
    'revision 1...2^53-1 and a time in 0...2^53-1, both whole numbers',
    flowBase({}, twoOwners()),
    [
      [openPrefs(prefsEnv(owner, {}, 1)), ok({ result: 'rejected', rev: null })],
      [openPrefs(prefsEnv(owner, { prefsRev: 0, writtenAt: 1 }, 2)), ok({ result: 'rejected', rev: null })],
      [openPrefs(prefsEnv(owner, { prefsRev: 1, writtenAt: -1 }, 3)), ok({ result: 'rejected', rev: null })],
      [
        openPrefs(
          prefsEnv(owner, {}, 4, 1, {
            raw: '{"schema":1,"body":{"n":1,"prefsRev":9007199254740992,"writtenAt":1}}',
          }),
        ),
        ok({ result: 'rejected', rev: null }),
      ],
      [
        openPrefs(
          prefsEnv(owner, {}, 5, 1, { raw: '{"schema":1,"body":{"n":1,"prefsRev":1.5,"writtenAt":1}}' }),
        ),
        ok({ result: 'rejected', rev: null }),
      ],
      [
        openPrefs(
          prefsEnv(owner, {}, 6, 1, {
            raw: '{"schema":1,"body":{"n":1,"prefsRev":1,"writtenAt":9007199254740992}}',
          }),
        ),
        ok({ result: 'rejected', rev: null }),
      ],
      [openPrefs(prefsEnv(owner, { prefsRev: 1, writtenAt: 0 }, 7)), prefsOk(1, 1, owner)],
    ],
  ),
  flow(
    'a write time more than a day ahead of the clock is refused',
    [7, 10],
    'the stamp time follows the same skew rule as the envelope counter',
    flowBase({}, twoOwners()),
    [
      [
        openPrefs(prefsEnv(owner, { prefsRev: 1, writtenAt: NOW + 2 * DAY }, 1)),
        ok({ result: 'rejected', rev: null }),
      ],
      [openPrefs(prefsEnv(owner, { prefsRev: 1, writtenAt: NOW + DAY - 1000 }, 2)), prefsOk(1, 1, owner)],
    ],
  ),
  flow(
    'a device that was offline takes the newest copy however many writes it missed',
    [9, 10],
    'owners are trusted: no revision jump is refused',
    flowBase({}, twoOwners()),
    [
      [openPrefs(prefsEnv(owner, { prefsRev: 1, writtenAt: 100 }, 1, 1)), prefsOk(1, 1, owner)],
      [openPrefs(prefsEnv(peer, { prefsRev: 11, writtenAt: 200 }, 1, 2)), prefsOk(2, 11, peer)],
      [
        openPrefs(prefsEnv(owner, { prefsRev: 5_000_000, writtenAt: 300 }, 2, 3)),
        prefsOk(3, 5_000_000, owner),
      ],
    ],
  ),
  flow(
    'a write time more than a day ahead of the clock is rejected',
    [7, 10],
    'the stamp time follows the same skew rule as the envelope counter',
    flowBase({}, twoOwners()),
    [
      [
        openPrefs(prefsEnv(owner, { prefsRev: 1, writtenAt: NOW + 2 * DAY }, 1)),
        ok({ result: 'rejected', rev: null }),
      ],
      [openPrefs(prefsEnv(owner, { prefsRev: 1, writtenAt: NOW + DAY - 1000 }, 2)), prefsOk(1, 1, owner)],
    ],
  ),
  flow(
    'the same counter again is a replay when no stamp is known',
    [9, 11],
    'a counter already seen, with nothing recorded about the stamp, is not accepted a second time',
    flowBase({}, twoOwners()),
    [
      [notOlder(6, { seq: 7 }), ok()],
      [openPrefs(prefsEnv(owner, { prefsRev: 1, writtenAt: 100 }, 7)), ok({ result: 'rejected', rev: null })],
      [openPrefs(prefsEnv(owner, { prefsRev: 1, writtenAt: 100 }, 8)), prefsOk(1, 1, owner)],
    ],
  ),
  flow(
    'after a rotation a copy of the new epoch wins from revision 1, and the old epoch is not read at all',
    [9, 18, 19],
    'the order starts with the epoch (revocation brings a rotation), so the accepted stamp is never cleared and never blocks',
    flowBase(relayAt(2, { '2': wrapOf(r2plain) }), twoOwners()),
    [
      [openPrefs(prefsEnv(owner, { prefsRev: 900, writtenAt: 100 }, 1, 1)), prefsOk(1, 900, owner)],
      [refresh('epoch', 'key'), ok({ epoch: 2, key: hex(r2plain.key) })],
      [
        openPrefs(prefsEnv(owner, { prefsRev: 900, writtenAt: 100 }, 2, 2)),
        ok({ result: 'unreadable', rev: 900, epoch: 1 }),
      ],
      [
        openPrefs(prefsEnv(peer, { prefsRev: 1, writtenAt: 200 }, 1, 3, { vaultEpoch: 2, key: r2plain.key })),
        ok({ result: 'ok', n: 3, rev: 1, epoch: 2, sender: peer.deviceId }),
      ],
      [
        openPrefs(
          prefsEnv(owner, { prefsRev: 1, writtenAt: 100 }, 3, 4, { vaultEpoch: 2, key: r2plain.key }),
        ),
        ok({ result: 'notNewer', rev: 1, epoch: 2, sender: peer.deviceId }),
      ],
    ],
  ),
  flow(
    'a stamped copy from a device that is not a trusted owner, or sealed for another object, is refused',
    [9, 10],
    'the stamp does not replace the sender and object checks',
    flowBase({}, twoOwners()),
    [
      [openPrefs(prefsEnv(stranger, { prefsRev: 9, writtenAt: 1 })), ok({ result: 'unreadable', rev: null })],
      [
        openPrefs(prefsEnv(owner, { prefsRev: 9, writtenAt: 1 }, 1, 1, { objectId: 'view' })),
        ok({ result: 'unreadable', rev: null }),
      ],
    ],
  ),
]);

put('scenarios/vault/keyring.json', [
  flow(
    'the keyring holds one key, for the current epoch only, and survives a restart',
    [18],
    'epoch, key, chain digest and issuer are persisted together',
    flowBase(),
    [
      [
        { op: 'report', report: ['epoch', 'key', 'digest', 'issuer'] },
        ok({
          epoch: 1,
          key: hex(VAULT_KEY),
          digest: hex(genesisDigest(RELAY_BYTES)),
          issuer: owner.deviceId,
        }),
      ],
      [{ op: 'restart' }, ok()],
      [
        { op: 'report', report: ['epoch', 'key', 'digest', 'issuer'] },
        ok({
          epoch: 1,
          key: hex(VAULT_KEY),
          digest: hex(genesisDigest(RELAY_BYTES)),
          issuer: owner.deviceId,
        }),
      ],
    ],
  ),
  flow(
    'after a rotation the old epoch is refused and the new one accepted, also after a restart',
    [18, 9],
    'the previous key is not kept',
    flowBase(relayAt(2, { '2': wrapOf(r2plain) })),
    [
      [acceptView(view()), accepted(1)],
      [refresh('epoch', 'key'), ok({ epoch: 2, key: hex(r2plain.key) })],
      [acceptView(view({ seq: 2 })), err('unknownVaultEpoch')],
      [acceptView(view({ seq: 2, vaultEpoch: 2, key: r2plain.key })), accepted(1)],
      [{ op: 'restart' }, ok()],
      [
        { op: 'report', report: ['epoch', 'key', 'digest', 'issuer'] },
        ok({ epoch: 2, key: hex(r2plain.key), digest: hex(r2plain.digest), issuer: owner.deviceId }),
      ],
      [acceptView(view({ seq: 3 })), err('unknownVaultEpoch')],
    ],
  ),
]);

// MARK: lease

const FREE = { lease: { state: 'FREE', epoch: 1 }, offer: false, demand: { viewers: 0, waits: 0 } };
const DEMAND = { viewers: 0, waits: 0 };
const leaseRelay = (o: { ttl?: number; acquire?: number; renewFails?: boolean } = {}): Json => ({
  status: FREE,
  acquire: { epoch: o.acquire ?? 5, ttlMs: o.ttl ?? 45_000 },
  renew:
    o.renewFails === true
      ? { error: 'unreachable' }
      : { ttlMs: o.ttl ?? 45_000, yield: false, demand: DEMAND },
});
const lcase = (
  name: string,
  requirements: number[],
  description: string,
  args: Record<string, Json>,
  pairs: readonly Pair[],
  only?: readonly string[],
): Case => ({
  name,
  requirements,
  description,
  ...(only === undefined ? {} : { only }),
  steps: [
    step(
      'lease.run',
      {
        kind: 'agent-vm',
        deviceId: me.deviceId,
        relay: leaseRelay(),
        ...args,
        steps: pairs.map((p) => p[0]),
      },
      { ok: true, results: pairs.map((p) => p[1]) },
    ),
  ],
});
const announce = (epoch: number): Record<string, Json> => ({
  op: 'handle',
  message: { kind: 'lease', lease: { state: 'HELD', holder: peer.deviceId, epoch } },
});
const known = (knownEpoch: number | null, refusals: number): Json => ({ knownEpoch, refusals });
const START: Record<string, Json> = { op: 'start' };
const TICK: Record<string, Json> = { op: 'tick' };
const advance = (ms: number): Record<string, Json> => ({ op: 'advance', ms });
const ANY: Json = {};

put('scenarios/lease/epoch.json', [
  lcase(
    'a lease epoch is accepted at most 1000 above the highest seen, 10,000 and 2^41 are refused',
    [15],
    'refused announcements are logged and change nothing',
    {},
    [
      [announce(10), known(10, 0)],
      [announce(1010), known(1010, 0)],
      [announce(2011), known(1010, 1)],
      [announce(11_010), known(1010, 2)],
      [announce(2 ** 41), known(1010, 3)],
    ],
  ),
  lcase('another 0.2 epochs are allowed for every elapsed second', [15], '10 s allow 2 more', {}, [
    [announce(10), known(10, 0)],
    [advance(10_000), ANY],
    [announce(1012), known(1012, 0)],
    [announce(2013), known(1012, 1)],
  ]),
  lcase(
    'after a restart the baseline is the epoch the receiver persisted',
    [15],
    'floor 500: 1600 is too far, 1500 is fine',
    { floor: 500 },
    [
      [announce(1600), known(null, 1)],
      [announce(1500), known(1500, 1)],
    ],
  ),
  lcase('an epoch above 2^40 is refused even as the first one seen', [15, 12], 'hard ceiling', {}, [
    [announce(MAXC + 1), known(null, 1)],
  ]),
  lcase(
    'a grant whose epoch is refused never makes this device holder',
    [15],
    'a follower stays a follower',
    { relay: leaseRelay({ acquire: 2 ** 41 }) },
    [
      [START, ANY],
      [TICK, ANY],
      [TICK, { state: 'follower', mayRequestGitHub: false }],
    ],
  ),
]);

// Resume is a TypeScript-only addition (the Swift client never restarts mid-lease): `only: ['ts']` keeps the Swift driver out of it.
const RESUME = (epoch: number, renewedAgoMs: number): Record<string, Json> => ({
  op: 'resume',
  epoch,
  renewedAgoMs,
});
const TS_ONLY = ['ts'];
put('scenarios/lease/resume.json', [
  lcase(
    'a resumed lease may not touch GitHub until a renewal succeeds, then it may',
    [15, 16],
    'the snapshot is not believed on its own',
    {},
    [
      [START, ANY],
      [TICK, ANY],
      [RESUME(5, 10_000), { resumed: true, state: 'holder', leaseEpoch: 5, mayRequestGitHub: false }],
      [TICK, { state: 'holder', mayRequestGitHub: true }],
    ],
    TS_ONLY,
  ),
  lcase(
    'a resumed lease whose first renewal cannot reach the relay is dropped at once',
    [15, 16],
    'unreachable is not confirmation',
    { relay: leaseRelay({ renewFails: true }) },
    [
      [START, ANY],
      [TICK, ANY],
      [RESUME(5, 10_000), { resumed: true, mayRequestGitHub: false }],
      [TICK, { state: 'follower', mayRequestGitHub: false, stops: ['lost'] }],
    ],
    TS_ONLY,
  ),
  lcase(
    'a resumed lease whose first renewal gets a server error is dropped at once',
    [15, 16],
    'a 5xx is not confirmation either',
    {},
    [
      [START, ANY],
      [TICK, ANY],
      [RESUME(5, 10_000), { resumed: true }],
      [{ op: 'script', relay: { renew: { error: 'internal', status: 503 } } }, ANY],
      [TICK, { state: 'follower', mayRequestGitHub: false, stops: ['lost'] }],
    ],
    TS_ONLY,
  ),
  lcase(
    'a lease whose self-fence deadline has passed is not resumed',
    [16],
    '28 s after the last renewal',
    {},
    [
      [START, ANY],
      [TICK, ANY],
      [RESUME(5, 28_000), { resumed: false, state: 'follower', mayRequestGitHub: false }],
    ],
    TS_ONLY,
  ),
  lcase(
    'a lease below the highest epoch this device persisted is not resumed',
    [12, 15],
    'a stale snapshot never takes an old epoch back',
    { floor: 10 },
    [
      [START, ANY],
      [TICK, ANY],
      [RESUME(5, 1_000), { resumed: false, mayRequestGitHub: false }],
    ],
    TS_ONLY,
  ),
]);

put('scenarios/lease/timing.json', [
  lcase(
    'a 10 minute TTL grant still fences after 28 s',
    [16],
    'TTL clamped to 45 s, minus the 15 s fence margin and 2 s guard',
    { relay: leaseRelay({ ttl: 600_000, renewFails: true }) },
    [
      [START, ANY],
      [TICK, ANY],
      [TICK, { state: 'holder', mayRequestGitHub: true }],
      [advance(27_999), { mayRequestGitHub: true }],
      [advance(1), { mayRequestGitHub: false }],
      [TICK, { mayRequestGitHub: false, stops: ['fenced'] }],
    ],
  ),
  lcase('a follower never requests GitHub', [16], 'only a holder may', {}, [
    [START, ANY],
    [TICK, { state: 'follower', mayRequestGitHub: false }],
  ]),
  lcase('a renew moves the deadline', [16], 'holder at 0 s, renew at 15 s, still allowed at 35 s', {}, [
    [START, ANY],
    [TICK, ANY],
    [TICK, { state: 'holder', mayRequestGitHub: true }],
    [advance(15_000), ANY],
    [TICK, { state: 'holder' }],
    [advance(20_000), { mayRequestGitHub: true }],
  ]),
  lcase(
    'without a renew the same 35 s are past the fence',
    [16],
    'contrast to the case above',
    { relay: leaseRelay({ renewFails: true }) },
    [
      [START, ANY],
      [TICK, ANY],
      [TICK, { state: 'holder', mayRequestGitHub: true }],
      [advance(35_000), { mayRequestGitHub: false }],
    ],
  ),
]);

// MARK: http

const clockSkew = (offset: number): Json => ({
  status: 401,
  bodyJson: { error: { code: 'clock_skew', message: 'x' } },
  errorServerTimeOffsetMs: offset,
});
const granted: Json = { status: 200, bodyJson: { epoch: 1, ttlMs: 45_000 } };
const hcase = (
  name: string,
  requirements: number[],
  description: string,
  args: Record<string, Json>,
  expect: Record<string, Json>,
): Case =>
  one(name, requirements, 'http.run', { identity: spec(3), marker: '', ...args }, { ok: true, ...expect });
const MARK = 'RELAY-SECRET-MARKER';

put('scenarios/http/client.json', [
  hcase(
    'one clock_skew answer is retried once with the corrected clock',
    [6],
    'the second request is signed with the relay time',
    { replies: [clockSkew(600_000), granted] },
    {
      callOk: true,
      requests: [{ method: 'POST', timestampDeltaSec: 0 }, { timestampDeltaSec: 600 }],
      clockOffsetSec: 600,
    },
  ),
  hcase(
    'a second clock_skew answer is not retried again',
    [6],
    'one retry only',
    { replies: [clockSkew(600_000), clockSkew(600_000)] },
    { callOk: false, errorKind: 'http', status: 401, code: 'clock_skew' },
  ),
  hcase(
    'a 401 with another code is not retried',
    [6],
    'only clock_skew',
    { replies: [{ status: 401, bodyJson: { error: { code: 'bad_signature', message: 'x' } } }, granted] },
    { callOk: false, code: 'bad_signature' },
  ),
  hcase(
    'a transport failure is unreachable and not retried',
    [6],
    'no retry',
    { replies: [{ transportError: true }, granted] },
    { callOk: false, errorKind: 'unreachable' },
  ),
  hcase(
    'the relay message is never shown, an unknown code reads as the generic sentence',
    [25],
    'only fixed local sentences',
    {
      replies: [{ status: 500, bodyJson: { error: { code: 'something_odd', message: MARK } } }],
      marker: MARK,
    },
    { callOk: false, status: 500, code: 'something_odd', sentenceGeneric: true, sentenceLeaksMarker: false },
  ),
  hcase(
    'a body that is not JSON never reaches the user',
    [25],
    'html from a proxy',
    { replies: [{ status: 502, body: `<html>${MARK}</html>` }], marker: MARK },
    { callOk: false, status: 502, sentenceLeaksMarker: false },
  ),
]);

// MARK: malicious relay (curated from the sets above, every one mapped to a requirement)

const find = (sub: string): Case => {
  const all = [...files.values()].flatMap((f) => f.cases).filter((c) => c.name.includes(sub));
  if (all.length !== 1) throw new Error(`pick "${sub}": ${all.length} matches`);
  return all[0] as Case;
};
put(
  'scenarios/malicious-relay/relay.json',
  [
    'a view from the current holder is accepted once',
    'a view signed by a device that is not trusted',
    'a view sealed under another key',
    'a view moved under another object id',
    'a view sealed more than 120 s ahead',
    'the relay clock offset moves the limit',
    'an unexpected sender, then a repeat',
    'the lease epoch the relay announced',
    'a handoff above the lease epoch',
    'an event redirected under another event id',
    'an event whose sealed audience excludes',
    'a lease epoch is accepted at most 1000 above',
    'a 10 minute TTL grant',
    'an agent cannot vouch for anyone',
    'the relay role claim is ignored',
    'listed keys that do not hash',
    'a device the relay flags is untrusted',
    'a wrap that skips an epoch',
    'a forked chain',
    'a revokedSet that hides the revoked id',
    'a tampered wrap',
    'the relay message is never shown',
    'a second clock_skew answer',
  ].map(find),
);

// MARK: malformed relay replies (a null reads as absent, anything that does not fit rejects the whole reply)

const meRec = adm(owner, me, 'mac', 'owner').record;
const badDevices = (name: string, description: string, record: Record<string, Json>): Case =>
  flow(name, [20, 25], description, obsBase(devices(ownerRec, record)), [
    [
      trustReport('trusted', 'owners'),
      err('unreachable', { trusted: idsO(owner), owners: [owner.deviceId] }),
    ],
  ]);
const wrapBad = (name: string, description: string, wrap: Json, error: string): Case =>
  flow(name, [19, 25], description, flowBase(relayAt(2, { '2': wrap })), [
    [refresh('epoch', 'key'), err(error, { epoch: 1, key: hex(VAULT_KEY) })],
  ]);
const nulled = (a: Admit, field: string): Admit => {
  const kept = Object.fromEntries(
    Object.entries(JSON.parse(JSON.stringify(a.approval)) as Record<string, Json>).filter(
      ([k]) => k !== field,
    ),
  );
  return {
    approval: { ...kept, [field]: null },
    sig: signApproval(kept as unknown as MutableApproval, owner),
  };
};

// Every endpoint, not only the ones that feed trust: a reply that does not fit is `unreachable`, never a crash.
function endpointShapeCases(): Case[] {
  const wrongShape: readonly (readonly [string, string, readonly string[]])[] = [
    ['info', 'GET /v1/info', ['null', '{}', '{"protocols":"x","initialized":true,"relayVersion":"v"}']],
    ['pairingResult', 'GET /v1/pairings/{id}/result', ['null', '{}', '{"approval":null}']],
    [
      'latestView',
      'GET /v1/blobs/view/latest',
      ['null', '{}', '{"leaseEpoch":1,"seq":1e300,"receivedAt":1,"viewEnv":"v"}'],
    ],
    ['createHandoff', 'POST /v1/blobs/handoff', ['null', '{}', '{"blobId":5}']],
    [
      'postEvents',
      'POST /v1/events',
      ['null', '{}', '{"cursor":"9e99"}', '{"cursor":1e300}', '{"cursor":1.5}'],
    ],
    [
      'events',
      'GET /v1/events',
      ['null', '{}', '{"events":null,"more":false}', '{"events":[null],"more":false}'],
    ],
    ['manifests', 'GET /v1/manifests', ['null', '{}', '{"manifests":null}', '{"manifests":[null]}']],
    ['postWait', 'POST /v1/waits', ['null', '{}', '{"cursor":"9e99"}', '{"cursor":1e300}', '{"cursor":1.5}']],
    ['waits', 'GET /v1/waits', ['null', '{}', '{"waits":null}', '{"waits":[null]}']],
    ['sharedPrefs', 'GET /v1/shared-prefs', ['null', '{"version":1.5,"prefsEnv":"e"}']],
  ];
  const rejected = wrongShape.flatMap(([call, route, bodies]) =>
    bodies.map((body) =>
      hcase(
        `${call} (${route}) answered with ${body} is unreachable`,
        [25],
        'the reply does not fit its shape',
        { call, replies: [{ status: 200, body }] },
        { callOk: false, errorKind: 'unreachable' },
      ),
    ),
  );
  const accepted: readonly (readonly [string, string])[] = [
    ['info', '{"protocols":[1],"initialized":false,"relayVersion":"v","relayId":null}'],
    ['postEvents', '{"cursor":7}'],
    ['events', '{"events":[],"more":false}'],
    ['manifests', '{"manifests":[]}'],
    ['waits', '{"waits":[]}'],
  ];
  return [
    ...rejected,
    ...accepted.map(([call, body]) =>
      hcase(
        `${call} answered with ${body} is accepted`,
        [25],
        'a null reads as absent',
        { call, replies: [{ status: 200, body }] },
        { callOk: true },
      ),
    ),
  ];
}

put('scenarios/malicious-relay/malformed.json', [
  flow(
    'a device record with approval and approvalSig null is an unapproved device, not an error',
    [20, 25],
    'the relay sends null for the setup device',
    obsBase(
      devices(ownerRec, { ...meRec, approval: null, approvalSig: null, approvedBy: null, leave: null }),
    ),
    [[trustReport('trusted', 'owners'), ok({ trusted: idsO(owner), owners: [owner.deviceId] })]],
  ),
  badDevices(
    'a device record without kxPub rejects the whole list',
    'required field missing',
    Object.fromEntries(Object.entries(meRec).filter(([k]) => k !== 'kxPub')),
  ),
  badDevices('a device record with a numeric deviceId rejects the whole list', 'wrong type', {
    ...meRec,
    deviceId: 5,
  }),
  badDevices('a device record with an unknown role rejects the whole list', 'unknown enum value', {
    ...meRec,
    role: 'root',
  }),
  badDevices('a device record with an unknown kind rejects the whole list', 'unknown enum value', {
    ...meRec,
    kind: 'toaster',
  }),
  badDevices('a non-integer score rejects the whole list', 'wrong number type', { ...meRec, score: 1.5 }),
  badDevices('a leave epoch beyond u32 rejects the whole list', 'u32 range', {
    ...meRec,
    leave: { vaultEpoch: 2 ** 32, timestamp: 1, sig: 'x' },
  }),
  flow(
    'a device list whose vaultEpoch is beyond u32 is rejected',
    [25],
    'u32 range',
    flowBase({ devices: { vaultEpoch: 2 ** 32, devices: [ownerRec] } }),
    [[{ op: 'updateTrust', report: ['trusted'] }, err('unreachable')]],
  ),
  flow(
    'a device list that is not a list is rejected',
    [25],
    'wrong type',
    flowBase({ devices: { vaultEpoch: 1, devices: 'x' } }),
    [[{ op: 'updateTrust', report: ['trusted'] }, err('unreachable')]],
  ),
  wrapBad('a wrap reply without its wrap is rejected', 'required field missing', { epoch: 2 }, 'unreachable'),
  wrapBad('a wrap reply with a numeric wrap is rejected', 'wrong type', { ...w2, wrap: 5 }, 'unreachable'),
  wrapBad(
    'a wrap reply with an epoch beyond u32 is rejected',
    'u32 range',
    { ...w2, epoch: 2 ** 32 },
    'unreachable',
  ),
  wrapBad(
    'a wrap reply with a chain whose prev is a number is rejected',
    'wrong type',
    { ...w2, chain: { prev: 5, revokedSet: [] } },
    'unreachable',
  ),
  wrapBad(
    'a wrap reply with null signer and sig reads as unsigned',
    'null is absent, an unsigned wrap is never installed',
    { ...w2, signer: null, sig: null },
    'unattested',
  ),
  lcase(
    'a lease grant without a TTL is rejected and makes nobody holder',
    [16, 25],
    'the TTL clamp never sees a missing number',
    { relay: { ...(leaseRelay() as Record<string, Json>), acquire: { epoch: 5 } } },
    [
      [START, ANY],
      [TICK, ANY],
      [TICK, { state: 'follower', mayRequestGitHub: false }],
    ],
  ),
  lcase(
    'a lease grant with a text TTL is rejected and makes nobody holder',
    [16, 25],
    'wrong type',
    { relay: { ...(leaseRelay() as Record<string, Json>), acquire: { epoch: 5, ttlMs: 'long' } } },
    [
      [START, ANY],
      [TICK, ANY],
      [TICK, { state: 'follower', mayRequestGitHub: false }],
    ],
  ),
  bad(
    'an approval with revokedDeviceIds null is refused for its missing revocation state',
    [23, 25],
    'pairing.verifyResult',
    resultArgs(baseLink, nulled(good, 'revokedDeviceIds')),
    'missingRevocationState',
  ),
  bad(
    'an approval with vaultDigest null is refused for its missing revocation state',
    [23, 25],
    'pairing.verifyResult',
    resultArgs(baseLink, nulled(good, 'vaultDigest')),
    'missingRevocationState',
  ),
  bad(
    'an approval whose vaultEpoch is a text is malformed',
    [23, 25],
    'pairing.verifyResult',
    resultArgs(baseLink, {
      ...good,
      approval: { ...(good.approval as Record<string, Json>), vaultEpoch: '1' },
    }),
    'malformed',
  ),
  ...endpointShapeCases(),
]);

// MARK: vectors/v1/live.json (requirement 27: the Live Activity card sealed for one phone's widget, relay DESIGN 7.5)
// Every expectation is computed with node:crypto (ChaCha20-Poly1305) and the documented byte layout, not with the code under test.

{
  const LIVE_REQ = [27];
  const lkey = Uint8Array.from({ length: 32 }, (_, i) => i);
  const lnonce = Uint8Array.from({ length: 12 }, (_, i) => 0xa0 + i);
  const lctx = { target: 'phonephonephonephonephone', collapseId: 'live-mo4x9z', stage: 'update' };
  const be16 = (n: number): Buffer => Buffer.from([n >> 8, n & 0xff]);
  const aadOf = (c: { target: string; collapseId: string; stage: string }): Buffer =>
    Buffer.concat([
      Buffer.from('wb-live-v2'),
      ...[c.target, c.collapseId, c.stage].map((f) =>
        Buffer.concat([be16(Buffer.byteLength(f)), Buffer.from(f)]),
      ),
    ]);
  const sealRef = (key: Uint8Array, nonce: Uint8Array, c: typeof lctx, plain: Buffer): string => {
    const cipher = createCipheriv('chacha20-poly1305', key, nonce, { authTagLength: 16 });
    cipher.setAAD(aadOf(c), { plaintextLength: plain.length });
    const ct = Buffer.concat([cipher.update(plain), cipher.final()]);
    return Buffer.concat([Buffer.from(nonce), ct, cipher.getAuthTag()]).toString('base64url');
  };
  const lplain = Buffer.from('{"sealedAt":1800000120000,"state":{"type":"live","v":2}}');
  const lw = sealRef(lkey, lnonce, lctx, lplain);
  const sealArgs = {
    key: hex(lkey),
    nonce: hex(lnonce),
    ...lctx,
    plaintext: lplain.toString('hex'),
  };
  const openArgs = (w: string, over: Record<string, Json> = {}): Record<string, Json> => ({
    key: hex(lkey),
    w,
    ...lctx,
    ...over,
  });
  const flipped = (at: number): string => {
    const raw = Buffer.from(lw, 'base64url');
    raw[at] = (raw[at] ?? 0) ^ 1;
    return raw.toString('base64url');
  };
  const refused = (name: string, args: Record<string, Json>): Case =>
    bad(`a live card ${name} does not open`, LIVE_REQ, 'live.open', args, 'authentication');
  put('vectors/v1/live.json', [
    one(
      'the authenticated data is the label then target, collapse id and stage, each behind a two byte length',
      LIVE_REQ,
      'live.aad',
      lctx,
      { ok: true, hex: aadOf(lctx).toString('hex') },
    ),
    one(
      'a field of the authenticated data is its UTF-8 bytes (a multi-byte collapse id)',
      LIVE_REQ,
      'live.aad',
      { ...lctx, collapseId: 'live-\u5b57' },
      { ok: true, hex: aadOf({ ...lctx, collapseId: 'live-\u5b57' }).toString('hex') },
    ),
    one('a card sealed with a fixed key and nonce', LIVE_REQ, 'live.seal', sealArgs, { ok: true, w: lw }),
    one('the sealed card opens to its plaintext', LIVE_REQ, 'live.open', openArgs(lw), {
      ok: true,
      plaintext: lplain.toString('hex'),
    }),
    one(
      'an empty plaintext seals to a nonce and a tag only',
      LIVE_REQ,
      'live.seal',
      { ...sealArgs, plaintext: '' },
      { ok: true, w: sealRef(lkey, lnonce, lctx, Buffer.alloc(0)) },
    ),
    ...(['start', 'end'] as const).map((stage) =>
      one(
        `a card sealed for the stage ${stage}`,
        LIVE_REQ,
        'live.seal',
        { ...sealArgs, stage },
        { ok: true, w: sealRef(lkey, lnonce, { ...lctx, stage }, lplain) },
      ),
    ),
    refused('for another phone', openArgs(lw, { target: 'otherotherotherotherother' })),
    refused('for another activity', openArgs(lw, { collapseId: 'live-mo4x9y' })),
    refused('sealed as an update opened as a start', openArgs(lw, { stage: 'start' })),
    refused('sealed as an update opened as an end', openArgs(lw, { stage: 'end' })),
    refused('under another key', openArgs(lw, { key: hex(fill(9)) })),
    refused('with a changed nonce', openArgs(flipped(0))),
    refused('with a changed ciphertext', openArgs(flipped(12))),
    refused('with a changed tag', openArgs(flipped(Buffer.from(lw, 'base64url').length - 1))),
    refused('that is shorter than a nonce and a tag', openArgs('A'.repeat(37))),
    refused('that is empty', openArgs('')),
    refused('with padding', openArgs(`${lw}==`)),
    refused('with a character outside base64url', openArgs(`${lw.slice(0, -1)}+`)),
    refused('over 3072 characters', openArgs('A'.repeat(3073))),
    refused('under a key of 31 bytes', openArgs(lw, { key: hex(fill(9, 31)) })),
    bad(
      'a card is not sealed under a key of 31 bytes',
      LIVE_REQ,
      'live.seal',
      { ...sealArgs, key: hex(fill(9, 31)) },
      'invalid',
    ),
    bad(
      'a card is not sealed under a nonce of 24 bytes',
      LIVE_REQ,
      'live.seal',
      { ...sealArgs, nonce: hex(fill(9, 24)) },
      'invalid',
    ),
    bad(
      'a card of 2277 bytes would be 3074 characters and is not sealed',
      LIVE_REQ,
      'live.seal',
      { ...sealArgs, plaintext: Buffer.alloc(2277).toString('hex') },
      'payload',
    ),
    one(
      'a card of 2276 bytes is exactly 3072 characters and is sealed',
      LIVE_REQ,
      'live.seal',
      { ...sealArgs, plaintext: Buffer.alloc(2276).toString('hex') },
      { ok: true, w: sealRef(lkey, lnonce, lctx, Buffer.alloc(2276)) },
    ),
  ]);
}

// MARK: write

const text = (f: CaseFile): string => `${JSON.stringify(f, null, 2)}\n`;
const reqs = (f: CaseFile): string =>
  [...new Set(f.cases.flatMap((c) => c.requirements))].sort((a, b) => a - b).join(', ');
const readme = `# Conformance suite

Generated by \`npm run generate\` (\`scripts/generate.ts\`); do not edit by hand. Every case lists the DESIGN engine 5.3 requirements it covers, and every \`expect\` was written by hand from the design and \`docs/relay/vectors/swift-vectors.json\`, never recorded from an implementation. The format and the comparison rule are in \`harness/protocol.ts\`; the same files run against the TypeScript driver (\`drivers/ts.ts\`) and the Swift driver (\`wb-conformance-swift\`).

| File | Cases | Requirements |
| --- | --- | --- |
${[...files.entries()].map(([p, f]) => `| \`${p}\` | ${f.cases.length} | ${reqs(f)} |`).join('\n')}

Requirements covered: ${[...new Set([...files.values()].flatMap((f) => f.cases.flatMap((c) => c.requirements)))].sort((a, b) => a - b).join(', ')}.
`;

const outputs = new Map<string, string>([
  ...[...files.entries()].map(([p, f]) => [p, text(f)] as const),
  ['README.md', readme],
]);
let stale = 0;
for (const [p, body] of outputs) {
  const path = join(root, p);
  const current = existsSync(path) ? readFileSync(path, 'utf8') : null;
  if (current === body) continue;
  stale += 1;
  if (check) console.error(`out of date: ${p}`);
  else {
    mkdirSync(dirname(path), { recursive: true });
    writeFileSync(path, body);
  }
}
if (check && stale > 0) process.exit(1);
console.log(
  `${outputs.size} files${check ? ' checked' : ' written'}, ${[...files.values()].reduce((n, f) => n + f.cases.length, 0)} cases`,
);
