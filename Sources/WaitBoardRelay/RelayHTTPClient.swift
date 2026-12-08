// The HTTP implementation of `RelayAPI`: signed requests (2.4), the clock offset, one retry on `clock_skew`, error decoding.
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Crypto
import WaitBoardCore

public final class RelayHTTPClient: RelayAPI {
    public let baseURL: String
    private let identity: DeviceIdentity
    private let transport: HTTPTransport
    public let clockOffset: ClockOffset
    public var clockOffsetMs: Int64 { clockOffset.milliseconds }

    public init(baseURL: String, identity: DeviceIdentity, transport: HTTPTransport = URLSessionTransport(), clockOffset: ClockOffset = ClockOffset()) {
        self.baseURL = baseURL.hasSuffix("/") ? String(baseURL.dropLast()) : baseURL
        self.identity = identity; self.transport = transport; self.clockOffset = clockOffset
    }

    // MARK: transport

    struct ErrorBody: Decodable {
        struct Inner: Decodable { var code: String; var message: String?; var retryAfterMs: Int?; var serverTime: Int64? }
        var error: Inner
    }

    /// Send a signed request. `signed: false` for the few unauthenticated endpoints.
    @discardableResult
    func send(_ method: String, _ path: String, body: Data? = nil, contentType: String = "application/json", signed: Bool = true,
              extraHeaders: [String: String] = [:], retryOnSkew: Bool = true) throws -> HTTPReply {
        guard let url = URL(string: baseURL + path) else { throw RelayAPIError.unreachable("bad url") }
        var req = URLRequest(url: url)
        req.httpMethod = method
        if let body { req.httpBody = body; req.setValue(contentType, forHTTPHeaderField: "Content-Type") }
        extraHeaders.forEach { req.setValue($1, forHTTPHeaderField: $0) }
        let sentAt = Int64(Date().timeIntervalSince1970 * 1000)
        if signed {
            let h = try RequestSigning.headers(identity: identity, method: method, path: path, body: body ?? Data(), timestamp: clockOffset.now())
            h.forEach { req.setValue($1, forHTTPHeaderField: $0) }
        }
        let reply: HTTPReply
        do { reply = try transport.send(req) } catch { throw RelayAPIError.unreachable(String(describing: error)) }
        let receivedAt = Int64(Date().timeIntervalSince1970 * 1000)
        if let st = reply.headers["wb-server-time"].flatMap(Int64.init) { clockOffset.update(serverTime: st, sentAt: sentAt, receivedAt: receivedAt) }
        guard !(200..<300).contains(reply.status) else { return reply }
        if let e = try? JSONDecoder().decode(ErrorBody.self, from: reply.body) {
            if e.error.code == "clock_skew", retryOnSkew, let st = e.error.serverTime {
                clockOffset.update(serverTime: st, now: receivedAt)
                return try send(method, path, body: body, contentType: contentType, signed: signed, extraHeaders: extraHeaders, retryOnSkew: false)
            }
            throw RelayAPIError.http(status: reply.status, code: e.error.code, message: e.error.message ?? "", retryAfterMs: e.error.retryAfterMs)
        }
        throw RelayAPIError.http(status: reply.status, code: reply.status >= 500 ? "unavailable" : "bad_request", message: "", retryAfterMs: nil)
    }

    private func json<T: Decodable>(_ type: T.Type, _ r: HTTPReply) throws -> T {
        do { return try JSONDecoder().decode(T.self, from: r.body) } catch { throw RelayAPIError.unreachable("malformed reply: \(error)") }
    }

    @discardableResult
    private func post<B: Encodable>(_ path: String, _ body: B) throws -> HTTPReply { try send("POST", path, body: try JSONEncoder().encode(body)) }

    /// The signed upgrade request for `GET /v1/ws` (7.1). The caller opens the WebSocket with it.
    public func webSocketRequest() throws -> URLRequest {
        guard let url = URL(string: baseURL + "/v1/ws") else { throw RelayAPIError.unreachable("bad url") }
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        let h = try RequestSigning.headers(identity: identity, method: "GET", path: "/v1/ws", body: Data(), timestamp: clockOffset.now())
        h.forEach { req.setValue($1, forHTTPHeaderField: $0) }
        return req
    }

    // MARK: unsigned and setup

    public func info() throws -> RelayInfo { try json(RelayInfo.self, try send("GET", "/v1/info", signed: false)) }

    // MARK: lease

    public func postStatus(_ status: StatusBody) throws -> StatusReply { try json(StatusReply.self, try post("/v1/status", status)) }
    public func acquire() throws -> AcquireReply { try json(AcquireReply.self, try send("POST", "/v1/lease/acquire", body: Data("{}".utf8))) }

    public func renew(epoch: UInt64, status: StatusBody) throws -> RenewReply {
        struct B: Encodable { var epoch: UInt64; var status: StatusBody }
        return try json(RenewReply.self, try post("/v1/lease/renew", B(epoch: epoch, status: status)))
    }

