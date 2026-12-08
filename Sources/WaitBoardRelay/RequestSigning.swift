// Signed requests and replay protection (DESIGN 2.4).
import Foundation
import Crypto

/// Server clock offset measured from `WB-Server-Time`, applied to every signed timestamp.
public final class ClockOffset {
    private var offset: Int64 = 0
    private let lock = NSLock()
    public init() {}
    public var milliseconds: Int64 { lock.lock(); defer { lock.unlock() }; return offset }

    /// `offset = serverTime - (sendTime + receiveTime) / 2`, all in unix ms.
    public func update(serverTime: Int64, sentAt: Int64, receivedAt: Int64) {
        let (sum, o1) = sentAt.addingReportingOverflow(receivedAt)
        let (d, o2) = serverTime.subtractingReportingOverflow(sum / 2)
        set(o1 || o2 ? nil : d)
    }
    /// After `401 clock_skew` the body carries the server time but no usable round trip.
    public func update(serverTime: Int64, now: Int64) {
        let (d, o) = serverTime.subtractingReportingOverflow(now)
        set(o ? nil : d)
    }
    /// The server's clock is its own claim: an offset beyond a year (or an overflow) is ignored and the last good one kept, so a hostile value cannot crash a signer.
    private func set(_ value: Int64?) {
        let limit: Int64 = 365 * 86_400 * 1000      // not `abs`: it traps on Int64.min
        guard let value, value >= -limit, value <= limit else { return }
        lock.lock(); offset = value; lock.unlock()
    }
    public func now(local: Date = Date()) -> Int64 {
        let (t, o) = Int64((local.timeIntervalSince1970 * 1000).rounded()).addingReportingOverflow(milliseconds)
        return o ? Int64((local.timeIntervalSince1970 * 1000).rounded()) : t
    }
}

public enum RequestSigning {
    public static let protocolVersion = "1"
    public static let maxSkewMs: Int64 = 120_000
    public static let nonceRetentionMs: Int64 = 300_000

    /// The path the relay signs (DESIGN 2.4): the WHATWG `pathname + search` of the request target, with no fragment and no empty query.
    /// Relay paths are plain lowercase segments with a numeric query, so the target is already canonical apart from a trailing `?` or `#`.
    public static func canonicalPath(_ target: String) -> String {
        var t = Substring(target)
        if let i = t.firstIndex(of: "#") { t = t[..<i] }
        if t.hasSuffix("?") { t = t.dropLast() }
        return String(t)
    }

    /// The string that is signed: `WB1\nMETHOD\npath\ntimestamp\nnonce\nsha256hex(body)` with no trailing newline.
    public static func signedString(method: String, path: String, timestamp: String, nonce: String, body: Data) -> String {
        ["WB1", method, path, timestamp, nonce, Hex.encode(SHA256.hash(data: body))].joined(separator: "\n")
    }

    /// The `WB-*` headers for a request. `nonce` is injectable for test vectors only.
    public static func headers(identity: DeviceIdentity, method: String, path rawPath: String, body: Data = Data(), timestamp: Int64, nonce: Data? = nil) throws -> [String: String] {
        let path = canonicalPath(rawPath)
        let n = Base64URL.encode(nonce ?? Data((0..<16).map { _ in UInt8.random(in: 0...255) }))
        let ts = String(timestamp)
        let sig = try identity.signKey.signature(for: Data(signedString(method: method, path: path, timestamp: ts, nonce: n, body: body).utf8))
        return ["WB-Protocol": protocolVersion, "WB-Device": identity.deviceId, "WB-Timestamp": ts, "WB-Nonce": n, "WB-Signature": Base64URL.encode(sig)]
    }

    public static func verify(signPub: Data, method: String, path: String, headers: [String: String], body: Data) -> Bool {
        guard let ts = headers["WB-Timestamp"], let n = headers["WB-Nonce"], let s = headers["WB-Signature"], let sig = Base64URL.decode(s),
              let key = StrictEd25519.publicKey(signPub) else { return false }
        return key.isValidSignature(sig, for: Data(signedString(method: method, path: path, timestamp: ts, nonce: n, body: body).utf8))
    }
}

public enum RequestRejection: String, Error, Equatable {
    case unknownDevice = "unknown_device", revoked, clockSkew = "clock_skew", replay, badSignature = "bad_signature"
}

/// The relay's checks (DESIGN 2.4). The nonce is only written once the signature verifies: an unauthenticated request must not be able to fill the table.
/// The Swift side uses it in the in-process fake relay of the tests and the vectors.
public final class RequestVerifier {
    private var nonces: [String: Int64] = [:]
    private var lastPurge: Int64 = 0
    private let lock = NSLock()
    public init() {}

    /// Number of nonces held, for tests.
    public var storedNonces: Int { lock.lock(); defer { lock.unlock() }; return nonces.count }

    public func check(signPub: Data?, revoked: Bool, deviceId: String, method: String, path: String, headers: [String: String], body: Data, serverNow: Int64) throws {
        guard let signPub else { throw RequestRejection.unknownDevice }
        if revoked { throw RequestRejection.revoked }
        // `ts` is the caller's number: compare without subtracting, so no value can overflow
        guard let ts = headers["WB-Timestamp"].flatMap(Int64.init), ts >= serverNow - RequestSigning.maxSkewMs, ts <= serverNow + RequestSigning.maxSkewMs else { throw RequestRejection.clockSkew }
        let k = deviceId + "|" + (headers["WB-Nonce"] ?? "")
        lock.lock()
        if serverNow - lastPurge >= 60_000 { nonces = nonces.filter { $0.value > serverNow }; lastPurge = serverNow }
        let seen = nonces[k].map { $0 > serverNow } ?? false
        lock.unlock()
        if seen { throw RequestRejection.replay }
        guard RequestSigning.verify(signPub: signPub, method: method, path: path, headers: headers, body: body) else { throw RequestRejection.badSignature }
        lock.lock(); defer { lock.unlock() }
        if let exp = nonces[k], exp > serverNow { throw RequestRejection.replay }       // the same request raced in between
        nonces[k] = serverNow + RequestSigning.nonceRetentionMs
    }
}
