// The relay's request and reply shapes and the API a client talks through (Sources/WaitBoardRelay/RelayAPI.swift, DESIGN relay 9).
// The lease client and the session depend on this interface only, so the conformance driver and tests run them against a scripted relay.
import type { DeviceKind, DeviceRole, DeviceTier } from './identity';
import type { VaultRotation, WrapChain } from './vault';

export interface LeaseInfo {
  /** FREE | HELD | HANDOFF */
  readonly state: string;
  readonly holder?: string | null;
  readonly epoch: number;
  readonly heldForMs?: number;
}

export interface Demand {
  readonly viewers: number;
  readonly waits: number;
}
export const NO_DEMAND: Demand = { viewers: 0, waits: 0 };
export const sameDemand = (a: Demand, b: Demand): boolean => a.viewers === b.viewers && a.waits === b.waits;

export interface StatusBody {
  readonly eligible: boolean;
  readonly score: number;
  readonly tier: DeviceTier;
  readonly viewing: boolean;
  readonly ineligibleReason?: string;
  readonly protocol: number;
  readonly schema: number;
  readonly statusEnv?: string;
}

export interface StatusReply {
  readonly lease: LeaseInfo;
  readonly offer: boolean;
  readonly demand: Demand;
  readonly waitsCursor?: number;
  readonly eventsCursor?: number;
  readonly viewSeq?: number;
  readonly vaultEpoch?: number;
  readonly pendingRotation?: boolean;
}

export interface HandoffRef {
  readonly blobId: string;
  readonly size: number;
  readonly leaseEpoch: number;
}

export interface AcquireReply {
  readonly epoch: number;
  readonly ttlMs: number;
  readonly handoff?: HandoffRef;
}

export interface RenewReply {
  readonly ttlMs: number;
  readonly yield: boolean;
  readonly demand: Demand;
  readonly waitsCursor?: number;
}

export interface ViewPost {
  readonly leaseEpoch: number;
  readonly seq: number;
  readonly polledAt: number;
  readonly unchanged?: boolean;
  readonly viewEnv?: string;
}

export interface LatestView {
  readonly leaseEpoch: number;
  readonly seq: number;
  readonly receivedAt: number;
  readonly viewEnv: string;
}

export interface EventPost {
  readonly id: string;
  readonly collapseId: string;
  readonly targets: readonly string[];
  readonly eventEnv: string;
  /** A Live Activity stage (relay DESIGN 7.5), set by the holder. Absent for a plain notification. */
  readonly live?: 'start' | 'update' | 'end';
  /**
   * With `live`: the card sealed for the one target phone under its `liveKey` (`sealLiveWidget`, base64url). The relay puts it into the push's content state
   * untouched. A live post without it is delivered over the socket only (no push); it needs exactly one target.
   */
  readonly liveWidget?: string;
}

export interface StoredEvent {
  readonly cursor: number;
  readonly id: string;
  readonly collapseId: string;
  readonly receivedAt: number;
  readonly eventEnv: string;
}

export interface StoredWait {
  readonly cursor: number;
  readonly id: string;
  readonly expiresAt: number;
  readonly creator: string;
  readonly waitEnv: string;
}

export interface StoredManifest {
  readonly deviceId: string;
  readonly receivedAt: number;
  readonly manifestEnv: string;
}

export interface VaultWrapReply {
  readonly epoch: number;
  readonly wrap: string;
  readonly signer?: string;
  readonly sig?: string;
  readonly revoked?: string;
  readonly chain?: WrapChain;
}

export interface LeaveDeclaration {
  readonly vaultEpoch: number;
  /** Unix ms, the leaving device's clock. */
  readonly timestamp: number;
  /** base64url Ed25519. */
  readonly sig: string;
}

export interface ApprovalDevice {
  readonly deviceId: string;
  readonly signPub: string;
  readonly kxPub: string;
  readonly kind: DeviceKind;
}

