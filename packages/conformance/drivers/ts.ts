// The TypeScript driver: JSON lines on stdin, JSON lines on stdout (DESIGN engine 11.3). Each command is a pure function of its arguments;
// state lives only inside `flow.run`, `lease.run` and `http.run`, which build everything from the command and run a scripted sequence.
// Bytes are lowercase hex unless a field says base64url. Errors are mapped to the fixed names of harness/protocol.ts.
import { createInterface } from 'node:readline';
import {
  AGENT_CONDITIONS,
  ClockOffset,
  LeaseClient,
  MemoryKeyStore,
  RelayApiError,
  RelayError,
  RelayHttpClient,
  RelaySession,
  VaultKeyring,
  approvalCanonicalJson,
  attestationMessage,
  base32Decode,
  base32Encode,
  base64urlDecode,
  canonicalPath,
  chainDigest,
  deviceIdOf,
  fingerprintOf,
  finishPairing,
  hexDecode,
  hexEncode,
  identityFrom,
  idBytesOf,
  isFuture,
  leaveMessage,
  liveAad,
  logSafe,
  openEnvelope,
  openLiveWidget,
  sealLiveWidget,
  parseHeader,
  parseAcquireReply,
  parseDevices,
  parseRenewReply,
  parseStatusReply,
  parseWrapReply,
  parsePairingLink,
  parseRelayId,
  pairingTranscript,
  plausible,
  refreshVaultKey,
  relayErrorSentence,
  sealEnvelope,
  senderIdOf,
  signedString,
  unwrap,
  updatedAt,
  verifyApprovalSignature,
  verifyLeave,
  LOCAL_SENTENCES,
  type Approval,
  type DeviceIdentity,
  type DeviceKind,
  type DeviceRecord,
  type DeviceRole,
  type EnvelopeHeader,
  type HttpReply,
  type HttpRequest,
  type LeaseServerMessage,
  type ObjectTypeCode,
  type PairingLink,
  type RelayApi,
  type StopReason,
  type VaultWrapReply,
} from '../../relay-crypto/src/index';
import { scriptedRelay } from '../../relay-crypto/src/testing';

type J = null | boolean | number | string | readonly J[] | { readonly [k: string]: J };
type Obj = { readonly [k: string]: J };
type Reply = Record<string, J | undefined>;

const enc = new TextEncoder();
const hex = (s: unknown): Uint8Array => hexDecode(String(s)) ?? new Uint8Array(0);
const b64 = (s: unknown): Uint8Array => base64urlDecode(String(s)) ?? new Uint8Array(0);
const str = (v: J | undefined): string => (typeof v === 'string' ? v : '');
const num = (v: J | undefined, d = 0): number => (typeof v === 'number' ? v : d);
const obj = (v: J | undefined): Obj =>
  typeof v === 'object' && v !== null && !Array.isArray(v) ? (v as Obj) : {};
const arr = (v: J | undefined): readonly J[] => (Array.isArray(v) ? (v as readonly J[]) : []);
const strs = (v: J | undefined): string[] => arr(v).map(String);

/** Maps any thrown value to one of the fixed error names. */
export function errorName(e: unknown): string {
  if (e instanceof StoreFailure) return 'storeFailure';
  if (e instanceof RelayError) return e.code;
  if (e instanceof RelayApiError)
    return e.kind === 'unreachable' ? 'unreachable' : `api:${e.relayCode ?? 'unknown'}`;
  return `other:${e instanceof Error ? e.message : String(e)}`;
}

const fail = (e: unknown): Reply => ({ ok: false, error: errorName(e) });

const identityOf = (v: J | undefined): DeviceIdentity =>
  identityFrom(hex(obj(v)['signSeed']), hex(obj(v)['kxSeed']));
const sorted = (s: Iterable<string>): string[] => [...s].sort();
const liveContext = (a: Obj): { target: string; collapseId: string; stage: 'start' | 'update' | 'end' } => ({
  target: str(a['target']),
  collapseId: str(a['collapseId']),
  stage: str(a['stage']) as 'start' | 'update' | 'end',
});

// MARK: sealing of probe envelopes (receiver cases need a real header; both drivers build it the same way)

