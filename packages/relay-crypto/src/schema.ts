// Runtime validation of what the relay sends, at the `RelayApi` boundary. It matches how the Swift client decodes (`Codable`): a JSON `null`
// reads as an absent optional, a field of the wrong type, an unknown enum value or a number outside its integer range rejects the whole
// reply. A rejected reply is `RelayApiError('unreachable')`, Swift's "malformed reply"; no TypeError ever escapes (requirement 25).
import { RelayApiError } from './relayApi';
import type {
  AcquireReply,
  Approval,
  DeviceRecord,
  LatestView,
  RenewReply,
  StatusReply,
  StoredEvent,
  StoredManifest,
  StoredWait,
  VaultWrapReply,
} from './relayApi';
import type { PairingResultReply, RelayInfo } from './http';
import type { WrapChain } from './vault';

type Rec = { readonly [k: string]: unknown };

const bad = (): never => {
  throw new RelayApiError('unreachable');
};

const isRec = (v: unknown): v is Rec => typeof v === 'object' && v !== null && !Array.isArray(v);

/** `null` members become absent, at any depth (Swift decodes `null` into `nil`). */
export function dropNulls(v: unknown): unknown {
  if (Array.isArray(v)) return v.map(dropNulls);
  if (!isRec(v)) return v;
  return Object.fromEntries(
    Object.entries(v)
      .filter(([, x]) => x !== null)
      .map(([k, x]) => [k, dropNulls(x)]),
  );
}

const rec = (v: unknown): Rec => (isRec(v) ? v : bad());
const text = (v: unknown): string => (typeof v === 'string' ? v : bad());
const bool = (v: unknown): boolean => (typeof v === 'boolean' ? v : bad());
const int = (v: unknown, max = Number.MAX_SAFE_INTEGER): number =>
  typeof v === 'number' && Number.isSafeInteger(v) && v >= 0 && v <= max ? v : bad();
const u32 = (v: unknown): number => int(v, 0xffff_ffff);
const signedInt = (v: unknown): number => (typeof v === 'number' && Number.isSafeInteger(v) ? v : bad());
const list = <T>(v: unknown, f: (x: unknown) => T): T[] => (Array.isArray(v) ? v.map(f) : bad());
const oneOf = <T extends string>(v: unknown, allowed: readonly T[]): T => {
  const s = text(v);
  return (allowed as readonly string[]).includes(s) ? (s as T) : bad();
};
const opt = <T>(o: Rec, k: string, f: (x: unknown) => T): T | undefined =>
  o[k] === undefined ? undefined : f(o[k]);
const maybe = <K extends string, T>(k: K, v: T | undefined): { readonly [P in K]?: T } =>
  (v === undefined ? {} : { [k]: v }) as { readonly [P in K]?: T };

const KINDS = ['mac', 'ios', 'agent-vm', 'agent-cf'] as const;
const ROLES = ['owner', 'agent'] as const;
const TIERS = ['human', 'agent'] as const;

const wrapChain = (v: unknown): WrapChain => {
  const o = rec(v);
  return { prev: text(o['prev']), revokedSet: list(o['revokedSet'], text) };
};

const wrapFields = (o: Rec): { signer?: string; sig?: string; revoked?: string; chain?: WrapChain } => ({
  ...maybe('signer', opt(o, 'signer', text)),
  ...maybe('sig', opt(o, 'sig', text)),
  ...maybe('revoked', opt(o, 'revoked', text)),
  ...maybe('chain', opt(o, 'chain', wrapChain)),
});

export function parseWrapReply(raw: unknown): VaultWrapReply {
  const o = rec(dropNulls(raw));
  return { epoch: u32(o['epoch']), wrap: text(o['wrap']), ...wrapFields(o) };
}

