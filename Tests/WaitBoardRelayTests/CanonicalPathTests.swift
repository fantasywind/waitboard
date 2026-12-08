import XCTest
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import WaitBoardCore
@testable import WaitBoardRelay

/// DESIGN 2.4: the signed path is the WHATWG `pathname + search` of what is actually sent.
final class CanonicalPathTests: XCTestCase {
    private final class Capture: HTTPTransport {
        var requests: [URLRequest] = []
        func send(_ request: URLRequest) throws -> HTTPReply {
            requests.append(request)
            return HTTPReply(status: 200, headers: [:], body: Data(#"{"events":[],"more":false}"#.utf8))
        }
    }

    func testRequestWithQueryIsSignedOverPathAndQueryAsSent() throws {
        let identity = DeviceIdentity()
        let t = Capture()
        let api = RelayHTTPClient(baseURL: "https://relay.test", identity: identity, transport: t)
        _ = try api.events(after: 812, limit: 50)
        let req = try XCTUnwrap(t.requests.first)
        let c = try XCTUnwrap(URLComponents(url: try XCTUnwrap(req.url), resolvingAgainstBaseURL: false))
        let sent = c.percentEncodedPath + (c.percentEncodedQuery.map { "?" + $0 } ?? "")
        XCTAssertEqual(sent, "/v1/events?after=812&limit=50")
        // header-name case differs between Foundation implementations, so read them by field name
        let h = Dictionary(uniqueKeysWithValues: ["WB-Timestamp", "WB-Nonce", "WB-Signature"].compactMap { n in req.value(forHTTPHeaderField: n).map { (n, $0) } })
        XCTAssertTrue(RequestSigning.verify(signPub: identity.signPub, method: "GET", path: sent, headers: h, body: Data()))
        XCTAssertFalse(RequestSigning.verify(signPub: identity.signPub, method: "GET", path: "/v1/events", headers: h, body: Data()), "the query is part of the signature")
    }

    func testEmptyQueryAndFragmentAreDropped() {
        XCTAssertEqual(RequestSigning.canonicalPath("/v1/events?"), "/v1/events")
        XCTAssertEqual(RequestSigning.canonicalPath("/v1/events?after=1#x"), "/v1/events?after=1")
        XCTAssertEqual(RequestSigning.canonicalPath("/v1/status"), "/v1/status")
    }
}