export interface WrapRef {
  readonly deviceId: string;
  readonly wrap: string;
  readonly signer?: string;
  readonly sig?: string;
  readonly revoked?: string;
  readonly chain?: WrapChain;
}

/** What an owner signs when it admits a device (the shape the relay validates). */
export interface Approval {
  readonly v: number;
  readonly pairingId: string;
  readonly relayId: string;
  readonly approverDeviceId: string;
  readonly device: ApprovalDevice;
  readonly role: DeviceRole;
  readonly vaultEpoch: number;
  readonly wraps: readonly WrapRef[];
  readonly trustedDeviceIds?: readonly string[];
  readonly trustedOwnerIds?: readonly string[];
  readonly revokedDeviceIds?: readonly string[];
  readonly vaultDigest?: string;
  readonly vaultIssuer?: string;
}

/** A device as `GET /v1/devices` lists it. */
export interface DeviceRecord {
  readonly deviceId: string;
  readonly kind: DeviceKind;
  readonly role: DeviceRole;
  readonly signPub: string;
  readonly kxPub: string;
  readonly approval?: Approval;
  readonly approvalSig?: string;
  readonly approvedBy?: string;
  readonly metaEnv?: string;
  readonly statusEnv?: string;
  readonly eligible?: boolean;
  readonly score?: number;
  readonly tier?: DeviceTier;
  readonly viewing?: boolean;
  readonly lastSeenMs?: number;
  readonly revoked?: boolean;
  readonly leave?: LeaveDeclaration;
}

/** An error body from the relay, or no usable answer at all (network down, timeout, malformed reply). */
export class RelayApiError extends Error {
  constructor(
    readonly kind: 'http' | 'unreachable',
    readonly status: number = 0,
    /** Relay-controlled text: never shown, never logged unsanitized (requirement 25). */
    readonly relayCode: string | null = null,
  ) {
    super(kind === 'http' ? `http:${status}` : 'unreachable');
    this.name = 'RelayApiError';
  }
  get isUnreachable(): boolean {
    return this.kind === 'unreachable' || (this.kind === 'http' && this.status >= 500);
  }
}

/** Everything a device asks of the relay. Calls are async; callers serialize them (one tick at a time). */
export interface RelayApi {
  /** Relay clock minus this device's clock, in ms, as measured from the last reply (0 when unknown). */
  readonly clockOffsetMs: number;
  postStatus(status: StatusBody): Promise<StatusReply>;
  acquire(): Promise<AcquireReply>;
  renew(epoch: number, status: StatusBody): Promise<RenewReply>;
  release(epoch: number, reason: string, handoffBlobId: string | null): Promise<void>;
  postView(view: ViewPost): Promise<void>;
  latestView(): Promise<LatestView | null>;
  createHandoff(leaseEpoch: number, size: number, chunks: number): Promise<string>;
  putHandoffChunk(blobId: string, index: number, data: Uint8Array): Promise<void>;
  commitHandoff(blobId: string, sha256: string): Promise<void>;
  getHandoff(blobId: string): Promise<Uint8Array>;
  postEvents(leaseEpoch: number, events: readonly EventPost[]): Promise<number>;
  events(
    after: number,
    limit: number,
  ): Promise<{ readonly events: readonly StoredEvent[]; readonly more: boolean }>;
  putMeta(metaEnv: string): Promise<void>;
  sharedPrefs(): Promise<{ readonly version: number; readonly prefsEnv: string } | null>;
  putManifest(envelope: Uint8Array): Promise<void>;
  manifests(): Promise<readonly StoredManifest[]>;
  postWait(id: string, expiresAt: number, waitEnv: string): Promise<number>;
  deleteWait(id: string): Promise<void>;
  waits(after: number): Promise<readonly StoredWait[]>;
  devices(): Promise<{ readonly vaultEpoch: number; readonly devices: readonly DeviceRecord[] }>;
  vaultWrap(epoch: number | null): Promise<VaultWrapReply>;
}

export type { VaultRotation };
