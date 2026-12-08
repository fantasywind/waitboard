// Byte and text encodings the relay protocol uses: base32 ids, base64url, hex, big-endian integers, canonical JSON.
import Foundation

public enum Base32 {
    private static let alphabet = Array("abcdefghijklmnopqrstuvwxyz234567".utf8)
    private static let decodeTable: [UInt8: UInt8] = Dictionary(uniqueKeysWithValues: alphabet.enumerated().map { ($1, UInt8($0)) })

    /// Lowercase RFC 4648 without padding.
    public static func encode(_ bytes: some Sequence<UInt8>) -> String {
        var out = [UInt8](), acc = 0, bits = 0
        for b in bytes {
            acc = (acc << 8) | Int(b); bits += 8
            while bits >= 5 { out.append(alphabet[(acc >> (bits - 5)) & 31]); bits -= 5 }
            acc &= (1 << bits) - 1
        }
        if bits > 0 { out.append(alphabet[(acc << (5 - bits)) & 31]) }
        return String(decoding: out, as: UTF8.self)
    }

    /// Strict: lowercase alphabet only, a length that can come from whole bytes, and zero padding bits. One byte string has exactly one spelling.
    public static func decode(_ s: String) -> Data? {
        var out = Data(), acc = 0, bits = 0
        for c in s.utf8 {
            guard let v = decodeTable[c] else { return nil }
            acc = (acc << 5) | Int(v); bits += 5
            if bits >= 8 { out.append(UInt8((acc >> (bits - 8)) & 0xff)); bits -= 8 }
            acc &= (1 << bits) - 1
        }
        guard bits < 5, acc == 0 else { return nil }
        return out
    }
}

public enum Base64URL {
    public static func encode(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    public static func decode(_ s: String) -> Data? {
        guard s.utf8.allSatisfy({ ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x41 && $0 <= 0x5a) || ($0 >= 0x61 && $0 <= 0x7a) || $0 == 0x2d || $0 == 0x5f }),
              s.count % 4 != 1 else { return nil }
        var t = s.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        t += String(repeating: "=", count: (4 - t.count % 4) % 4)
        return Data(base64Encoded: t)
    }
}

public enum Hex {
    public static func encode(_ bytes: some Sequence<UInt8>) -> String { bytes.map { String(format: "%02x", $0) }.joined() }
}

extension Data {
    func u32be(at i: Int) -> UInt32 { (0..<4).reduce(0) { ($0 << 8) | UInt32(self[startIndex + i + $1]) } }
    func u64be(at i: Int) -> UInt64 { (0..<8).reduce(0) { ($0 << 8) | UInt64(self[startIndex + i + $1]) } }
    mutating func appendU32(_ v: UInt32) { append(contentsOf: (0..<4).map { UInt8((v >> UInt32(24 - 8 * $0)) & 0xff) }) }
    mutating func appendU64(_ v: UInt64) { append(contentsOf: (0..<8).map { UInt8((v >> UInt64(56 - 8 * $0)) & 0xff) }) }
}

public func u32beBytes(_ v: UInt32) -> Data { var d = Data(); d.appendU32(v); return d }

/// JSON with recursively sorted keys and no whitespace: the byte form that signatures over structured data cover.
/// Strings are escaped exactly as `JSON.stringify` does (only `"`, `\`, control characters), so the relay computes the same bytes.
public enum CanonicalJSON {
    public indirect enum Value: Equatable {
        case null, bool(Bool), int(Int64), string(String), array([Value]), object([String: Value])
    }

    public static func encode(_ v: Value) -> String {
        switch v {
        case .null: return "null"
        case .bool(let b): return b ? "true" : "false"
        case .int(let i): return String(i)
        case .string(let s): return quote(s)
        case .array(let a): return "[" + a.map(encode).joined(separator: ",") + "]"
        case .object(let o):
            // JSON.stringify callers sort by UTF-16 code units
            let keys = o.keys.sorted { Array($0.utf16).lexicographicallyPrecedes(Array($1.utf16)) }
            return "{" + keys.map { quote($0) + ":" + encode(o[$0]!) }.joined(separator: ",") + "}"
        }
    }

    public static func quote(_ s: String) -> String {
        var out = "\""
        for u in s.unicodeScalars {
            switch u {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\u{08}": out += "\\b"
            case "\u{0C}": out += "\\f"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            default:
                if u.value < 0x20 { out += String(format: "\\u%04x", u.value) } else { out.unicodeScalars.append(u) }
            }
        }
        return out + "\""
    }
}