const ZERO_KEY = new Uint8Array(32);
const ZERO_RELAY = new Uint8Array(16);

function probeHeader(h: Obj, now: number): EnvelopeHeader {
  const sender = idBytesOf(str(h['sender']));
  if (sender === null) throw new RelayError('invalid');
  const data = sealEnvelope({
    plaintext: new Uint8Array(0),
    type: num(h['type']) as ObjectTypeCode,
    vaultEpoch: num(h['vaultEpoch']),
    vaultKey: ZERO_KEY,
    leaseEpoch: BigInt(num(h['leaseEpoch'])),
    seq: BigInt(num(h['seq'])),
    sender,
    createdAtMs: num(h['createdAt'], now),
    context: { relayId: ZERO_RELAY, objectId: 'probe' },
  });
  return parseHeader(data);
}

const headerFields = (h: EnvelopeHeader): Reply => ({
  type: h.type,
  vaultEpoch: h.vaultEpoch,
  leaseEpoch: Number(h.leaseEpoch),
  seq: Number(h.seq),
  sender: senderIdOf(h),
  createdAt: Number(h.createdAt),
});

// MARK: stateless commands

const stateless: Record<string, (a: Obj) => Reply> = {
  'base32.decode': (a) => {
    const d = base32Decode(str(a['text']));
    return d === null ? { ok: false, error: 'invalid' } : { ok: true, hex: hexEncode(d) };
  },
  'base32.encode': (a) => ({ ok: true, text: base32Encode(hex(a['hex'])) }),
  // the Live Activity card sealed for one phone's widget (relay DESIGN 7.5)
  'live.aad': (a) => ({ ok: true, hex: hexEncode(liveAad(liveContext(a))) }),
  'live.seal': (a) => ({
    ok: true,
    w: sealLiveWidget(hex(a['key']), hex(a['plaintext']), liveContext(a), hex(a['nonce'])),
  }),
  'live.open': (a) => {
    const p = openLiveWidget(hex(a['key']), str(a['w']), liveContext(a));
    return p === null ? { ok: false, error: 'authentication' } : { ok: true, plaintext: hexEncode(p) };
  },
  'base64url.decode': (a) => {
    const d = base64urlDecode(str(a['text']));
    return d === null ? { ok: false, error: 'invalid' } : { ok: true, hex: hexEncode(d) };
  },
  'id.check': (a) => (idBytesOf(str(a['text'])) === null ? { ok: false, error: 'invalid' } : { ok: true }),
  'id.derive': (a) => {
    const sp = b64(a['signPub']);
    const kp = b64(a['kxPub']);
    return { ok: true, deviceId: deviceIdOf(sp, kp), fingerprint: fingerprintOf(sp, kp) };
  },
  'relayId.parse': (a) => {
    const r = parseRelayId(str(a['text']));
    return r === null ? { ok: false, error: 'invalid' } : { ok: true, bytes: hexEncode(r.bytes) };
  },
  'signing.string': (a) => {
    const path = canonicalPath(str(a['path']));
    return {
      ok: true,
      path,
      string: signedString(str(a['method']), path, str(a['timestamp']), str(a['nonce']), hex(a['body'])),
    };
  },
  'envelope.seal': (a) => {
    try {
      const sender = idBytesOf(str(a['sender']));
      if (sender === null) return { ok: false, error: 'invalid' };
      const data = sealEnvelope({
        plaintext: hex(a['plaintext']),
        type: num(a['type']) as ObjectTypeCode,
        vaultEpoch: num(a['vaultEpoch']),
        vaultKey: hex(a['key']),
        leaseEpoch: BigInt(num(a['leaseEpoch'])),
        seq: BigInt(num(a['seq'])),
        sender,
        createdAtMs: num(a['createdAt']),
        context: { relayId: hex(a['relayId']), objectId: str(a['objectId']) },
        salt: hex(a['salt']),
        nonce: hex(a['nonce']),
      });
      return { ok: true, hex: hexEncode(data) };
    } catch (e) {
      return fail(e);
    }
  },
  'envelope.open': (a) => {
    try {
      const o = openEnvelope(hex(a['data']), (e) => (e === num(a['keyEpoch']) ? hex(a['key']) : null), {
        relayId: hex(a['relayId']),
        objectId: str(a['objectId']),
      });
      return { ok: true, plaintext: hexEncode(o.plaintext), ...headerFields(o.header) };
    } catch (e) {
      return fail(e);
    }
  },
  'vault.digest': (a) => {
    try {
      const r = a['revoked'];
      return {
        ok: true,
        hex: hexEncode(
          chainDigest(
            hex(a['relayId']),
            num(a['epoch']),
            hex(a['prev']),
            typeof r === 'string' ? r : null,
            strs(a['revokedSet']),
          ),
        ),
      };
    } catch (e) {
      return fail(e);
    }
  },
  'vault.attestation': (a) => {
    try {
      const id = idBytesOf(str(a['recipientId'])) ?? new Uint8Array(0);
      return {
        ok: true,
        hex: hexEncode(
          attestationMessage(hex(a['relayId']), num(a['epoch']), id, hex(a['digest']), hex(a['wrap'])),
        ),
      };
    } catch (e) {
      return fail(e);
    }
  },
  'vault.unwrap': (a) => {
    try {
      return {
        ok: true,
        key: hexEncode(unwrap(hex(a['wrap']), identityOf(a['identity']), hex(a['relayId']), num(a['epoch']))),
      };
    } catch (e) {
      return fail(e);
    }
  },
  'pairing.parseLink': (a) => {
    try {
      const l = parsePairingLink(str(a['text']), strs(a['allowHttpHosts']));
      return {
        ok: true,
        relayURL: l.relayURL,
        pairingId: l.pairingId,
        code: l.code,
        approverFingerprint: l.approverFingerprint,
        approverRole: l.approverRole,
      };
    } catch (e) {
      return fail(e);
    }
  },
  'pairing.transcript': (a) => ({
    ok: true,
    hex: hexEncode(
      pairingTranscript(
        str(a['pairingId']),
        b64(a['signPub']),
        b64(a['kxPub']),
        str(a['kind']) as DeviceKind,
      ),
    ),
  }),
  'approval.canonical': (a) => ({
    ok: true,
    json: approvalCanonicalJson(a['approval'] as unknown as Approval),
  }),
  'approval.verify': (a) => ({
    ok: true,
    valid: verifyApprovalSignature(a['approval'] as unknown as Approval, str(a['sig']), b64(a['signPub'])),
  }),
  'pairing.verifyResult': (a) => {
    try {
      const l = obj(a['link']);
      const link: PairingLink = {
        relayURL: str(l['relayURL']),
        pairingId: str(l['pairingId']),
        code: str(l['code']),
        approverFingerprint: str(l['approverFingerprint']),
        approverRole: 'owner',
      };
      const relay = parseRelayId(str(a['relayId']));
      if (relay === null) return { ok: false, error: 'notInitialized' };
      const r = finishPairing(
        link,
        identityOf(a['identity']),
        a['approval'] as unknown as Approval,
        str(a['sig']),
        b64(a['approverSignPub']),
        b64(a['approverKxPub']),
        relay,
      );
      return {
        ok: true,
        epoch: r.epoch,
        issuer: r.issuer,
        key: hexEncode(r.vaultKey),
        digest: hexEncode(r.digest),
        revoked: sorted(r.revoked),
      };
    } catch (e) {
      return fail(e);
    }
  },
  'leave.message': (a) => ({
    ok: true,
    hex: hexEncode(
      leaveMessage(
        hex(a['relayId']),
        idBytesOf(str(a['deviceId'])) ?? new Uint8Array(0),
        num(a['epoch']),
        num(a['ms']),
      ),
    ),
  }),
  'leave.verify': (a) => {
    const l = obj(a['leave']);
    return {
      ok: true,
      valid: verifyLeave(
        { vaultEpoch: num(l['vaultEpoch']), timestamp: num(l['timestamp']), sig: str(l['sig']) },
        str(a['deviceId']),
        b64(a['signPub']),
        b64(a['kxPub']),
        hex(a['relayId']),
        num(a['now']),
      ),
    };
  },
  'time.plausible': (a) => ({ ok: true, plausible: plausible(BigInt(num(a['ms'])), num(a['now'])) }),
  'time.isFuture': (a) => ({
    ok: true,
    future: isFuture(BigInt(num(a['createdAt'])), num(a['now']), num(a['offsetMs'])),
  }),
  'time.updatedAt': (a) => {
    const r = updatedAt(
      BigInt(num(a['sealedAt'])),
      num(a['receivedAt']),
      a['alive'] === true,
      num(a['offsetMs']),
      num(a['now']),
    );
    return { ok: true, ms: r === null ? null : Math.round(r) };
  },
  'text.logSafe': (a) => ({ ok: true, text: logSafe(str(a['text'])) }),
};

