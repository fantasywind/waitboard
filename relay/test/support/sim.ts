/** Simulated WaitBoard device: real Ed25519 keys and request signing against any relay harness. */
import {
  b32Encode,
  b64urlDecode,
  b64urlEncode,
  canonicalJson,
  concat,
  sha256,
  sha256Hex,
  utf8,
} from '../../src/core/encoding';

export interface Target {
  fetch(req: Request): Promise<Response>;
  now(): number;
}

export interface Reply<T = Record<string, any>> {
  status: number;
  body: T;
  headers: Headers;
}

export interface StatusInput {
  eligible?: boolean;
  score?: number;
  tier?: 'human' | 'agent';
  viewing?: boolean;
  ineligibleReason?: string;
}

type SignKey = Awaited<ReturnType<typeof crypto.subtle.importKey>>;
const B32 = 'abcdefghijklmnopqrstuvwxyz234567';
export function b32Decode(s: string): Uint8Array {
  let bits = 0;
  let acc = 0;
  const out: number[] = [];
  for (const ch of s) {
    acc = (acc << 5) | B32.indexOf(ch);
    bits += 5;
    if (bits >= 8) {
      out.push((acc >>> (bits - 8)) & 255);
      bits -= 8;
      acc &= (1 << bits) - 1;
    }
  }
  return Uint8Array.from(out);
}

const buf = (u: Uint8Array): Uint8Array<ArrayBuffer> => new Uint8Array(u);
const rnd = (n: number): Uint8Array => {
  const out = new Uint8Array(n);
  for (let i = 0; i < n; i += 65536) crypto.getRandomValues(out.subarray(i, Math.min(n, i + 65536)));
  return out;
};

export interface EnvelopeOpts {
  type: number;
  sender: string;
  vaultEpoch?: number;
  leaseEpoch?: number;
  seq?: number;
  size?: number;
}

/** A structurally valid WBE1 envelope with random ciphertext (the relay only reads the header). */
export function envelope(o: EnvelopeOpts): Uint8Array {
  const total = Math.max(112, o.size ?? 160);
  const out = new Uint8Array(total);
  out.set(utf8('WBE1'), 0);
  const v = new DataView(out.buffer);
  v.setUint8(4, 1);
  v.setUint8(5, o.type);
  v.setUint32(8, o.vaultEpoch ?? 1, false);
  v.setBigUint64(12, BigInt(o.leaseEpoch ?? 0), false);
  v.setBigUint64(20, BigInt(o.seq ?? 0), false);
  out.set(b32Decode(o.sender), 28);
  v.setBigInt64(44, BigInt(Date.now()), false);
  out.set(rnd(total - 52), 52);
  return out;
}

export const wrapBytes = (): string => b64urlEncode(concat(Uint8Array.of(1), rnd(92)));

export class Sim {
  private constructor(
    readonly target: Target,
    readonly name: string,
    readonly kind: 'mac' | 'ios' | 'agent-vm' | 'agent-cf',
    readonly signPub: Uint8Array,
    readonly kxPub: Uint8Array,
    readonly deviceId: string,
    private readonly signKey: SignKey,
  ) {}

  /** Seconds of clock error this device applies to its timestamps (ms). */
  skewMs = 0;
  lastSeq = 0;

  static async create(target: Target, kind: Sim['kind'] = 'mac', name = kind): Promise<Sim> {
    const pair = (await crypto.subtle.generateKey({ name: 'Ed25519' }, true, [
      'sign',
      'verify',
    ])) as unknown as {
      publicKey: SignKey;
      privateKey: SignKey;
    };
    const signPub = new Uint8Array((await crypto.subtle.exportKey('raw', pair.publicKey)) as ArrayBuffer);
    const kxPub = rnd(32);
    const deviceId = b32Encode((await sha256(concat(signPub, kxPub))).subarray(0, 16));
    return new Sim(target, name, kind, signPub, kxPub, deviceId, pair.privateKey);
  }

  get signPubB64(): string {
    return b64urlEncode(this.signPub);
  }
  get kxPubB64(): string {
    return b64urlEncode(this.kxPub);
  }
  get role(): 'owner' | 'agent' {
    return this.kind === 'mac' || this.kind === 'ios' ? 'owner' : 'agent';
  }
  get tier(): 'human' | 'agent' {
    return this.role === 'owner' ? 'human' : 'agent';
  }

  async sign(message: Uint8Array): Promise<string> {
    return b64urlEncode(new Uint8Array(await crypto.subtle.sign('Ed25519', this.signKey, buf(message))));
  }

