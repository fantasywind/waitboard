// The relay's request and reply shapes (DESIGN 9) and the API a client talks through. The lease client depends on the protocol only,
// so tests drive it with an in-process relay.
import Foundation
import WaitBoardCore

public struct LeaseInfo: Codable, Equatable {
    public var state: String          // FREE | HELD | HANDOFF
    public var holder: String?
    public var epoch: UInt64
    public var heldForMs: Int64?
    public init(state: String, holder: String?, epoch: UInt64, heldForMs: Int64? = nil) { self.state = state; self.holder = holder; self.epoch = epoch; self.heldForMs = heldForMs }
}

public struct Demand: Codable, Equatable {
    public var viewers: Int
    public var waits: Int
    public init(viewers: Int = 0, waits: Int = 0) { self.viewers = viewers; self.waits = waits }
}

/// `eligible`, `score`, `tier`, `viewing`, `ineligibleReason`, protocol and schema versions, and the encrypted raw inputs.
public struct StatusBody: Codable, Equatable {
    public var eligible: Bool
    public var score: Int
    public var tier: DeviceTier
    public var viewing: Bool
    public var ineligibleReason: String?
    public var `protocol`: Int
    public var schema: Int
    public var statusEnv: String?

    public init(_ s: ElectionStatus, protocolVersion: Int = 1, schema: Int = 1, statusEnv: String? = nil) {
        eligible = s.eligible; score = s.score; tier = s.tier; viewing = s.viewing; ineligibleReason = s.reason?.rawValue
        self.protocol = protocolVersion; self.schema = schema; self.statusEnv = statusEnv
    }
}

public struct StatusReply: Codable, Equatable {
    public var lease: LeaseInfo
    public var offer: Bool
    public var demand: Demand
    public var waitsCursor: Int64?
    public var eventsCursor: Int64?
    public var viewSeq: Int64?
    public var vaultEpoch: UInt32?
    /// A device revoked itself and an owner has to rotate the vault key (`POST /v1/vault/rotate`).
    public var pendingRotation: Bool?
}

public struct HandoffRef: Codable, Equatable {
    public var blobId: String
    public var size: Int
    public var leaseEpoch: UInt64
    public init(blobId: String, size: Int, leaseEpoch: UInt64) { self.blobId = blobId; self.size = size; self.leaseEpoch = leaseEpoch }
}

public struct AcquireReply: Codable, Equatable {
    public var epoch: UInt64
    public var ttlMs: Int
    public var handoff: HandoffRef?
}

public struct RenewReply: Codable, Equatable {
    public var ttlMs: Int
    public var `yield`: Bool
    public var demand: Demand
    public var waitsCursor: Int64?
}

public struct ViewPost: Codable, Equatable {
    public var leaseEpoch: UInt64
    public var seq: UInt64
    public var polledAt: Int64
    public var unchanged: Bool?
    public var viewEnv: String?
}

public struct LatestView: Codable, Equatable {
    public var leaseEpoch: UInt64
    public var seq: UInt64
    public var receivedAt: Int64
    public var viewEnv: String
}

public struct EventPost: Codable, Equatable {
    public var id: String
    public var collapseId: String
    public var targets: [String]
    public var eventEnv: String
    /// A Live Activity stage (DESIGN 7.5), set by the holder: "start", "update" or "end". Absent for a plain notification.
    public var live: String?
    /// With `live`: the card sealed for the one target phone under its widget key (`LiveSeal`, base64url); the relay forwards it untouched as the `w` of the push.
    public var liveWidget: String?
    public init(id: String, collapseId: String, targets: [String], eventEnv: String, live: String? = nil, liveWidget: String? = nil) {
        self.id = id; self.collapseId = collapseId; self.targets = targets; self.eventEnv = eventEnv; self.live = live; self.liveWidget = liveWidget
    }
}

public struct StoredEvent: Codable, Equatable {
    public var cursor: Int64
    public var id: String
    public var collapseId: String
    public var receivedAt: Int64
    public var eventEnv: String
}

public struct StoredWait: Codable, Equatable {
    public var cursor: Int64
    public var id: String
    public var expiresAt: Int64
    public var creator: String
    public var waitEnv: String
}