// MARK: flow.run

interface RelayScript {
  clockOffsetMs?: number;
  devices?: { vaultEpoch: number; devices: DeviceRecord[] };
  wraps?: Record<string, VaultWrapReply>;
  handoffs?: Record<string, string>;
}

/** A store whose writes to the named items fail (a full or read-only disk); the driver reports that as `storeFailure` in every language. */
class StoreFailure extends Error {}
class FlakyStore extends MemoryKeyStore {
  constructor(private readonly failing: ReadonlySet<string>) {
    super();
  }
  override write(name: string, data: Uint8Array): void {
    if (this.failing.has(name)) throw new StoreFailure(name);
    super.write(name, data);
  }
}

class Flow {
  private readonly store: FlakyStore;
  private relay: RelayScript;
  private now: number;
  private session: RelaySession;

  constructor(private readonly a: Obj) {
    this.relay = { ...(obj(a['relay']) as unknown as RelayScript) };
    this.store = new FlakyStore(new Set(strs(a['failWrites'])));
    this.now = num(a['now']);
    for (const [name, value] of Object.entries(obj(a['storeInit'])))
      this.store.write(name, enc.encode(JSON.stringify(value)));
    for (const [name, value] of Object.entries(obj(a['storeInitRaw'])))
      this.store.write(name, enc.encode(String(value)));
    const kr = obj(a['keyring']);
    const ring = new VaultKeyring(this.store);
    ring.install(
      hex(kr['key']),
      num(kr['epoch']),
      typeof kr['digest'] === 'string' ? hex(kr['digest']) : null,
      typeof kr['issuer'] === 'string' ? kr['issuer'] : null,
    );
    this.session = this.open(ring);
  }