  async signedHeaders(
    method: string,
    path: string,
    body: Uint8Array,
    opts: { ts?: number; nonce?: string } = {},
  ): Promise<Headers> {
    const ts = String(opts.ts ?? this.target.now() + this.skewMs);
    const nonce = opts.nonce ?? b64urlEncode(rnd(16));
    const text = `WB1\n${method}\n${path}\n${ts}\n${nonce}\n${await sha256Hex(body)}`;
    return new Headers({
      'WB-Protocol': '1',
      'WB-Device': this.deviceId,
      'WB-Timestamp': ts,
      'WB-Nonce': nonce,
      'WB-Signature': await this.sign(utf8(text)),
    });
  }

  async build(
    method: string,
    path: string,
    body?: unknown,
    opts: { ts?: number; nonce?: string; headers?: Record<string, string> } = {},
  ): Promise<Request> {
    const raw =
      body === undefined ? new Uint8Array() : body instanceof Uint8Array ? body : utf8(JSON.stringify(body));
    const headers = await this.signedHeaders(method, path, raw, opts);
    if (body !== undefined)
      headers.set(
        'content-type',
        body instanceof Uint8Array ? 'application/octet-stream' : 'application/json',
      );
    for (const [k, v] of Object.entries(opts.headers ?? {})) headers.set(k, v);
    return new Request(`https://relay.test${path}`, { method, headers, body: raw.length ? buf(raw) : null });
  }

  async call(
    method: string,
    path: string,
    body?: unknown,
    opts: { ts?: number; nonce?: string; headers?: Record<string, string> } = {},
  ): Promise<Reply> {
    return readReply(await this.target.fetch(await this.build(method, path, body, opts)));
  }

  get = (path: string): Promise<Reply> => this.call('GET', path);
  post = (path: string, body: unknown = {}): Promise<Reply> => this.call('POST', path, body);

  // ---- protocol helpers -------------------------------------------------------------------------------

  deviceMetaEnv(): string {
    return b64urlEncode(envelope({ type: 7, sender: this.deviceId }));
  }

  statusBody(s: StatusInput = {}): Record<string, unknown> {
    return {
      eligible: s.eligible ?? true,
      score:
        s.score ??
        (this.kind === 'mac' ? 100 : this.kind === 'ios' ? 80 : this.kind === 'agent-vm' ? 20 : 10),
      tier: s.tier ?? this.tier,
      viewing: s.viewing ?? false,
      ...(s.ineligibleReason ? { ineligibleReason: s.ineligibleReason } : {}),
      protocol: 1,
      schema: 1,
    };
  }

  status = (s: StatusInput = {}): Promise<Reply> => this.post('/v1/status', this.statusBody(s));
  acquire = (): Promise<Reply> => this.post('/v1/lease/acquire', {});
  renew = (epoch: number, s: StatusInput = {}): Promise<Reply> =>
    this.post('/v1/lease/renew', { epoch, status: this.statusBody(s) });
  release = (epoch: number, reason = 'shutdown', handoffBlobId?: string): Promise<Reply> =>
    this.post('/v1/lease/release', { epoch, reason, ...(handoffBlobId ? { handoffBlobId } : {}) });

  /** Status then acquire; returns the acquire reply. */
  async becomeHolder(s: StatusInput = {}): Promise<Reply> {
    await this.status(s);
    return this.acquire();
  }

  viewBody(leaseEpoch: number, seq: number, extra: Record<string, unknown> = {}): Record<string, unknown> {
    return {
      leaseEpoch,
      seq,
      polledAt: this.target.now(),
      viewEnv: b64urlEncode(envelope({ type: 1, sender: this.deviceId, leaseEpoch, seq })),
      ...extra,
    };
  }

  async uploadHandoff(
    leaseEpoch: number,
    size = 300,
  ): Promise<{ blobId: string; sha: string; whole: Uint8Array }> {
    const whole = envelope({ type: 2, sender: this.deviceId, leaseEpoch, seq: 1, size });
    const chunks = Math.ceil(whole.length / 1048576);
    const created = await this.post('/v1/blobs/handoff', { leaseEpoch, size: whole.length, chunks });
    if (created.status !== 201) throw new Error(`handoff create failed: ${JSON.stringify(created.body)}`);
    const blobId = created.body.blobId as string;
    for (let n = 0; n < chunks; n++) {
      const r = await this.call(
        'PUT',
        `/v1/blobs/handoff/${blobId}/chunks/${n}`,
        whole.subarray(n * 1048576, (n + 1) * 1048576),
      );
      if (r.status !== 204) throw new Error(`chunk failed: ${JSON.stringify(r.body)}`);
    }
    const sha = await sha256Hex(whole);
    const c = await this.post(`/v1/blobs/handoff/${blobId}/commit`, { sha256: sha });
    if (c.status !== 204) throw new Error(`commit failed: ${JSON.stringify(c.body)}`);
    return { blobId, sha, whole };
  }

