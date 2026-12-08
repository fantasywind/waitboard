import Foundation
import Crypto

/// Ed25519 verification with the public key checks of RFC 8032 strict mode, matching the TypeScript client
/// (noble `zip215: false`, DESIGN engine 5.3 requirement 24). CryptoKit accepts a small-order public key such as the
/// identity point, for which R = identity and S = 0 verifies against any message; such a key and any non-canonical
/// encoding are refused here before CryptoKit sees the signature.
enum StrictEd25519 {
    /// The eight points of the torsion subgroup, sign bit cleared (libsodium `has_small_order`).
    private static let smallOrder: [[UInt8]] = [
        "0100000000000000000000000000000000000000000000000000000000000000",
        "c7176a703d4dd84fba3c0b760d10670f2a2053fa2c39ccc64ec7fd7792ac037a",
        "0000000000000000000000000000000000000000000000000000000000000000",
        "26e8958fc2b227b045c3f489f2ef98f0d5dfac05d3c63339b13802886d53fc05",
        "ecffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff7f",
    ].map { hex in stride(from: 0, to: hex.count, by: 2).map { i in
        UInt8(hex[hex.index(hex.startIndex, offsetBy: i) ..< hex.index(hex.startIndex, offsetBy: i + 2)], radix: 16)!
    } }

    /// True when `encoded` is a 32-byte point encoding that is canonical and not of small order.
    static func isAcceptablePublicKey(_ encoded: Data) -> Bool {
        guard encoded.count == 32 else { return false }
        var y = [UInt8](encoded)
        y[31] &= 0x7F
        // y >= p = 2^255 - 19 is a non-canonical encoding.
        if y[31] == 0x7F, y[1 ... 30].allSatisfy({ $0 == 0xFF }), y[0] >= 0xED { return false }
        return !smallOrder.contains(y)
    }

    /// The public key, or nil when it is malformed, non-canonical or of small order.
    static func publicKey(_ raw: Data) -> Curve25519.Signing.PublicKey? {
        guard isAcceptablePublicKey(raw) else { return nil }
        return try? Curve25519.Signing.PublicKey(rawRepresentation: raw)
    }
}