  /** The scripted `GET /v1/devices` reply, checked like the HTTP client checks it. */
  private devicesReply(): Promise<{ vaultEpoch: number; devices: readonly DeviceRecord[] }> {
    try {
      if (this.relay.devices === undefined) throw new RelayApiError('unreachable');
      return Promise.resolve(parseDevices(this.relay.devices));
    } catch (e) {
      return Promise.reject(e);
    }
  }

  private api(): RelayApi {
    const r = (): RelayScript => this.relay;
    return scriptedRelay({
      get clockOffsetMs(): number {
        return r().clockOffsetMs ?? 0;
      },
      devices: () => this.devicesReply(),
      vaultWrap: (epoch) => {
        const w = r().wraps?.[String(epoch)];
        if (w === undefined) return Promise.reject(new RelayApiError('http', 404, 'not_found'));
        try {
          return Promise.resolve(parseWrapReply(w));
        } catch (e) {
          return Promise.reject(e);
        }
      },
      getHandoff: (blobId) => {
        const h = r().handoffs?.[blobId];
        return h === undefined ? Promise.reject(new RelayApiError('unreachable')) : Promise.resolve(hex(h));
      },
    } as Partial<RelayApi>);
  }

  private open(keyring: VaultKeyring): RelaySession {
    const seeds = new Map(
      Object.entries(obj(this.a['seeds'])).map(([k, v]) => [k, v as DeviceRole] as const),
    );
    return new RelaySession({
      config: {
        relayURL: 'https://relay.example',
        relayId: str(this.a['relayId']),
        deviceId: identityOf(this.a['identity']).deviceId,
        kind: (str(this.a['kind']) || 'agent-vm') as DeviceKind,
        role: (str(this.a['role']) || 'agent') as DeviceRole,
      },
      identity: identityOf(this.a['identity']),
      keyring,
      api: this.api(),
      store: this.store,
      trustedSeeds: seeds,
      revoked: strs(this.a['revoked']),
      now: () => this.now,
    });
  }