    public func release(epoch: UInt64, reason: String, handoffBlobId: String?) throws {
        struct B: Encodable { var epoch: UInt64; var reason: String; var handoffBlobId: String? }
        try post("/v1/lease/release", B(epoch: epoch, reason: Self.reasonCode(reason), handoffBlobId: handoffBlobId))
    }

    /// The relay accepts `[a-z_]{1,32}`.
    static func reasonCode(_ r: String) -> String {
        let s = String(r.lowercased().map { ($0 >= "a" && $0 <= "z") ? $0 : "_" }.prefix(32))
        return s.isEmpty ? "released" : s
    }

    // MARK: blobs

    public func postView(_ view: ViewPost) throws { try post("/v1/blobs/view", view) }

    public func latestView() throws -> LatestView? {
        do { return try json(LatestView.self, try send("GET", "/v1/blobs/view/latest")) } catch let e as RelayAPIError where e.code == "not_found" { return nil }
    }

    public func createHandoff(leaseEpoch: UInt64, size: Int, chunks: Int) throws -> String {
        struct B: Encodable { var leaseEpoch: UInt64; var size: Int; var chunks: Int }
        struct R: Decodable { var blobId: String }
        return try json(R.self, try post("/v1/blobs/handoff", B(leaseEpoch: leaseEpoch, size: size, chunks: chunks))).blobId
    }

    public func putHandoffChunk(blobId: String, index: Int, data: Data) throws {
        try send("PUT", "/v1/blobs/handoff/\(blobId)/chunks/\(index)", body: data, contentType: "application/octet-stream")
    }

    public func commitHandoff(blobId: String, sha256: String) throws {
        struct B: Encodable { var sha256: String }
        try post("/v1/blobs/handoff/\(blobId)/commit", B(sha256: sha256))
    }

    public func getHandoff(blobId: String) throws -> Data { try send("GET", "/v1/blobs/handoff/\(blobId)").body }

    // MARK: events, manifests, waits

    public func postEvents(leaseEpoch: UInt64, events: [EventPost]) throws -> Int64 {
        struct B: Encodable { var leaseEpoch: UInt64; var events: [EventPost] }
        struct R: Decodable { var cursor: Int64 }
        return try json(R.self, try post("/v1/events", B(leaseEpoch: leaseEpoch, events: events))).cursor
    }

    public func events(after cursor: Int64, limit: Int) throws -> (events: [StoredEvent], more: Bool) {
        struct R: Decodable { var events: [StoredEvent]; var more: Bool }
        let r = try json(R.self, try send("GET", "/v1/events?after=\(cursor)&limit=\(limit)"))
        return (r.events, r.more)
    }

    public func putManifest(_ envelope: Data) throws { try send("PUT", "/v1/manifests/self", body: envelope, contentType: "application/octet-stream") }

    public func manifests() throws -> [StoredManifest] {
        struct R: Decodable { var manifests: [StoredManifest] }
        return try json(R.self, try send("GET", "/v1/manifests")).manifests
    }

    public func postWait(id: String, expiresAt: Int64, waitEnv: String) throws -> Int64 {
        struct B: Encodable { var id: String; var expiresAt: Int64; var waitEnv: String }
        struct R: Decodable { var cursor: Int64 }
        return try json(R.self, try post("/v1/waits", B(id: id, expiresAt: expiresAt, waitEnv: waitEnv))).cursor
    }

    public func deleteWait(id: String) throws { try send("DELETE", "/v1/waits/\(id)") }

    public func waits(after cursor: Int64) throws -> [StoredWait] {
        struct R: Decodable { var waits: [StoredWait] }
        return try json(R.self, try send("GET", "/v1/waits?after=\(cursor)")).waits
    }

    // MARK: devices and vault

    public func devices() throws -> (vaultEpoch: UInt32, devices: [DeviceRecord]) {
        struct R: Decodable { var vaultEpoch: UInt32; var devices: [DeviceRecord] }
        let r = try json(R.self, try send("GET", "/v1/devices"))
        return (r.vaultEpoch, r.devices)
    }

    public func vaultWrap(epoch: UInt32?) throws -> VaultWrapReply { try json(VaultWrapReply.self, try send("GET", "/v1/vault/wrap" + (epoch.map { "?epoch=\($0)" } ?? ""))) }

    // MARK: management (owner devices)

    public func setup(secret: String, device: SetupDevice, vault: VaultRotation) throws -> (relayId: String, deviceId: String) {
        struct B: Encodable { var setupSecret: String; var device: SetupDevice; var vault: VaultRotation }
        struct R: Decodable { var relayId: String; var deviceId: String }
        let r = try json(R.self, try post("/v1/setup", B(setupSecret: secret, device: device, vault: vault)))
        return (r.relayId, r.deviceId)
    }

    public func createPairing(id: String, expiresInSec: Int = 300) throws {
        struct B: Encodable { var pairingId: String; var expiresInSec: Int }
        try post("/v1/pairings", B(pairingId: id, expiresInSec: expiresInSec))
    }

