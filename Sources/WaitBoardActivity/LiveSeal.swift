// The Live Activity card sealed for ONE iPhone's widget (relay DESIGN 7.5). The widget cannot read the keychain, so each iPhone has its own `liveKey` (32 random
// bytes, kept in a file of the app group container, published to the holders inside its sealed device metadata and never to the relay). A holder seals the card
// for each target phone under that key: `w = base64url(nonce12 || ChaCha20-Poly1305(liveKey, nonce12, aad, plaintext) || tag16)`. The TypeScript twin is
// packages/relay-crypto/src/live.ts; docs/relay/vectors/live-widget.json and the conformance vectors keep both byte for byte the same.
import Crypto
import Foundation
import WaitBoardCore

public enum LiveSealError: Error, Equatable {
    /// The key is not 32 bytes or the nonce not 12.
    case badKeyOrNonce
    /// A field of the authenticated data is longer than 65535 bytes.
    case fieldTooLong
    /// The sealed card would be longer than `LiveSeal.maxWireChars`.
    case tooLarge
}

/// What the sealing binds the card to: the phone that draws it, the activity (its collapse id) and the stage. A relay that hands the card to another phone,
/// another activity or another stage makes it fail to open.
public struct LiveSealContext: Equatable {
    public var target: String
    public var collapseId: String
    public var stage: String
    public init(target: String, collapseId: String, stage: String) { self.target = target; self.collapseId = collapseId; self.stage = stage }
}

/// Why a card was not drawn. Never carries any of the card (a debug build shows it on the card).
public enum LiveSealRefusal: String, Error, Equatable {
    case wire, size, encoding, authentication, body, age, type, version, rows
}

public enum LiveSeal {
    public static let label = "wb-live-v2"
    public static let keyBytes = 32, nonceBytes = 12, tagBytes = 16
    /// The longest `w` (base64url characters) a holder sends and the relay accepts; four rows of any text stay well below it.
    public static let maxWireChars = 3072
    /// The same horizon as the push's `stale-date` (8 h): an older card is not drawn.
    public static let maxAge: TimeInterval = 8 * 3600
    /// A card sealed this far ahead of the device clock is refused: 10 min, because the holder seals with the relay-corrected time and the phone's own clock may run behind.
    public static let maxAhead: TimeInterval = 600

    /// `"wb-live-v2" || (u16be length || utf8)` for the target, the collapse id and the stage: no field can run into the next.
    public static func aad(_ c: LiveSealContext) throws -> Data {
        var out = Data(label.utf8)
        for field in [c.target, c.collapseId, c.stage] {
            let b = Data(field.utf8)
            guard b.count <= 0xffff else { throw LiveSealError.fieldTooLong }
            out.append(UInt8(b.count >> 8)); out.append(UInt8(b.count & 0xff)); out.append(b)
        }
        return out
    }

    /// A fresh key for this device's widget.
    public static func newKey() -> Data { SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) } }

    // MARK: bytes

    /// Seals `plaintext`. The nonce is 12 fresh random bytes unless a test pins it (it must never be reused with a key).
    public static func sealBytes(_ plaintext: Data, key: Data, context: LiveSealContext, nonce: Data? = nil) throws -> String {
        let n = nonce ?? Data((0..<nonceBytes).map { _ in UInt8.random(in: 0...255) })
        guard key.count == keyBytes, n.count == nonceBytes else { throw LiveSealError.badKeyOrNonce }
        let box = try ChaChaPoly.seal(plaintext, using: SymmetricKey(data: key), nonce: ChaChaPoly.Nonce(data: n), authenticating: try aad(context))
        let w = base64urlEncode(box.combined)
        guard w.utf8.count <= maxWireChars else { throw LiveSealError.tooLarge }
        return w
    }

    /// The plaintext, or the reason it did not verify: wrong key, another phone, activity or stage, changed, truncated, oversized, not base64url.
    public static func openBytes(_ w: String, key: Data, context: LiveSealContext) -> Result<Data, LiveSealRefusal> {
        guard key.count == keyBytes, w.utf8.count <= maxWireChars else { return .failure(.size) }
        guard let d = base64urlDecode(w), d.count >= nonceBytes + tagBytes else { return .failure(.encoding) }
        guard let a = try? aad(context), let box = try? ChaChaPoly.SealedBox(combined: d),
              let plain = try? ChaChaPoly.open(box, using: SymmetricKey(data: key), authenticating: a) else { return .failure(.authentication) }
        return .success(plain)
    }

    // MARK: the card

    /// What is sealed: the card and the time (ms) it was sealed at, which the widget checks against its 8 hour horizon.
    struct Body: Codable { var sealedAt: Int64; var state: LiveActivityState }

    public static func seal(_ state: LiveActivityState, sealedAt: Date, key: Data, context: LiveSealContext, nonce: Data? = nil) throws -> String {
        let body = Body(sealedAt: Int64((sealedAt.timeIntervalSince1970 * 1000).rounded()), state: state)
        return try sealBytes(try WaitJSON.encoder.encode(body), key: key, context: context, nonce: nonce)
    }

    /// The card with the time it was sealed at. Refuses (fail closed, never throws) a card of another version, with nothing to draw or more rows than fit, one that
    /// is older than `maxAge` or sealed further ahead than `maxAhead`.
    public static func open(_ w: String, key: Data, context: LiveSealContext, now: Date) -> Result<(state: LiveActivityState, sealedAt: Date), LiveSealRefusal> {
        let plain: Data
        switch openBytes(w, key: key, context: context) { case .failure(let r): return .failure(r); case .success(let p): plain = p }
        guard let body = try? WaitJSON.decoder.decode(Body.self, from: plain) else { return .failure(.body) }
        let sealedAt = Date(timeIntervalSince1970: TimeInterval(body.sealedAt) / 1000)
        let age = now.timeIntervalSince(sealedAt)
        guard age <= maxAge, age >= -maxAhead else { return .failure(.age) }
        guard body.state.type == "live" else { return .failure(.type) }
        guard body.state.v == LiveActivityState.version else { return .failure(.version) }
        guard !body.state.rows.isEmpty, body.state.rows.count <= LiveSummary.maxRows else { return .failure(.rows) }
        return .success((body.state, sealedAt))
    }

    // MARK: base64url (strict characters, like the relay's)

    static func base64urlEncode(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    static func base64urlDecode(_ s: String) -> Data? {
        guard s.utf8.allSatisfy({ ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x41 && $0 <= 0x5a) || ($0 >= 0x61 && $0 <= 0x7a) || $0 == 0x2d || $0 == 0x5f }), s.utf8.count % 4 != 1 else { return nil }
        var t = s.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        t += String(repeating: "=", count: (4 - t.utf8.count % 4) % 4)
        return Data(base64Encoded: t)
    }
}