  private snapshot(what: readonly string[]): Reply {
    const s = this.session;
    const out: Reply = {};
    for (const w of what) {
      if (w === 'trusted') out['trusted'] = sorted(s.trustedDevices);
      else if (w === 'owners')
        out['owners'] = sorted([...s.trustedDevices].filter((id) => s.isTrustedOwner(id)));
      else if (w === 'relayFlagged') out['relayFlagged'] = sorted(s.unconfirmedRevocations);
      else if (w === 'chainRevoked') out['chainRevoked'] = sorted(s.chainRevoked);
      else if (w === 'epoch') out['epoch'] = s.keyring.epoch;
      else if (w === 'key')
        out['key'] = s.keyring.currentKey === null ? null : hexEncode(s.keyring.currentKey);
      else if (w === 'digest') out['digest'] = s.keyring.digest === null ? null : hexEncode(s.keyring.digest);
      else if (w === 'issuer') out['issuer'] = s.keyring.issuer;
      else if (w === 'missedRotation') out['missedRotation'] = s.missedRotation;
      else if (w === 'keyNames')
        out['keyNames'] = this.store
          .names()
          .filter((n) => n.startsWith('vault.key.'))
          .sort();
      else if (w === 'receiverRecord') out['receiverRecord'] = this.stored('receiver');
      else if (w === 'trustRecord') out['trustRecord'] = this.stored('trust');
    }
    return out;
  }

  private stored(name: string): J {
    const d = this.store.read(name);
    return d === null ? null : (JSON.parse(new TextDecoder().decode(d)) as J);
  }

  private async step(s: Obj): Promise<Reply> {
    const session = this.session;
    const op = str(s['op']);
    try {
      let result: Reply = { ok: true };
      switch (op) {
        case 'acceptView': {
          const got = session.acceptView<{ n: number }>(
            hex(s['data']),
            num(s['receivedAt']),
            typeof s['holder'] === 'string' ? s['holder'] : null,
            this.now,
          );
          result = { ok: true, accepted: got !== null, n: got?.view.n ?? null };
          break;
        }
        case 'sealedTime': {
          const t = session.sealedTime(
            hex(s['data']),
            typeof s['holder'] === 'string' ? s['holder'] : null,
            this.now,
          );
          result = { ok: true, sealedTime: t === null ? null : Number(t) };
          break;
        }
        case 'downloadHandoff': {
          const r = await session.downloadHandoff<{ n: number }>(
            { blobId: str(s['blobId']), size: 0, leaseEpoch: num(s['leaseEpoch']) },
            typeof s['expectedSender'] === 'string' ? s['expectedSender'] : null,
            typeof s['ownLeaseEpoch'] === 'number' ? s['ownLeaseEpoch'] : null,
          );
          result = { ok: true, result: r.kind, n: r.kind === 'state' ? r.state.n : null };
          break;
        }
        case 'openEvent': {
          const r = session.openEvent<{ n: number }>(str(s['id']), str(s['envelope']));
          result = { ok: true, accepted: r !== null, n: r?.event.n ?? null };
          break;
        }
        case 'openStampedPrefs': {
          const r = session.openStampedPrefs<{ n: number }>(b64(s['envelope']));
          const known = session.acceptedPrefsStamp;
          result = {
            ok: true,
            result: r.kind,
            n: r.kind === 'ok' || r.kind === 'notNewer' ? r.body.n : null,
            rev: known?.rev ?? null,
            epoch: known?.epoch ?? null,
            sender: known?.sender ?? null,
          };
          break;
        }
        case 'refreshVault':
          await refreshVaultKey(session);
          break;
        case 'updateTrust':
          session.updateTrust((await this.devicesReply()).devices);
          break;
        case 'markRevoked':
          session.markRevokedAll(strs(s['ids']));
          break;
        case 'check': {
          const t = s['trusted'];
          const trusted = t === 'session' ? session.trustedDevices : new Set(strs(t));
          session.receiver.check(
            probeHeader(obj(s['header']), this.now),
            typeof s['holder'] === 'string' ? s['holder'] : null,
            trusted,
            typeof s['epoch'] === 'number' ? s['epoch'] : undefined,
          );
          break;
        }
        case 'applied':
          session.receiver.applied(probeHeader(obj(s['header']), this.now));
          break;
        case 'acceptNotOlder':
          session.receiver.acceptNotOlder(
            probeHeader(obj(s['header']), this.now),
            typeof s['epoch'] === 'number' ? s['epoch'] : undefined,
            this.now,
          );
          break;
        case 'setNow':
          this.now = num(s['now']);
          break;
        case 'setRelay':
          this.relay = { ...this.relay, ...(obj(s['relay']) as unknown as RelayScript) };
          break;
        case 'restart': {
          const ring = new VaultKeyring(this.store);
          this.session = this.open(ring);
          break;
        }
        case 'report':
          break;
        default:
          return { ok: false, error: `unknownOp:${op}` };
      }
      return { ...result, ...this.snapshot(strs(s['report'])) };
    } catch (e) {
      return { ...fail(e), ...this.snapshot(strs(s['report'])) };
    }
  }