  async setup(secret: string): Promise<Reply> {
    const wrap = wrapBytes();
    return this.call('POST', '/v1/setup', {
      setupSecret: secret,
      device: {
        deviceId: this.deviceId,
        signPub: this.signPubB64,
        kxPub: this.kxPubB64,
        kind: 'mac',
        role: 'owner',
        encMeta: this.deviceMetaEnv(),
      },
      vault: { epoch: 1, wraps: [{ deviceId: this.deviceId, wrap }] },
    });
  }

  // ---- pairing ------------------------------------------------------------------------------------------

  /** Owner opens a pairing; returns the id and the secret code `c` that never reaches the relay. */
  async openPairing(expiresInSec = 300): Promise<{ id: string; code: Uint8Array; reply: Reply }> {
    const id = b32Encode(rnd(16));
    const code = rnd(16);
    const reply = await this.post('/v1/pairings', { pairingId: id, expiresInSec });
    return { id, code, reply };
  }

  transcript(pairingId: string): Uint8Array {
    return concat(utf8('WBPAIR1'), utf8(pairingId), this.signPub, this.kxPub, utf8(this.kind));
  }

  /** New device claims a pairing (unsigned request). `tamper` swaps the keys under the original signatures. */
  async claim(pairingId: string, code: Uint8Array, opts: { tamperMac?: boolean } = {}): Promise<Reply> {
    const t = this.transcript(pairingId);
    const hmacKey = await crypto.subtle.importKey(
      'raw',
      buf(code),
      { name: 'HMAC', hash: 'SHA-256' },
      false,
      ['sign'],
    );
    const mac = opts.tamperMac ? rnd(32) : new Uint8Array(await crypto.subtle.sign('HMAC', hmacKey, buf(t)));
    const body = {
      signPub: this.signPubB64,
      kxPub: this.kxPubB64,
      kind: this.kind,
      encMetaForApprover: b64urlEncode(rnd(120)),
      mac: b64urlEncode(mac),
      selfSig: await this.sign(t),
    };
    const res = await this.target.fetch(
      new Request(`https://relay.test/v1/pairings/${pairingId}/claim`, {
        method: 'POST',
        headers: { 'content-type': 'application/json' },
        body: JSON.stringify(body),
      }),
    );
    return readReply(res);
  }

  /** Existing owner approves a claim for `newcomer`. */
  async approve(pairingId: string, newcomer: Sim, relayId: string, vaultEpoch = 1): Promise<Reply> {
    const approval = {
      v: 1,
      pairingId,
      relayId,
      approverDeviceId: this.deviceId,
      device: {
        deviceId: newcomer.deviceId,
        signPub: newcomer.signPubB64,
        kxPub: newcomer.kxPubB64,
        kind: newcomer.kind,
      },
      role: newcomer.role,
      vaultEpoch,
      wraps: [{ deviceId: newcomer.deviceId, wrap: wrapBytes() }],
    };
    const approvalSig = await this.sign(utf8(canonicalJson(approval)));
    return this.post(`/v1/pairings/${pairingId}/approve`, { approval, approvalSig });
  }

  /** Full pairing between an existing owner and a new device; returns the new device (enrolled). */
  async pair(newcomer: Sim, relayId: string): Promise<void> {
    const { id, code } = await this.openPairing();
    const c = await newcomer.claim(id, code);
    if (c.status !== 202) throw new Error(`claim failed ${JSON.stringify(c.body)}`);
    const a = await this.approve(id, newcomer, relayId);
    if (a.status !== 200) throw new Error(`approve failed ${JSON.stringify(a.body)}`);
  }
}

export async function readReply(res: Response): Promise<Reply> {
  const text = await res.text();
  let body: Record<string, any> = {};
  if (text) {
    try {
      body = JSON.parse(text) as Record<string, any>;
    } catch {
      body = { raw: text };
    }
  }
  return { status: res.status, body, headers: res.headers };
}

export const errCode = (r: Reply): string | undefined =>
  (r.body.error as { code?: string } | undefined)?.code;

export { b64urlDecode, b64urlEncode };
