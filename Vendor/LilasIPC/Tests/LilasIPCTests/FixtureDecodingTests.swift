import XCTest
@testable import LilasIPC

final class FixtureDecodingTests: XCTestCase {
    private let decoder = JSONDecoder()

    private func decode<T: Decodable>(_ type: T.Type, _ name: String) throws -> T {
        try decoder.decode(T.self, from: Fixtures.data(name))
    }

    func testDecodesEveryGoldenFixture() throws {
        var covered: Set<String> = []
        func mark(_ name: String) { covered.insert(name) }

        let hello = try decode(IPCRequest<HelloParams>.self, "hello.request.json"); mark("hello.request.json")
        XCTAssertEqual(hello.params?.client?.name, "lilas-desktop")
        XCTAssertEqual(hello.params?.protocolVersion, "1.0")

        let helloResult = try decode(IPCResponse<HelloResult>.self, "hello.response.json"); mark("hello.response.json")
        XCTAssertEqual(helloResult.result, HelloResult(tool: "lilas", version: "0.1.0", protocolVersion: "1.0"))

        let caps = try decode(IPCRequest<EmptyParams>.self, "capabilities.request.json"); mark("capabilities.request.json")
        XCTAssertEqual(caps.method, "capabilities")

        let capsResult = try decode(IPCResponse<CapabilitiesResult>.self, "capabilities.response.json"); mark("capabilities.response.json")
        XCTAssertEqual(capsResult.result?.methods, IPCProtocol.Method.all)
        XCTAssertEqual(capsResult.result?.actions.map(\.risk), [.normal, .high])
        XCTAssertEqual(capsResult.result?.actions.last?.title, nil)

        _ = try decode(IPCRequest<EmptyParams>.self, "status.request.json"); mark("status.request.json")
        let status = try decode(IPCResponse<StatusResult>.self, "status.response.json"); mark("status.response.json")
        XCTAssertEqual(status.result?.health, .ok)
        XCTAssertEqual(status.result?.metrics.first?.series, [MetricPoint(ts: 1_765_800_000, value: 3)])
        XCTAssertEqual(status.result?.items.first, Item(id: "job-1", title: "nightly digest", state: "running", badges: ["loop"], actions: ["loop.pause"]))

        let subscribe = try decode(IPCRequest<SubscribeParams>.self, "subscribe.request.json"); mark("subscribe.request.json")
        XCTAssertEqual(subscribe.params, SubscribeParams(types: ["loop.job.failed"], minSeverity: .notice))
        let ack = try decode(IPCResponse<SubscribeResult>.self, "subscribe.response.json"); mark("subscribe.response.json")
        XCTAssertEqual(ack.result?.subscription, "sub-1")

        let invoke = try decode(IPCRequest<InvokeParams>.self, "invoke.request.json"); mark("invoke.request.json")
        XCTAssertEqual(invoke.params, InvokeParams(action: "loop.pause", args: ["minutes": 30]))
        let invoked = try decode(IPCResponse<InvokeResult>.self, "invoke.response.json"); mark("invoke.response.json")
        XCTAssertEqual(invoked.result, InvokeResult(ok: true, summary: "paused for 30 minutes"))

        let configGet = try decode(IPCRequest<ConfigGetParams>.self, "config.get.request.json"); mark("config.get.request.json")
        XCTAssertEqual(configGet.params?.keys, ["notifications.disabled"])
        let configValues = try decode(IPCResponse<ConfigGetResult>.self, "config.get.response.json"); mark("config.get.response.json")
        XCTAssertEqual(configValues.result?.values, ["notifications.disabled": false])

        let configSet = try decode(IPCRequest<ConfigSetParams>.self, "config.set.request.json"); mark("config.set.request.json")
        XCTAssertEqual(configSet.params?.values, ["notifications.disabled": true])
        let configSetResult = try decode(IPCResponse<ConfigSetResult>.self, "config.set.response.json"); mark("config.set.response.json")
        XCTAssertEqual(configSetResult.result, ConfigSetResult(ok: true, values: ["notifications.disabled": true]))

        let failure = try decode(IPCResponse<EmptyParams>.self, "error.method-not-found.json"); mark("error.method-not-found.json")
        XCTAssertEqual(failure.error?.code, IPCErrorCode.methodNotFound)
        XCTAssertNil(failure.result)

        let notification = try decode(EventNotification.self, "event.notification.json"); mark("event.notification.json")
        XCTAssertEqual(notification.params.event.severity, .warning)
        XCTAssertEqual(notification.params.event.actions, ["loop.retry"])
        XCTAssertTrue(notification.params.event.hasValidBody)

        // A new fixture without a case above fails here, not silently.
        XCTAssertEqual(covered, Set(Fixtures.names))
        XCTAssertEqual(Fixtures.names.count, 16)
    }

    func testRequestsEncodeBackToTheirFixtures() throws {
        func assertRoundTrip<P: Codable & Sendable>(_ type: IPCRequest<P>.Type, _ name: String) throws {
            let request = try decoder.decode(type, from: Fixtures.data(name))
            let encoded = try JSONEncoder().encode(request)
            XCTAssertEqual(
                try JSONSerialization.jsonObject(with: encoded) as? NSDictionary,
                try JSONSerialization.jsonObject(with: Fixtures.data(name)) as? NSDictionary,
                name
            )
        }
        try assertRoundTrip(IPCRequest<HelloParams>.self, "hello.request.json")
        try assertRoundTrip(IPCRequest<SubscribeParams>.self, "subscribe.request.json")
        try assertRoundTrip(IPCRequest<InvokeParams>.self, "invoke.request.json")
        try assertRoundTrip(IPCRequest<ConfigGetParams>.self, "config.get.request.json")
        try assertRoundTrip(IPCRequest<ConfigSetParams>.self, "config.set.request.json")
    }

    func testIgnoresUnknownFieldsAndAppliesDefaults() throws {
        let json = #"{"id":"a","title":"t","state":"s","future":{"x":1}}"#
        let item = try decoder.decode(Item.self, from: Data(json.utf8))
        XCTAssertEqual(item, Item(id: "a", title: "t", state: "s"))
    }

    func testProtocolVersionParsing() {
        XCTAssertEqual(ProtocolVersion("1.0"), ProtocolVersion(major: 1, minor: 0))
        XCTAssertNil(ProtocolVersion("1"))
        XCTAssertNil(ProtocolVersion("1.x"))
        XCTAssertNil(ProtocolVersion("1.0.0"))
    }

    func testSeverityOrderingAndDoNotDisturb() {
        XCTAssertTrue(Severity.info < .notice && Severity.notice < .warning && Severity.warning < .critical)
        XCTAssertEqual(Severity.allCases.filter(\.breaksThroughDoNotDisturb), [.critical])
    }
}