function approval(v: unknown): Approval {
  const o = rec(v);
  const d = rec(o['device']);
  return {
    v: signedInt(o['v']),
    pairingId: text(o['pairingId']),
    relayId: text(o['relayId']),
    approverDeviceId: text(o['approverDeviceId']),
    device: {
      deviceId: text(d['deviceId']),
      signPub: text(d['signPub']),
      kxPub: text(d['kxPub']),
      kind: oneOf(d['kind'], KINDS),
    },
    role: oneOf(o['role'], ROLES),
    vaultEpoch: u32(o['vaultEpoch']),
    wraps: list(o['wraps'], (w) => {
      const x = rec(w);
      return { deviceId: text(x['deviceId']), wrap: text(x['wrap']), ...wrapFields(x) };
    }),
    ...maybe(
      'trustedDeviceIds',
      opt(o, 'trustedDeviceIds', (x) => list(x, text)),
    ),
    ...maybe(
      'trustedOwnerIds',
      opt(o, 'trustedOwnerIds', (x) => list(x, text)),
    ),
    ...maybe(
      'revokedDeviceIds',
      opt(o, 'revokedDeviceIds', (x) => list(x, text)),
    ),
    ...maybe('vaultDigest', opt(o, 'vaultDigest', text)),
    ...maybe('vaultIssuer', opt(o, 'vaultIssuer', text)),
  };
}

export const parseApproval = (raw: unknown): Approval => approval(dropNulls(raw));

function device(v: unknown): DeviceRecord {
  const o = rec(v);
  return {
    deviceId: text(o['deviceId']),
    kind: oneOf(o['kind'], KINDS),
    role: oneOf(o['role'], ROLES),
    signPub: text(o['signPub']),
    kxPub: text(o['kxPub']),
    ...maybe('approval', opt(o, 'approval', approval)),
    ...maybe('approvalSig', opt(o, 'approvalSig', text)),
    ...maybe('approvedBy', opt(o, 'approvedBy', text)),
    ...maybe('metaEnv', opt(o, 'metaEnv', text)),
    ...maybe('statusEnv', opt(o, 'statusEnv', text)),
    ...maybe('eligible', opt(o, 'eligible', bool)),
    ...maybe('score', opt(o, 'score', signedInt)),
    ...maybe(
      'tier',
      opt(o, 'tier', (x) => oneOf(x, TIERS)),
    ),
    ...maybe('viewing', opt(o, 'viewing', bool)),
    ...maybe('lastSeenMs', opt(o, 'lastSeenMs', signedInt)),
    ...maybe('revoked', opt(o, 'revoked', bool)),
    ...maybe(
      'leave',
      opt(o, 'leave', (x) => {
        const l = rec(x);
        return {
          vaultEpoch: u32(l['vaultEpoch']),
          timestamp: signedInt(l['timestamp']),
          sig: text(l['sig']),
        };
      }),
    ),
  };
}

export function parseDevices(raw: unknown): {
  readonly vaultEpoch: number;
  readonly devices: readonly DeviceRecord[];
} {
  const o = rec(dropNulls(raw));
  return { vaultEpoch: u32(o['vaultEpoch']), devices: list(o['devices'], device) };
}

const demand = (v: unknown): { viewers: number; waits: number } => {
  const o = rec(v);
  return { viewers: signedInt(o['viewers']), waits: signedInt(o['waits']) };
};

export function parseStatusReply(raw: unknown): StatusReply {
  const o = rec(dropNulls(raw));
  const l = rec(o['lease']);
  return {
    lease: {
      state: text(l['state']),
      epoch: int(l['epoch']),
      ...maybe('holder', opt(l, 'holder', text)),
      ...maybe('heldForMs', opt(l, 'heldForMs', signedInt)),
    },
    offer: bool(o['offer']),
    demand: demand(o['demand']),
    ...maybe('waitsCursor', opt(o, 'waitsCursor', signedInt)),
    ...maybe('eventsCursor', opt(o, 'eventsCursor', signedInt)),
    ...maybe('viewSeq', opt(o, 'viewSeq', signedInt)),
    ...maybe('vaultEpoch', opt(o, 'vaultEpoch', u32)),
    ...maybe('pendingRotation', opt(o, 'pendingRotation', bool)),
  } as StatusReply;
}