  async run(steps: readonly J[]): Promise<Reply> {
    const results: Reply[] = [];
    for (const s of steps) results.push(await this.step(obj(s)));
    return { ok: true, results: results as J[] };
  }
}

// MARK: lease.run

async function leaseRun(a: Obj): Promise<Reply> {
  const clock = { t: 1_000_000 };
  const logs: string[] = [];
  const stops: StopReason[] = [];
  let script = obj(a['relay']);
  const reply = <T>(key: string, parse: (raw: unknown) => T): Promise<T> => {
    const v = obj(script[key]);
    if (typeof v['error'] === 'string')
      return Promise.reject(
        v['error'] === 'unreachable'
          ? new RelayApiError('unreachable')
          : new RelayApiError('http', num(v['status'], 409), v['error']),
      );
    try {
      return Promise.resolve(parse(v));
    } catch (e) {
      return Promise.reject(e);
    }
  };
  const api = scriptedRelay({
    postStatus: () => reply('status', parseStatusReply),
    acquire: () => reply('acquire', parseAcquireReply),
    renew: () => reply('renew', parseRenewReply),
    release: () => Promise.resolve(),
  });
  const kind = (str(a['kind']) || 'agent-vm') as DeviceKind;
  const lease = new LeaseClient(str(a['deviceId']), kind, api, () => clock.t, {
    conditions: () => AGENT_CONDITIONS,
    didStopHolding: (r) => void stops.push(r),
  });
  lease.log = (l) => void logs.push(l);
  lease.persistedEpochFloor = () => (typeof a['floor'] === 'number' ? a['floor'] : null);
  let resumed = false;
  const results: J[] = [];
  for (const raw of arr(a['steps'])) {
    const s = obj(raw);
    switch (str(s['op'])) {
      case 'start':
        lease.start();
        break;
      case 'tick':
        await lease.tick();
        break;
      case 'advance':
        clock.t += num(s['ms']);
        break;
      case 'handle':
        await lease.handle(s['message'] as unknown as LeaseServerMessage);
        break;
      case 'script':
        script = { ...script, ...obj(s['relay']) };
        break;
      case 'resume': {
        // TS only (case.only): `ago` ms before now the lease was renewed, as a snapshot of a holder that was restarted would say
        const ago = num(s['renewedAgoMs']);
        resumed = await lease.resume({
          epoch: num(s['epoch']),
          renewedAt: clock.t - ago,
          ttl: num(s['ttlMs'], 45_000),
          handoffAt: clock.t - ago,
          waitsCursor: 0,
        });
        break;
      }
    }
    results.push({
      ...(str(s['op']) === 'resume' ? { resumed } : {}),
      state: lease.state,
      leaseEpoch: lease.leaseEpoch,
      mayRequestGitHub: lease.mayRequestGitHub,
      knownEpoch: lease.lastKnownLease?.epoch ?? null,
      refusals: logs.length,
      stops: [...stops],
    });
  }
  return { ok: true, results };
}

