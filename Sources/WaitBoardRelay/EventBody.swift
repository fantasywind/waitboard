// What an event envelope can carry. A Live Activity state travels in the same event envelope (DESIGN 7.5), told apart by `"type":"live"` inside the
// sealed body: the clear `live` field of a post is the relay's and cannot be trusted. Devices that read notifications skip such a body without a log line.
import Foundation
import WaitBoardCore

public enum EventBody: Codable {
    case notice(NoticeEvent)
    case live

    private struct Probe: Decodable { var type: String? }

    public init(from decoder: Decoder) throws {
        if try Probe(from: decoder).type == "live" { self = .live } else { self = .notice(try NoticeEvent(from: decoder)) }
    }

    public func encode(to encoder: Encoder) throws {
        switch self {
        case .notice(let e): try e.encode(to: encoder)
        case .live: throw EncodingError.invalidValue(self, .init(codingPath: [], debugDescription: "a live state is sealed as a LiveActivityState"))
        }
    }
}

extension RelaySession {
    /// A notification event, or nil for a Live Activity state (nothing to show or count here). Other failures throw as `openEvent` does.
    public func openNotice(id: String, envelope: String) throws -> (event: NoticeEvent, header: EnvelopeHeader)? {
        guard let opened = try openEvent(EventBody.self, id: id, envelope: envelope), case .notice(let e) = opened.event else { return nil }
        return (e, opened.header)
    }
}
