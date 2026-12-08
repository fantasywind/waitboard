// A device's signed declaration that it leaves the relay (DESIGN 2.7). The relay only carries it; owners verify it before they treat a sign-out as real.
import Foundation
import Crypto

/// What a device that signs itself out sends along: `sig` covers `LeaveAttestation.message`. The relay stores and lists it verbatim and never verifies it.
public struct LeaveDeclaration: Codable, Equatable {
    public var vaultEpoch: UInt32
    public var timestamp: Int64          // unix ms, the leaving device's clock
    public var sig: String               // base64url Ed25519
    public init(vaultEpoch: UInt32, timestamp: Int64, sig: String) { self.vaultEpoch = vaultEpoch; self.timestamp = timestamp; self.sig = sig }
}

public enum LeaveAttestation {
    /// `"WBLEAVE1" || relayId (16) || deviceId (16) || u32be(vaultEpoch) || u64be(timestamp)`. The relay and the device are in it so a declaration cannot be moved to
    /// another relay or device; the epoch so it is good for one vault epoch only: once any rotation happened, a copy of it is worth nothing.
    package static func message(relayId: Data, deviceId: Data, vaultEpoch: UInt32, timestamp: Int64) -> Data {
        var d = Data("WBLEAVE1".utf8) + relayId + deviceId + u32beBytes(vaultEpoch)
        d.appendU64(UInt64(bitPattern: timestamp))
        return d
    }

    /// A declaration older than this is not acted on by itself: a copy that sat on the relay for a week is more likely a leftover than a sign-out, so the owner
    /// is asked (`unconfirmedRevocations`) like for a bare flag. One in the future is judged by `verify`'s plausibility check.
    public static let maxAge: TimeInterval = 7 * 24 * 3600

    public static func isFresh(_ leave: LeaveDeclaration, now: Date = Date()) -> Bool {
        let age = now.timeIntervalSince1970 - Double(leave.timestamp) / 1000
        return age <= maxAge
    }

    public static func sign(identity: DeviceIdentity, relayId: Data, vaultEpoch: UInt32, now: Date = Date()) throws -> LeaveDeclaration {
        let ts = Int64((now.timeIntervalSince1970 * 1000).rounded())
        let sig = try identity.signKey.signature(for: message(relayId: relayId, deviceId: identity.deviceIdBytes, vaultEpoch: vaultEpoch, timestamp: ts))
        return LeaveDeclaration(vaultEpoch: vaultEpoch, timestamp: ts, sig: Base64URL.encode(sig))
    }

    /// True when `leave` is a signature by the key `signPub` over this relay, this device and this epoch, with a plausible time. `deviceId` must be the id
    /// `signPub` and `kxPub` hash to; the caller checks that the device is one it trusts and that `vaultEpoch` is the epoch it holds.
    public static func verify(_ leave: LeaveDeclaration, deviceId: String, signPub: Data, kxPub: Data, relayId: Data, now: Date = Date()) -> Bool {
        guard DeviceIdentity.isCanonical(deviceId), DeviceIdentity.deviceId(signPub: signPub, kxPub: kxPub) == deviceId, let idBytes = DeviceIdentity.idBytes(of: deviceId),
              ViewFreshness.plausible(ms: leave.timestamp, now: now), let sig = Base64URL.decode(leave.sig), let key = StrictEd25519.publicKey(signPub) else { return false }
        return key.isValidSignature(sig, for: message(relayId: relayId, deviceId: idBytes, vaultEpoch: leave.vaultEpoch, timestamp: leave.timestamp))
    }
}