// MARK: http.run

async function httpRun(a: Obj): Promise<Reply> {
  const identity = identityOf(a['identity']);
  const replies = arr(a['replies']).map(obj);
  const sent: { method: string; path: string; timestampDeltaSec: number; nonceChars: number }[] = [];
  let i = 0;
  const transport = (r: HttpRequest): Promise<HttpReply> => {
    const path = r.url.replace(/^https?:\/\/[^/]+/, '');
    const ts = Number(r.headers['WB-Timestamp']);
    sent.push({
      method: r.method,
      path,
      timestampDeltaSec: Math.round((ts - Date.now()) / 1000),
      nonceChars: (r.headers['WB-Nonce'] ?? '').length,
    });
    const s = replies[Math.min(i++, replies.length - 1)] ?? {};
    if (s['transportError'] === true) return Promise.reject(new Error('down'));
    const headers: Record<string, string> = {};
    if (typeof s['serverTimeOffsetMs'] === 'number')
      headers['wb-server-time'] = String(Date.now() + s['serverTimeOffsetMs']);
    let body = typeof s['body'] === 'string' ? s['body'] : JSON.stringify(s['bodyJson'] ?? {});
    if (typeof s['errorServerTimeOffsetMs'] === 'number') {
      const e = obj(obj(s['bodyJson'])['error']);
      body = JSON.stringify({ error: { ...e, serverTime: Date.now() + s['errorServerTimeOffsetMs'] } });
    }
    return Promise.resolve({ status: num(s['status'], 200), headers, body: enc.encode(body) });
  };
  const client = new RelayHttpClient(
    'https://relay.example',
    identity,
    transport,
    Date.now,
    new ClockOffset(),
  );
  const out: Reply = { ok: true };
  try {
    const calls: Readonly<Record<string, () => Promise<unknown>>> = {
      acquire: () => client.acquire(),
      info: () => client.info(),
      pairingResult: () => client.pairingResult('p'),
      latestView: () => client.latestView(),
      createHandoff: () => client.createHandoff(1, 1, 1),
      postEvents: () => client.postEvents(1, []),
      events: () => client.events(0, 10),
      manifests: () => client.manifests(),
      postWait: () => client.postWait('w', 1, 'e'),
      waits: () => client.waits(0),
      sharedPrefs: () => client.sharedPrefs(),
    };
    await (calls[str(a['call']) || 'acquire']?.() ?? Promise.reject(new Error('unknownCall')));
    out['callOk'] = true;
  } catch (e) {
    out['callOk'] = false;
    if (e instanceof RelayApiError) {
      out['errorKind'] = e.kind;
      out['status'] = e.status;
      out['code'] = e.relayCode;
      const marker = str(a['marker']);
      const sentence = relayErrorSentence(e);
      out['sentenceGeneric'] = sentence === LOCAL_SENTENCES['generic'];
      out['sentenceLeaksMarker'] = marker !== '' && sentence.includes(marker);
    } else out['errorKind'] = errorName(e);
  }
  out['requests'] = sent;
  out['clockOffsetSec'] = Math.round(client.clockOffsetMs / 1000);
  return out;
}

// MARK: main

export async function handle(command: Obj): Promise<Reply> {
  const cmd = str(command['cmd']);
  try {
    const f = stateless[cmd];
    if (f !== undefined) return f(command);
    if (cmd === 'flow.run') return await new Flow(command).run(arr(command['steps']));
    if (cmd === 'lease.run') return await leaseRun(command);
    if (cmd === 'http.run') return await httpRun(command);
    return { ok: false, error: `unknownCommand:${cmd}` };
  } catch (e) {
    return fail(e);
  }
}

if ((globalThis as { __WB_DRIVER_MAIN?: boolean }).__WB_DRIVER_MAIN === true) {
  const rl = createInterface({ input: process.stdin });
  for await (const line of rl) {
    if (line.trim() === '') continue;
    const command = JSON.parse(line) as Obj;
    const reply = await handle(command);
    process.stdout.write(JSON.stringify({ id: command['id'], ...reply }) + '\n');
  }
}