public struct StoredManifest: Codable, Equatable {
    public var deviceId: String
    public var receivedAt: Int64
    public var manifestEnv: String
}

public struct RelayInfo: Codable, Equatable {
    public struct Features: Codable, Equatable { public var apns: Bool; public var cloudAgent: Bool }
    public var protocols: [Int]
    public var relayVersion: String
    public var initialized: Bool
    public var relayId: String?
    public var features: Features?
}

public struct VaultWrapReply: Codable, Equatable {
    public var epoch: UInt32
    public var wrap: String
    public var signer: String?
    public var sig: String?
    public var revoked: String?
    public var chain: WrapChain?
    public init(epoch: UInt32, wrap: String, signer: String? = nil, sig: String? = nil, revoked: String? = nil, chain: WrapChain? = nil) {
        self.epoch = epoch; self.wrap = wrap; self.signer = signer; self.sig = sig; self.revoked = revoked; self.chain = chain
    }
}

public extension RelayAPI {
    var clockOffsetMs: Int64 { 0 }
}

public enum RelayAPIError: Error, Equatable {
    /// The relay answered with an error body.
    case http(status: Int, code: String, message: String, retryAfterMs: Int?)
    /// Nothing usable came back (network down, timeout, malformed reply).
    case unreachable(String)

    public var code: String? { if case .http(_, let c, _, _) = self { return c }; return nil }
    /// Safe to write to a log: the code and message come from the relay, so they go through `LogSafe` (the message is not needed to see what happened).
    public var logText: String {
        switch self {
        case .http(let status, let code, _, _): return "http:\(status):\(LogSafe.clean(code))"
        case .unreachable: return "unreachable"
        }
    }
    public var isUnreachable: Bool { if case .unreachable = self { return true }; if case .http(let s, _, _, _) = self { return s >= 500 }; return false }
}

/// Everything a device asks of the relay. Every call blocks until the reply (or a failure) and may be called from any one serial queue.
public protocol RelayAPI: AnyObject {
    /// Relay clock minus this device's clock, in ms, as measured from the last reply (0 when unknown).
    var clockOffsetMs: Int64 { get }
    func info() throws -> RelayInfo
    func postStatus(_ status: StatusBody) throws -> StatusReply
    func acquire() throws -> AcquireReply
    func renew(epoch: UInt64, status: StatusBody) throws -> RenewReply
    func release(epoch: UInt64, reason: String, handoffBlobId: String?) throws

    func postView(_ view: ViewPost) throws
    func latestView() throws -> LatestView?
    func createHandoff(leaseEpoch: UInt64, size: Int, chunks: Int) throws -> String
    func putHandoffChunk(blobId: String, index: Int, data: Data) throws
    func commitHandoff(blobId: String, sha256: String) throws
    func getHandoff(blobId: String) throws -> Data

    func postEvents(leaseEpoch: UInt64, events: [EventPost]) throws -> Int64
    func events(after cursor: Int64, limit: Int) throws -> (events: [StoredEvent], more: Bool)

    /// This device's own metadata (name, model), sealed under the vault epoch it holds.
    func putMeta(_ metaEnv: String) throws
    /// The owners' shared preferences and their version (nil when there are none), and a replacement guarded by `If-Match` (`409 version_conflict` when another owner was first).
    func sharedPrefs() throws -> (version: Int, prefsEnv: String)?
    func putSharedPrefs(_ envelope: Data, ifMatch version: Int) throws -> Int
    func putManifest(_ envelope: Data) throws
    func manifests() throws -> [StoredManifest]
    func postWait(id: String, expiresAt: Int64, waitEnv: String) throws -> Int64
    func deleteWait(id: String) throws
    func waits(after cursor: Int64) throws -> [StoredWait]

    func devices() throws -> (vaultEpoch: UInt32, devices: [DeviceRecord])
    /// The wrap for `epoch` (the current one when nil). A device that was offline fetches each epoch in turn.
    func vaultWrap(epoch: UInt32?) throws -> VaultWrapReply
    /// Complete a rotation the relay is waiting for after a device revoked itself. Owners only; `409 vault_conflict` when none is pending.
    func rotateVault(_ rotation: VaultRotation) throws
}
