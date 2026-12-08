import Crypto
import Foundation
import XCTest
@testable import WaitBoardRelay

final class StrictEd25519Tests: XCTestCase {
    private func bytes(_ hex: String) -> Data {
        Data(stride(from: 0, to: hex.count, by: 2).map { i in
            UInt8(hex[hex.index(hex.startIndex, offsetBy: i) ..< hex.index(hex.startIndex, offsetBy: i + 2)], radix: 16)!
        })
    }

    func testTheIdentityPointWithAZeroSignatureIsRefusedForAnyMessage() {
        let identity = bytes("01" + String(repeating: "00", count: 31))
        XCTAssertNil(StrictEd25519.publicKey(identity))
        // CryptoKit alone accepts it: this is the gap the check closes.
        let raw = try? Curve25519.Signing.PublicKey(rawRepresentation: identity)
        let sig = identity + Data(count: 32)
        XCTAssertEqual(raw?.isValidSignature(sig, for: Data("anything".utf8)), true)
    }

    func testEverySmallOrderEncodingWithEitherSignBitIsRefused() {
        let torsion = [
            "0100000000000000000000000000000000000000000000000000000000000000",
            "c7176a703d4dd84fba3c0b760d10670f2a2053fa2c39ccc64ec7fd7792ac037a",
            "0000000000000000000000000000000000000000000000000000000000000000",
            "26e8958fc2b227b045c3f489f2ef98f0d5dfac05d3c63339b13802886d53fc05",
            "ecffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff7f",
        ]
        for hex in torsion {
            var key = bytes(hex)
            XCTAssertFalse(StrictEd25519.isAcceptablePublicKey(key), hex)
            key[31] |= 0x80
            XCTAssertFalse(StrictEd25519.isAcceptablePublicKey(key), hex + " with sign bit")
        }
    }

    func testNonCanonicalEncodingsAreRefusedAndARealKeyIsAccepted() {
        XCTAssertFalse(StrictEd25519.isAcceptablePublicKey(bytes("ed" + String(repeating: "ff", count: 30) + "7f")))
        XCTAssertFalse(StrictEd25519.isAcceptablePublicKey(bytes("ee" + String(repeating: "ff", count: 30) + "7f")))
        XCTAssertFalse(StrictEd25519.isAcceptablePublicKey(Data(count: 31)))
        let key = Curve25519.Signing.PrivateKey()
        let pub = StrictEd25519.publicKey(key.publicKey.rawRepresentation)
        let msg = Data("hello".utf8)
        XCTAssertEqual(pub?.isValidSignature(try! key.signature(for: msg), for: msg), true)
    }
}