    public func claimPairing(id: String, claim: PairingClaim) throws {
        try send("POST", "/v1/pairings/\(id)/claim", body: try JSONEncoder().encode(claim), signed: false)
    }

    public struct PairingState: Decodable { public var state: String; public var claim: PairingClaim? }
    public func pairing(id: String) throws -> PairingState { try json(PairingState.self, try send("GET", "/v1/pairings/\(id)")) }

    public func approvePairing(id: String, approval: Approval, signature: String) throws {
        struct B: Encodable { var approval: Approval; var approvalSig: String }
        try post("/v1/pairings/\(id)/approve", B(approval: approval, approvalSig: signature))
    }

    public func cancelPairing(id: String) throws { try send("POST", "/v1/pairings/\(id)/cancel", body: Data("{}".utf8)) }

    public struct PairingResult: Decodable { public var approval: Approval; public var approvalSig: String; public var approverSignPub: String; public var approverKxPub: String }
    /// nil while the approval is still pending (`202`).
    public func pairingResult(id: String) throws -> PairingResult? {
        let r = try send("GET", "/v1/pairings/\(id)/result")
        return r.status == 202 ? nil : try json(PairingResult.self, r)
    }

    /// Revoking someone else carries the rotation. A device revoking itself sends none: the relay ignores wraps from the device that leaves
    /// and asks an owner to rotate (`rotationPending`). It sends its signed `leave` declaration instead (2.7), which the relay keeps and hands to the owners.
    public func revoke(deviceId: String, rotation: VaultRotation?, leave: LeaveDeclaration? = nil) throws {
        struct B: Encodable { var vault: VaultRotation?; var leave: LeaveDeclaration? }
        try post("/v1/devices/\(deviceId)/revoke", B(vault: rotation, leave: leave))
    }

    public func rotateVault(_ rotation: VaultRotation) throws {
        struct B: Encodable { var vault: VaultRotation }
        try post("/v1/vault/rotate", B(vault: rotation))
    }

    // MARK: cloud agent (owner devices, DESIGN 8.3)

    /// `POST /v1/agent/cloud`: registers the agent and hands the relay its sealed bundle. The request carries secrets: it is never logged, and `CloudAgentEnableRequest` prints a placeholder.
    public func enableCloudAgent(_ request: CloudAgentEnableRequest) throws { try post("/v1/agent/cloud", request) }

    public func cloudAgentStatus() throws -> CloudAgentStatus { try json(CloudAgentStatus.self, try send("GET", "/v1/agent/cloud")) }

    /// `DELETE /v1/agent/cloud` with the rotation that leaves the agent out.
    public func disableCloudAgent(rotation: VaultRotation) throws {
        struct B: Encodable { var vault: VaultRotation }
        try send("DELETE", "/v1/agent/cloud", body: try JSONEncoder().encode(B(vault: rotation)))
    }

    /// iOS only (DESIGN 7.5): the APNs device token, in clear because the relay has to address the push. `token` is the hex of the token bytes.
    /// The PUT replaces the whole registration, so every call sends all three tokens: a nil one clears it on the relay.
    /// `liveActivityStartToken`: the iOS 17.2 push-to-start token; `liveActivityToken`: the update token of the running activity.
    public func putPushToken(_ token: String, environment: String, liveActivityStartToken: String? = nil, liveActivityToken: String? = nil) throws {
        struct B: Encodable { var token: String; var environment: String; var liveActivityStartToken: String?; var liveActivityToken: String? }
        try send("PUT", "/v1/devices/self/push", body: try JSONEncoder().encode(B(token: token, environment: environment, liveActivityStartToken: liveActivityStartToken, liveActivityToken: liveActivityToken)))
    }

    public func putMeta(_ metaEnv: String) throws {
        struct B: Encodable { var metaEnv: String }
        try send("PUT", "/v1/devices/self/meta", body: try JSONEncoder().encode(B(metaEnv: metaEnv)))
    }

    public func sharedPrefs() throws -> (version: Int, prefsEnv: String)? {
        struct R: Decodable { var version: Int; var prefsEnv: String? }
        do {
            let r = try json(R.self, try send("GET", "/v1/shared-prefs"))
            return r.prefsEnv.map { (r.version, $0) }
        } catch let e as RelayAPIError where e.code == "not_found" { return nil }
    }

    public func putSharedPrefs(_ envelope: Data, ifMatch version: Int) throws -> Int {
        struct R: Decodable { var version: Int }
        return try json(R.self, try send("PUT", "/v1/shared-prefs", body: envelope, contentType: "application/octet-stream", extraHeaders: ["If-Match": String(version)])).version
    }

    public func admin(reset secret: String) throws {
        struct B: Encodable { var setupSecret: String; var confirm: String }
        try send("POST", "/v1/admin/reset", body: try JSONEncoder().encode(B(setupSecret: secret, confirm: "erase-everything")), signed: false)
    }
}

public struct SetupDevice: Codable, Equatable {
    public var deviceId: String
    public var signPub: String
    public var kxPub: String
    public var kind: DeviceKind
    public var role: DeviceRole
    public var encMeta: String
}