export function parseAcquireReply(raw: unknown): AcquireReply {
  const o = rec(dropNulls(raw));
  const h = opt(o, 'handoff', (x) => {
    const r = rec(x);
    return { blobId: text(r['blobId']), size: int(r['size']), leaseEpoch: int(r['leaseEpoch']) };
  });
  return { epoch: int(o['epoch']), ttlMs: signedInt(o['ttlMs']), ...maybe('handoff', h) };
}

export function parseRenewReply(raw: unknown): RenewReply {
  const o = rec(dropNulls(raw));
  return {
    ttlMs: signedInt(o['ttlMs']),
    yield: bool(o['yield']),
    demand: demand(o['demand']),
    ...maybe('waitsCursor', opt(o, 'waitsCursor', signedInt)),
  };
}

export function parseInfo(raw: unknown): RelayInfo {
  const o = rec(dropNulls(raw));
  text(o['relayVersion']);
  opt(o, 'features', (x) => {
    const f = rec(x);
    return { apns: bool(f['apns']), cloudAgent: bool(f['cloudAgent']) };
  });
  return {
    protocols: list(o['protocols'], signedInt),
    initialized: bool(o['initialized']),
    ...maybe('relayId', opt(o, 'relayId', text)),
  };
}

export function parsePairingResult(raw: unknown): PairingResultReply {
  const o = rec(dropNulls(raw));
  return {
    approval: approval(o['approval']),
    approvalSig: text(o['approvalSig']),
    approverSignPub: text(o['approverSignPub']),
    approverKxPub: text(o['approverKxPub']),
  };
}

export function parseLatestView(raw: unknown): LatestView {
  const o = rec(dropNulls(raw));
  return {
    leaseEpoch: int(o['leaseEpoch']),
    seq: int(o['seq']),
    receivedAt: signedInt(o['receivedAt']),
    viewEnv: text(o['viewEnv']),
  };
}

/** `{blobId}` of a created handoff. */
export function parseBlobId(raw: unknown): string {
  return text(rec(dropNulls(raw))['blobId']);
}

/** `{cursor}` of an accepted event batch or wait. */
export function parseCursor(raw: unknown): number {
  return signedInt(rec(dropNulls(raw))['cursor']);
}

export function parseEvents(raw: unknown): {
  readonly events: readonly StoredEvent[];
  readonly more: boolean;
} {
  const o = rec(dropNulls(raw));
  return {
    events: list(o['events'], (v): StoredEvent => {
      const e = rec(v);
      return {
        cursor: signedInt(e['cursor']),
        id: text(e['id']),
        collapseId: text(e['collapseId']),
        receivedAt: signedInt(e['receivedAt']),
        eventEnv: text(e['eventEnv']),
      };
    }),
    more: bool(o['more']),
  };
}

export function parseManifests(raw: unknown): readonly StoredManifest[] {
  return list(rec(dropNulls(raw))['manifests'], (v): StoredManifest => {
    const m = rec(v);
    return {
      deviceId: text(m['deviceId']),
      receivedAt: signedInt(m['receivedAt']),
      manifestEnv: text(m['manifestEnv']),
    };
  });
}

export function parseWaits(raw: unknown): readonly StoredWait[] {
  return list(rec(dropNulls(raw))['waits'], (v): StoredWait => {
    const w = rec(v);
    return {
      cursor: signedInt(w['cursor']),
      id: text(w['id']),
      expiresAt: signedInt(w['expiresAt']),
      creator: text(w['creator']),
      waitEnv: text(w['waitEnv']),
    };
  });
}

export function parseSharedPrefs(
  raw: unknown,
): { readonly version: number; readonly prefsEnv: string } | null {
  const o = rec(dropNulls(raw));
  const version = signedInt(o['version']);
  const prefsEnv = opt(o, 'prefsEnv', text);
  return prefsEnv === undefined ? null : { version, prefsEnv };
}
