// What the APNs content-state and the ActivityKit ContentState carry (relay DESIGN 7.5): `{v: 2, id, c, s, w}`. `w` is the card sealed for this one phone under
// its own widget key (`LiveSeal`); `c` (the collapse id of the activity) and `s` (the stage) are what that sealing bound into its authenticated data, repeated in
// clear so the widget can rebuild it. The relay and APNs see none of the phase, counts or job names. The widget opens `w` with a key from a file of the app group
// container: it cannot read the keychain.
import Foundation

public struct LiveActivityWire: Codable, Hashable {
    public static let version = 2
    public var v: Int
    /// The event id of the post (for the logs of the holder and the relay; not part of the authenticated data).
    public var id: String
    /// The collapse id of the activity.
    public var c: String
    /// The stage the card was sealed under: `start`, `update` or `end`.
    public var s: String
    /// The sealed card, base64url.
    public var w: String
    public init(v: Int = LiveActivityWire.version, id: String, c: String, s: String, w: String) { self.v = v; self.id = id; self.c = c; self.s = s; self.w = w }

    /// A content state an older build left running (`{v: 1, id, e}`) or anything malformed decodes to an empty wire instead of failing, so the activity is kept and
    /// the widget draws the placeholder until the next state replaces it.
    public init(from decoder: Decoder) throws {
        let k = try decoder.container(keyedBy: Keys.self)
        v = (try? k.decode(Int.self, forKey: .v)) ?? 0
        id = (try? k.decode(String.self, forKey: .id)) ?? ""
        c = (try? k.decode(String.self, forKey: .c)) ?? ""
        s = (try? k.decode(String.self, forKey: .s)) ?? ""
        w = (try? k.decode(String.self, forKey: .w)) ?? ""
    }
    private enum Keys: String, CodingKey { case v, id, c, s, w }
}
